enum MediaSourceType { local, smb, webdav }

class BrowserItem {
  final String name;
  final String path;
  final bool isDirectory;
  final int size;
  final DateTime? modified;
  final MediaSourceType sourceType;
  final String? smbServerId;

  /// 同目录下独立的封面图片（例如 `cover.jpg` / `cover.png`），供无内嵌封面的音频作为兜底封面。
  final BrowserItem? folderCoverItem;

  /// CUE 虚拟分轨元信息（仅由 CuePlaylistHelper 展开生成）。
  final String? cueTitle;
  final String? cuePerformer;
  final String? cueAlbum;
  final int? cueTrackNumber;
  final int? cueStartMs;
  final int? cueEndMs;
  final String? cueSourceKey;

  const BrowserItem({
    required this.name,
    required this.path,
    required this.isDirectory,
    required this.size,
    this.modified,
    required this.sourceType,
    this.smbServerId,
    this.folderCoverItem,
    this.cueTitle,
    this.cuePerformer,
    this.cueAlbum,
    this.cueTrackNumber,
    this.cueStartMs,
    this.cueEndMs,
    this.cueSourceKey,
  });

  BrowserItem copyWith({
    BrowserItem? folderCoverItem,
  }) {
    return BrowserItem(
      name: name,
      path: path,
      isDirectory: isDirectory,
      size: size,
      modified: modified,
      sourceType: sourceType,
      smbServerId: smbServerId,
      folderCoverItem: folderCoverItem ?? this.folderCoverItem,
      cueTitle: cueTitle,
      cuePerformer: cuePerformer,
      cueAlbum: cueAlbum,
      cueTrackNumber: cueTrackNumber,
      cueStartMs: cueStartMs,
      cueEndMs: cueEndMs,
      cueSourceKey: cueSourceKey,
    );
  }

  static const _videoExtensions = <String>{
    '.mp4', '.mkv', '.avi', '.mov', '.wmv', '.flv', '.webm', '.m4v',
    '.ts', '.m2ts', '.mts', '.3gp', '.3g2', '.mpg', '.mpeg', '.vob',
    '.ogv', '.rm', '.rmvb', '.asf', '.divx', '.f4v', '.mxf',
  };

  static const _audioExtensions = <String>{
    '.mp3', '.flac', '.wav', '.aac', '.m4a', '.ogg', '.opus', '.wma',
    '.ape', '.alac', '.dsf', '.dff', '.wv', '.aiff', '.ac3', '.dts', '.mka',
  };

  static const _comicExtensions = <String>{'.cbz', '.zip'};

  static const _imageExtensions = <String>{
    '.jpg', '.jpeg', '.png', '.webp', '.bmp', '.gif',
  };

  /// mpv 支持的全部外挂字幕扩展名（含文本与图形字幕）。
  static const _autoSubtitleExtensions = <String>{
    '.srt', '.ass', '.ssa', '.vtt', '.sub', '.idx', '.sup',
    '.smi', '.sami', '.mks', '.lrc', '.mpl2', '.rt', '.jss', '.pjs', '.aqt',
  };

  static const _allSubtitleExtensions = <String>{
    ..._autoSubtitleExtensions,
    '.txt',
  };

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

  String get extension {
    final lower = name.toLowerCase();
    final dot = lower.lastIndexOf('.');
    return dot < 0 ? '' : lower.substring(dot);
  }

  String get baseNameWithoutExt {
    final dot = name.lastIndexOf('.');
    return dot <= 0 ? name : name.substring(0, dot);
  }

  String get formatLabel {
    if (isDirectory) return '';
    final ext = extension;
    return ext.startsWith('.') ? ext.substring(1).toUpperCase() : ext.toUpperCase();
  }

  bool get isVideo => !isDirectory && _videoExtensions.contains(extension);
  bool get isAudio =>
      !isDirectory && (isCueTrack || _audioExtensions.contains(extension));
  bool get isCue => !isDirectory && extension == '.cue';
  bool get isCueTrack => cueStartMs != null;
  bool get isComic => !isDirectory && _comicExtensions.contains(extension);
  bool get isImage => !isDirectory && _imageExtensions.contains(extension);
  bool get isSubtitle => !isDirectory && _allSubtitleExtensions.contains(extension);
  bool get isAutoSubtitle => !isDirectory && _autoSubtitleExtensions.contains(extension);
  bool get isPlayableMedia => isVideo || isAudio || isCue;

  /// 文件浏览器中显示所有非系统隐藏项（含非媒体文件）。
  bool get isVisibleInBrowser =>
      !isHiddenSystemEntry(name, isDirectory: isDirectory);

  bool get isSupported =>
      isVisibleInBrowser && (isDirectory || isVideo || isAudio || isCue || isComic);

  /// 判断当前字幕文件是否自动匹配给定视频文件名（如 movie123.srt / movie123.chs.ass / movie123.eng&chs.ass）。
  bool matchesVideoSubtitle(String videoName) {
    if (!isAutoSubtitle) return false;
    final vDot = videoName.lastIndexOf('.');
    final videoStem =
        (vDot <= 0 ? videoName : videoName.substring(0, vDot)).toLowerCase();
    final subStem = baseNameWithoutExt.toLowerCase();
    if (subStem == videoStem) return true;
    return subStem.startsWith('$videoStem.');
  }

  /// 提取外挂字幕的语言/标签后缀（例如 `movie123.eng&chs.ass` -> `eng&chs`）。
  String? extractSubtitleTag(String videoName) {
    final vDot = videoName.lastIndexOf('.');
    final videoStem =
        (vDot <= 0 ? videoName : videoName.substring(0, vDot)).toLowerCase();
    final subStem = baseNameWithoutExt;
    if (subStem.toLowerCase().startsWith('$videoStem.')) {
      final tag = subStem.substring(videoStem.length + 1).trim();
      return tag.isEmpty ? null : tag;
    }
    return null;
  }

  String get _baseCacheKey => sourceType == MediaSourceType.local
      ? 'local:$path'
      : '${sourceType.name}:${smbServerId ?? ''}:$path:$size';

  /// 物理文件缓存键（CUE 虚拟分轨指向同一 WAV 文件）。
  String get physicalCacheKey => cueSourceKey ?? _baseCacheKey;

  /// 安全获取远程服务 ID，避免缺失时触发空指针强解包。
  String requireServerId() {
    final id = smbServerId?.trim();
    if (id == null || id.isEmpty) {
      throw StateError('远程资源缺少 serverId: $name ($path)');
    }
    return id;
  }

  String get cacheKey => isCueTrack
      ? '${_baseCacheKey}#cue_${cueTrackNumber ?? 0}_${cueStartMs ?? 0}'
      : _baseCacheKey;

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
