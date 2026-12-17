import 'dart:math' as math;
import 'dart:typed_data';

/// Pure-Dart baseline YCbCr JPEG encoder (SOF0 4:4:4) for thumbnail output
/// without external native plugins or pub dependencies.
Uint8List encodeJpeg(
  Uint8List rgba,
  int width,
  int height, {
  int quality = 85,
}) {
  if (width <= 0 || height <= 0) {
    throw ArgumentError('Invalid image dimensions ${width}x$height');
  }
  if (rgba.length < width * height * 4) {
    throw ArgumentError('RGBA buffer smaller than ${width * height * 4}');
  }
  final q = quality.clamp(1, 100);
  final scale = q < 50 ? (5000 ~/ q) : (200 - q * 2);

  final yQuant = _scaleQuant(_stdLumQuant, scale);
  final cQuant = _scaleQuant(_stdChromQuant, scale);

  final yTable = _encodeTableSpec(_dcLumBits, _dcLumVals, _acLumBits, _acLumVals);
  final cTable = _encodeTableSpec(
    _dcChromBits,
    _dcChromVals,
    _acChromBits,
    _acChromVals,
  );

  final out = BytesBuilder(copy: false);
  void writeU16(int v) {
    out.addByte((v >> 8) & 0xFF);
    out.addByte(v & 0xFF);
  }

  // SOI
  out.add([0xFF, 0xD8]);

  // APP0 (JFIF 1.1)
  out.add([0xFF, 0xE0]);
  writeU16(16);
  out.add([0x4A, 0x46, 0x49, 0x46, 0x00]); // "JFIF\0"
  out.add([1, 1, 0, 0, 1, 0, 1, 0, 0]);

  // DQT (Luminance table 0, Chrominance table 1)
  out.add([0xFF, 0xDB]);
  writeU16(67);
  out.addByte(0);
  for (var i = 0; i < 64; i++) {
    out.addByte(yQuant[_zigzag[i]]);
  }
  out.add([0xFF, 0xDB]);
  writeU16(67);
  out.addByte(1);
  for (var i = 0; i < 64; i++) {
    out.addByte(cQuant[_zigzag[i]]);
  }

  // SOF0 (Baseline DCT, 3 components 4:4:4)
  out.add([0xFF, 0xC0]);
  writeU16(17);
  out.addByte(8);
  writeU16(height);
  writeU16(width);
  out.addByte(3);
  out.add([1, 0x11, 0]); // Y: 1x1, quant 0
  out.add([2, 0x11, 1]); // Cb: 1x1, quant 1
  out.add([3, 0x11, 1]); // Cr: 1x1, quant 1

  // DHT (DC0, AC0, DC1, AC1)
  void writeDht(int tcTh, List<int> bits, List<int> vals) {
    out.add([0xFF, 0xC4]);
    writeU16(2 + 1 + 16 + vals.length);
    out.addByte(tcTh);
    out.add(bits);
    out.add(vals);
  }

  writeDht(0x00, _dcLumBits, _dcLumVals);
  writeDht(0x10, _acLumBits, _acLumVals);
  writeDht(0x01, _dcChromBits, _dcChromVals);
  writeDht(0x11, _acChromBits, _acChromVals);

  // SOS
  out.add([0xFF, 0xDA]);
  writeU16(12);
  out.addByte(3);
  out.add([1, 0x00]);
  out.add([2, 0x11]);
  out.add([3, 0x11]);
  out.add([0, 63, 0]);

  final bw = _BitWriter(out);
  var prevY = 0;
  var prevCb = 0;
  var prevCr = 0;

  final blockY = Float64List(64);
  final blockCb = Float64List(64);
  final blockCr = Float64List(64);
  final duY = Int32List(64);
  final duCb = Int32List(64);
  final duCr = Int32List(64);

  for (var by = 0; by < height; by += 8) {
    for (var bx = 0; bx < width; bx += 8) {
      var idx = 0;
      for (var y = 0; y < 8; y++) {
        final sy = (by + y < height) ? (by + y) : (height - 1);
        final rowOff = sy * width * 4;
        for (var x = 0; x < 8; x++) {
          final sx = (bx + x < width) ? (bx + x) : (width - 1);
          final p = rowOff + sx * 4;
          final r = rgba[p].toDouble();
          final g = rgba[p + 1].toDouble();
          final b = rgba[p + 2].toDouble();
          blockY[idx] = 0.299 * r + 0.587 * g + 0.114 * b - 128.0;
          blockCb[idx] = -0.168736 * r - 0.331264 * g + 0.5 * b;
          blockCr[idx] = 0.5 * r - 0.418688 * g - 0.081312 * b;
          idx++;
        }
      }
      _fdctAndQuant(blockY, yQuant, duY);
      _fdctAndQuant(blockCb, cQuant, duCb);
      _fdctAndQuant(blockCr, cQuant, duCr);

      prevY = _writeDu(bw, duY, prevY, yTable);
      prevCb = _writeDu(bw, duCb, prevCb, cTable);
      prevCr = _writeDu(bw, duCr, prevCr, cTable);
    }
  }

  bw.flush();
  // EOI
  out.add([0xFF, 0xD9]);
  return out.takeBytes();
}

List<int> _scaleQuant(List<int> base, int scale) => [
  for (var i = 0; i < 64; i++) ((base[i] * scale + 50) ~/ 100).clamp(1, 255),
];

void _fdctAndQuant(Float64List block, List<int> quant, Int32List out) {
  final tmp = Float64List(64);
  for (var row = 0; row < 8; row++) {
    final off = row * 8;
    for (var u = 0; u < 8; u++) {
      var sum = 0.0;
      for (var x = 0; x < 8; x++) {
        sum += block[off + x] * _cosTable[x * 8 + u];
      }
      tmp[off + u] = sum * (u == 0 ? _invSqrt8 : 0.5);
    }
  }
  for (var col = 0; col < 8; col++) {
    for (var v = 0; v < 8; v++) {
      var sum = 0.0;
      for (var y = 0; y < 8; y++) {
        sum += tmp[y * 8 + col] * _cosTable[y * 8 + v];
      }
      final val = sum * (v == 0 ? _invSqrt8 : 0.5);
      final idx = v * 8 + col;
      out[idx] = (val / quant[idx]).round();
    }
  }
}

int _writeDu(
  _BitWriter bw,
  Int32List du,
  int prevDc,
  _HuffmanPair table,
) {
  final dc = du[0];
  final diff = dc - prevDc;
  if (diff == 0) {
    bw.writeCode(table.dc[0]);
  } else {
    final size = _bitLength(diff);
    bw.writeCode(table.dc[size]);
    bw.writeBits(diff > 0 ? diff : ((1 << size) - 1 + diff), size);
  }

  var end0 = 63;
  while (end0 > 0 && du[_zigzag[end0]] == 0) {
    end0--;
  }
  if (end0 == 0) {
    bw.writeCode(table.ac[0x00]); // EOB
    return dc;
  }

  var i = 1;
  while (i <= end0) {
    final start = i;
    while (du[_zigzag[i]] == 0 && i <= end0) {
      i++;
    }
    var zeroRun = i - start;
    while (zeroRun >= 16) {
      bw.writeCode(table.ac[0xF0]); // ZRL
      zeroRun -= 16;
    }
    final val = du[_zigzag[i]];
    final size = _bitLength(val);
    bw.writeCode(table.ac[(zeroRun << 4) | size]);
    bw.writeBits(val > 0 ? val : ((1 << size) - 1 + val), size);
    i++;
  }
  if (end0 != 63) {
    bw.writeCode(table.ac[0x00]); // EOB
  }
  return dc;
}

int _bitLength(int v) {
  var a = v < 0 ? -v : v;
  var bits = 0;
  while (a > 0) {
    bits++;
    a >>= 1;
  }
  return bits;
}

class _BitWriter {
  _BitWriter(this.out);
  final BytesBuilder out;
  int _buf = 0;
  int _bits = 0;

  void writeCode((int code, int len) entry) => writeBits(entry.$1, entry.$2);

  void writeBits(int value, int length) {
    _buf = (_buf << length) | (value & ((1 << length) - 1));
    _bits += length;
    while (_bits >= 8) {
      _bits -= 8;
      final byte = (_buf >> _bits) & 0xFF;
      out.addByte(byte);
      if (byte == 0xFF) out.addByte(0x00);
    }
  }

  void flush() {
    if (_bits > 0) {
      final pad = 8 - _bits;
      writeBits((1 << pad) - 1, pad);
    }
  }
}

class _HuffmanPair {
  const _HuffmanPair(this.dc, this.ac);
  final List<(int, int)> dc;
  final List<(int, int)> ac;
}

_HuffmanPair _encodeTableSpec(
  List<int> dcBits,
  List<int> dcVals,
  List<int> acBits,
  List<int> acVals,
) => _HuffmanPair(
  _buildCodes(dcBits, dcVals, 12),
  _buildCodes(acBits, acVals, 256),
);

List<(int, int)> _buildCodes(List<int> bits, List<int> vals, int tableSize) {
  final table = List<(int, int)>.filled(tableSize, const (0, 0));
  var code = 0;
  var pos = 0;
  for (var len = 1; len <= 16; len++) {
    final count = bits[len - 1];
    for (var i = 0; i < count; i++) {
      final sym = vals[pos++];
      if (sym < tableSize) table[sym] = (code, len);
      code++;
    }
    code <<= 1;
  }
  return table;
}

final _invSqrt8 = 1.0 / math.sqrt(8.0);
final Float64List _cosTable = () {
  final t = Float64List(64);
  for (var x = 0; x < 8; x++) {
    for (var u = 0; u < 8; u++) {
      t[x * 8 + u] = math.cos((2 * x + 1) * u * math.pi / 16.0);
    }
  }
  return t;
}();

const _zigzag = [
  0, 1, 8, 16, 9, 2, 3, 10,
  17, 24, 32, 25, 18, 11, 4, 5,
  12, 19, 26, 33, 40, 48, 41, 34,
  27, 20, 13, 6, 7, 14, 21, 28,
  35, 42, 49, 56, 57, 50, 43, 36,
  29, 22, 15, 23, 30, 37, 44, 51,
  58, 59, 52, 45, 38, 31, 39, 46,
  53, 60, 61, 54, 47, 55, 62, 63,
];

const _stdLumQuant = [
  16, 11, 10, 16, 24, 40, 51, 61,
  12, 12, 14, 19, 26, 58, 60, 55,
  14, 13, 16, 24, 40, 57, 69, 56,
  14, 17, 22, 29, 51, 87, 80, 62,
  18, 22, 37, 56, 68, 109, 103, 77,
  24, 35, 55, 64, 81, 104, 113, 92,
  49, 64, 78, 87, 103, 121, 120, 101,
  72, 92, 95, 98, 112, 100, 103, 99,
];

const _stdChromQuant = [
  17, 18, 24, 47, 99, 99, 99, 99,
  18, 21, 26, 66, 99, 99, 99, 99,
  24, 26, 56, 99, 99, 99, 99, 99,
  47, 66, 99, 99, 99, 99, 99, 99,
  99, 99, 99, 99, 99, 99, 99, 99,
  99, 99, 99, 99, 99, 99, 99, 99,
  99, 99, 99, 99, 99, 99, 99, 99,
  99, 99, 99, 99, 99, 99, 99, 99,
];

const _dcLumBits = [0, 1, 5, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0, 0, 0];
const _dcLumVals = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11];
const _acLumBits = [0, 2, 1, 3, 3, 2, 4, 3, 5, 5, 4, 4, 0, 0, 1, 0x7d];
const _acLumVals = [
  0x01, 0x02, 0x03, 0x00, 0x04, 0x11, 0x05, 0x12, 0x21, 0x31, 0x41, 0x06,
  0x13, 0x51, 0x61, 0x07, 0x22, 0x71, 0x14, 0x32, 0x81, 0x91, 0xa1, 0x08,
  0x23, 0x42, 0xb1, 0xc1, 0x15, 0x52, 0xd1, 0xf0, 0x24, 0x33, 0x62, 0x72,
  0x82, 0x09, 0x0a, 0x16, 0x17, 0x18, 0x19, 0x1a, 0x25, 0x26, 0x27, 0x28,
  0x29, 0x2a, 0x34, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44, 0x45,
  0x46, 0x47, 0x48, 0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58, 0x59,
  0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x73, 0x74, 0x75,
  0x76, 0x77, 0x78, 0x79, 0x7a, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88, 0x89,
  0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a, 0xa2, 0xa3,
  0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4, 0xb5, 0xb6,
  0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7, 0xc8, 0xc9,
  0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda, 0xe1, 0xe2,
  0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf1, 0xf2, 0xf3, 0xf4,
  0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0xfa,
];
const _dcChromBits = [0, 3, 1, 1, 1, 1, 1, 1, 1, 1, 1, 0, 0, 0, 0, 0];
const _dcChromVals = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11];
const _acChromBits = [0, 2, 1, 2, 4, 4, 3, 4, 7, 5, 4, 4, 0, 1, 2, 0x77];
const _acChromVals = [
  0x00, 0x01, 0x02, 0x03, 0x11, 0x04, 0x05, 0x21, 0x31, 0x06, 0x12, 0x41,
  0x51, 0x07, 0x61, 0x71, 0x13, 0x22, 0x32, 0x81, 0x08, 0x14, 0x42, 0x91,
  0xa1, 0xb1, 0xc1, 0x09, 0x23, 0x33, 0x52, 0xf0, 0x15, 0x62, 0x72, 0xd1,
  0x0a, 0x16, 0x24, 0x34, 0xe1, 0x25, 0xf1, 0x17, 0x18, 0x19, 0x1a, 0x26,
  0x27, 0x28, 0x29, 0x2a, 0x35, 0x36, 0x37, 0x38, 0x39, 0x3a, 0x43, 0x44,
  0x45, 0x46, 0x47, 0x48, 0x49, 0x4a, 0x53, 0x54, 0x55, 0x56, 0x57, 0x58,
  0x59, 0x5a, 0x63, 0x64, 0x65, 0x66, 0x67, 0x68, 0x69, 0x6a, 0x73, 0x74,
  0x75, 0x76, 0x77, 0x78, 0x79, 0x7a, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87,
  0x88, 0x89, 0x8a, 0x92, 0x93, 0x94, 0x95, 0x96, 0x97, 0x98, 0x99, 0x9a,
  0xa2, 0xa3, 0xa4, 0xa5, 0xa6, 0xa7, 0xa8, 0xa9, 0xaa, 0xb2, 0xb3, 0xb4,
  0xb5, 0xb6, 0xb7, 0xb8, 0xb9, 0xba, 0xc2, 0xc3, 0xc4, 0xc5, 0xc6, 0xc7,
  0xc8, 0xc9, 0xca, 0xd2, 0xd3, 0xd4, 0xd5, 0xd6, 0xd7, 0xd8, 0xd9, 0xda,
  0xe2, 0xe3, 0xe4, 0xe5, 0xe6, 0xe7, 0xe8, 0xe9, 0xea, 0xf2, 0xf3, 0xf4,
  0xf5, 0xf6, 0xf7, 0xf8, 0xf9, 0xfa,
];
