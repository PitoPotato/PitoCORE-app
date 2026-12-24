import 'dart:convert';

/// QR Model 2, byte mode, error correction L, mask 0. Versions 1–25 cover join links.
List<String> qrRows(String text) {
  const eccSizes = [7, 10, 15, 20, 26, 18, 20, 24, 30, 18, 20, 24, 26, 30, 22, 24, 28, 30, 28, 28, 28, 28, 30, 30, 26];
  const blockCounts = [1, 1, 1, 1, 1, 2, 2, 2, 2, 4, 4, 4, 4, 4, 6, 6, 6, 6, 7, 8, 8, 9, 9, 10, 12];
  final bytes = utf8.encode(text);
  for (var version = 1; version <= eccSizes.length; version++) {
    final ecc = eccSizes[version - 1], blocks = blockCounts[version - 1];
    final align = version ~/ 7 + 2;
    var modules = (16 * version + 128) * version + 64;
    if (version >= 2) modules -= (25 * align - 10) * align - 55;
    if (version >= 7) modules -= 36;
    final words = modules ~/ 8, capacity = words - ecc * blocks;
    final countBits = version < 10 ? 8 : 16;
    if (4 + countBits + 8 * bytes.length > capacity * 8) continue;

    final bits = <int>[];
    void add(int value, int count) {
      for (var i = count - 1; i >= 0; i--) {
        bits.add((value >> i) & 1);
      }
    }

    add(4, 4);
    add(bytes.length, countBits);
    for (final byte in bytes) {
      add(byte, 8);
    }
    final left = capacity * 8 - bits.length;
    add(0, left < 4 ? left : 4);
    add(0, (-bits.length) % 8);
    for (var i = 0; bits.length < capacity * 8; i++) {
      add(i.isEven ? 0xec : 0x11, 8);
    }
    final data = [
      for (var i = 0; i < bits.length; i += 8) bits.getRange(i, i + 8).fold(0, (value, bit) => value * 2 + bit),
    ];
    return _matrix(version, _interleave(data, words, blocks, ecc));
  }
  throw ArgumentError('QR payload too long');
}

int _multiply(int x, int y) {
  var value = 0;
  while (y != 0) {
    if (y.isOdd) value ^= x;
    x = (x << 1) ^ (x & 128 == 0 ? 0 : 0x11d);
    y >>= 1;
  }
  return value;
}

List<int> _interleave(List<int> data, int words, int blocks, int ecc) {
  final divisor = List.filled(ecc, 0)..[ecc - 1] = 1;
  for (var i = 0, root = 1; i < ecc; i++, root = _multiply(root, 2)) {
    for (var j = 0; j < ecc; j++) {
      divisor[j] = _multiply(divisor[j], root) ^ (j + 1 < ecc ? divisor[j + 1] : 0);
    }
  }
  final chunks = <List<int>>[], parity = <List<int>>[];
  final shortSize = words ~/ blocks - ecc, shortCount = blocks - words % blocks;
  for (var block = 0, start = 0; block < blocks; block++) {
    final length = shortSize + (block < shortCount ? 0 : 1);
    final chunk = data.sublist(start, start + length);
    chunks.add(chunk);
    start += length;
    final remainder = List.filled(ecc, 0);
    for (final word in chunk) {
      final factor = word ^ remainder[0];
      for (var i = 0; i < ecc; i++) {
        remainder[i] = (i + 1 < ecc ? remainder[i + 1] : 0) ^ _multiply(divisor[i], factor);
      }
    }
    parity.add(remainder);
  }
  return [
    for (var i = 0; i <= shortSize; i++)
      for (final chunk in chunks)
        if (i < chunk.length) chunk[i],
    for (var i = 0; i < ecc; i++)
      for (final remainder in parity) remainder[i],
  ];
}

List<String> _matrix(int version, List<int> words) {
  final size = version * 4 + 17;
  final grid = List.generate(size, (_) => List.filled(size, -1));
  void put(int x, int y, bool dark) {
    if (x >= 0 && y >= 0 && x < size && y < size) grid[y][x] = dark ? 1 : 0;
  }

  for (var i = 0; i < size; i++) {
    put(6, i, i.isEven);
    put(i, 6, i.isEven);
  }
  for (final (x, y) in [(3, 3), (size - 4, 3), (3, size - 4)]) {
    for (var dy = -4; dy <= 4; dy++) {
      for (var dx = -4; dx <= 4; dx++) {
        final distance = dx.abs() > dy.abs() ? dx.abs() : dy.abs();
        put(x + dx, y + dy, distance != 2 && distance != 4);
      }
    }
  }
  if (version > 1) {
    final count = version ~/ 7 + 2;
    final step = (version * 4 + count * 2 + 1) ~/ (count * 2 - 2) * 2;
    final centers = [6, for (var i = count - 2; i >= 0; i--) size - 7 - i * step];
    for (final x in centers) {
      for (final y in centers) {
        if ((x == 6 && (y == 6 || y == size - 7)) || (x == size - 7 && y == 6)) continue;
        for (var dy = -2; dy <= 2; dy++) {
          for (var dx = -2; dx <= 2; dx++) {
            put(x + dx, y + dy, dx.abs() == 2 || dy.abs() == 2 || (dx == 0 && dy == 0));
          }
        }
      }
    }
  }
  // BCH format information for level L and mask 0, with the fixed format mask.
  const format = 0x77c4;
  bool formatBit(int i) => (format >> i) & 1 != 0;
  for (var i = 0; i < 6; i++) {
    put(8, i, formatBit(i));
  }
  put(8, 7, formatBit(6));
  put(8, 8, formatBit(7));
  put(7, 8, formatBit(8));
  for (var i = 9; i < 15; i++) {
    put(14 - i, 8, formatBit(i));
  }
  for (var i = 0; i < 8; i++) {
    put(size - 1 - i, 8, formatBit(i));
  }
  for (var i = 8; i < 15; i++) {
    put(8, size - 15 + i, formatBit(i));
  }
  put(8, size - 8, true);

  if (version >= 7) {
    var remainder = version;
    for (var i = 0; i < 12; i++) {
      remainder = (remainder << 1) ^ ((remainder >> 11) * 0x1f25);
    }
    final info = (version << 12) | remainder;
    for (var i = 0; i < 18; i++) {
      final x = size - 11 + i % 3, y = i ~/ 3, dark = (info >> i) & 1 != 0;
      put(x, y, dark);
      put(y, x, dark);
    }
  }

  var bit = 0, up = true;
  for (var right = size - 1; right > 0; right -= 2) {
    if (right == 6) right--;
    for (var row = 0; row < size; row++) {
      final y = up ? size - 1 - row : row;
      for (var x = right; x >= right - 1; x--) {
        if (grid[y][x] != -1) continue;
        final dark = bit < words.length * 8 && (words[bit ~/ 8] >> (7 - bit % 8)) & 1 != 0;
        put(x, y, dark != (x + y).isEven);
        bit++;
      }
    }
    up = !up;
  }
  return [for (final row in grid) row.join()];
}
