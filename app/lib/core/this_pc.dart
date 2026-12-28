import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'api.dart';
import 'i18n.dart';

/// A line from `pitocore pair --app`.
sealed class PairStep {}

class PairShown extends PairStep {
  PairShown(this.link, this.qr);

  final String link;

  /// Rows of 0 and 1.
  final List<String> qr;
}

class PairClaimed extends PairStep {
  PairClaimed(this.name, this.code);

  final String name, code;
}

class PairDone extends PairStep {}

class PairFailed extends PairStep {
  PairFailed(this.reason);

  final PairProblem reason;
}

enum PairProblem { missing, old, stopped, noAddress, expired, failed }

/// Whether [machine] is the PC this app runs on.
bool isThisPc(Machine machine) =>
    Platform.isWindows &&
    Uri.parse(machine.url).host.split('.').first.toLowerCase() == Platform.localHostname.toLowerCase().split('.').first;

/// The core on this PC. It talks to it by running its own command as the signed-in user, never over the network.
class ThisPc {
  Process? _process;

  static final _windows = '${Platform.environment['SystemRoot']}\\System32';
  static final _powershell = '$_windows\\WindowsPowerShell\\v1.0\\powershell.exe';
  static final _home = '${Platform.environment['LOCALAPPDATA']}\\PitoCORE\\windows-setup';
  static final _python = '$_home\\venv\\Scripts\\python.exe';
  static final _setup = '${File(Platform.resolvedExecutable).parent.path}\\data\\core-setup';

  /// Whether this copy of the app carries the files to install the core.
  bool get canInstall => File('$_setup\\install-core.ps1').existsSync();

  Future<String?> machineId() async {
    final client = newClient()..findProxy = (_) => 'DIRECT';
    try {
      final record = jsonDecode((await File('$_home\\setup.json').readAsString()).replaceFirst('\ufeff', ''));
      if (record case {'corePort': final int port} when port > 0 && port <= 65535) {
        final hello = await sendJson(client, 'GET', Uri.http('127.0.0.1:$port', '/api/v1/hello'))
            .timeout(const Duration(seconds: 2));
        if (hello case {'api': 1, 'machine_id': final String id} when RegExp(r'^[0-9a-f]{32}$').hasMatch(id)) {
          return id;
        }
      }
    } on Exception {
      // The local core may be missing, stopped or configured to require a Serve identity.
    } finally {
      client.close(force: true);
    }
    return null;
  }

  Stream<PairStep> pair(Set<String> permissions) async* {
    if (!File(_python).existsSync()) {
      yield PairFailed(PairProblem.missing);
      return;
    }
    final Process process;
    try {
      process = _process = await Process.start(
          _python, ['-I', '-m', 'pitocore', 'pair', '--app', if (permissions.isNotEmpty) ...['--allow', permissions.join(',')]]);
    } on ProcessException {
      yield PairFailed(PairProblem.failed);
      return;
    }
    unawaited(process.stderr.drain<void>());
    // Writing to a process that has ended is no error worth telling.
    unawaited(process.stdin.done.catchError((_) {}));
    var ended = false;
    await for (final line in process.stdout.transform(utf8.decoder).transform(const LineSplitter())) {
      final step = parse(line);
      if (step == null) continue;
      ended = step is PairDone || step is PairFailed;
      yield step;
    }
    // A core before 0.4.1 does not know the option and leaves with 2.
    final code = await process.exitCode;
    if (!ended) yield PairFailed(code == 2 ? PairProblem.old : PairProblem.failed);
  }

  static PairStep? parse(String line) {
    final Object? data;
    try {
      data = jsonDecode(line);
    } on FormatException {
      return null;
    }
    return switch (data) {
      {'link': final String link, 'qr': final List<Object?> qr} => PairShown(link, qr.cast<String>()),
      {'name': final String name, 'code': final String code} => PairClaimed(name, code),
      {'paired': true} => PairDone(),
      {'problem': 'stopped'} => PairFailed(PairProblem.stopped),
      {'problem': 'no_address'} => PairFailed(PairProblem.noAddress),
      {'problem': 'expired'} => PairFailed(PairProblem.expired),
      _ => null,
    };
  }

  /// The devices paired with this PC. Null when the core is missing or too old to tell.
  Future<List<Json>?> devices() async {
    if (!File(_python).existsSync()) return null;
    final result = await Process.run(_python, ['-I', '-m', 'pitocore', 'devices', '--app'], stdoutEncoding: utf8);
    return result.exitCode == 0 ? (jsonDecode(result.stdout as String) as List).cast<Json>() : null;
  }

  Future<void> allow(String id, Set<String> permissions) async {
    final result = await Process.run(
        _python, ['-I', '-m', 'pitocore', 'allow', id, permissions.where((p) => p != 'view').join(',')]);
    if (result.exitCode != 0) throw const ApiError('core_devices', 'Couldn\'t change the permissions of this device.');
  }

  /// Null when the local core is missing or does not support the drives command.
  Future<({bool all, List<String> places})?> drives() async {
    if (!File(_python).existsSync()) return null;
    final result = await Process.run(_python, ['-I', '-m', 'pitocore', 'drives', '--app'], stdoutEncoding: utf8);
    if (result.exitCode != 0) return null;
    final data = jsonDecode(result.stdout as String) as Json;
    return (all: data['all'] as bool, places: (data['places'] as List).cast<String>());
  }

  Future<void> allDrives(bool on) async {
    try {
      final result = await Process.run(_python, ['-I', '-m', 'pitocore', 'drives', on ? 'on' : 'off']);
      if (result.exitCode == 0) return;
    } on ProcessException {
      // The local core may have been removed since checking the choice.
    }
    throw ApiError('core_drives', tr('Could not finish. Try again.'));
  }

  void answer(bool yes) => _process?.stdin.writeln(yes ? 'yes' : 'no');

  /// The core closes the pairing when its input ends.
  void close() {
    _process?.stdin.close().ignore();
    _process = null;
  }

  /// Starts the core's own sign-in task.
  Future<void> start() async {
    final Object? record;
    try {
      record = jsonDecode((await File('$_home\\setup.json').readAsString()).replaceFirst('\ufeff', ''));
    } on Exception {
      throw const ApiError('core_start', 'Couldn\'t read the core installation details on this PC.');
    }
    final task = record is Map ? record['task'] : null;
    if (task is! String || !RegExp(r'^PitoCORE-[0-9a-f]{32}$').hasMatch(task)) {
      throw const ApiError('core_start', 'The core on this PC has no startup task. Reinstall the core.');
    }
    final result = await Process.run('$_windows\\schtasks.exe', ['/run', '/tn', '\\$task']);
    if (result.exitCode != 0) throw const ApiError('core_start', 'Windows couldn\'t start the core.');
  }

  /// Installs the core in a window of its own, which asks before each change. Ends when that window closes.
  Future<void> install() => _script(
      r'''Start-Process -Wait -FilePath $env:PITO_SHELL -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}\install-core.ps1" -NoPair -Language {1}' -f $env:PITO_SETUP, $env:PITO_LANGUAGE)''');

  /// Puts the core that came with this app in place of the installed one. A failure puts the old one back.
  Future<void> update() => _script(r'''
$ErrorActionPreference = 'Stop'
$wheel = (Get-ChildItem -LiteralPath $env:PITO_SETUP -Filter '*.whl' | Select-Object -First 1).FullName
& $env:PITO_SHELL -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "$env:PITO_SETUP\deploy\windows\setup.ps1" -ApproveInstall -ApproveSignIn -Package $wheel
if ($LASTEXITCODE -eq 3) {
  # The sign-in task was changed by hand. The window says how and asks.
  Start-Process -Wait -FilePath $env:PITO_SHELL -ArgumentList ('-NoProfile -ExecutionPolicy Bypass -File "{0}\install-core.ps1" -NoPair -Language {1}' -f $env:PITO_SETUP, $env:PITO_LANGUAGE)
  exit 0
}
exit $LASTEXITCODE''');

  Future<void> _script(String text) async {
    final bytes = [for (final unit in text.codeUnits) ...[unit & 255, unit >> 8]];
    final result = await Process.run(_powershell, ['-NoProfile', '-NonInteractive', '-EncodedCommand', base64.encode(bytes)],
        environment: {'PITO_SETUP': _setup, 'PITO_SHELL': _powershell, 'PITO_LANGUAGE': language == 'vi' ? '1066' : '1033'});
    if (result.exitCode != 0) {
      throw const ApiError('core_setup', 'Couldn\'t install the core. Any running version was kept.');
    }
  }
}
