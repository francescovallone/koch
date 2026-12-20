import 'dart:typed_data';

// Exact IEEE-754 powers of 10 from 10^0 to 10^22 for Clinger's fast float path.
const List<double> pow10Table = [
  1e0, 1e1, 1e2, 1e3, 1e4, 1e5, 1e6, 1e7, 1e8, 1e9, 1e10, 1e11,
  1e12, 1e13, 1e14, 1e15, 1e16, 1e17, 1e18, 1e19, 1e20, 1e21, 1e22,
];

// 0 = normal unescaped ASCII (0x20..0x7F except '"' and '\')
// 1 = '"' (string terminator)
// 2 = '\' (escape)
// 3 = >= 0x80 (UTF-8 multi-byte)
// 4 = < 0x20 (illegal unescaped control char)
final Uint8List stringStopLut = _buildStringStopLut();

// 128-entry LUT for String scanning (0 = plain ASCII, non-zero = '"' / '\' / < 0x20).
final Uint8List asciiStringStopLut = _buildAsciiStringStopLut();

// -1 for non-hex, 0..15 for ASCII hex digits.
final Int8List hexLut = _buildHexLut();

// 0 for invalid escape, otherwise the resulting ASCII code unit.
final Uint8List escapeLut = _buildEscapeLut();

Uint8List _buildStringStopLut() {
  final lut = Uint8List(256);
  for (var i = 0; i < 0x20; i++) {
    lut[i] = 4;
  }
  lut[0x22] = 1; // '"'
  lut[0x5C] = 2; // '\'
  for (var i = 0x80; i < 256; i++) {
    lut[i] = 3;
  }
  return lut;
}

Uint8List _buildAsciiStringStopLut() {
  final lut = Uint8List(128);
  for (var i = 0; i < 0x20; i++) {
    lut[i] = 4;
  }
  lut[0x22] = 1; // '"'
  lut[0x5C] = 2; // '\'
  return lut;
}

Int8List _buildHexLut() {
  final lut = Int8List(256)..fillRange(0, 256, -1);
  for (var i = 0; i <= 9; i++) {
    lut[0x30 + i] = i;
  }
  for (var i = 0; i < 6; i++) {
    lut[0x41 + i] = 10 + i; // A-F
    lut[0x61 + i] = 10 + i; // a-f
  }
  return lut;
}

Uint8List _buildEscapeLut() {
  final lut = Uint8List(256);
  lut[0x22] = 0x22; // \"
  lut[0x5C] = 0x5C; // \\
  lut[0x2F] = 0x2F; // \/
  lut[0x62] = 0x08; // \b
  lut[0x66] = 0x0C; // \f
  lut[0x6E] = 0x0A; // \n
  lut[0x72] = 0x0D; // \r
  lut[0x74] = 0x09; // \t
  return lut;
}
