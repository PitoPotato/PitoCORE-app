import 'dart:io';

final _rules = [
  (
    'secret',
    RegExp(
      r"""-----BEGIN [^-\r\n]{0,60}PRIVATE KEY-----[\s\S]*?(?:-----END [^-\r\n]{0,60}PRIVATE KEY-----|$)""",
      caseSensitive: false,
    ),
  ),
  (
    'secret',
    RegExp(r"""\b[a-z][\w+.-]{0,24}://[^\s/<>@]+@""", caseSensitive: false),
  ),
  (
    'secret',
    RegExp(r"""\b(?:bearer|basic)\s+[^\s,;"'<>]+""", caseSensitive: false),
  ),
  (
    'secret',
    RegExp(
      r"""(?:^|(?<![\w]))(?:[\w.-]{0,64}(?:password|passwd|pwd|token|secret|key|cookie|authorization|credential|signature|session|auth|pass|pin|jwt|dsn)[\w.-]{0,32})["']?\s*[:=]\s*(?:"(?:\\.|[^"\\\r\n])*"|'(?:\\.|[^'\\\r\n])*'|[^\s,;&<>]+)""",
      caseSensitive: false,
    ),
  ),
  (
    'secret',
    RegExp(
      r"""\b(?:eyJ[\w_-]*\.[\w_-]+\.[\w_-]*|(?:sk-|gh[pousr]_|github_pat_|tskey-|xox[baprs]-|AKIA|AIza)[\w.-]{5,})""",
      caseSensitive: false,
    ),
  ),
  ('mail', RegExp(r"""(?<![\w.+%-])[\w.+%-]+@[\w.-]+""", caseSensitive: false)),
  (
    'user',
    RegExp(
      r"""(?:/home/|/Users/|[a-z]:[\\/]{1,2}Users[\\/]{1,2})[^\\/\r\n"'<>]+""",
      caseSensitive: false,
    ),
  ),
  ('host', RegExp(r"""(?<![\w.-])[\w.-]+\.ts\.net\b""", caseSensitive: false)),
  (
    'host',
    RegExp(r"""\b(?:[\da-f]{2}[:-]){5}[\da-f]{2}\b""", caseSensitive: false),
  ),
  (
    'host',
    RegExp(
      r"""(?<![\da-f:])(?:(?:[\da-f]{1,4}:){0,6}[\da-f]{0,4}::(?:[\da-f]{1,4}:){0,5}[\da-f]{0,4}|(?:[\da-f]{1,4}:){3,7}[\da-f]{1,4}\b)(?:%[\w.-]+)?""",
      caseSensitive: false,
    ),
  ),
  (
    'host',
    RegExp(r"""(?<!\d)(?:\d{1,3}\.){3}\d{1,3}(?!\d)""", caseSensitive: false),
  ),
  (
    'secret',
    RegExp(r"""[a-z0-9_+=-][a-z0-9_+/=-]{27,}""", caseSensitive: false),
  ),
];

String redact(String text, {Iterable<String> identities = const []}) {
  final marks = <(String, String), String>{};
  final counts = <String, int>{};
  String mark(String kind, String value) => marks.putIfAbsent((
    kind,
    value,
  ), () => '<$kind-${counts.update(kind, (n) => n + 1, ifAbsent: () => 1)}>');

  for (final (i, (kind, rule)) in _rules.indexed) {
    if (i == 1 && text.length > 16384) {
      text = text
          .split('\n')
          .map((line) => line.length > 16384 ? mark('secret', line) : line)
          .join('\n');
    }
    text = text.replaceAllMapped(rule, (m) => mark(kind, m[0]!));
  }
  final names = {
    for (final key in ['USERNAME', 'USER'])
      if (Platform.environment[key] != null) Platform.environment[key]!: 'user',
    Platform.localHostname: 'host',
    for (final name in identities) name: 'host',
  };
  for (final value
      in names.keys.toList()..sort((a, b) => b.length.compareTo(a.length))) {
    if (value.isEmpty) continue;
    final pattern = RegExp(
      r'(?<![\w<])' + RegExp.escape(value) + r'(?!\w)',
      caseSensitive: false,
    );
    text = text.replaceAllMapped(pattern, (_) => mark(names[value]!, value));
  }
  return text;
}
