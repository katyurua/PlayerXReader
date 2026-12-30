import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../l10n/l10n_ext.dart';
import '../models/browser_item.dart';
import '../models/browser_settings.dart';
import '../services/album_folder_cover_service.dart';
import '../services/app_database.dart';
import '../services/audio_loudness_service.dart';
import '../services/media_history_service.dart';
import '../services/streaming_zip_reader.dart';
import '../services/thumbnail_service.dart';

class VideoThumbnailBox extends StatefulWidget {
  final BrowserItem item;
  final int refreshNonce;
  final double width;
  final double height;
  final BoxFit imageFit;
  final bool albumMode;
  final String? folderKey;
  final VoidCallback? onLoaded;

  const VideoThumbnailBox({
    required this.item,
    required this.refreshNonce,
    required this.width,
    required this.height,
    this.imageFit = BoxFit.cover,
    this.albumMode = false,
    this.folderKey,
    this.onLoaded,
  });

  @override
  State<VideoThumbnailBox> createState() => VideoThumbnailBoxState();
}

class VideoThumbnailBoxState extends State<VideoThumbnailBox> {
  Future<Uint8List?>? _future;

  @override
  void initState() {
    super.initState();
    _trigger();
  }

  void _trigger() {
    if (widget.item.isVideo || widget.item.isComic || widget.item.isAudio || widget.item.isImage) {
      ThumbnailService.instance.markVisible(widget.item.cacheKey);
      _future = ThumbnailService.instance
          .getThumbnail(
            widget.item,
            generation: ThumbnailService.instance.currentGeneration,
          )
          .then((bytes) {
        if (bytes != null) widget.onLoaded?.call();
        return bytes;
      });
    } else {
      _future = null;
    }
  }

  @override
  void dispose() {
    if (widget.item.isVideo || widget.item.isComic || widget.item.isAudio || widget.item.isImage) {
      ThumbnailService.instance.cancelItem(widget.item.cacheKey);
    }
    super.dispose();
  }

  @override
  void didUpdateWidget(covariant VideoThumbnailBox oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.cacheKey != widget.item.cacheKey ||
        oldWidget.refreshNonce != widget.refreshNonce) {
      _trigger();
    }
  }

  @override
  Widget build(BuildContext context) {
    if (widget.item.isDirectory) {
      final fk = widget.folderKey;
      if (fk != null && fk.isNotEmpty) {
        return _AlbumFolderCoverOrIcon(
          folderKey: fk,
          width: widget.width,
          height: widget.height,
        );
      }
      return _buildDefaultFolderIcon(context, widget.width, widget.height);
    }

    final scheme = Theme.of(context).colorScheme;
    if (!widget.item.isVideo && !widget.item.isComic && !widget.item.isAudio && !widget.item.isImage) {
      final IconData icon;
      final Color iconColor;
      if (widget.item.isCue) {
        icon = Icons.queue_music_rounded;
        iconColor = scheme.primary;
      } else if (widget.item.isSubtitle) {
        icon = Icons.subtitles_outlined;
        iconColor = scheme.onSurfaceVariant;
      } else if (widget.item.isImage) {
        icon = Icons.image_outlined;
        iconColor = scheme.onSurfaceVariant;
      } else {
        icon = Icons.insert_drive_file_outlined;
        iconColor = scheme.onSurfaceVariant;
      }
      return Container(
        width: widget.width,
        height: widget.height,
        decoration: BoxDecoration(
          color: scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Icon(icon, color: iconColor, size: 28),
      );
    }

    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Container(
        width: widget.width,
        height: widget.height,
        color: scheme.surfaceContainerHigh,
        child: FutureBuilder<Uint8List?>(
          future: _future,
          builder: (context, snap) {
            final data = snap.data;
            if (data != null) {
              if (widget.albumMode) {
                return Stack(
                  fit: StackFit.expand,
                  children: [
                    Image.memory(
                      data,
                      fit: BoxFit.cover,
                      cacheWidth: 24,
                      filterQuality: FilterQuality.low,
                      gaplessPlayback: true,
                    ),
                    Container(color: Colors.black.withValues(alpha: 0.45)),
                    Center(
                      child: Image.memory(
                        data,
                        fit: BoxFit.contain,
                        cacheWidth: 256,
                        gaplessPlayback: true,
                      ),
                    ),
                  ],
                );
              }
              return Image.memory(
                data,
                fit: widget.imageFit,
                cacheWidth: 256,
                gaplessPlayback: true,
              );
            }
            final isNonComicZip = widget.item.isComic &&
                (StreamingZipReader.knownNonComicKeys
                        .contains(widget.item.cacheKey) ||
                    widget.item.extension == '.zip');
            return Center(
              child: Icon(
                widget.item.isAudio
                    ? Icons.music_note_rounded
                    : widget.item.isImage
                        ? Icons.image_outlined
                        : isNonComicZip
                            ? Icons.folder_zip_rounded
                            : widget.item.isComic
                                ? Icons.menu_book_rounded
                                : Icons.movie_outlined,
                color: widget.item.isAudio
                    ? scheme.primary
                    : scheme.onSurfaceVariant,
                size: 28,
              ),
            );
          },
        ),
      ),
    );
  }
}

class MediaMetaSubtitle extends StatefulWidget {
  final BrowserItem item;
  final int refreshNonce;

  const MediaMetaSubtitle({
    required this.item,
    required this.refreshNonce,
  });

  @override
  State<MediaMetaSubtitle> createState() => MediaMetaSubtitleState();
}

class MediaMetaSubtitleState extends State<MediaMetaSubtitle> {
  MediaProgress? _progress;
  ({int lastPage, int totalPages})? _comicProgress;
  String? _loudnessLabel;

  @override
  void initState() {
    super.initState();
    AudioLoudnessService.instance.version.addListener(_onLoudnessVersionChanged);
    _load();
  }

  @override
  void dispose() {
    AudioLoudnessService.instance.version.removeListener(_onLoudnessVersionChanged);
    super.dispose();
  }

  void _onLoudnessVersionChanged() {
    if (widget.item.isAudio) {
      _loadLoudness();
    }
  }

  @override
  void didUpdateWidget(covariant MediaMetaSubtitle oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.cacheKey != widget.item.cacheKey ||
        oldWidget.refreshNonce != widget.refreshNonce) {
      _load();
    }
  }

  Future<void> _loadLoudness() async {
    if (!widget.item.isAudio) return;
    final label = await AudioLoudnessService.instance.getDisplayLoudnessLabel(widget.item);
    if (mounted && label != _loudnessLabel) {
      setState(() => _loudnessLabel = label);
    }
  }

  Future<void> _load() async {
    if (widget.item.isPlayableMedia && !widget.item.isCue) {
      final p = await MediaHistoryService.instance.getProgress(widget.item.cacheKey);
      if (mounted && p?.displayText != _progress?.displayText) {
        setState(() => _progress = p);
      }
      if (widget.item.isAudio) {
        await _loadLoudness();
      } else if (_loudnessLabel != null && mounted) {
        setState(() => _loudnessLabel = null);
      }
      return;
    }
    if (widget.item.isComic) {
      final cp = await AppDatabase.instance.getComicProgress(widget.item.cacheKey);
      if (mounted && cp != _comicProgress) {
        setState(() => _comicProgress = cp);
      }
    }
  }

  String _fmtModified(DateTime dt) {
    final l = dt.toLocal();
    final y = l.year.toString().padLeft(4, '0');
    final m = l.month.toString().padLeft(2, '0');
    final d = l.day.toString().padLeft(2, '0');
    final hh = l.hour.toString().padLeft(2, '0');
    final mm = l.minute.toString().padLeft(2, '0');
    return '$y-$m-$d $hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    if (widget.item.isDirectory) {
      return Row(
        children: [
          Text(context.l10n.folderLabel, style: const TextStyle(fontSize: 12)),
          const Spacer(),
          if (widget.item.modified != null)
            Text(
              _fmtModified(widget.item.modified!),
              style: TextStyle(
                fontSize: 11,
                color: Theme.of(context).colorScheme.outline,
              ),
            ),
        ],
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        Row(
          children: [
            Text(widget.item.formattedSize, style: const TextStyle(fontSize: 12)),
            const Spacer(),
            if (widget.item.modified != null) ...[
              Text(
                _fmtModified(widget.item.modified!),
                style: TextStyle(
                  fontSize: 11,
                  color: Theme.of(context).colorScheme.outline,
                ),
              ),
              const SizedBox(width: 6),
            ],
            Text(
              widget.item.formatLabel,
              style: TextStyle(
                fontSize: 11,
                color: Theme.of(context).colorScheme.primary,
                fontWeight: FontWeight.w600,
              ),
            ),
          ],
        ),
        if (widget.item.isPlayableMedia)
          Row(
            children: [
              Text(
                _progress?.displayText ?? '--:--',
                style: TextStyle(
                  fontSize: 11,
                  color: Theme.of(context).colorScheme.outline,
                ),
              ),
              if (widget.item.isAudio && _loudnessLabel != null) ...[
                Text(
                  ' · $_loudnessLabel',
                  style: TextStyle(
                    fontSize: 11,
                    color: Theme.of(context).colorScheme.outline,
                  ),
                ),
              ],
            ],
          )
        else if (widget.item.isComic && _comicProgress != null)
          Text(
            _comicProgress!.totalPages > 0
                ? '【P ${_comicProgress!.lastPage + 1}/${_comicProgress!.totalPages}】'
                : '【P ${_comicProgress!.lastPage + 1}】',
            style: TextStyle(
              fontSize: 11,
              color: Theme.of(context).colorScheme.primary,
              fontWeight: FontWeight.w500,
            ),
          ),
      ],
    );
  }
}

class BrowserListItemTile extends StatefulWidget {
  final BrowserItem item;
  final int refreshNonce;
  final bool isHighlighted;
  final BrowserSettings browserSettings;
  final bool albumMode;
  final String? folderKey;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  const BrowserListItemTile({
    required this.item,
    required this.refreshNonce,
    required this.isHighlighted,
    required this.browserSettings,
    this.albumMode = false,
    this.folderKey,
    required this.onTap,
    this.onLongPress,
  });

  @override
  State<BrowserListItemTile> createState() => BrowserListItemTileState();
}

class BrowserListItemTileState extends State<BrowserListItemTile> {
  int _localNonce = 0;

  @override
  Widget build(BuildContext context) {
    final double thumbW = widget.albumMode
        ? widget.browserSettings.albumThumbSize
        : widget.browserSettings.listThumbWidth;
    final double thumbH = widget.albumMode
        ? widget.browserSettings.albumThumbSize
        : widget.browserSettings.listThumbHeight;
    final double vPad = widget.albumMode
        ? widget.browserSettings.albumVerticalPadding
        : widget.browserSettings.listVerticalPadding;

    return InkWell(
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      child: Padding(
        padding: EdgeInsets.symmetric(
          horizontal: widget.albumMode ? 12 : 10,
          vertical: vPad,
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            VideoThumbnailBox(
              item: widget.item,
              refreshNonce: widget.refreshNonce,
              width: thumbW,
              height: thumbH,
              albumMode: widget.albumMode,
              folderKey: widget.folderKey,
              onLoaded: (widget.item.isVideo || widget.item.isComic)
                  ? () {
                      if (mounted) setState(() => _localNonce++);
                    }
                  : null,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    widget.item.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 13.5,
                      height: 1.2,
                      color: widget.isHighlighted
                          ? Theme.of(context).colorScheme.primary
                          : null,
                      fontWeight: widget.isHighlighted
                          ? FontWeight.bold
                          : FontWeight.normal,
                    ),
                  ),
                  const SizedBox(height: 3),
                  MediaMetaSubtitle(
                    item: widget.item,
                    refreshNonce: widget.refreshNonce + _localNonce,
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class BrowserGridItemCard extends StatefulWidget {
  final BrowserItem item;
  final int refreshNonce;
  final bool isHighlighted;
  final bool isBookshelf;
  final String? folderKey;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;

  const BrowserGridItemCard({
    required this.item,
    required this.refreshNonce,
    required this.isHighlighted,
    this.isBookshelf = false,
    this.folderKey,
    required this.onTap,
    this.onLongPress,
  });

  @override
  State<BrowserGridItemCard> createState() => BrowserGridItemCardState();
}

class BrowserGridItemCardState extends State<BrowserGridItemCard> {
  int _localNonce = 0;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: widget.onTap,
      onLongPress: widget.onLongPress,
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(5),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: VideoThumbnailBox(
                  item: widget.item,
                  refreshNonce: widget.refreshNonce,
                  width: double.infinity,
                  height: double.infinity,
                  imageFit:
                      widget.isBookshelf ? BoxFit.contain : BoxFit.cover,
                  folderKey: widget.folderKey,
                  onLoaded: (widget.item.isVideo || widget.item.isComic)
                      ? () {
                          if (mounted) setState(() => _localNonce++);
                        }
                      : null,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                widget.item.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: widget.isBookshelf ? 12 : 13,
                  height: 1.2,
                  color: widget.isHighlighted
                      ? Theme.of(context).colorScheme.primary
                      : null,
                  fontWeight:
                      widget.isHighlighted ? FontWeight.bold : FontWeight.normal,
                ),
              ),
              const SizedBox(height: 2),
              MediaMetaSubtitle(
                item: widget.item,
                refreshNonce: widget.refreshNonce + _localNonce,
              ),
            ],
          ),
        ),
      ),
    );
  }
}



Widget _buildDefaultFolderIcon(
  BuildContext context,
  double width,
  double height,
) {
  final isDark = Theme.of(context).brightness == Brightness.dark;
  final scheme = Theme.of(context).colorScheme;
  return Container(
    width: width,
    height: height,
    decoration: BoxDecoration(
      color: scheme.surfaceContainerHigh,
      borderRadius: BorderRadius.circular(8),
    ),
    child: Icon(
      Icons.folder_rounded,
      color: isDark ? const Color(0xFFFFC857) : const Color(0xFFE09F00),
      size: 34,
    ),
  );
}

class _AlbumFolderCoverOrIcon extends StatefulWidget {
  final String folderKey;
  final double width;
  final double height;

  const _AlbumFolderCoverOrIcon({
    required this.folderKey,
    required this.width,
    required this.height,
  });

  @override
  State<_AlbumFolderCoverOrIcon> createState() => _AlbumFolderCoverOrIconState();
}

class _AlbumFolderCoverOrIconState extends State<_AlbumFolderCoverOrIcon> {
  Uint8List? _bytes;
  int _lastVersion = -1;
  bool _loading = false;

  @override
  void initState() {
    super.initState();
    AlbumFolderCoverService.instance.version.addListener(_onVersionChanged);
    _syncOrLoad();
  }

  @override
  void didUpdateWidget(covariant _AlbumFolderCoverOrIcon oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.folderKey != widget.folderKey) {
      _bytes = null;
      _loading = false;
      _syncOrLoad();
    }
  }

  @override
  void dispose() {
    AlbumFolderCoverService.instance.version.removeListener(_onVersionChanged);
    super.dispose();
  }

  void _onVersionChanged() {
    if (!mounted) return;
    _syncOrLoad();
  }

  void _syncOrLoad() {
    final svc = AlbumFolderCoverService.instance;
    final ver = svc.version.value;
    final syncBytes = svc.getCoverBytesSync(widget.folderKey);
    if (syncBytes != null) {
      if (!identical(_bytes, syncBytes) || _lastVersion != ver) {
        setState(() {
          _bytes = syncBytes;
          _lastVersion = ver;
          _loading = false;
        });
      }
      return;
    }
    if (!svc.hasReadyCover(widget.folderKey)) {
      if (_bytes != null || _lastVersion != ver) {
        setState(() {
          _bytes = null;
          _lastVersion = ver;
          _loading = false;
        });
      }
      return;
    }
    if (_loading && _lastVersion == ver) return;
    _loading = true;
    _lastVersion = ver;
    final key = widget.folderKey;
    svc.loadCoverBytes(key).then((loaded) {
      if (!mounted || widget.folderKey != key) return;
      setState(() {
        _bytes = loaded;
        _loading = false;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final data = _bytes;
    if (data == null) {
      return _buildDefaultFolderIcon(context, widget.width, widget.height);
    }
    return RepaintBoundary(
      child: ClipRRect(
        borderRadius: BorderRadius.circular(8),
        child: Container(
          width: widget.width,
          height: widget.height,
          color: Theme.of(context).colorScheme.surfaceContainerHigh,
          child: Stack(
            fit: StackFit.expand,
            children: [
              // 超低分辨率底图利用双线性放大自然形成柔和毛玻璃填充两侧/上下空白，零实时模糊开销
              Image.memory(
                data,
                fit: BoxFit.cover,
                cacheWidth: 20,
                filterQuality: FilterQuality.low,
                gaplessPlayback: true,
              ),
              Container(color: Colors.black.withValues(alpha: 0.38)),
              Center(
                child: Image.memory(
                  data,
                  fit: BoxFit.contain,
                  cacheWidth: 192,
                  gaplessPlayback: true,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
