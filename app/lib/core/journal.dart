import 'dart:io';
import 'redact.dart';

/// Errors of the app itself, for the owner to read in the settings. It holds no output of the server.
abstract final class Journal {
  static Iterable<String> Function()? identities;
  static final lines = <String>[];
  static File? _file;
  static const _limit = 300;

  static Future<void> open(String folder) async {
    final file = File('$folder${Platform.pathSeparator}app.log');
    try {
      await file.parent.create(recursive: true);
      if (await file.exists()) {
        final old = (await file.readAsLines()).map((line) =>
            redact(line, identities: identities?.call() ?? const [])).toList();
        lines.insertAll(0, old.skip(old.length > _limit ? old.length - _limit : 0));
        if (old.length > _limit) await file.writeAsString('${lines.join('\n')}\n');
      }
      _file = file;
    } on Exception {
      // Without a file the lines last until the app closes.
    }
  }

  static void add(Object error, [StackTrace? stack]) {
    final place = stack == null ? '' : ' | ${stack.toString().split('\n').take(3).map((l) => l.trim()).join(' < ')}';
    final text = redact('$error$place', identities: identities?.call() ?? const []).replaceAll(RegExp(r'[\r\n]+'), ' ');
    final line = '${DateTime.now().toIso8601String().substring(0, 19)} $text';
    lines.add(line);
    if (lines.length > _limit) lines.removeAt(0);
    try {
      _file?.writeAsStringSync('$line\n', mode: FileMode.append);
    } on FileSystemException {
      // Nothing more can be done about a full or locked disk.
    }
  }

  static void clear() {
    lines.clear();
    try {
      _file?.writeAsStringSync('');
    } on FileSystemException {
      // The next start trims it.
    }
  }
}
