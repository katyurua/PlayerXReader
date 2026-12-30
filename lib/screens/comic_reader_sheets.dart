part of 'comic_reader_screen.dart';

extension _ComicReaderSheets on _ComicReaderScreenState {
  void _showBookmarksAndComfortSheet() {
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: const Color(0xFF181A24),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModal) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 16, 18, 20),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '阅读辅助与书签',
                  style: TextStyle(
                    color: Colors.white,
                    fontSize: 16,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                const SizedBox(height: 8),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('音量键翻页', style: TextStyle(color: Colors.white)),
                  subtitle: const Text(
                    '音量+ 上一页，音量- 下一页',
                    style: TextStyle(color: Colors.white60, fontSize: 12),
                  ),
                  value: _volumeKeyPageTurn,
                  onChanged: (v) {
                    setModal(() {});
                    _setState(() => _volumeKeyPageTurn = v);
                    unawaited(AppDatabase.instance.setKv('comic_volume_key_turn_v1', v ? '1' : '0'));
                    unawaited(_ComicReaderScreenState._volumeKeyChannel.invokeMethod('setIntercept', v));
                  },
                ),
                Row(
                  children: [
                    const Text('护眼暖色遮罩', style: TextStyle(color: Colors.white)),
                    const Spacer(),
                    Text(
                      '${(_eyeCareOpacity / 0.45 * 100).round()}%',
                      style: const TextStyle(color: Colors.white70, fontSize: 12),
                    ),
                  ],
                ),
                Slider(
                  value: _eyeCareOpacity,
                  min: 0.0,
                  max: 0.45,
                  onChanged: (v) {
                    setModal(() {});
                    _setState(() => _eyeCareOpacity = v);
                  },
                  onChangeEnd: (v) => unawaited(
                    AppDatabase.instance.setKv(
                      'comic_eye_care_opacity_v1',
                      v.toStringAsFixed(3),
                    ),
                  ),
                ),
                const Divider(color: Colors.white12),
                Row(
                  children: [
                    const Text(
                      '书签列表',
                      style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
                    ),
                    const Spacer(),
                    TextButton.icon(
                      onPressed: () async {
                        await _toggleBookmarkCurrentPage();
                        setModal(() {});
                      },
                      icon: Icon(
                        _bookmarks.contains(_currentPage)
                            ? Icons.bookmark_remove_outlined
                            : Icons.bookmark_add_outlined,
                        size: 18,
                      ),
                      label: Text(
                        _bookmarks.contains(_currentPage) ? '移除当前页' : '添加当前页',
                      ),
                    ),
                  ],
                ),
                if (_bookmarks.isEmpty)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 12),
                    child: Text('暂无书签', style: TextStyle(color: Colors.white54)),
                  )
                else
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 180),
                    child: ListView.builder(
                      shrinkWrap: true,
                      itemCount: _bookmarks.length,
                      itemBuilder: (_, i) {
                        final page = _bookmarks[i];
                        return ListTile(
                          dense: true,
                          leading: const Icon(Icons.bookmark_rounded, color: Color(0xFFFFC857), size: 18),
                          title: Text('第 ${page + 1} 页', style: const TextStyle(color: Colors.white)),
                          trailing: IconButton(
                            icon: const Icon(Icons.delete_outline, color: Colors.white54, size: 18),
                            onPressed: () async {
                              _setState(() => _bookmarks.remove(page));
                              setModal(() {});
                              await _saveBookmarks();
                            },
                          ),
                          onTap: () {
                            Navigator.pop(ctx);
                            _jumpToPage(page);
                          },
                        );
                      },
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _showReaderSettingsSheet() {
    showModalBottomSheet(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setSheetState) => SafeArea(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.all(16),
            children: [
              Text(context.l10n.readerSettingsTitle, style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 12),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(context.l10n.rememberComicPosTitle),
                subtitle: Text(context.l10n.rememberComicPosSub),
                value: _settings.rememberComicPosition,
                onChanged: (v) async {
                  await _updateSettings(
                      _settings.copyWith(rememberComicPosition: v));
                  setSheetState(() {});
                },
              ),
              Text('${context.l10n.verticalEngineTitle}: ${_settings.verticalEngine.l10nLabel(context.l10n)}'),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: ComicVerticalEngine.values.map((eng) {
                  return ChoiceChip(
                    label: Text(eng.l10nLabel(context.l10n)),
                    selected: _settings.verticalEngine == eng,
                    onSelected: (_) async {
                      await _updateSettings(
                          _settings.copyWith(verticalEngine: eng));
                      setSheetState(() {});
                    },
                  );
                }).toList(),
              ),
              const SizedBox(height: 12),
              Text(context.l10n.scaleAlgoLabel(_settings.scaleAlgorithm.label)),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                children: ComicScaleAlgorithm.values.map((alg) {
                  return ChoiceChip(
                    label: Text(alg.label),
                    selected: _settings.scaleAlgorithm == alg,
                    onSelected: (_) async {
                      await _updateSettings(_settings.copyWith(scaleAlgorithm: alg));
                      setSheetState(() {});
                    },
                  );
                }).toList(),
              ),
              const SizedBox(height: 16),
              Text(context.l10n.verticalDividerLabel(_settings.verticalDividerPx)),
              Slider(
                value: _settings.verticalDividerPx.toDouble(),
                min: 1,
                max: 10,
                divisions: 9,
                label: '${_settings.verticalDividerPx} px',
                onChanged: (v) async {
                  await _updateSettings(
                    _settings.copyWith(verticalDividerPx: v.round()),
                  );
                  setSheetState(() {});
                },
              ),
              const SizedBox(height: 8),
              Text(context.l10n.slideshowIntervalLabel(_settings.slideshowSeconds)),
              Slider(
                value: _settings.slideshowSeconds.toDouble(),
                min: 1,
                max: 60,
                divisions: 59,
                label: context.l10n.unitSec(_settings.slideshowSeconds),
                onChanged: (v) async {
                  await _updateSettings(
                    _settings.copyWith(slideshowSeconds: v.round()),
                  );
                  setSheetState(() {});
                },
              ),
              const Divider(),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(context.l10n.sharpenFilterTitle),
                value: _settings.sharpenEnabled,
                onChanged: (v) async {
                  await _updateSettings(_settings.copyWith(sharpenEnabled: v));
                  setSheetState(() {});
                },
              ),
              if (_settings.sharpenEnabled) ...[
                Wrap(
                  spacing: 8,
                  children: ComicSharpenFilter.values.map((f) {
                    return ChoiceChip(
                      label: Text(f.l10nLabel(context.l10n)),
                      selected: _settings.sharpenFilter == f,
                      onSelected: (_) async {
                        await _updateSettings(
                            _settings.copyWith(sharpenFilter: f));
                        setSheetState(() {});
                      },
                    );
                  }).toList(),
                ),
                const SizedBox(height: 8),
                Text(context.l10n.sharpenStrengthLabel(_settings.sharpenStrength.toStringAsFixed(1))),
                Slider(
                  value: _settings.sharpenStrength,
                  min: 0.1,
                  max: 2.0,
                  divisions: 19,
                  label: _settings.sharpenStrength.toStringAsFixed(1),
                  onChanged: (v) async {
                    await _updateSettings(
                        _settings.copyWith(sharpenStrength: v));
                    setSheetState(() {});
                  },
                ),
              ],
              const Divider(),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(context.l10n.autoDownscaleTitle),
                subtitle: Text(context.l10n.autoDownscaleSub),
                value: _settings.autoDownscale,
                onChanged: (v) async {
                  await _updateSettings(_settings.copyWith(autoDownscale: v));
                  setSheetState(() {});
                },
              ),
              if (_settings.autoDownscale) ...[
                Text('${context.l10n.downscaleTargetRes}: ${_settings.downscaleShortEdge}p'),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  children: ComicSettings.downscaleShortEdgeOptions.map((px) {
                    return ChoiceChip(
                      label: Text('${px}p'),
                      selected: _settings.downscaleShortEdge == px,
                      onSelected: (_) async {
                        await _updateSettings(
                            _settings.copyWith(downscaleShortEdge: px));
                        setSheetState(() {});
                      },
                    );
                  }).toList(),
                ),
                const SizedBox(height: 10),
                Text('${context.l10n.downscaleAlgoTitle}: ${_settings.downscaleAlgorithm.l10nLabel(context.l10n)}'),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: ComicDownscaleAlgorithm.values.map((alg) {
                    return ChoiceChip(
                      label: Text(alg.l10nLabel(context.l10n)),
                      selected: _settings.downscaleAlgorithm == alg,
                      onSelected: (_) async {
                        await _updateSettings(
                            _settings.copyWith(downscaleAlgorithm: alg));
                        setSheetState(() {});
                      },
                    );
                  }).toList(),
                ),
                const SizedBox(height: 10),
                Text('${context.l10n.downscaleFormatTitle}: ${_settings.downscaleFormat.l10nLabel(context.l10n)}'),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: ComicDownscaleFormat.values.map((fmt) {
                    return ChoiceChip(
                      label: Text(fmt.name.toUpperCase()),
                      selected: _settings.downscaleFormat == fmt,
                      onSelected: (_) async {
                        await _updateSettings(
                            _settings.copyWith(downscaleFormat: fmt));
                        setSheetState(() {});
                      },
                    );
                  }).toList(),
                ),
                const SizedBox(height: 10),
                Text(
                  _settings.downscaleFormat == ComicDownscaleFormat.png
                      ? context.l10n.downscaleQualityPngHint(_settings.downscaleQuality)
                      : context.l10n.downscaleQualityLabel(_settings.downscaleQuality),
                ),
                Slider(
                  value: _settings.downscaleQuality.toDouble(),
                  min: 30,
                  max: 100,
                  divisions: 14,
                  label: '${_settings.downscaleQuality}',
                  onChanged: (v) async {
                    await _updateSettings(
                        _settings.copyWith(downscaleQuality: v.round()));
                    setSheetState(() {});
                  },
                ),
                const SizedBox(height: 4),
                Text(context.l10n.downscaleConcurrencyLabel(_settings.downscaleConcurrency)),
                Slider(
                  value: _settings.downscaleConcurrency.toDouble(),
                  min: 1,
                  max: 6,
                  divisions: 5,
                  label: context.l10n.unitWorkers(_settings.downscaleConcurrency),
                  onChanged: (v) async {
                    await _updateSettings(
                        _settings.copyWith(downscaleConcurrency: v.round()));
                    setSheetState(() {});
                  },
                ),
              ],
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(context.l10n.downscaleDebugTitle),
                subtitle: Text(context.l10n.downscaleDebugSub),
                value: _settings.downscaleDebug,
                onChanged: (v) async {
                  await _updateSettings(_settings.copyWith(downscaleDebug: v));
                  setSheetState(() {});
                },
              ),
            ],
          ),
        ),
      ),
    );
  }
}
