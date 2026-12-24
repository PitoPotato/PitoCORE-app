import 'dart:convert';

import 'package:flutter/services.dart';

/// The languages of the app by their own names. English is written in the code, the others are in `assets/i18n`.
const languages = {
  'en': 'English',
  'zh': '简体中文',
  'hi': 'हिन्दी',
  'es': 'Español',
  'ar': 'العربية',
  'fr': 'Français',
  'pt': 'Português (Brasil)',
  'ru': 'Русский',
  'id': 'Bahasa Indonesia',
  'de': 'Deutsch',
  'ja': '日本語',
  'vi': 'Tiếng Việt',
};

String _language = 'en';
Map<String, dynamic> _words = const {};

String get language => _language;

/// Loads the texts of [code]. An unknown language is English.
Future<void> loadLanguage(String code) async {
  final known = languages.containsKey(code) ? code : 'en';
  final words = known == 'en'
      ? const <String, dynamic>{}
      : jsonDecode(await rootBundle.loadString('assets/i18n/$known.json', cache: false)) as Map<String, dynamic>;
  _language = known;
  _words = words;
}

/// [english] in the language of the app. `{name}` is replaced by the value of that name in [values].
/// Always pass a plain literal, so that the test finds every text.
String tr(String english, [Map<String, Object?> values = const {}]) =>
    _fill(_words[english] as String? ?? english, values);

/// A text about [n] things: `trn(n, '{n} file', '{n} files')`. `{n}` is filled in.
/// The translation is found by [many] and holds one text for each plural form of its language.
String trn(int n, String one, String many, [Map<String, Object?> values = const {}]) {
  final forms = _words[many] as Map<String, dynamic>?;
  final text = forms == null ? (pluralForm('en', n) == 'one' ? one : many) : forms[pluralForm(_language, n)] ?? forms['other'];
  return _fill(text as String, {'n': n, ...values});
}

String _fill(String text, Map<String, Object?> values) => values.isEmpty
    ? text
    : text.replaceAllMapped(RegExp(r'\{(\w+)\}'), (m) => values.containsKey(m[1]) ? '${values[m[1]]}' : m[0]!);

/// The plural forms each language needs, as in the Unicode CLDR for whole numbers.
const pluralForms = {
  'en': ['one', 'other'],
  'zh': ['other'],
  'hi': ['one', 'other'],
  'es': ['one', 'other'],
  'ar': ['zero', 'one', 'two', 'few', 'many', 'other'],
  'fr': ['one', 'other'],
  'pt': ['one', 'other'],
  'ru': ['one', 'few', 'many'],
  'id': ['other'],
  'de': ['one', 'other'],
  'ja': ['other'],
  'vi': ['other'],
};

String pluralForm(String language, int n) {
  final ten = n.remainder(10).abs(), hundred = n.remainder(100).abs();
  n = n.abs();
  return switch (language) {
    'zh' || 'id' || 'ja' || 'vi' => 'other',
    'hi' || 'fr' || 'pt' => n == 0 || n == 1 ? 'one' : 'other',
    'ru' => ten == 1 && hundred != 11
        ? 'one'
        : ten >= 2 && ten <= 4 && (hundred < 12 || hundred > 14)
            ? 'few'
            : 'many',
    'ar' => switch (n) {
        0 => 'zero',
        1 => 'one',
        2 => 'two',
        _ when hundred >= 3 && hundred <= 10 => 'few',
        _ when hundred >= 11 => 'many',
        _ => 'other',
      },
    _ => n == 1 ? 'one' : 'other',
  };
}
