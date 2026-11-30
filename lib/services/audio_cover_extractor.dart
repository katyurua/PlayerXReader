import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../models/browser_item.dart';
import 'remote_server_repository.dart';

/// 轻量级音频内嵌专辑封面提取器（纯 Dart 按需字节读取）。
///
/// 直接解析 MP3 (ID3v2 APIC/PIC)、FLAC (METADATA_BLOCK_PICTURE) 和
/// M4A/MP4/ALAC (moov/udta/meta/ilst/covr) 的元数据头部，仅读取几十 KB 到封面所在区间，
/// 避免 FFmpeg 探测整首音频造成数秒延迟与数 MB 流量浪费。
class AudioCoverExtractor {
  AudioCoverExtractor._();

  static const int _maxTagReadBytes = 4 * 1024 * 1024;

  static Future<Uint8List?> extract(BrowserItem item) async {
    if (!item.isAudio) return null;
    RandomAccessFile? raf;
    try {
      int totalSize = item.size;
      if (item.sourceType == MediaSourceType.local) {
        final f = File(item.path);
        if (!await f.exists()) return null;
        raf = await f.open(mode: FileMode.read);
        totalSize = await raf.length();
      }
      if (totalSize <= 16) return null;

      Future<Uint8List> readRange(int offset, int length) async {
        if (offset < 0 || offset >= totalSize || length <= 0) {
          return Uint8List(0);
        }
        final toRead = min(length, totalSize - offset);
        final localRaf = raf;
        if (localRaf != null) {
          await localRaf.setPosition(offset);
          return await localRaf.read(toRead);
        }
        return RemoteServerRepository.instance.readRemoteRange(
          item,
          offset: offset,
          length: toRead,
        );
      }

      final head = await readRange(0, 16384);
      if (head.length < 12) return null;

      // 1. MP3 ID3v2
      if (head[0] == 0x49 && head[1] == 0x44 && head[2] == 0x33) {
        return await _parseId3v2Cover(head, readRange);
      }

      // 2. FLAC
      if (head[0] == 0x66 &&
          head[1] == 0x4C &&
          head[2] == 0x61 &&
          head[3] == 0x43) {
        return await _parseFlacCover(head, totalSize, readRange);
      }

      // 3. M4A / MP4 / ALAC
      if (head.length >= 8 &&
          head[4] == 0x66 &&
          head[5] == 0x74 &&
          head[6] == 0x79 &&
          head[7] == 0x70) {
        return await _parseMp4Cover(head, totalSize, readRange);
      }

      return null;
    } catch (_) {
      return null;
    } finally {
      await raf?.close().catchError((_) {});
    }
  }

  static Future<Uint8List?> _parseId3v2Cover(
    Uint8List head,
    Future<Uint8List> Function(int offset, int length) readRange,
  ) async {
    if (head.length < 10) return null;
    final major = head[3];
    if (major < 2 || major > 4) return null;
    final flags = head[5];
    final tagSize = ((head[6] & 0x7F) << 21) |
        ((head[7] & 0x7F) << 14) |
        ((head[8] & 0x7F) << 7) |
        (head[9] & 0x7F);
    if (tagSize <= 0 || tagSize > _maxTagReadBytes) return null;

    final totalLen = 10 + tagSize;
    Uint8List buf;
    if (head.length >= totalLen) {
      buf = Uint8List.sublistView(head, 0, totalLen);
    } else {
      final rest = await readRange(head.length, totalLen - head.length);
      final builder = BytesBuilder(copy: false)
        ..add(head)
        ..add(rest);
      buf = builder.takeBytes();
    }

    int pos = 10;
    // Skip extended header if present (bit 6)
    if ((flags & 0x40) != 0 && pos + 4 <= buf.length) {
      final extSize = major == 4
          ? (((buf[pos] & 0x7F) << 21) |
              ((buf[pos + 1] & 0x7F) << 14) |
              ((buf[pos + 2] & 0x7F) << 7) |
              (buf[pos + 3] & 0x7F))
          : ((buf[pos] << 24) |
              (buf[pos + 1] << 16) |
              (buf[pos + 2] << 8) |
              buf[pos + 3]);
      pos += major == 4 ? extSize : (extSize + 4);
    }

    if (major == 2) {
      while (pos + 6 <= buf.length) {
        final id = String.fromCharCodes(buf.sublist(pos, pos + 3));
        if (buf[pos] == 0) break;
        final frameSize =
            (buf[pos + 3] << 16) | (buf[pos + 4] << 8) | buf[pos + 5];
        pos += 6;
        if (frameSize <= 0 || pos + frameSize > buf.length) break;
        if (id == 'PIC') {
          final img = _extractId3PicFrame(
            Uint8List.sublistView(buf, pos, pos + frameSize),
            isV22: true,
          );
          if (img != null) return img;
        }
        pos += frameSize;
      }
    } else {
      while (pos + 10 <= buf.length) {
        if (buf[pos] == 0) break;
        final id = String.fromCharCodes(buf.sublist(pos, pos + 4));
        final frameSize = major == 4
            ? (((buf[pos + 4] & 0x7F) << 21) |
                ((buf[pos + 5] & 0x7F) << 14) |
                ((buf[pos + 6] & 0x7F) << 7) |
                (buf[pos + 7] & 0x7F))
            : ((buf[pos + 4] << 24) |
                (buf[pos + 5] << 16) |
                (buf[pos + 6] << 8) |
                buf[pos + 7]);
        pos += 10;
        if (frameSize <= 0 || pos + frameSize > buf.length) break;
        if (id == 'APIC') {
          final img = _extractId3PicFrame(
            Uint8List.sublistView(buf, pos, pos + frameSize),
            isV22: false,
          );
          if (img != null) return img;
        }
        pos += frameSize;
      }
    }
    return null;
  }

  static Uint8List? _extractId3PicFrame(
    Uint8List data, {
    required bool isV22,
  }) {
    if (data.length < 8) return null;
    final encoding = data[0];
    int p = 1;
    if (isV22) {
      p += 3; // 3-byte image format e.g. JPG / PNG
    } else {
      while (p < data.length && data[p] != 0) {
        p++;
      }
      p++; // null terminator after MIME
    }
    if (p >= data.length) return null;
    p++; // picture type byte
    // Skip description (terminated by 0x00 or 0x00 0x00 for UTF-16)
    final isUtf16 = encoding == 1 || encoding == 2;
    if (isUtf16) {
      while (p + 1 < data.length) {
        if (data[p] == 0 && data[p + 1] == 0) {
          p += 2;
          break;
        }
        p += 2;
      }
    } else {
      while (p < data.length && data[p] != 0) {
        p++;
      }
      p++;
    }
    if (p >= data.length) return null;
    final img = Uint8List.sublistView(data, p);
    return _looksLikeImage(img) ? img : null;
  }

  static Future<Uint8List?> _parseFlacCover(
    Uint8List head,
    int totalSize,
    Future<Uint8List> Function(int offset, int length) readRange,
  ) async {
    int offset = 4;
    int steps = 0;
    while (offset + 4 <= totalSize && steps < 32) {
      steps++;
      final hdr = offset + 4 <= head.length
          ? Uint8List.sublistView(head, offset, offset + 4)
          : await readRange(offset, 4);
      if (hdr.length < 4) break;
      final isLast = (hdr[0] & 0x80) != 0;
      final blockType = hdr[0] & 0x7F;
      final blockLen = (hdr[1] << 16) | (hdr[2] << 8) | hdr[3];
      final dataStart = offset + 4;
      if (blockType == 6 && blockLen > 32 && blockLen <= _maxTagReadBytes) {
        final block = dataStart + blockLen <= head.length
            ? Uint8List.sublistView(head, dataStart, dataStart + blockLen)
            : await readRange(dataStart, blockLen);
        final img = _parseFlacPictureBlock(block);
        if (img != null) return img;
      }
      if (isLast) break;
      offset = dataStart + blockLen;
    }
    return null;
  }

  static Uint8List? _parseFlacPictureBlock(Uint8List b) {
    if (b.length < 32) return null;
    final bd = ByteData.sublistView(b);
    int p = 4; // skip picture type
    if (p + 4 > b.length) return null;
    final mimeLen = bd.getUint32(p);
    p += 4 + mimeLen;
    if (p + 4 > b.length) return null;
    final descLen = bd.getUint32(p);
    p += 4 + descLen + 16; // skip width, height, depth, indexed colors (4*4)
    if (p + 4 > b.length) return null;
    final dataLen = bd.getUint32(p);
    p += 4;
    if (dataLen <= 0 || p + dataLen > b.length) return null;
    final img = Uint8List.sublistView(b, p, p + dataLen);
    return _looksLikeImage(img) ? img : null;
  }

  static Future<Uint8List?> _parseMp4Cover(
    Uint8List head,
    int totalSize,
    Future<Uint8List> Function(int offset, int length) readRange,
  ) async {
    int offset = 0;
    int steps = 0;
    while (offset + 8 <= totalSize && steps < 24) {
      steps++;
      final hdr = offset + 16 <= head.length
          ? Uint8List.sublistView(head, offset, offset + 16)
          : await readRange(offset, 16);
      if (hdr.length < 8) break;
      final bd = ByteData.sublistView(hdr);
      int boxSize = bd.getUint32(0);
      final type = String.fromCharCodes(hdr.sublist(4, 8));
      int headerLen = 8;
      if (boxSize == 1) {
        if (hdr.length < 16) break;
        boxSize = bd.getUint64(8);
        headerLen = 16;
      } else if (boxSize == 0) {
        boxSize = totalSize - offset;
      }
      if (boxSize < headerLen) break;

      if (type == 'moov') {
        final payloadLen = boxSize - headerLen;
        if (payloadLen <= 0 || payloadLen > _maxTagReadBytes) return null;
        final moov = (offset + boxSize <= head.length)
            ? Uint8List.sublistView(head, offset + headerLen, offset + boxSize)
            : await readRange(offset + headerLen, payloadLen);
        return _findCovrInMoov(moov);
      }
      offset += boxSize;
    }
    return null;
  }

  static Uint8List? _findCovrInMoov(Uint8List moov) {
    final udta = _findMp4SubBox(moov, 0, moov.length, 'udta');
    if (udta == null) return null;
    final meta = _findMp4SubBox(moov, udta.$1, udta.$2, 'meta');
    if (meta == null || meta.$1 + 4 > meta.$2) return null;
    // 'meta' is a FullBox (4 bytes version/flags before children)
    final ilst = _findMp4SubBox(moov, meta.$1 + 4, meta.$2, 'ilst');
    if (ilst == null) return null;
    final covr = _findMp4SubBox(moov, ilst.$1, ilst.$2, 'covr');
    if (covr == null) return null;
    final dataBox = _findMp4SubBox(moov, covr.$1, covr.$2, 'data');
    if (dataBox == null || dataBox.$1 + 8 > dataBox.$2) return null;
    // 'data' box has 8-byte type/locale header before raw image bytes
    final img = Uint8List.sublistView(moov, dataBox.$1 + 8, dataBox.$2);
    return _looksLikeImage(img) ? img : null;
  }

  static (int, int)? _findMp4SubBox(
    Uint8List buf,
    int start,
    int end,
    String targetType,
  ) {
    int p = start;
    final bd = ByteData.sublistView(buf);
    while (p + 8 <= end) {
      int size = bd.getUint32(p);
      final type = String.fromCharCodes(buf.sublist(p + 4, p + 8));
      int hdrLen = 8;
      if (size == 1 && p + 16 <= end) {
        size = bd.getUint64(p + 8);
        hdrLen = 16;
      } else if (size == 0) {
        size = end - p;
      }
      if (size < hdrLen || p + size > end) break;
      if (type == targetType) {
        return (p + hdrLen, p + size);
      }
      p += size;
    }
    return null;
  }

  static bool _looksLikeImage(Uint8List bytes) {
    if (bytes.length < 16) return false;
    // JPEG: FF D8 FF
    if (bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF) return true;
    // PNG: 89 50 4E 47
    if (bytes[0] == 0x89 &&
        bytes[1] == 0x50 &&
        bytes[2] == 0x4E &&
        bytes[3] == 0x47) {
      return true;
    }
    // WebP: RIFF....WEBP
    if (bytes.length >= 12 &&
        bytes[0] == 0x52 &&
        bytes[1] == 0x49 &&
        bytes[2] == 0x46 &&
        bytes[3] == 0x46 &&
        bytes[8] == 0x57 &&
        bytes[9] == 0x45 &&
        bytes[10] == 0x42 &&
        bytes[11] == 0x50) {
      return true;
    }
    return false;
  }
}
