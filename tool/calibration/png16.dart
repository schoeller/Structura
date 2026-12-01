import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';

/// Minimal 16-bit grayscale PNG reader — exactly what TUM/ETH3D/ICL-NUIM depth
/// maps are (bit depth 16, colour type 0, non-interlaced). Supports all five
/// scanline filters via zlib inflate. Anything else throws.
class DepthPng {
  final int width;
  final int height;
  final Uint16List depthMm; // raw 16-bit values (caller applies scale)

  DepthPng(this.width, this.height, this.depthMm);
}

DepthPng readDepthPng(String path) =>
    readDepthPngBytes(File(path).readAsBytesSync());

DepthPng readDepthPngBytes(Uint8List bytes) {
  // signature
  const sig = <int>[137, 80, 78, 71, 13, 10, 26, 10];
  for (var i = 0; i < 8; i++) {
    if (bytes[i] != sig[i]) throw FormatException('not a PNG');
  }

  var o = 8;
  int chunkLen() => (bytes[o] << 24) | (bytes[o + 1] << 16) | (bytes[o + 2] << 8) | bytes[o + 3];
  String chunkType() => String.fromCharCodes(bytes.sublist(o + 4, o + 8));

  int? width, height, bitDepth, colorType;
  final idat = <int>[];

  while (o < bytes.length) {
    final len = chunkLen();
    final type = chunkType();
    final dataStart = o + 8;
    final data = Uint8List.sublistView(bytes, dataStart, dataStart + len);
    switch (type) {
      case 'IHDR':
        final b = ByteData.sublistView(data);
        width = b.getUint32(0);
        height = b.getUint32(4);
        bitDepth = data[8];
        colorType = data[9];
        if (data[12] != 0) throw FormatException('interlaced PNG unsupported');
        break;
      case 'IDAT':
        idat.addAll(data);
        break;
      case 'IEND':
        o = bytes.length;
        continue;
    }
    o = dataStart + len + 4; // skip CRC
  }

  if (width == null || height == null) throw FormatException('no IHDR');
  if (bitDepth != 16 || colorType != 0) {
    throw FormatException(
        'expected 16-bit grayscale PNG (got bitdepth=$bitDepth colorType=$colorType)');
  }

  final raw = ZLibDecoder().decodeBytes(Uint8List.fromList(idat));
  final bpp = 2;
  final stride = width * bpp;
  final img = Uint16List(width * height);
  final prev = Uint8List(stride);
  final cur = Uint8List(stride);

  var rp = 0;
  for (var y = 0; y < height; y++) {
    final filter = raw[rp++];
    cur.setAll(0, raw.sublist(rp, rp + stride));
    rp += stride;
    for (var x = 0; x < stride; x++) {
      final a = x >= bpp ? cur[x - bpp] : 0;
      final b = prev[x];
      final c = x >= bpp ? prev[x - bpp] : 0;
      switch (filter) {
        case 1:
          cur[x] = (cur[x] + a) & 0xFF;
          break;
        case 2:
          cur[x] = (cur[x] + b) & 0xFF;
          break;
        case 3:
          cur[x] = (cur[x] + ((a + b) >> 1)) & 0xFF;
          break;
        case 4:
          final pa = (b - c).abs(), pb = (a - c).abs(), pc = (a + b - 2 * c).abs();
          final pred = pa <= pb && pa <= pc ? a : (pb <= pc ? b : c);
          cur[x] = (cur[x] + pred) & 0xFF;
          break;
      }
    }
    final bd = ByteData.sublistView(cur);
    for (var x = 0; x < width; x++) {
      img[y * width + x] = bd.getUint16(x * 2);
    }
    prev.setAll(0, cur);
  }
  return DepthPng(width, height, img);
}
