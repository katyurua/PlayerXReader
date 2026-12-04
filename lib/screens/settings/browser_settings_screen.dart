import 'package:flutter/material.dart';

import '../../l10n/l10n_ext.dart';
import '../../models/browser_settings.dart';

class BrowserSettingsScreen extends StatefulWidget {
  const BrowserSettingsScreen({super.key});

  @override
  State<BrowserSettingsScreen> createState() => _BrowserSettingsScreenState();
}

class _BrowserSettingsScreenState extends State<BrowserSettingsScreen> {
  BrowserSettings _settings = const BrowserSettings();
  bool _loading = true;
  final TextEditingController _keywordsCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _keywordsCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final loaded = await BrowserSettings.load();
    if (mounted) {
      setState(() {
        _settings = loaded;
        _keywordsCtrl.text = loaded.albumKeywords;
        _loading = false;
      });
    }
  }

  Future<void> _update(BrowserSettings next) async {
    setState(() => _settings = next);
    await next.save();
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
                  '列表视图',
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
                  '专辑视图',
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
                              '专辑封面尺寸（1:1 正方形）：${_settings.albumThumbSize.round()} × ${_settings.albumThumbSize.round()} px',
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
                              '专辑行上下间距（到分割线）：${_settings.albumVerticalPadding.round()} px',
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
                  '自动识别专辑文件夹',
                  style: Theme.of(context).textTheme.titleSmall,
                ),
                const SizedBox(height: 4),
                Text(
                  '两个判断模式可独立开关；同时开启时优先判断模式 1，命中后直接应用专辑视图；手动切换视图后将记忆该目录选择。',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 8),
                Card(
                  child: Column(
                    children: [
                      SwitchListTile(
                        title: const Text('模式 1：关键词模式'),
                        subtitle: const Text('文件夹名称命中任意关键词即判定为专辑文件夹'),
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
                                    '关键词列表（每行一个，不区分大小写）',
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
                                  label: const Text('语法说明'),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            TextField(
                              controller: _keywordsCtrl,
                              maxLines: 5,
                              minLines: 3,
                              decoration: const InputDecoration(
                                border: OutlineInputBorder(),
                                hintText:
                                    '例如：\nflac mp3\n[Hi-Res]\n*ost*\n/^album-\\d+/',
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
                        title: const Text('模式 2：文件判断模式'),
                        subtitle: const Text(
                            '打开文件夹时，若含有音频文件且不含视频文件，则判定为专辑文件夹'),
                        value: _settings.autoAlbumByFilesEnabled,
                        onChanged: (v) => _update(
                          _settings.copyWith(autoAlbumByFilesEnabled: v),
                        ),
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
      appBar: AppBar(title: const Text('关键词 / 通配符 / 正则说明')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _buildSection(
            context,
            title: '1. 普通关键词与符号',
            desc: '每行一条规则，默认不区分大小写，只要文件夹名称中包含该文字或符号即可匹配。',
            examples: const [
              ('flac mp3', '匹配包含 "FLAC MP3" 或 "flac mp3" 的文件夹'),
              ('[Hi-Res]', '匹配包含 "[hi-res]" 的文件夹（方括号按普通符号处理）'),
              ('OST', '匹配包含 "OST"、"ost"、"Game OST" 的文件夹'),
            ],
          ),
          _buildSection(
            context,
            title: '2. 通配符（* 与 ?）',
            desc: '规则中包含 * 或 ? 时自动按通配符匹配：\n• * 表示匹配任意数量（0 个或多个）任意字符\n• ? 表示匹配任意单个字符\n其他符号（如方括号、点号）会自动转义，可放心混用。',
            examples: const [
              ('*flac*', '匹配任意位置含有 flac 的文件夹'),
              ('vol.?', '匹配 "Vol.1"、"vol.A" 等'),
              ('*[24bit]*', '匹配包含 "[24bit]" 的文件夹'),
            ],
          ),
          _buildSection(
            context,
            title: '3. 正则表达式',
            desc: '支持三种写法（均不区分大小写）：\n• 用斜杠包裹：/表达式/\n• 添加前缀：regex:表达式\n• 使用行首 ^ 或行尾 \$ 锚点',
            examples: const [
              (r'/^OST-\d+/', '匹配以 "OST-" 加数字开头的文件夹，如 "OST-01"'),
              (r'/(flac|dsd|ape)/', '匹配包含 flac、dsd 或 ape 的文件夹'),
              (r'regex:\[\d{4}\]', '匹配包含四位年份方括号的文件夹，如 "[2026]"'),
              (r'^专辑.*$', '匹配以 "专辑" 开头的文件夹'),
            ],
          ),
        ],
      ),
    );
  }
}
