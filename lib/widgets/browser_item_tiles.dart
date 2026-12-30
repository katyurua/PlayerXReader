part of 'browser_item_cards.dart';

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
