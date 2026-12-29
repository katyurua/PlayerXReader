import 'package:flutter/material.dart';

import '../../l10n/l10n_ext.dart';
import '../../models/browser_settings.dart';
import '../../models/playback_settings.dart';
import '../../services/thumbnail_service.dart';

class BrowserSettingsScreen extends StatefulWidget {
  const BrowserSettingsScreen({super.key});

  @override
  State<BrowserSettingsScreen> createState() => _BrowserSettingsScreenState();
}

class _BrowserSettingsScreenState extends State<BrowserSettingsScreen> {
  BrowserSettings _settings = const BrowserSettings();
  PlaybackSettings _pbSettings = const PlaybackSettings();
  bool _loading = true;
  final TextEditingController _keywordsCtrl = TextEditingController();
  final TextEditingController _subDirWhitelistCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _keywordsCtrl.dispose();
    _subDirWhitelistCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final loaded = await BrowserSettings.load();
    final pbLoaded = await PlaybackSettings.load();
    if (mounted) {
      setState(() {
        _settings = loaded;
        _pbSettings = pbLoaded;
        _keywordsCtrl.text = loaded.albumKeywords;
        _subDirWhitelistCtrl.text = loaded.autoAlbumSubDirWhitelist;
        _loading = false;
      });
    }
  }

  Future<void> _update(BrowserSettings next) async {
    setState(() => _settings = next);
    await next.save();
  }

  Future<void> _updatePlayback(PlaybackSettings next) async {
    setState(() => _pbSettings = next);
    await next.save();
  }

  Future<void> _pickThumbWorkers() async {
    final chosen = await showModalBottomSheet<int>(
      context: context,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(
                context.l10n.thumbConcurrencyTitle,
                style: Theme.of(context).textTheme.titleMedium,
              ),
            ),
            const Divider(height: 1),
            ...[1, 2, 3, 4].map(
              (n) => ListTile(
                title: Text('$n ${context.l10n.unitWorkerSuffix}'),
                trailing: n == _pbSettings.thumbnailConcurrency
                    ? Icon(Icons.check,
                        color: Theme.of(context).colorScheme.primary)
                    : null,
                onTap: () => Navigator.pop(ctx, n),
              ),
            ),
          ],
        ),
      ),
    );
    if (chosen != null) {
      ThumbnailService.instance.setMaxWorkers(chosen);
      await _updatePlayback(_pbSettings.copyWith(thumbnailConcurrency: chosen));
    }
  }

  void _openPatternHelp() {
    Navigator.push(
      context,
      MaterialPageRoute(builder: (_) => const AlbumPatternHelpScreen()),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.browserSettingsTitle)),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Text(
                  context.l10n.listViewSection,
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 6),
                Card(
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              context.l10n.listThumbWidthLabel(_settings.listThumbWidth.round(), _settings.listThumbHeight.round()),
                            ),
                            Slider(
                              value: _settings.listThumbWidth,
                              min: 80,
                              max: 150,
                              divisions: 14,
                              label: '${_settings.listThumbWidth.round()} px',
                              onChanged: (v) => _update(
                                _settings.copyWith(listThumbWidth: v),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const Divider(height: 1),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              context.l10n.listRowPaddingLabel(_settings.listVerticalPadding.round()),
                            ),
                            Slider(
                              value: _settings.listVerticalPadding,
                              min: 0,
                              max: 16,
                              divisions: 16,
                              label:
                                  '${_settings.listVerticalPadding.round()} px',
                              onChanged: (v) => _update(
                                _settings.copyWith(listVerticalPadding: v),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  context.l10n.albumViewSection,
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 6),
                Card(
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              context.l10n.albumCoverSquareLabel(_settings.albumThumbSize.round()),
                            ),
                            Slider(
                              value: _settings.albumThumbSize,
                              min: 64,
                              max: 150,
                              divisions: 43,
                              label: '${_settings.albumThumbSize.round()} px',
                              onChanged: (v) => _update(
                                _settings.copyWith(albumThumbSize: v),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const Divider(height: 1),
                      Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 10),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              context.l10n.albumPadDividerLabel(_settings.albumVerticalPadding.round()),
                            ),
                            Slider(
                              value: _settings.albumVerticalPadding,
                              min: 0,
                              max: 16,
                              divisions: 16,
                              label:
                                  '${_settings.albumVerticalPadding.round()} px',
                              onChanged: (v) => _update(
                                _settings.copyWith(albumVerticalPadding: v),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Text(
                  context.l10n.albumAutoFolderTitle,
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 4),
                Text(
                  context.l10n.albumAutoFolderDesc,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 8),
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        title: Text(context.l10n.albumMode1Title),
                        subtitle: Text(context.l10n.albumMode1Sub),
                        value: _settings.autoAlbumKeywordEnabled,
                        onChanged: (v) => _update(
                          _settings.copyWith(autoAlbumKeywordEnabled: v),
                        ),
                      ),
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Expanded(
                                  child: Text(
                                    context.l10n.albumKeywordsLabel,
                                    style:
                                        Theme.of(context).textTheme.bodySmall,
                                  ),
                                ),
                                TextButton.icon(
                                  onPressed: _openPatternHelp,
                                  icon: const Icon(
                                    Icons.help_outline_rounded,
                                    size: 16,
                                  ),
                                  label: Text(context.l10n.albumSyntaxHelp),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            TextField(
                              controller: _keywordsCtrl,
                              maxLines: 5,
                              minLines: 3,
                              decoration: InputDecoration(
                                border: const OutlineInputBorder(),
                                hintText: context.l10n.albumKeywordsHint,
                                isDense: true,
                              ),
                              onChanged: (val) => _update(
                                _settings.copyWith(albumKeywords: val),
                              ),
                            ),
                          ],
                        ),
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        title: Text(context.l10n.albumMode2Title),
                        subtitle: Text(context.l10n.albumMode2Sub),
                        value: _settings.autoAlbumByFilesEnabled,
                        onChanged: (v) => _update(
                          _settings.copyWith(autoAlbumByFilesEnabled: v),
                        ),
                      ),
                      if (_settings.autoAlbumByFilesEnabled) ...[
                        const Divider(height: 1),
                        SwitchListTile(
                          title: const Text('检查子文件夹'),
                          subtitle: const Text(
                            '开启时存在子文件夹则不判为专辑（匹配白名单的子文件夹除外）',
                          ),
                          value: _settings.autoAlbumByFilesCheckSubDir,
                          onChanged: (v) => _update(
                            _settings.copyWith(autoAlbumByFilesCheckSubDir: v),
                          ),
                        ),
                        if (_settings.autoAlbumByFilesCheckSubDir)
                          Padding(
                            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Expanded(
                                      child: Text(
                                        '子文件夹名关键词白名单（每行一条，语法同模式 1）',
                                        style: Theme.of(context)
                                            .textTheme
                                            .bodySmall,
                                      ),
                                    ),
                                    TextButton.icon(
                                      onPressed: _openPatternHelp,
                                      icon: const Icon(
                                        Icons.help_outline_rounded,
                                        size: 16,
                                      ),
                                      label: Text(context.l10n.albumSyntaxHelp),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                TextField(
                                  controller: _subDirWhitelistCtrl,
                                  maxLines: 5,
                                  minLines: 3,
                                  decoration: const InputDecoration(
                                    border: OutlineInputBorder(),
                                    hintText: 'Scans\nCovers\nBooklet\n*cd*\n/^disc\\s*\\d+/',
                                    isDense: true,
                                  ),
                                  onChanged: (val) => _update(
                                    _settings.copyWith(
                                      autoAlbumSubDirWhitelist: val,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Text(context.l10n.thumbSectionTitle, style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 6),
                Card(
                  child: Column(
                    children: [
                      ListTile(
                        leading: const Icon(Icons.photo_library_outlined),
                        title: Text(context.l10n.thumbConcurrencyTitle),
                        subtitle: Text(context.l10n.thumbConcurrencySub(_pbSettings.thumbnailConcurrency)),
                        trailing: const Icon(Icons.chevron_right),
                        onTap: _pickThumbWorkers,
                      ),
                      const Divider(height: 1),
                      SwitchListTile(
                        secondary: const Icon(Icons.bug_report_outlined),
                        title: Text(context.l10n.thumbDebugTitle),
                        subtitle: Text(context.l10n.thumbDebugSub),
                        value: _pbSettings.thumbDebugOverlay,
                        onChanged: (v) async {
                          ThumbnailService.instance.setDebugOverlay(v);
                          await _updatePlayback(
                            _pbSettings.copyWith(thumbDebugOverlay: v),
                          );
                        },
                      ),
                    ],
                  ),
                ),
              ],
            ),
    );
  }
}

class AlbumPatternHelpScreen extends StatelessWidget {
  const AlbumPatternHelpScreen({super.key});

  Widget _buildSection(
    BuildContext context, {
    required String title,
    required String desc,
    required List<(String rule, String matchExample)> examples,
  }) {
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: Theme.of(context)
                  .textTheme
                  .titleMedium
                  ?.copyWith(fontWeight: FontWeight.w600),
            ),
            const SizedBox(height: 6),
            Text(desc, style: Theme.of(context).textTheme.bodyMedium),
            const SizedBox(height: 10),
            ...examples.map(
              (e) => Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Container(
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 2),
                      decoration: BoxDecoration(
                        color: Theme.of(context).colorScheme.secondaryContainer,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        e.$1,
                        style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        e.$2,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(context.l10n.patternHelpTitle)),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _buildSection(
            context,
            title: context.l10n.patternSec1Title,
            desc: context.l10n.patternSec1Desc,
            examples: [
              ('flac mp3', context.l10n.patternSec1Ex1),
              ('[Hi-Res]', context.l10n.patternSec1Ex2),
              ('OST', context.l10n.patternSec1Ex3),
            ],
          ),
          _buildSection(
            context,
            title: context.l10n.patternSec2Title,
            desc: context.l10n.patternSec2Desc,
            examples: [
              ('*flac*', context.l10n.patternSec2Ex1),
              ('vol.?', context.l10n.patternSec2Ex2),
              ('*[24bit]*', context.l10n.patternSec2Ex3),
            ],
          ),
          _buildSection(
            context,
            title: context.l10n.patternSec3Title,
            desc: context.l10n.patternSec3Desc,
            examples: [
              (r'/^OST-\d+/', context.l10n.patternSec3Ex1),
              (r'/(flac|dsd|ape)/', context.l10n.patternSec3Ex2),
              (r'regex:\[\d{4}\]', context.l10n.patternSec3Ex3),
              (context.l10n.patternSec3Ex4Pat, context.l10n.patternSec3Ex4),
            ],
          ),
        ],
      ),
    );
  }
}
