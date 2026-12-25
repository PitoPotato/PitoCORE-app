import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:pitocore/core/app_state.dart';
import 'package:pitocore/core/i18n.dart';
import 'package:pitocore/ui/glass.dart';
import 'package:pitocore/ui/shell.dart';
import 'package:pitocore/ui/term_view.dart';
import 'package:pitocore/ui/words.dart';

import 'fakes.dart';
import 'screens_test.dart' show show, finish, places;

final _token = RegExp(r"""\s+|//[^\r\n]*|/\*|r?(?:'''|"{3}|'|")|[\w$]+|.""");
final _openingQuote = RegExp(r"""^(r?)('''|"{3}|'|")$""");
final _quoted = RegExp(r"""^(r?)('''|"{3}|'|")(.*)\2$""", dotAll: true);
final _escape = RegExp(r'\\(u\{[\da-fA-F]+\}|u[\da-fA-F]{4}|x[\da-fA-F]{2}|.)');
final _placeholder = RegExp(r'\{(\w+)\}');
final _vietnamese = RegExp(
  '[àáảãạăằắẳẵặâầấẩẫậđèéẻẽẹêềếểễệìíỉĩịòóỏõọôồốổỗộơờớởỡợùúủũụưừứửữựỳýỷỹỵ]'
  r'|[a-z][\u0300\u0301\u0302\u0303\u0306\u0309\u031b\u0323]',
  caseSensitive: false,
);

Set<String> _names(String text) => {
  for (final match in _placeholder.allMatches(text)) match[1]!,
};

String? _literal(String token) {
  final quoted = _quoted.firstMatch(token);
  if (quoted == null) return null;
  final content = quoted[3]!;
  if (quoted[1] == 'r') return content;
  if (RegExp(r'(?<!\\)(?:\\\\)*\$(?:\w|\{)').hasMatch(content)) return null;
  return content.replaceAllMapped(_escape, (match) {
    final escape = match[1]!;
    if (escape.length > 1) {
      final hex = escape.startsWith('u{')
          ? escape.substring(2, escape.length - 1)
          : escape.substring(1);
      return String.fromCharCode(int.parse(hex, radix: 16));
    }
    return const {
          'n': '\n',
          'r': '\r',
          't': '\t',
          'b': '\b',
          'f': '\f',
          'v': '\v',
        }[escape] ??
        escape;
  });
}

typedef _Token = ({String text, int start});

/// Keeps a string as one token while also scanning code inside its interpolations.
Iterable<List<_Token>> _tokenLists(String source) {
  final lists = <List<_Token>>[];
  var offset = 0;
  void scan({bool interpolation = false}) {
    final tokens = <_Token>[];
    lists.add(tokens);
    var braces = 0;
    while (offset < source.length) {
      final match = _token.matchAsPrefix(source, offset)!;
      final text = match[0]!, start = offset;
      offset = match.end;
      if (text.trim().isEmpty || text.startsWith('//')) continue;
      if (text == '/*') {
        var comments = 1;
        while (comments > 0 && offset < source.length) {
          if (source.startsWith('/*', offset)) {
            comments++;
            offset += 2;
          } else if (source.startsWith('*/', offset)) {
            comments--;
            offset += 2;
          } else {
            offset++;
          }
        }
        continue;
      }
      final opening = _openingQuote.firstMatch(text);
      if (opening != null) {
        final raw = opening[1] == 'r', quote = opening[2]!;
        while (offset < source.length) {
          if (source.startsWith(quote, offset)) {
            offset += quote.length;
            break;
          }
          if (!raw && source[offset] == r'\') {
            offset += 2;
          } else if (!raw && source.startsWith(r'${', offset)) {
            offset += 2;
            scan(interpolation: true);
          } else {
            offset++;
          }
        }
      } else if (text == '{') {
        braces++;
      } else if (text == '}') {
        if (interpolation && braces == 0) return;
        braces--;
      }
      tokens.add((text: source.substring(start, offset), start: start));
    }
  }

  scan();
  return lists;
}

void _readCalls(
  String path,
  String source,
  List<_Token> tokens,
  Map<String, bool> keys,
  List<String> problems,
) {
  for (var i = 0; i + 1 < tokens.length; i++) {
    final call = tokens[i].text;
    if ((call != 'tr' && call != 'trn') || tokens[i + 1].text != '(') continue;
    final plural = call == 'trn';
    final needed = plural ? 3 : 1;
    final args = <String?>[];
    var depth = 0, start = i + 2;
    for (var j = start; j < tokens.length && args.length < needed; j++) {
      final token = tokens[j].text;
      if (depth == 0 && (token == ',' || token == ')')) {
        args.add(j == start + 1 ? _literal(tokens[start].text) : null);
        start = j + 1;
        if (token == ')') break;
      } else if (const ['(', '[', '{'].contains(token)) {
        depth++;
      } else if (const [')', ']', '}'].contains(token)) {
        depth--;
      }
    }
    final line =
        '\n'.allMatches(source.substring(0, tokens[i].start)).length + 1;
    final location = '$path:$line';
    if (args.length != needed ||
        (plural && args[1] == null) ||
        args.last == null) {
      problems.add('$location: $call requires literal English text');
      continue;
    }
    final key = args.last!;
    if (plural && !setEquals(_names(key), _names(args[1]!))) {
      problems.add(
        '$location: plural English texts have different placeholders',
      );
    }
    if (keys.containsKey(key) && keys[key] != plural) {
      problems.add('$location: key is used by both tr and trn: $key');
    }
    keys[key] = plural;
  }
}

class _LocalDevice extends FakeDevice {
  _LocalDevice(this.folder);
  final Directory folder;

  @override
  Future<({String cache, String dir, String name})> info() async =>
      (cache: folder.path, dir: folder.path, name: 'Orchard PC');
}

class _SlowDirectory extends Fake implements Directory {
  bool started = false;
  final ready = Completer<void>();

  @override
  Future<Directory> create({bool recursive = false}) async {
    started = true;
    await ready.future;
    throw const FileSystemException('Simulated save failure');
  }
}

class _SlowFile extends NoFile {
  _SlowFile(this.parent);

  @override
  final _SlowDirectory parent;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(() => loadLanguage('en'));

  final keys = <String, bool>{};
  final sourceProblems = <String>[];
  setUpAll(() {
    for (final file in Directory(
      'lib',
    ).listSync(recursive: true).whereType<File>()) {
      final path = file.path.replaceAll('\\', '/');
      if (!path.endsWith('.dart') || path == 'lib/core/i18n.dart') continue;
      final source = file.readAsStringSync();
      final text = path == 'lib/ui/words.dart'
          ? source.replaceFirstMapped(
              RegExp(r'const _marked = \{[\s\S]*?\n\};'),
              (match) => match[0]!.replaceAll(RegExp(r'[^\r\n]'), ' '),
            )
          : source;
      for (final mark in _vietnamese.allMatches(text)) {
        final line = '\n'.allMatches(text.substring(0, mark.start)).length + 1;
        sourceProblems.add('$path:$line: Vietnamese mark ${mark[0]}');
      }
      for (final tokens in _tokenLists(source)) {
        _readCalls(path, source, tokens, keys, sourceProblems);
      }
    }
  });

  test('app source uses English and literal translation keys', () {
    expect(sourceProblems, isEmpty, reason: sourceProblems.join('\n'));
    expect(keys, isNotEmpty);
  });

  for (final code in languages.keys.where((code) => code != 'en')) {
    test('$code catalog matches the source keys, placeholders and plural forms', () {
      final catalog = jsonDecode(
        File('assets/i18n/$code.json').readAsStringSync(),
      ) as Map<String, dynamic>;
      expect(
        catalog,
        isNotEmpty,
        reason: '$code catalog is empty (${keys.length} missing keys)',
      );
      final problems = [
        for (final key in keys.keys.where((key) => !catalog.containsKey(key)))
          'Missing key: $key',
        for (final key in catalog.keys.where((key) => !keys.containsKey(key)))
          'Extra key: $key',
      ];
      void checkText(Object? text, String key, String label) {
        if (text is! String) {
          problems.add('$label: expected a string');
        } else if (!setEquals(_names(key), _names(text))) {
          problems.add(
            '$label: expected placeholders ${_names(key)}, found ${_names(text)}',
          );
        }
      }

      for (final MapEntry(key: key, value: translated) in catalog.entries) {
        if (!keys.containsKey(key)) continue;
        if (!keys[key]!) {
          checkText(translated, key, key);
          continue;
        }
        if (translated is! Map<String, dynamic>) {
          problems.add('$key: expected a map of plural forms');
          continue;
        }
        final forms = pluralForms[code]!.toSet();
        final missing = forms.difference(translated.keys.toSet());
        final extra = translated.keys.toSet().difference(forms);
        if (missing.isNotEmpty || extra.isNotEmpty) {
          problems.add('$key: missing forms $missing, extra forms $extra');
        }
        for (final form in translated.keys) {
          checkText(translated[form], key, '$key ($form)');
        }
      }
      expect(problems, isEmpty, reason: problems.join('\n'));
    });
  }

  const rules = [
    (
      ['en', 'de', 'es'],
      {
        'one': [-1, 1],
        'other': [-2, 0, 2, 11, 21, 100, 101],
      },
    ),
    (
      ['hi', 'fr', 'pt'],
      {
        'one': [-1, 0, 1],
        'other': [-2, 2, 11, 21, 100, 101],
      },
    ),
    (
      ['zh', 'id', 'ja', 'vi'],
      {
        'other': [-1, 0, 1, 2, 3, 10, 11, 21, 100, 101],
      },
    ),
    (
      ['ar'],
      {
        'zero': [0],
        'one': [-1, 1],
        'two': [-2, 2],
        'few': [3, 10, 103, 110],
        'many': [-112, 11, 99, 111, 199],
        'other': [100, 101, 102, 200],
      },
    ),
    (
      ['ru'],
      {
        'one': [-21, -1, 1, 21, 101],
        'few': [-2, 2, 3, 4, 22, 102, 104],
        'many': [-112, 0, 5, 10, 11, 12, 13, 14, 25, 99, 100, 111, 112, 114],
      },
    ),
  ];
  test('plural rules cover each language and integer boundaries', () {
    expect([
      for (final (codes, _) in rules) ...codes,
    ], unorderedEquals(languages.keys));
    for (final (codes, forms) in rules) {
      for (final code in codes) {
        expect(pluralForms[code], unorderedEquals(forms.keys));
        for (final MapEntry(key: form, value: counts) in forms.entries) {
          for (final count in counts) {
            expect(pluralForm(code, count), form, reason: '$code with $count');
          }
        }
      }
    }
    expect(pluralForm('unknown', 1), 'one');
    expect(pluralForm('unknown', 0), 'other');
  });

  test(
    'English plural fallback uses the English rule and fills placeholders',
    () async {
      await loadLanguage('unknown');
      expect(language, 'en');
      expect(
        trn(-1, '{n} file in {folder}', '{n} files in {folder}', {
          'folder': 'Demo',
        }),
        '-1 file in Demo',
      );
      expect(
        trn(0, '{n} file in {folder}', '{n} files in {folder}', {
          'folder': 'Demo',
        }),
        '0 files in Demo',
      );
    },
  );

  for (final (code, shortDate, fullDate, fractional, trimmed) in [
    ('en', '2/3', '2/3/2025', '-12.50', '-12.5'),
    ('de', '3.2.', '3.2.2025', '-12,50', '-12,5'),
    ('ja', '2/3', '2025/2/3', '-12.50', '-12.5'),
    ('vi', '3/2', '3/2/2025', '-12,50', '-12,5'),
    ('ar', '3/2', '3/2/2025', '-12.50', '-12.5'),
  ]) {
    test('$code formats dates and decimals', () async {
      await loadLanguage(code);
      final date = DateTime(2025, 2, 3, 8, 5);
      expect(dayMonth(date), shortDate);
      expect(when(date, now: DateTime(2025, 2, 4, 0, 1)), tr('Yesterday'));
      expect(when(date, now: DateTime(2025, 2, 3), daily: true), tr('Today'));
      expect(when(date, now: DateTime(2025, 2, 3)), '08:05');
      expect(when(date, now: DateTime(2025, 3, 1)), shortDate);
      expect(when(date, now: DateTime(2026, 3, 1)), fullDate);
      expect(decimal(-12.5, 2), fractional);
      expect(decimal(-12.5, 2, trimZero: true), trimmed);
      expect(decimal(10, 2, trimZero: true), '10');
    });
  }

  test('loads and saves the language in app.json', () async {
    final folder = Directory.systemTemp.createTempSync('pitocore-i18n-');
    addTearDown(() => folder.deleteSync(recursive: true));
    final device = _LocalDevice(folder);
    final file = File.fromUri(folder.uri.resolve('app.json'));
    var state = await AppState.load(device);
    expect((state.prefs.language, language), ('en', 'en'));
    state.dispose();

    file.writeAsStringSync('{}');
    state = await AppState.load(device);
    expect((state.prefs.language, language), ('vi', 'vi'));
    expect(file.existsSync(), isTrue);
    await state.setLanguage('ja');
    state.dispose();

    expect(jsonDecode(file.readAsStringSync())['prefs']['language'], 'ja');
    state = await AppState.load(device);
    expect((state.prefs.language, language), ('ja', 'ja'));
    state.dispose();
  });

  testWidgets('changing language redraws the open display settings', (
    tester,
  ) async {
    final slow = _SlowDirectory();
    final (state, nav) = await show(
      tester,
      const Size(1280, 800),
      places['settings-display']!,
      paired: false,
      file: _SlowFile(slow),
    );
    expect(find.text('Language'), findsOneWidget);
    expect(find.text('English'), findsOneWidget);
    final assets = tester.binding.defaultBinaryMessenger;
    final catalog = jsonDecode(
      File('assets/i18n/vi.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final vietnamese = ByteData.sublistView(
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'Language': catalog['Language'],
            'Display': catalog['Display'],
          }),
        ),
      ),
    );
    assets.setMockMessageHandler('flutter/assets', (message) async {
      final asset = utf8.decode(
        message!.buffer.asUint8List(
          message.offsetInBytes,
          message.lengthInBytes,
        ),
      );
      return asset == 'assets/i18n/vi.json' ? vietnamese : null;
    });
    addTearDown(() => assets.setMockMessageHandler('flutter/assets', null));
    final saved = expectLater(
      state.setLanguage('vi'),
      throwsA(isA<FileSystemException>()),
    );
    try {
      await tester.idle();
      await tester.pump();
      expect(slow.started, isTrue);
      expect(nav.settings, 2);
      expect(find.text('Language'), findsNothing);
      expect(find.text('Ngôn ngữ'), findsOneWidget);
      expect(find.text('Tiếng Việt'), findsOneWidget);
      expect(find.text('Display'), findsNothing);
      expect(find.text(catalog['Display'] as String), findsWidgets);
    } finally {
      slow.ready.complete();
      await tester.pump();
      await saved;
    }
    await finish(tester, state);
  });

  testWidgets('Arabic uses RTL with an LTR terminal', (tester) async {
    final (state, _) = await show(
      tester,
      const Size(390, 844),
      places['terminal']!,
      locale: 'ar',
    );
    final view = find.byType(TermView);
    expect(
      Directionality.of(tester.element(find.byType(Shell))),
      TextDirection.rtl,
    );
    final terminal = find.descendant(
      of: view,
      matching: find.byWidgetPredicate(
        (widget) => widget.runtimeType.toString() == 'TerminalView',
      ),
    );
    expect(terminal, findsOneWidget);
    expect(Directionality.of(tester.element(terminal)), TextDirection.ltr);
    await finish(tester, state);
  });

  testWidgets('the lit part sits under the chosen name in both directions', (
    tester,
  ) async {
    for (final direction in TextDirection.values) {
      for (final index in [0, 1, 2]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Directionality(
              textDirection: direction,
              child: Center(
                child: Segments(
                  const ['one', 'two', 'three'],
                  index: index,
                  onChange: (_) {},
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester.getCenter(find.byType(Lit)).dx,
          closeTo(
            tester.getCenter(find.text(['one', 'two', 'three'][index])).dx,
            1,
          ),
          reason: '$direction $index',
        );
      }
    }
  });
}
