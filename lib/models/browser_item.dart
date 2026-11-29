enum MediaSourceType { local, smb }

class BrowserItem {
  final String name;
  final String path;
  final bool isDirectory;
  final int size;
  final DateTime? modified;
  final MediaSourceType sourceType;
  final String? smbServerId;

  const BrowserItem({
    required this.name,
    required this.path,
    required this.isDirectory,
    required this.size,
    this.modified,
    required this.sourceType,
    this.smbServerId,
  });

  static const _videoExtensions = <String>{
    '.mp4',
    '.mkv',
    '.avi',
    '.mov',
    '.wmv',
    '.flv',
    '.webm',
    '.m4v',
    '.ts',
    '.m2ts',
    '.3gp',
    '.mpg',
    '.mpeg',
    '.rmvb',
  };

  bool get isVideo {
    if (isDirectory) return false;
    final lower = name.toLowerCase();
    final dot = lower.lastIndexOf('.');
    if (dot < 0) return false;
    return _videoExtensions.contains(lower.substring(dot));
  }

  String get cacheKey =>
      sourceType == MediaSourceType.local ? 'local:$path' : 'smb:${smbServerId ?? ''}:$path:$size';

  String get formattedSize {
    if (isDirectory) return '';
    if (size < 1024) return '$size B';
    if (size < 1024 * 1024) return '${(size / 1024).toStringAsFixed(1)} KB';
    if (size < 1024 * 1024 * 1024) {
      return '${(size / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(size / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
}
