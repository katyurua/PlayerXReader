import 'dart:convert';

/// 缓存文件名与路径安全工具类。
///
/// Android（ext4 / f2fs）单层文件名长度上限为 255 字节（`NAME_MAX`）。
/// 若直接对长路径（尤其是包含日文、中文的 SMB 路径）做 Base64URL 编码，
/// 文件名长度很容易超过 300 字节并在底层触发 `ENAMETOOLONG`（errno=36）。
class CacheKeyUtils {
  CacheKeyUtils._();

  /// 将任意长度的 `cacheKey` 转换为文件系统安全的短文件名主干（不含扩展名）。
  ///
  /// - 若 Base64URL 编码后不超过 180 字符，直接返回（保留短路径可读性与向后兼容）。
  /// - 超过 180 字符时，使用 4 路独立 32-bit FNV/混合哈希生成定长 128-bit 十六进制摘要
  ///   并拼接原始 UTF-8 字节长度，总长度固定在 42 字符以内，彻底避免超长路径报错。
  static String safeFileStem(String key) {
    final b64 = base64Url.encode(utf8.encode(key)).replaceAll('=', '');
    if (b64.length <= 180) return b64;

    final bytes = utf8.encode(key);
    int h1 = 0x811c9dc5;
    int h2 = 0x9e3779b9;
    int h3 = 0x85ebca6b;
    int h4 = 0xc2b2ae35;
    for (int i = 0; i < bytes.length; i++) {
      final b = bytes[i];
      h1 = ((h1 ^ b) * 0x01000193) & 0xFFFFFFFF;
      h2 = ((h2 + b + i) * 0x85ebca6b) & 0xFFFFFFFF;
      h3 = ((h3 ^ (b + (i << 3))) * 0xc2b2ae35) & 0xFFFFFFFF;
      h4 = ((h4 + (b ^ 0x5a) + i * 31) * 0x27d4eb2f) & 0xFFFFFFFF;
    }
    return 'h_${h1.toRadixString(16).padLeft(8, '0')}'
        '${h2.toRadixString(16).padLeft(8, '0')}'
        '${h3.toRadixString(16).padLeft(8, '0')}'
        '${h4.toRadixString(16).padLeft(8, '0')}_${bytes.length}';
  }
}
