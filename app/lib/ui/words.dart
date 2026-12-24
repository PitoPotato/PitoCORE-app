String two(int n) => n.toString().padLeft(2, '0');

String clock(DateTime t) => '${two(t.hour)}:${two(t.minute)}';
String dayMonth(DateTime t) => '${t.day}/${t.month}';

DateTime fromSeconds(num seconds) => DateTime.fromMillisecondsSinceEpoch((seconds * 1000).round());

/// "17:32" today, "Hôm qua", then the date.
String when(DateTime t, {DateTime? now, bool daily = false}) {
  now ??= DateTime.now();
  final days = DateTime.utc(now.year, now.month, now.day).difference(DateTime.utc(t.year, t.month, t.day)).inDays;
  if (days == 0) return daily ? 'Hôm nay' : clock(t);
  if (days == 1) return 'Hôm qua';
  return t.year == now.year ? dayMonth(t) : '${dayMonth(t)}/${t.year}';
}

String span(num seconds) {
  final minutes = seconds ~/ 60;
  if (minutes < 1) return 'vài giây';
  if (minutes < 60) return '$minutes phút';
  if (minutes < 60 * 24) return '${minutes ~/ 60} giờ';
  return '${minutes ~/ (60 * 24)} ngày';
}

String size(num bytes) {
  var value = bytes.toDouble();
  for (final unit in ['B', 'KB', 'MB', 'GB', 'TB']) {
    if (value < 1024 || unit == 'TB') {
      final text = value >= 10 || unit == 'B' ? value.toStringAsFixed(0) : value.toStringAsFixed(1);
      return '${text.replaceAll('.', ',').replaceAll(',0', '')} $unit';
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

/// Lower case without Vietnamese marks, so that "dich vu" finds "Dịch vụ".
String plain(String text) => text.toLowerCase().split('').map((c) => _bare[c] ?? c).join();
