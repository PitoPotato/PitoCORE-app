import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pitocore/core/qr.dart';

void main() {
  // Reference matrices from node-qrcode 1.5.4, forced byte mode, L, and mask 0.
  test('version 1 matrix', () {
    expect(qrRows('Hello, world!').join('\n'), '''
111111100101101111111
100000100111001000001
101110101101101011101
101110100101001011101
101110100010101011101
100000100000101000001
111111101010101111111
000000001101100000000
111011111111011000100
010010011011000010011
111000100100110111111
101000001000000100010
000001100110100010000
000000001101101110110
111111101110110010111
100000101101000100000
101110101101110100010
101110100111110110110
101110101111100010101
100000101111000010010
111111101011000100011''');
  });

  test('UTF-8 and larger matrices with interleaved blocks match the reference', () {
    for (final (text, size, hash) in [
      ('Tiếng Việt', 21, '80b7fd97307f0c9434b6310f9e00cdf4e43fec3e3cfd8f1686b8269461150c66'),
      ('x' * 180, 49, 'ef346cdff5de9b30a175753fc70f69a3a3dea239028c68361adc33277ae12135'),
      ('x' * 400, 69, 'c689e5090c3a99c062094a1891f7a01daf567a07efd427e56c1ff543a1575cd1'),
      ('x' * 900, 101, 'aba5d65af81f1e71ba6150bcfc315bd3be6542668483f7c4dca39bcff198ef6f'),
    ]) {
      final rows = qrRows(text);
      expect(rows, hasLength(size));
      expect(sha256.convert(utf8.encode(rows.join('\n'))).toString(), hash);
    }
  });
}
