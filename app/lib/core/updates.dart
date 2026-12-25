import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'api.dart';
import 'device.dart';

const appVersion = '0.9.0';

/// The public half of the key that signs releases. A test build brings its own.
const releaseKey = String.fromEnvironment(
  'PITOCORE_RELEASE_KEY',
  defaultValue:
      '3cbsKavBNjwmGSS34MCDmOEy6yUtC0kyRllJnanu1dDByzX3cGahfDgzskQetfp821hbS3UP0uuKgWeUQA6YWw==',
);
String get appPlatform => Platform.isAndroid ? 'android' : 'windows';

/// The name of each platform's file in a release.
const releaseFiles = {
  'android': 'PitoCORE.apk',
  'windows': 'PitoCORE-windows.zip',
};

/// Writes one file of a release to [target], from a paired machine or a public address.
typedef Fetch =
    Future<void> Function(
      String platform,
      String version,
      File target,
      int size, {
      void Function(double)? progress,
    });

List<int>? _version(String? value) {
  if (value == null ||
      !RegExp(r'^(0|[1-9][0-9]{0,8})(\.(0|[1-9][0-9]{0,8})){2}$')
          .hasMatch(value)) {
    return null;
  }
  return value.split('.').map(int.parse).toList();
}

bool newer(String? candidate, String installed) {
  final next = _version(candidate), current = _version(installed);
  if (next == null || current == null) return false;
  for (var i = 0; i < 3; i++) {
    if (next[i] != current[i]) return next[i] > current[i];
  }
  return false;
}

class AppRelease {
  AppRelease(this.platform, this.data, this.manifest, this.signature);

  final String platform, manifest, signature;
  final Json data;
  String get version => data['version'] as String;
  String get notes => data['notes'] as String? ?? '';
  int get size => data['size'] as int;
  String get filename => releaseFiles[platform]!;

  static AppRelease? from(Json updates, {String? platform}) {
    final kind = platform ?? appPlatform;
    if (updates case {
      'app': final Json app,
      'release': final String manifest,
      'signature': final String signature,
    }) {
      if (app[kind] case final Json data) {
        if (data case {
          'version': final String _,
          'size': final int _,
          'sha256': final String _,
        }) {
          return AppRelease(kind, data, manifest, signature);
        }
      }
    }
    return null;
  }

  Future<void> download(
    Fetch fetch,
    Device device,
    String cache,
    Future<void> Function(File file) install, {
    String key = releaseKey,
    String installed = appVersion,
    void Function(double)? progress,
  }) async {
    final folder = await Directory(cache)
        .create(recursive: true)
        .then((dir) => dir.createTemp('release-'));
    try {
      final file = File('${folder.path}${Platform.pathSeparator}$filename');
      if (size <= 0 || size > 2 * 1024 * 1024 * 1024) {
        throw const ApiError('update_size', 'The file size is invalid.');
      }
      await fetch(
        platform,
        version,
        file,
        size,
        progress: progress,
      );
      Json signed;
      try {
        final point = base64.decode(key),
            bytes = base64.decode(manifest),
            proof = base64.decode(signature);
        if (point.length != 64 ||
            proof.length != 64 ||
            !await device.verifyRelease(point, bytes, proof)) {
          throw const FormatException();
        }
        signed = jsonDecode(utf8.decode(bytes)) as Json;
      } on Exception {
        throw const ApiError(
          'update_signature',
          'Couldn\'t verify the update signature.',
        );
      } on TypeError {
        throw const ApiError(
          'update_signature',
          'The update information is invalid.',
        );
      }
      if (signed case {
        'version': final String verified,
        'files': final Json files,
      }) {
        if (!newer(verified, installed) || verified != version) {
          throw const ApiError(
            'update_version',
            'The downloaded version must be newer than the installed one.',
          );
        }
        if (files[platform] case {
          'name': final String name,
          'size': final int length,
          'sha256': final String digest,
        }) {
          if (name != filename ||
              length != size ||
              await file.length() != length) {
            throw const ApiError(
              'update_size',
              'The file size or name doesn\'t match.',
            );
          }
          if ((await sha256.bind(file.openRead()).first).toString() != digest) {
            throw const ApiError(
              'update_hash',
              'The download doesn\'t match the signed release.',
            );
          }
          await install(file);
          return;
        }
      }
      throw const ApiError(
        'update_signature',
        'The signed update information is missing.',
      );
    } finally {
      await folder.delete(recursive: true);
    }
  }
}

// Use Windows' ZIP reader, extracting ordinary files into a freshly created directory.
const _unzip = r'''
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.IO.Compression.FileSystem
$root = [IO.Path]::GetFullPath($env:PITO_UPDATE_STAGE).TrimEnd('\') + '\'
$zip = [IO.Compression.ZipFile]::OpenRead($env:PITO_UPDATE_ZIP)
try {
  foreach ($entry in $zip.Entries) {
    $name = $entry.FullName.Replace('\', '/')
    $folder = $name.EndsWith('/')
    $parts = $name.TrimEnd('/').Split('/')
    foreach ($part in $parts) {
      if ($part -notmatch '^[ A-Za-z0-9_.+-]+$' -or $part -match '[ .]$' -or
          $part -match '^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])(\.|$)') { throw 'Invalid ZIP path' }
    }
    if (($parts.Length -gt 1 -or $folder) -and $parts[0] -ne 'data') { throw 'Invalid ZIP directory' }
    if ($parts.Length -eq 1 -and !$folder -and $name -notmatch '^(pitocore\.exe|[a-zA-Z0-9_.-]+\.dll)$') {
      throw 'Invalid ZIP file'
    }
    $path = [IO.Path]::GetFullPath([IO.Path]::Combine($root, ($parts -join '\')))
    if (!$path.StartsWith($root, [StringComparison]::OrdinalIgnoreCase)) { throw 'Invalid ZIP path' }
    if ($folder) { [void][IO.Directory]::CreateDirectory($path); continue }
    [void][IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($path))
    $source = $entry.Open()
    try {
      $target = [IO.File]::Open($path, [IO.FileMode]::CreateNew)
      try { $source.CopyTo($target) } finally { $target.Dispose() }
    } finally { $source.Dispose() }
  }
} finally { $zip.Dispose() }
''';

// Run outside the installation so Flutter can release all of its mapped files.
const _swapWindows = r'''
$ErrorActionPreference = 'Stop'
$app = [IO.Path]::GetFullPath($env:PITO_UPDATE_APP)
$stage = [IO.Path]::GetFullPath($env:PITO_UPDATE_STAGE)
$parent = [IO.Path]::GetDirectoryName($app)
if ([IO.Path]::GetDirectoryName($stage) -ne $parent -or
    [IO.Path]::GetFileName($stage) -notlike '.pitocore-update-*') { exit 1 }
$previous = $app + '.pitocore-previous'
$backup = Join-Path $stage 'backup'
$incoming = Join-Path $stage 'incoming'
$displaced = Join-Path $stage 'displaced'
$ready = Join-Path $previous 'ready'
$moves = [Collections.Generic.List[object]]::new()

function Move-BundleEntry($item, [string]$destination) {
  if ($item.PSIsContainer) { [IO.Directory]::Move($item.FullName, $destination) }
  else { [IO.File]::Move($item.FullName, $destination) }
  $moves.Add(@{ Source = $item.FullName; Destination = $destination; Folder = $item.PSIsContainer })
}

function Copy-BundleEntry($item, [string]$destination) {
  if ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) { throw 'Unexpected bundle link' }
  if ($item.PSIsContainer) {
    [void][IO.Directory]::CreateDirectory($destination)
    foreach ($child in Get-ChildItem -LiteralPath $item.FullName -Force) {
      Copy-BundleEntry $child (Join-Path $destination $child.Name)
    }
  } else { [IO.File]::Copy($item.FullName, $destination) }
}

$owner = Get-Process -Id ([int]$env:PITO_UPDATE_PID)
[IO.File]::WriteAllText((Join-Path $stage 'waiting'), '')
if (!$owner.WaitForExit(30000)) {
  Remove-Item -LiteralPath $stage -Recurse -Force
  exit 1
}

$candidate = $null
$saved = $false
try {
  [void][IO.Directory]::CreateDirectory($backup)
  [void][IO.Directory]::CreateDirectory($displaced)
  $installed = @(Get-ChildItem -LiteralPath $app -Force | Where-Object {
    $_.Name -eq 'data' -or $_.Name -match '^(pitocore\.exe|.+\.dll)$'
  })
  foreach ($item in $installed) { Copy-BundleEntry $item (Join-Path $backup $item.Name) }
  # The previous bundle is complete and runnable before the first installed file moves.
  [IO.Directory]::Move($backup, $previous)
  $saved = $true
  $replacement = @(Get-ChildItem -LiteralPath $incoming -Force)
  foreach ($item in $installed) {
    if ($replacement.Name -contains $item.Name) { Move-BundleEntry $item (Join-Path $displaced $item.Name) }
  }
  foreach ($item in $replacement) {
    Move-BundleEntry $item (Join-Path $app $item.Name)
  }
  $env:PITO_UPDATE_READY = $ready
  $candidate = Start-Process -FilePath (Join-Path $app 'pitocore.exe') -WorkingDirectory $app -WindowStyle Normal -PassThru
  $deadline = [Diagnostics.Stopwatch]::StartNew()
  while (![IO.File]::Exists($ready)) {
    if ($candidate.HasExited -or $deadline.Elapsed.TotalSeconds -ge 45) { throw 'Updated app did not start' }
    Start-Sleep -Milliseconds 200
  }
} catch {
  Remove-Item Env:PITO_UPDATE_READY -ErrorAction SilentlyContinue
  if ($null -ne $candidate -and !$candidate.HasExited) {
    try { $candidate.Kill(); [void]$candidate.WaitForExit(5000) } catch { }
  }
  $restored = $true
  for ($i = $moves.Count - 1; $i -ge 0; $i--) {
    $move = $moves[$i]
    try {
      if ($move.Folder) { [IO.Directory]::Move($move.Destination, $move.Source) }
      else { [IO.File]::Move($move.Destination, $move.Source) }
    } catch { $restored = $false }
  }
  $fallback = $app
  if (!$restored) { $fallback = $previous }
  try {
    Start-Process -FilePath (Join-Path $fallback 'pitocore.exe') -WorkingDirectory $fallback -WindowStyle Normal
  } finally {
    if ($saved -and $restored) { Remove-Item -LiteralPath $previous -Recurse -Force -ErrorAction SilentlyContinue }
    if ($restored) { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue }
  }
  exit 1
}
Remove-Item -LiteralPath $previous -Recurse -Force -ErrorAction SilentlyContinue
Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction SilentlyContinue
''';

String _powershellCommand(String script) => base64.encode([
  for (final code in script.codeUnits) ...[code & 255, code >> 8],
]);

Future<void> installWindows(File file, Future<bool> Function() mayLeave) async {
  final app = File(Platform.resolvedExecutable).parent;
  final parent = app.parent;
  final old = Directory('${app.path}.pitocore-previous');
  if (await FileSystemEntity.type(old.path, followLinks: false) !=
      FileSystemEntityType.notFound) {
    throw const ApiError(
      'update_previous',
      'Check the previous version\'s folder before updating again.',
    );
  }
  final stage = await parent.createTemp('.pitocore-update-');
  var handedOff = false;
  try {
    final windows = Platform.environment['SystemRoot'];
    final powershell =
        '$windows\\System32\\WindowsPowerShell\\v1.0\\powershell.exe';
    final incoming = await Directory('${stage.path}\\incoming').create();
    final result = await Process.run(
      powershell,
      [
        '-NoProfile',
        '-NonInteractive',
        '-EncodedCommand',
        _powershellCommand(_unzip),
      ],
      environment: {
        'PITO_UPDATE_STAGE': incoming.path,
        'PITO_UPDATE_ZIP': file.path,
      },
    );
    if (result.exitCode != 0 ||
        !await File('${incoming.path}\\pitocore.exe').exists() ||
        !await File('${incoming.path}\\flutter_windows.dll').exists() ||
        !await File('${incoming.path}\\data\\icudtl.dat').exists() ||
        !await File('${incoming.path}\\data\\app.so').exists()) {
      throw const ApiError(
        'update_archive',
        'Couldn\'t open the Windows update package.',
      );
    }
    if (!await mayLeave()) {
      throw const ApiError(
        'update_unsaved',
        'Save your work before updating.',
      );
    }
    // PowerShell never starts when Windows gives it no console, as a detached process has none.
    await Process.start(
      powershell,
      [
        '-NoProfile',
        '-NonInteractive',
        '-WindowStyle',
        'Hidden',
        '-EncodedCommand',
        _powershellCommand(_swapWindows),
      ],
      workingDirectory: parent.path,
      environment: {
        'PITO_UPDATE_APP': app.path,
        'PITO_UPDATE_STAGE': stage.path,
        'PITO_UPDATE_PID': '$pid',
      },
    );
    final waiting = File('${stage.path}\\waiting');
    final deadline = Stopwatch()..start();
    while (!await waiting.exists()) {
      if (deadline.elapsed.inSeconds >= 10) {
        throw const ApiError(
          'update_move',
          'Couldn\'t start the Windows updater.',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    handedOff = true;
  } on FileSystemException {
    throw const ApiError(
      'update_move',
      'Couldn\'t write to the PitoCORE installation folder.',
    );
  } on ProcessException {
    throw const ApiError(
      'update_move',
      'Couldn\'t start the Windows updater.',
    );
  } finally {
    if (!handedOff && await stage.exists()) await stage.delete(recursive: true);
  }
}

Future<void> confirmWindowsReleaseStarted() async {
  if (!Platform.isWindows) return;
  final previous = Directory(
    '${File(Platform.resolvedExecutable).parent.path}.pitocore-previous',
  );
  final marker = '${previous.path}\\ready';
  if (Platform.environment['PITO_UPDATE_READY']?.toLowerCase() ==
      marker.toLowerCase()) {
    await File(marker).writeAsString('', flush: true);
    return;
  }
  // The previous updater handed cleanup directly to the new app.
  final legacy = File('${previous.path}\\version');
  if (await FileSystemEntity.type(previous.path, followLinks: false) ==
          FileSystemEntityType.directory &&
      await legacy.exists() &&
      await legacy.readAsString() == appVersion) {
    await for (final item in previous.list(followLinks: false)) {
      if (item.path != legacy.path) await item.delete(recursive: true);
    }
    await legacy.delete();
    await previous.delete();
  }
}
