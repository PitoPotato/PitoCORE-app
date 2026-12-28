import '../core/i18n.dart';

String two(int n) => n.toString().padLeft(2, '0');

String clock(DateTime t) => '${two(t.hour)}:${two(t.minute)}';
String dayMonth(DateTime t) => switch (language) {
      'en' || 'zh' || 'ja' => '${t.month}/${t.day}',
      'de' || 'ru' => '${t.day}.${t.month}.',
      _ => '${t.day}/${t.month}',
    };

String decimal(num value, int digits, {bool trimZero = false}) {
  var text = value.toStringAsFixed(digits);
  if (trimZero && text.contains('.')) text = text.replaceFirst(RegExp(r'\.?0+$'), '');
  return const {'de', 'es', 'fr', 'id', 'pt', 'ru', 'vi'}.contains(language) ? text.replaceFirst('.', ',') : text;
}

DateTime fromSeconds(num seconds) => DateTime.fromMillisecondsSinceEpoch((seconds * 1000).round());

/// The time today, yesterday, or the date.
String when(DateTime t, {DateTime? now, bool daily = false}) {
  now ??= DateTime.now();
  final days = DateTime.utc(now.year, now.month, now.day).difference(DateTime.utc(t.year, t.month, t.day)).inDays;
  if (days == 0) return daily ? tr('Today') : clock(t);
  if (days == 1) return tr('Yesterday');
  final date = dayMonth(t);
  if (t.year == now.year) return date;
  return switch (language) {
    'zh' || 'ja' => '${t.year}/$date',
    'de' || 'ru' => '$date${t.year}',
    _ => '$date/${t.year}',
  };
}

String span(num seconds) {
  final minutes = seconds ~/ 60;
  if (minutes < 1) return tr('A few seconds');
  if (minutes < 60) return trn(minutes, '{n} minute', '{n} minutes');
  if (minutes < 60 * 24) return trn(minutes ~/ 60, '{n} hour', '{n} hours');
  return trn(minutes ~/ (60 * 24), '{n} day', '{n} days');
}

/// A short time to the second.
String took(num seconds) {
  final all = seconds.round(), rest = all % 60;
  final short = trn(rest, '{n} second', '{n} seconds');
  if (all < 60) return short;
  if (all >= 3600 || rest == 0) return span(all);
  return '${span(all)} $short';
}

/// How long something lasted: to the second below an hour, to the minute below a day.
String lasted(num seconds) {
  final minutes = seconds ~/ 60, rest = minutes % 60;
  if (minutes < 60) return took(seconds);
  return minutes >= 60 * 24 || rest == 0 ? span(seconds) : '${span(seconds)} ${span(rest * 60)}';
}

String size(num bytes) {
  var value = bytes.toDouble();
  for (final unit in ['B', 'KB', 'MB', 'GB', 'TB']) {
    if (value < 1024 || unit == 'TB') {
      final digits = value >= 10 || unit == 'B' ? 0 : 1;
      return '${decimal(value, digits, trimZero: true)} $unit';
    }
    value /= 1024;
  }
  return '';
}

/// The end of a path, with the home folder as "~".
String shortPath(String? path) {
  if (path == null || path.isEmpty) return '';
  final home = RegExp(r'^/home/[^/]+').firstMatch(path)?[0];
  return home == null ? path : '~${path.substring(home.length)}';
}

String baseName(String path) {
  final parts = path.split(RegExp(r'[/\\]')).where((p) => p.isNotEmpty);
  return parts.isEmpty ? path : parts.last;
}

const _marked = {
  'a': 'àáảãạăằắẳẵặâầấẩẫậ',
  'd': 'đ',
  'e': 'èéẻẽẹêềếểễệ',
  'i': 'ìíỉĩị',
  'o': 'òóỏõọôồốổỗộơờớởỡợ',
  'u': 'ùúủũụưừứửữự',
  'y': 'ỳýỷỹỵ',
};
final _bare = {
  for (final MapEntry(:key, :value) in _marked.entries)
    for (final letter in value.split('')) letter: key
};

/// Lower case without Vietnamese marks for search.
String plain(String text) => text.toLowerCase().split('').map((c) => _bare[c] ?? c).join();
