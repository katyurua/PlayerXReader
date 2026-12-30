part of 'audio_player_screen.dart';

class _CenteredPlaylistView extends StatefulWidget {
  final List<BrowserItem> playlist;
  final int currentIndex;
  final ValueChanged<int> onSelect;

  const _CenteredPlaylistView({
    required this.playlist,
    required this.currentIndex,
    required this.onSelect,
  });

  @override
  State<_CenteredPlaylistView> createState() => _CenteredPlaylistViewState();
}

class _CenteredPlaylistViewState extends State<_CenteredPlaylistView> {
  static const double _itemExtent = 56.0;
  ScrollController? _scrollCtrl;
  bool _centered = false;

  @override
  void dispose() {
    _scrollCtrl?.dispose();
    super.dispose();
  }

  double _calcTargetOffset(double viewportHeight) {
    final totalH = widget.playlist.length * _itemExtent;
    final maxExtent = (totalH - viewportHeight).clamp(0.0, double.infinity);
    final raw =
        widget.currentIndex * _itemExtent + _itemExtent / 2 - viewportHeight / 2;
    return raw.clamp(0.0, maxExtent);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final maxH = constraints.maxHeight;
        final totalH = widget.playlist.length * _itemExtent;
        final effectiveH = maxH.isFinite ? maxH.clamp(0.0, totalH) : totalH;
        final target = _calcTargetOffset(effectiveH);

        if (_scrollCtrl == null) {
          _scrollCtrl = ScrollController(initialScrollOffset: target);
        } else if (!_centered) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || _centered) return;
            final ctrl = _scrollCtrl;
            if (ctrl != null && ctrl.hasClients) {
              final maxExt = ctrl.position.maxScrollExtent;
              final desired = _calcTargetOffset(ctrl.position.viewportDimension)
                  .clamp(0.0, maxExt);
              if ((ctrl.offset - desired).abs() > 1.0) {
                ctrl.jumpTo(desired);
              }
              _centered = true;
            }
          });
        }

        return ListView.builder(
          controller: _scrollCtrl,
          shrinkWrap: true,
          itemExtent: _itemExtent,
          itemCount: widget.playlist.length,
          itemBuilder: (_, i) {
            final it = widget.playlist[i];
            final active = i == widget.currentIndex;
            return ListTile(
              leading: Icon(
                active ? Icons.equalizer_rounded : Icons.music_note_rounded,
                color: active ? const Color(0xFF4F8EF7) : Colors.white60,
              ),
              title: Text(
                it.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  color: active ? const Color(0xFF4F8EF7) : Colors.white,
                  fontWeight: active ? FontWeight.w700 : FontWeight.normal,
                ),
              ),
              onTap: () => widget.onSelect(i),
            );
          },
        );
      },
    );
  }
}

extension _AudioPlayerScreenSheets on _AudioPlayerScreenState {
  Future<void> _showCoverPickerSheet() async {
    final item = _currentItem;
    final rawBytes = await showAlbumCoverPickerSheet(
      context,
      currentItem: item,
    );
    if (rawBytes == null || rawBytes.isEmpty || !mounted) return;
    final dirKey = AlbumFolderCoverService.buildDirKeyForItem(item);
    final hdBytes = await AlbumFolderCoverService.instance.setManualCover(
      dirKey,
      rawBytes,
      albumItems: _playlistCtrl.playlist,
    );
    if (!mounted) return;
    if (hdBytes == null || hdBytes.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('封面图片解析失败，请尝试其他图片')),
      );
      return;
    }
    if (_currentItem.cacheKey == item.cacheKey ||
        AlbumFolderCoverService.buildDirKeyForItem(_currentItem) == dirKey) {
      _setState(() => _coverBytes = hdBytes);
      _syncBackgroundNotification(includeArtwork: true);
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已设为当前专辑文件夹封面')),
    );
  }

  Future<void> _showPlaylistSheet() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF181A24),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 8),
              child: Row(
                children: [
                  const Text(
                    '播放列表',
                    style: TextStyle(
                      color: Colors.white,
                      fontSize: 16,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const Spacer(),
                  Text(
                    '共 ${_playlistCtrl.playlist.length} 首',
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.6),
                      fontSize: 13,
                    ),
                  ),
                ],
              ),
            ),
            const Divider(height: 1, color: Colors.white12),
            Flexible(
              child: _CenteredPlaylistView(
                playlist: _playlistCtrl.playlist,
                currentIndex: _playlistCtrl.currentIndex,
                onSelect: (i) async {
                  Navigator.pop(ctx);
                  if (i == _playlistCtrl.currentIndex) return;
                  await _saveProgress();
                  _playlistCtrl.currentIndex = i;
                  await _openCurrent();
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _showLyricsSheet() async {
    final item = _currentItem;
    final currentOverride = await LyricsService.instance.getOverride(item);
    final lyricFiles = LyricsService.listSiblingLyrics(widget.directoryItems);
    final savedOnline = await NeteaseLyricService.instance.getSavedMeta(item);
    final browser = await BrowserSettings.load();
    if (!mounted) return;

    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF181A24),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) {
        Widget buildOption({
          required IconData icon,
          required String title,
          String? subtitle,
          required bool selected,
          required Future<void> Function() onTap,
        }) {
          return ListTile(
            leading: Icon(
              selected ? Icons.check_circle_rounded : icon,
              color: selected ? const Color(0xFF4F8EF7) : Colors.white70,
            ),
            title: Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                color: selected ? const Color(0xFF4F8EF7) : Colors.white,
                fontWeight: selected ? FontWeight.w700 : FontWeight.normal,
              ),
            ),
            subtitle: subtitle != null
                ? Text(
                    subtitle,
                    style: TextStyle(
                      color: Colors.white.withValues(alpha: 0.55),
                      fontSize: 12,
                    ),
                  )
                : null,
            onTap: () async {
              Navigator.pop(ctx);
              await onTap();
            },
          );
        }

        return SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 14, 18, 8),
                child: Row(
                  children: [
                    const Text(
                      '选择歌词',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const Spacer(),
                    Text(
                      '外挂 ${lyricFiles.length} 个',
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.6),
                        fontSize: 13,
                      ),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, color: Colors.white12),
              Flexible(
                child: ListView(
                  shrinkWrap: true,
                  children: [
                    buildOption(
                      icon: Icons.auto_awesome_outlined,
                      title: '自动匹配',
                      subtitle: '同名优先，未匹配项使用 Bigram Dice 模糊匹配',
                      selected: currentOverride == null || currentOverride.isEmpty,
                      onTap: () async {
                        await LyricsService.instance.setOverride(item, null);
                        await _loadLyrics(item, forceReload: true);
                      },
                    ),
                    buildOption(
                      icon: Icons.audio_file_outlined,
                      title: '仅使用内嵌歌词',
                      selected: currentOverride == '__embedded__',
                      onTap: () async {
                        await LyricsService.instance.setOverride(item, '__embedded__');
                        await _loadLyrics(item, forceReload: true);
                      },
                    ),
                    if (browser.expNeteaseLyricDownload || savedOnline != null)
                      buildOption(
                        icon: Icons.cloud_download_outlined,
                        title: '在线搜索 / 更换歌词（网易云）',
                        subtitle: savedOnline != null
                            ? '已缓存：${savedOnline.title} - ${savedOnline.artist}（${savedOnline.matchPercent}%）'
                            : '模糊搜索并保存到本地 LRC',
                        selected: currentOverride == LyricsService.overrideNetease,
                        onTap: () async {
                          final changed = await NeteaseLyricPickerSheet.show(
                            context,
                            item: item,
                            durationMs: _duration.inMilliseconds > 0
                                ? _duration.inMilliseconds
                                : null,
                          );
                          if (changed) {
                            await LyricsService.instance.setOverride(item, null);
                            await _loadLyrics(item, forceReload: true);
                          }
                        },
                      ),
                    buildOption(
                      icon: Icons.subtitles_off_outlined,
                      title: '关闭歌词',
                      selected: currentOverride == LyricsService.overrideOff ||
                          currentOverride == '__none__',
                      onTap: () async {
                        await LyricsService.instance.setOverride(
                          item,
                          LyricsService.overrideOff,
                        );
                        await _loadLyrics(item, forceReload: true);
                      },
                    ),
                    if (lyricFiles.isNotEmpty) ...[
                      const Divider(height: 1, color: Colors.white12),
                      ...lyricFiles.map(
                        (lf) => buildOption(
                          icon: Icons.description_outlined,
                          title: lf.name,
                          selected: currentOverride == lf.path,
                          onTap: () async {
                            await LyricsService.instance.setOverride(item, lf.path);
                            await _loadLyrics(item, forceReload: true);
                          },
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  Future<void> _showAppearanceSheet() async {
    final item = _currentItem;
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF181A24),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          Future<void> updateSettings(PlaybackSettings next) async {
            _setState(() => _playbackSettings = next);
            setModalState(() {});
            await next.save();
          }

          Future<void> updateOffset(int nextMs) async {
            final clamped = nextMs.clamp(-40000, 40000);
            _setState(() => _lyricsOffsetMs = clamped);
            setModalState(() {});
            await LyricsService.instance.setOffsetMs(item, clamped);
          }

          final offsetSec = _lyricsOffsetMs / 1000.0;
          final offsetText = offsetSec == 0
              ? '0.0s'
              : '${offsetSec > 0 ? '+' : ''}${offsetSec.toStringAsFixed(1)}s';

          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 14, 20, 18),
              child: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        const Text(
                          '歌词排版与时间轴',
                          style: TextStyle(
                            color: Colors.white,
                            fontSize: 16,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const Spacer(),
                        TextButton(
                          onPressed: () {
                            updateSettings(_playbackSettings.copyWith(
                              lyricsFontSize: 25.0,
                              lyricsLineHeight: 1.28,
                              lyricsLetterSpacing: -0.2,
                              lyricsLineSpacing: 10.0,
                              lyricsCenterAlign: false,
                            ));
                          },
                          child: const Text('重置排版'),
                        ),
                      ],
                    ),
                    const Divider(height: 12, color: Colors.white12),
                    Text(
                      '时间轴偏移：$offsetText（正数提前，负数延后）',
                      style: const TextStyle(color: Colors.white70, fontSize: 13),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        OutlinedButton(
                          onPressed: () => updateOffset(_lyricsOffsetMs - 500),
                          child: const Text('-0.5s'),
                        ),
                        OutlinedButton(
                          onPressed: () => updateOffset(_lyricsOffsetMs - 100),
                          child: const Text('-0.1s'),
                        ),
                        OutlinedButton(
                          onPressed: () => updateOffset(0),
                          child: const Text('归零'),
                        ),
                        OutlinedButton(
                          onPressed: () => updateOffset(_lyricsOffsetMs + 100),
                          child: const Text('+0.1s'),
                        ),
                        OutlinedButton(
                          onPressed: () => updateOffset(_lyricsOffsetMs + 500),
                          child: const Text('+0.5s'),
                        ),
                      ],
                    ),
                    Slider(
                      value: _lyricsOffsetMs.toDouble().clamp(-40000.0, 40000.0),
                      min: -40000,
                      max: 40000,
                      divisions: 800,
                      onChanged: (v) => updateOffset((v / 100).round() * 100),
                    ),
                    const Divider(height: 12, color: Colors.white12),
                    Text(
                      '字体大小：${_playbackSettings.lyricsFontSize.toStringAsFixed(0)} px',
                      style: const TextStyle(color: Colors.white70, fontSize: 13),
                    ),
                    Slider(
                      value: _playbackSettings.lyricsFontSize,
                      min: 16,
                      max: 38,
                      divisions: 22,
                      onChanged: (v) => updateSettings(
                        _playbackSettings.copyWith(lyricsFontSize: v),
                      ),
                    ),
                    Text(
                      '行高：${_playbackSettings.lyricsLineHeight.toStringAsFixed(2)}',
                      style: const TextStyle(color: Colors.white70, fontSize: 13),
                    ),
                    Slider(
                      value: _playbackSettings.lyricsLineHeight,
                      min: 1.0,
                      max: 2.0,
                      divisions: 20,
                      onChanged: (v) => updateSettings(
                        _playbackSettings.copyWith(lyricsLineHeight: v),
                      ),
                    ),
                    Text(
                      '字间距：${_playbackSettings.lyricsLetterSpacing.toStringAsFixed(1)}',
                      style: const TextStyle(color: Colors.white70, fontSize: 13),
                    ),
                    Slider(
                      value: _playbackSettings.lyricsLetterSpacing,
                      min: -1.0,
                      max: 4.0,
                      divisions: 50,
                      onChanged: (v) => updateSettings(
                        _playbackSettings.copyWith(lyricsLetterSpacing: v),
                      ),
                    ),
                    Text(
                      '行间距：${_playbackSettings.lyricsLineSpacing.toStringAsFixed(0)} px',
                      style: const TextStyle(color: Colors.white70, fontSize: 13),
                    ),
                    Slider(
                      value: _playbackSettings.lyricsLineSpacing,
                      min: 2,
                      max: 28,
                      divisions: 26,
                      onChanged: (v) => updateSettings(
                        _playbackSettings.copyWith(lyricsLineSpacing: v),
                      ),
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text(
                        '居中对齐',
                        style: TextStyle(color: Colors.white, fontSize: 14),
                      ),
                      value: _playbackSettings.lyricsCenterAlign,
                      onChanged: (v) => updateSettings(
                        _playbackSettings.copyWith(lyricsCenterAlign: v),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }
}
