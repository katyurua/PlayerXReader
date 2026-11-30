import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../models/browser_item.dart';
import '../models/browser_settings.dart';
import '../services/app_logger.dart';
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
  final VoidCallback? onLoaded;

  const VideoThumbnailBox({
    required this.item,
    required this.refreshNonce,
    required this.width,
    required this.height,
    this.imageFit = BoxFit.cover,
    this.albumMode = false,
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
      return Container(
        width: widget.width,
        height: widget.height,
        decoration: BoxDecoration(
          color: const Color(0xFF1E2433),
          borderRadius: BorderRadius.circular(8),
        ),
        child: const Icon(Icons.folder_rounded, color: Color(0xFFFFC857), size: 34),
      );
    }

    if (!widget.item.isVideo && !widget.item.isComic && !widget.item.isAudio && !widget.item.isImage) {
      final IconData icon;
      if (widget.item.isSubtitle) {
        icon = Icons.subtitles_outlined;
      } else if (widget.item.isImage) {
        icon = Icons.image_outlined;
      } else {
        icon = Icons.insert_drive_file_outlined;
      }
      return Container(
        width: widget.width,
        height: widget.height,
        decoration: BoxDecoration(
          color: const Color(0xFF1E2433),
          borderRadius: BorderRadius.circular(8),
        ),
        child: Icon(icon, color: Colors.white54, size: 28),
      );
    }

    return ClipRRect(
      borderRadius: BorderRadius.circular(8),
      child: Container(
        width: widget.width,
        height: widget.height,
        color: const Color(0xFF1A1E29),
        child: FutureBuilder<Uint8List?>(
          future: _future,
          builder: (context, snap) {
            final data = snap.data;
            if (data != null) {
              if (widget.albumMode) {
                return Stack(
                  fit: StackFit.expand,
                  children: [
                    ClipRect(
                      child: ImageFiltered(
                        imageFilter: ui.ImageFilter.blur(sigmaX: 14, sigmaY: 14),
                        child: Image.memory(
                          data,
                          fit: BoxFit.cover,
                          cacheWidth: 96,
                          gaplessPlayback: true,
                        ),
                      ),
                    ),
                    Container(color: Colors.black.withValues(alpha: 0.25)),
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
              return Image.memory(data, fit: widget.imageFit, cacheWidth: 256);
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
                    ? const Color(0xFF4F8EF7)
                    : Colors.white54,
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

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant MediaMetaSubtitle oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.cacheKey != widget.item.cacheKey ||
        oldWidget.refreshNonce != widget.refreshNonce) {
      _load();
    }
  }

  Future<void> _load() async {
    if (!widget.item.isPlayableMedia) return;
    final p = await MediaHistoryService.instance.getProgress(widget.item.cacheKey);
    if (mounted) setState(() => _progress = p);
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
      return const Text('文件夹', style: TextStyle(fontSize: 12));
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
          Text(
            _progress?.displayText ?? '--:--',
            style: TextStyle(
              fontSize: 11,
              color: Theme.of(context).colorScheme.outline,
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
  final VoidCallback onTap;

  const BrowserListItemTile({
    required this.item,
    required this.refreshNonce,
    required this.isHighlighted,
    required this.browserSettings,
    this.albumMode = false,
    required this.onTap,
  });

  @override
  State<BrowserListItemTile> createState() => BrowserListItemTileState();
}

class BrowserListItemTileState extends State<BrowserListItemTile> {
  int _localNonce = 0;

  @override
  Widget build(BuildContext context) {
    final double thumbW = widget.albumMode
        ? (widget.browserSettings.listThumbWidth >
                widget.browserSettings.listThumbHeight
            ? widget.browserSettings.listThumbWidth
            : widget.browserSettings.listThumbHeight)
        : widget.browserSettings.listThumbWidth;
    final double thumbH =
        widget.albumMode ? thumbW : widget.browserSettings.listThumbHeight;
    final double vPad = widget.albumMode
        ? (widget.browserSettings.listVerticalPadding < 6
            ? 6.0
            : widget.browserSettings.listVerticalPadding)
        : widget.browserSettings.listVerticalPadding;

    return InkWell(
      onTap: widget.onTap,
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
              onLoaded: () {
                if (mounted) setState(() => _localNonce++);
              },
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
  final VoidCallback onTap;

  const BrowserGridItemCard({
    required this.item,
    required this.refreshNonce,
    required this.isHighlighted,
    this.isBookshelf = false,
    required this.onTap,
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
                  onLoaded: () {
                    if (mounted) setState(() => _localNonce++);
                  },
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


/// 专辑视图卡片：1:1 正方形封面前景采用 BoxFit.contain 完整显示（不裁剪），
/// 底层使用同源封面高斯模糊（毛玻璃）衬底，兼顾正方形与长方形封面视觉效果。
class BrowserAlbumCard extends StatefulWidget {
  final BrowserItem item;
  final int refreshNonce;
  final bool isHighlighted;
  final VoidCallback onTap;

  const BrowserAlbumCard({
    super.key,
    required this.item,
    required this.refreshNonce,
    required this.isHighlighted,
    required this.onTap,
  });

  @override
  State<BrowserAlbumCard> createState() => BrowserAlbumCardState();
}

class BrowserAlbumCardState extends State<BrowserAlbumCard> {
  Future<Uint8List?>? _future;
  int _localNonce = 0;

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
        if (bytes != null && mounted) {
          setState(() => _localNonce++);
        }
        return bytes;
      });
    } else {
      _future = null;
    }
  }

  @override
  void didUpdateWidget(covariant BrowserAlbumCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.item.cacheKey != widget.item.cacheKey ||
        oldWidget.refreshNonce != widget.refreshNonce) {
      _trigger();
    }
  }

  @override
  void dispose() {
    if (widget.item.isVideo || widget.item.isComic || widget.item.isAudio || widget.item.isImage) {
      ThumbnailService.instance.cancelItem(widget.item.cacheKey);
    }
    super.dispose();
  }

  Widget _buildFallbackIcon() {
    final IconData icon;
    final Color color;
    if (widget.item.isDirectory) {
      icon = Icons.folder_rounded;
      color = const Color(0xFFFFC857);
    } else if (widget.item.isAudio) {
      icon = Icons.album_rounded;
      color = const Color(0xFF4F8EF7);
    } else if (widget.item.isComic) {
      icon = Icons.menu_book_rounded;
      color = Colors.white54;
    } else if (widget.item.isVideo) {
      icon = Icons.movie_outlined;
      color = Colors.white54;
    } else if (widget.item.isSubtitle) {
      icon = Icons.subtitles_outlined;
      color = Colors.white54;
    } else if (widget.item.isImage) {
      icon = Icons.image_outlined;
      color = Colors.white54;
    } else {
      icon = Icons.insert_drive_file_outlined;
      color = Colors.white54;
    }
    return Container(
      color: const Color(0xFF1A1E29),
      child: Center(child: Icon(icon, color: color, size: 42)),
    );
  }

  Widget _buildAlbumArtwork(Uint8List data) {
    return Stack(
      fit: StackFit.expand,
      children: [
        ClipRect(
          child: ImageFiltered(
            imageFilter: ui.ImageFilter.blur(sigmaX: 18, sigmaY: 18),
            child: Image.memory(
              data,
              fit: BoxFit.cover,
              cacheWidth: 128,
              gaplessPlayback: true,
            ),
          ),
        ),
        Container(color: Colors.black.withValues(alpha: 0.28)),
        Center(
          child: Image.memory(
            data,
            fit: BoxFit.contain,
            cacheWidth: 512,
            gaplessPlayback: true,
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final primary = Theme.of(context).colorScheme.primary;
    return InkWell(
      borderRadius: BorderRadius.circular(12),
      onTap: widget.onTap,
      child: Card(
        margin: EdgeInsets.zero,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: widget.isHighlighted
              ? BorderSide(color: primary, width: 1.5)
              : BorderSide.none,
        ),
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AspectRatio(
                aspectRatio: 1.0,
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(8),
                  child: _future == null
                      ? _buildFallbackIcon()
                      : FutureBuilder<Uint8List?>(
                          future: _future,
                          builder: (_, snap) {
                            final data = snap.data;
                            if (data != null) {
                              return _buildAlbumArtwork(data);
                            }
                            return _buildFallbackIcon();
                          },
                        ),
                ),
              ),
              const SizedBox(height: 6),
              Text(
                widget.item.name,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13,
                  height: 1.2,
                  color: widget.isHighlighted ? primary : null,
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
