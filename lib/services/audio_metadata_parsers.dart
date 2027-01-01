part of 'audio_metadata_extractor.dart';

Future<AudioTagMetadata> _parseId3v2(
  Uint8List head,
  Future<Uint8List> Function(int offset, int length) readRange,
) async {
  final major = head[3];
  if (major < 2 || major > 4) return const AudioTagMetadata();
  final flags = head[5];
  final tagSize = _readSyncSafeInt(head, 6);
  if (tagSize <= 0) return const AudioTagMetadata();

  final total = math.min(tagSize + 10, AudioMetadataExtractor._maxTagReadBytes);
  Uint8List buf;
  if (total <= head.length) {
    buf = Uint8List.sublistView(head, 0, total);
  } else {
    final rest = await readRange(head.length, total - head.length);
    final builder = BytesBuilder(copy: false)
      ..add(head)
      ..add(rest);
    buf = builder.takeBytes();
  }
  if (buf.length < 10) return const AudioTagMetadata();

  int pos = 10;
  final limit = math.min(buf.length, tagSize + 10);

  // 跳过扩展头
  if ((flags & 0x40) != 0 && pos + 4 <= limit) {
    final extSize = major == 4
        ? _readSyncSafeInt(buf, pos)
        : _readUint32BE(buf, pos);
    pos += major == 4 ? extSize : (extSize + 4);
  }

  String? title;
  String? artist;
  String? album;
  String? albumArtist;
  int? durationMs;

  if (major == 2) {
    while (pos + 6 <= limit) {
      if (buf[pos] == 0) break;
      final id = ascii.decode(Uint8List.sublistView(buf, pos, pos + 3), allowInvalid: true);
      final frameSize =
          (buf[pos + 3] << 16) | (buf[pos + 4] << 8) | buf[pos + 5];
      pos += 6;
      if (frameSize <= 0 || pos + frameSize > limit) break;
      final payload = Uint8List.sublistView(buf, pos, pos + frameSize);
      pos += frameSize;
      if (payload.length > 1) {
        final text = _decodeId3String(Uint8List.sublistView(payload, 1), payload[0]);
        if (id == 'TT2') title ??= AudioMetadataExtractor._cleanText(text);
        if (id == 'TP1') artist ??= AudioMetadataExtractor._cleanText(text);
        if (id == 'TAL') album ??= AudioMetadataExtractor._cleanText(text);
        if (id == 'TP2') albumArtist ??= AudioMetadataExtractor._cleanText(text);
        if (id == 'TLE') durationMs ??= int.tryParse(text.trim());
      }
    }
  } else {
    while (pos + 10 <= limit) {
      if (buf[pos] == 0) break;
      final id = ascii.decode(Uint8List.sublistView(buf, pos, pos + 4), allowInvalid: true);
      final frameSize = major == 4
          ? _readSyncSafeInt(buf, pos + 4)
          : _readUint32BE(buf, pos + 4);
      pos += 10;
      if (frameSize <= 0 || pos + frameSize > limit) break;
      final payload = Uint8List.sublistView(buf, pos, pos + frameSize);
      pos += frameSize;
      if (payload.length > 1) {
        if (id == 'TIT2' || id == 'TPE1' || id == 'TALB' || id == 'TPE2' || id == 'TLEN') {
          final text = _decodeId3String(Uint8List.sublistView(payload, 1), payload[0]);
          if (id == 'TIT2') title ??= AudioMetadataExtractor._cleanText(text);
          if (id == 'TPE1') artist ??= AudioMetadataExtractor._cleanText(text);
          if (id == 'TALB') album ??= AudioMetadataExtractor._cleanText(text);
          if (id == 'TPE2') albumArtist ??= AudioMetadataExtractor._cleanText(text);
          if (id == 'TLEN') durationMs ??= int.tryParse(text.trim());
        }
      }
      if (title != null && artist != null && album != null && durationMs != null) {
        break;
      }
    }
  }

  return AudioTagMetadata(
    title: title,
    artist: artist,
    album: album,
    albumArtist: albumArtist,
    durationMs: durationMs,
  );
}

AudioTagMetadata _parseId3v1(Uint8List tail) {
  if (tail.length < 128) return const AudioTagMetadata();
  if (tail[0] != 0x54 || tail[1] != 0x41 || tail[2] != 0x47) {
    return const AudioTagMetadata();
  }
  String readField(int start, int len) =>
      AudioMetadataExtractor._cleanText(latin1.decode(Uint8List.sublistView(tail, start, start + len))) ?? '';

  final t = readField(3, 30);
  final ar = readField(33, 30);
  final al = readField(63, 30);
  return AudioTagMetadata(
    title: t.isEmpty ? null : t,
    artist: ar.isEmpty ? null : ar,
    album: al.isEmpty ? null : al,
  );
}

Future<AudioTagMetadata> _parseFlac(
  Uint8List head,
  int totalSize,
  Future<Uint8List> Function(int offset, int length) readRange,
) async {
  int pos = 4;
  int steps = 0;
  String? title;
  String? artist;
  String? album;
  String? albumArtist;
  int? durationMs;

  while (pos + 4 <= totalSize && steps < 32) {
    steps++;
    final hdr = pos + 4 <= head.length
        ? Uint8List.sublistView(head, pos, pos + 4)
        : await readRange(pos, 4);
    if (hdr.length < 4) break;
    final isLast = (hdr[0] & 0x80) != 0;
    final blockType = hdr[0] & 0x7F;
    final blockLen = (hdr[1] << 16) | (hdr[2] << 8) | hdr[3];
    final dataStart = pos + 4;

    // STREAMINFO block (type 0) -> duration
    if (blockType == 0 && blockLen >= 18) {
      final si = dataStart + blockLen <= head.length
          ? Uint8List.sublistView(head, dataStart, dataStart + blockLen)
          : await readRange(dataStart, blockLen);
      if (si.length >= 18) {
        final sampleRate = (si[10] << 12) | (si[11] << 4) | (si[12] >> 4);
        final totalSamples = ((si[13] & 0x0F) << 32) |
            (si[14] << 24) |
            (si[15] << 16) |
            (si[16] << 8) |
            si[17];
        if (sampleRate > 0 && totalSamples > 0) {
          durationMs = ((totalSamples * 1000) / sampleRate).round();
        }
      }
    }

    // VORBIS_COMMENT block (type 4)
    if (blockType == 4 && blockLen > 0 && blockLen <= AudioMetadataExtractor._maxTagReadBytes) {
      final data = dataStart + blockLen <= head.length
          ? Uint8List.sublistView(head, dataStart, dataStart + blockLen)
          : await readRange(dataStart, blockLen);
      if (data.length >= 8) {
        int c = 0;
        final vendorLen = _readUint32LE(data, c);
        c += 4 + vendorLen;
        if (c + 4 <= data.length) {
          final count = _readUint32LE(data, c);
          c += 4;
          for (int i = 0; i < count && c + 4 <= data.length; i++) {
            final len = _readUint32LE(data, c);
            c += 4;
            if (c + len > data.length) break;
            final entry = utf8.decode(
              Uint8List.sublistView(data, c, c + len),
              allowMalformed: true,
            );
            c += len;
            final eq = entry.indexOf('=');
            if (eq <= 0) continue;
            final k = entry.substring(0, eq).toUpperCase();
            final v = AudioMetadataExtractor._cleanText(entry.substring(eq + 1));
            if (v == null) continue;
            if (k == 'TITLE') {
              title ??= v;
            } else if (k == 'ARTIST') {
              artist ??= v;
            } else if (k == 'ALBUM') {
              album ??= v;
            } else if (k == 'ALBUMARTIST' || k == 'ALBUM ARTIST') {
              albumArtist ??= v;
            }
          }
        }
      }
      break;
    }

    if (isLast) break;
    pos = dataStart + blockLen;
  }

  return AudioTagMetadata(
    title: title,
    artist: artist,
    album: album,
    albumArtist: albumArtist,
    durationMs: durationMs,
  );
}

Future<AudioTagMetadata> _parseOgg(
  Uint8List head,
  int totalSize,
  Future<Uint8List> Function(int offset, int length) readRange,
) async {
  int offset = 0;
  int pagesRead = 0;
  final packetBuf = BytesBuilder(copy: false);
  bool collectingComment = false;

  while (offset + 27 < totalSize && pagesRead < 16) {
    pagesRead++;
    final hdr = offset + 27 <= head.length
        ? Uint8List.sublistView(head, offset, offset + 27)
        : await readRange(offset, 27);
    if (hdr.length < 27) break;
    if (hdr[0] != 0x4F || hdr[1] != 0x67 || hdr[2] != 0x67 || hdr[3] != 0x53) {
      break;
    }
    final segCount = hdr[26];
    final segStart = offset + 27;
    if (segStart + segCount > totalSize) break;
    final segTable = segStart + segCount <= head.length
        ? Uint8List.sublistView(head, segStart, segStart + segCount)
        : await readRange(segStart, segCount);
    if (segTable.length < segCount) break;

    int bodyLen = 0;
    for (int i = 0; i < segCount; i++) {
      bodyLen += segTable[i];
    }
    final bodyStart = segStart + segCount;
    if (bodyStart + bodyLen > totalSize) break;

    // Read page body if we are on page >= 2 or collecting a multi-page comment packet
    if (pagesRead >= 2 || collectingComment) {
      final body = bodyStart + bodyLen <= head.length
          ? Uint8List.sublistView(head, bodyStart, bodyStart + bodyLen)
          : await readRange(bodyStart, bodyLen);
      if (body.length < bodyLen) break;

      int cursor = 0;
      for (int i = 0; i < segCount; i++) {
        final l = segTable[i];
        if (collectingComment) {
          packetBuf.add(Uint8List.sublistView(body, cursor, cursor + l));
          cursor += l;
          if (l < 255) {
            // Comment packet finished!
            return _parseOggCommentPacket(packetBuf.takeBytes());
          }
        } else {
          // Start of a new packet — check for OpusTags or \x03vorbis
          final remaining = bodyLen - cursor;
          if (remaining >= 8 &&
              body[cursor] == 0x4F && // O
              body[cursor + 1] == 0x70 && // p
              body[cursor + 2] == 0x75 && // u
              body[cursor + 3] == 0x73 && // s
              body[cursor + 4] == 0x54 && // T
              body[cursor + 5] == 0x61 && // a
              body[cursor + 6] == 0x67 && // g
              body[cursor + 7] == 0x73) { // s
            collectingComment = true;
            packetBuf.add(Uint8List.sublistView(body, cursor, cursor + l));
            cursor += l;
            if (l < 255) {
              return _parseOggCommentPacket(packetBuf.takeBytes());
            }
          } else if (remaining >= 7 &&
              body[cursor] == 0x03 &&
              body[cursor + 1] == 0x76 && // v
              body[cursor + 2] == 0x6F && // o
              body[cursor + 3] == 0x72 && // r
              body[cursor + 4] == 0x62 && // b
              body[cursor + 5] == 0x69 && // i
              body[cursor + 6] == 0x73) { // s
            collectingComment = true;
            packetBuf.add(Uint8List.sublistView(body, cursor, cursor + l));
            cursor += l;
            if (l < 255) {
              return _parseOggCommentPacket(packetBuf.takeBytes());
            }
          } else {
            cursor += l;
          }
        }
        if (packetBuf.length > AudioMetadataExtractor._maxTagReadBytes) {
          return const AudioTagMetadata();
        }
      }
    }

    offset = bodyStart + bodyLen;
  }

  if (collectingComment && packetBuf.length > 8) {
    return _parseOggCommentPacket(packetBuf.takeBytes());
  }
  return const AudioTagMetadata();
}

AudioTagMetadata _parseOggCommentPacket(Uint8List packet) {
  int c = 0;
  if (packet.length >= 8 &&
      packet[0] == 0x4F &&
      packet[1] == 0x70 &&
      packet[2] == 0x75 &&
      packet[3] == 0x73 &&
      packet[4] == 0x54 &&
      packet[5] == 0x61 &&
      packet[6] == 0x67 &&
      packet[7] == 0x73) {
    c = 8; // skip "OpusTags"
  } else if (packet.length >= 7 && packet[0] == 0x03) {
    c = 7; // skip "\x03vorbis"
  } else {
    return const AudioTagMetadata();
  }
  if (c + 4 > packet.length) return const AudioTagMetadata();
  final vendorLen = _readUint32LE(packet, c);
  c += 4 + vendorLen;
  if (c + 4 > packet.length) return const AudioTagMetadata();
  final count = _readUint32LE(packet, c);
  c += 4;
  String? title;
  String? artist;
  String? album;
  String? albumArtist;
  for (int i = 0; i < count && c + 4 <= packet.length; i++) {
    final len = _readUint32LE(packet, c);
    c += 4;
    if (c + len > packet.length) break;
    final entry = utf8.decode(
      Uint8List.sublistView(packet, c, c + len),
      allowMalformed: true,
    );
    c += len;
    final eq = entry.indexOf('=');
    if (eq <= 0) continue;
    final k = entry.substring(0, eq).toUpperCase();
    final v = AudioMetadataExtractor._cleanText(entry.substring(eq + 1));
    if (v == null) continue;
    if (k == 'TITLE') {
      title ??= v;
    } else if (k == 'ARTIST') {
      artist ??= v;
    } else if (k == 'ALBUM') {
      album ??= v;
    } else if (k == 'ALBUMARTIST' || k == 'ALBUM ARTIST') {
      albumArtist ??= v;
    }
  }
  return AudioTagMetadata(
    title: title,
    artist: artist,
    album: album,
    albumArtist: albumArtist,
  );
}

Future<AudioTagMetadata> _parseMp4(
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
    final type = String.fromCharCodes(Uint8List.sublistView(hdr, 4, 8));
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
      if (payloadLen <= 0 || payloadLen > AudioMetadataExtractor._maxTagReadBytes) {
        return const AudioTagMetadata();
      }
      final moov = (offset + boxSize <= head.length)
          ? Uint8List.sublistView(head, offset + headerLen, offset + boxSize)
          : await readRange(offset + headerLen, payloadLen);
      return _parseMp4Moov(moov);
    }
    offset += boxSize;
  }
  return const AudioTagMetadata();
}

AudioTagMetadata _parseMp4Moov(Uint8List moov) {
  final udta = _findMp4SubBox(moov, 0, moov.length, 'udta');
  if (udta == null) return const AudioTagMetadata();
  final meta = _findMp4SubBox(moov, udta.$1, udta.$2, 'meta');
  if (meta == null || meta.$1 + 4 > meta.$2) return const AudioTagMetadata();
  final ilst = _findMp4SubBox(moov, meta.$1 + 4, meta.$2, 'ilst');
  if (ilst == null) return const AudioTagMetadata();

  String? readIlstText(String atomName) {
    final atom = _findMp4SubBox(moov, ilst.$1, ilst.$2, atomName);
    if (atom == null) return null;
    final dataBox = _findMp4SubBox(moov, atom.$1, atom.$2, 'data');
    if (dataBox == null || dataBox.$1 + 8 > dataBox.$2) return null;
    final bytes = Uint8List.sublistView(moov, dataBox.$1 + 8, dataBox.$2);
    return AudioMetadataExtractor._cleanText(utf8.decode(bytes, allowMalformed: true));
  }

  return AudioTagMetadata(
    title: readIlstText('\u00A9nam'),
    artist: readIlstText('\u00A9ART'),
    album: readIlstText('\u00A9alb'),
    albumArtist: readIlstText('aART'),
  );
}

(int, int)? _findMp4SubBox(
  Uint8List buf,
  int start,
  int end,
  String targetType,
) {
  int p = start;
  final bd = ByteData.sublistView(buf);
  while (p + 8 <= end) {
    int size = bd.getUint32(p);
    final type = String.fromCharCodes(Uint8List.sublistView(buf, p + 4, p + 8));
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

String _decodeId3String(Uint8List bytes, int enc) {
  if (bytes.isEmpty) return '';
  if (enc == 0) return latin1.decode(bytes).replaceAll('\x00', '');
  if (enc == 3) return utf8.decode(bytes, allowMalformed: true).replaceAll('\x00', '');
  if (enc == 1) {
    if (bytes.length >= 2 && bytes[0] == 0xFE && bytes[1] == 0xFF) {
      return _decodeUtf16(Uint8List.sublistView(bytes, 2), littleEndian: false);
    }
    if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xFE) {
      return _decodeUtf16(Uint8List.sublistView(bytes, 2), littleEndian: true);
    }
    return _decodeUtf16(bytes, littleEndian: true);
  }
  if (enc == 2) return _decodeUtf16(bytes, littleEndian: false);
  return utf8.decode(bytes, allowMalformed: true).replaceAll('\x00', '');
}

String _decodeUtf16(Uint8List bytes, {required bool littleEndian}) {
  final len = bytes.length & ~1;
  final units = List<int>.generate(len ~/ 2, (i) {
    final b0 = bytes[i * 2];
    final b1 = bytes[i * 2 + 1];
    return littleEndian ? (b0 | (b1 << 8)) : ((b0 << 8) | b1);
  });
  return String.fromCharCodes(units).replaceAll('\x00', '');
}

int _readSyncSafeInt(Uint8List b, int off) =>
    ((b[off] & 0x7F) << 21) |
    ((b[off + 1] & 0x7F) << 14) |
    ((b[off + 2] & 0x7F) << 7) |
    (b[off + 3] & 0x7F);

int _readUint32BE(Uint8List b, int off) =>
    (b[off] << 24) | (b[off + 1] << 16) | (b[off + 2] << 8) | b[off + 3];

int _readUint32LE(Uint8List b, int off) =>
    b[off] | (b[off + 1] << 8) | (b[off + 2] << 16) | (b[off + 3] << 24);
