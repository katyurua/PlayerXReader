enum MediaSourceType { local, smb, webdav }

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
    '.mp4', '.mkv', '.avi', '.mov', '.wmv', '.flv', '.webm', '.m4v',
    '.ts', '.m2ts', '.mts', '.3gp', '.3g2', '.mpg', '.mpeg', '.vob',
    '.ogv', '.rm', '.rmvb', '.asf', '.divx', '.f4v', '.mxf', '.iso',
  };

  static const _audioExtensions = <String>{
    '.mp3', '.flac', '.wav', '.aac', '.m4a', '.ogg', '.opus', '.wma',
    '.ape', '.alac', '.dsf', '.dff', '.wv', '.aiff', '.ac3', '.dts', '.mka',
  };

  static const _comicExtensions = <String>{'.cbz', '.zip'};

  String get extension {
    final lower = name.toLowerCase();
    final dot = lower.lastIndexOf('.');
    return dot < 0 ? '' : lower.substring(dot);
  }

  String get formatLabel {
    if (isDirectory) return '';
    final ext = extension;
    return ext.startsWith('.') ? ext.substring(1).toUpperCase() : ext.toUpperCase();
  }

  static const _hiddenSystemDirs = <String>{
    r'$recycle.bin',
    'system volume information',
    'recycler',
    'recycled',
    'config.msi',
    'lost+found',
    '@eadir',
    '#recycle',
    '#snapshot',
    'msdownld.tmp',
  };

  /// 过滤 Windows / NAS / macOS 默认隐藏的系统目录与元数据文件夹。
  static bool isHiddenSystemEntry(String name, {bool isDirectory = true}) {
    final trimmed = name.trim();
    if (trimmed.isEmpty || trimmed == '.' || trimmed == '..') return true;
    if (trimmed.startsWith('.')) return true;
    final lower = trimmed.toLowerCase();
    if (_hiddenSystemDirs.contains(lower)) return true;
    if (isDirectory && lower.startsWith(r'$')) return true;
    return false;
  }

  bool get isVideo => !isDirectory && _videoExtensions.contains(extension);
  bool get isAudio => !isDirectory && _audioExtensions.contains(extension);
  bool get isComic => !isDirectory && _comicExtensions.contains(extension);
  bool get isPlayableMedia => isVideo || isAudio;
  bool get isSupported {
    if (isHiddenSystemEntry(name, isDirectory: isDirectory)) return false;
    return isDirectory || isVideo || isAudio || isComic;
  }

  String get cacheKey => sourceType == MediaSourceType.local
      ? 'local:$path'
      : '${sourceType.name}:${smbServerId ?? ''}:$path:$size';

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
