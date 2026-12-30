import 'dart:async';

import 'package:flutter/material.dart';

import '../models/browser_item.dart';
import '../services/audio_metadata_extractor.dart';
import '../services/netease_lyric_service.dart';

/// 网易云在线歌词手动搜索与更换弹窗。
///
/// - 打开时自动提取当前曲目的 Tag / 文件名 / 文件夹线索并执行一次模糊搜索；
/// - 展示歌曲名、歌手、专辑、时长与算法匹配率百分比；
/// - 支持手动修改关键词重新搜索，或清除当前曲目已下载的本地 LRC。
class NeteaseLyricPickerSheet extends StatefulWidget {
  final BrowserItem item;
  final int? durationMs;

  const NeteaseLyricPickerSheet({
    super.key,
    required this.item,
    this.durationMs,
  });

  /// 弹出选择窗口；若用户成功下载/更换或清除了歌词，返回 `true`。
  static Future<bool> show(
    BuildContext context, {
    required BrowserItem item,
    int? durationMs,
  }) async {
    final changed = await showModalBottomSheet<bool>(
      context: context,
      backgroundColor: const Color(0xFF181A24),
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (_) => NeteaseLyricPickerSheet(
        item: item,
        durationMs: durationMs,
      ),
    );
    return changed == true;
  }

  @override
  State<NeteaseLyricPickerSheet> createState() =>
      _NeteaseLyricPickerSheetState();
}

class _NeteaseLyricPickerSheetState extends State<NeteaseLyricPickerSheet> {
  final TextEditingController _controller = TextEditingController();

  LyricSearchHint? _hint;
  SavedOnlineLyricMeta? _savedMeta;
  List<NeteaseSongCandidate> _candidates = const [];
  bool _loading = true;
  bool _downloading = false;
  int? _downloadingSongId;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    unawaited(_bootstrap());
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _bootstrap() async {
    try {
      final results = await Future.wait([
        NeteaseLyricService.instance.buildSearchHint(
          widget.item,
          playerDurationMs: widget.durationMs,
        ),
        NeteaseLyricService.instance.getSavedMeta(widget.item),
      ]);
      if (!mounted) return;
      final hint = results[0] as LyricSearchHint;
      final saved = results[1] as SavedOnlineLyricMeta?;
      setState(() {
        _hint = hint;
        _savedMeta = saved;
        _controller.text = hint.primaryQuery;
      });
      await _runSearch(hint.primaryQuery);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorText = '提取歌曲信息失败：$e';
      });
    }
  }

  Future<void> _runSearch(String query) async {
    final q = query.trim();
    if (q.isEmpty) return;
    setState(() {
      _loading = true;
      _errorText = null;
    });
    try {
      final list = await NeteaseLyricService.instance.searchCandidates(
        q,
        hint: _hint,
        limit: 15,
      );
      if (!mounted) return;
      setState(() {
        _candidates = list;
        _loading = false;
        if (list.isEmpty) {
          _errorText = '未找到匹配的歌曲，请尝试精简关键词后重试';
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _errorText = '搜索失败：$e';
      });
    }
  }

  Future<void> _pickCandidate(NeteaseSongCandidate c) async {
    if (_downloading) return;
    setState(() {
      _downloading = true;
      _downloadingSongId = c.id;
    });
    final saved = await NeteaseLyricService.instance.downloadAndSaveForItem(
      widget.item,
      c,
    );
    if (!mounted) return;
    if (saved != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('已下载并应用歌词：${c.name} - ${c.artistText}'),
        ),
      );
      Navigator.pop(context, true);
    } else {
      setState(() {
        _downloading = false;
        _downloadingSongId = null;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('「${c.name}」暂无可用歌词'),
        ),
      );
    }
  }

  Future<void> _removeCached() async {
    await NeteaseLyricService.instance.removeCachedForItem(widget.item);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已移除本地下载的网易云歌词')),
    );
    Navigator.pop(context, true);
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    final maxHeight = MediaQuery.of(context).size.height * 0.82;
    final hint = _hint;

    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: SafeArea(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(18, 14, 10, 8),
                child: Row(
                  children: [
                    const Icon(Icons.cloud_download_outlined,
                        color: Color(0xFF4F8EF7), size: 20),
                    const SizedBox(width: 8),
                    const Expanded(
                      child: Text(
                        '在线搜索 / 更换歌词（网易云）',
                        style: TextStyle(
                          color: Colors.white,
                          fontSize: 16,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    if (_savedMeta != null)
                      TextButton.icon(
                        onPressed: _downloading ? null : _removeCached,
                        icon: const Icon(Icons.delete_outline,
                            size: 16, color: Colors.redAccent),
                        label: const Text(
                          '删除缓存',
                          style: TextStyle(color: Colors.redAccent, fontSize: 12),
                        ),
                      ),
                  ],
                ),
              ),
              if (hint != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 0, 18, 8),
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      '线索(${hint.fromCue ? "CUE" : (hint.fromTag ? "Tag" : "文件名/目录")})：'
                      '${hint.title}'
                      '${hint.artist != null ? " · ${hint.artist}" : ""}'
                      '${hint.album != null ? " · ${hint.album}" : ""}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: Colors.white.withValues(alpha: 0.55),
                        fontSize: 12,
                      ),
                    ),
                  ),
                ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _controller,
                        style: const TextStyle(color: Colors.white, fontSize: 14),
                        textInputAction: TextInputAction.search,
                        onSubmitted: _runSearch,
                        decoration: InputDecoration(
                          hintText: '输入歌名、歌手或专辑名',
                          hintStyle: TextStyle(
                            color: Colors.white.withValues(alpha: 0.4),
                          ),
                          isDense: true,
                          filled: true,
                          fillColor: Colors.white.withValues(alpha: 0.08),
                          contentPadding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 10),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(10),
                            borderSide: BorderSide.none,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: _loading || _downloading
                          ? null
                          : () => _runSearch(_controller.text),
                      style: FilledButton.styleFrom(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 14, vertical: 10),
                      ),
                      child: const Text('搜索'),
                    ),
                  ],
                ),
              ),
              const Divider(height: 1, color: Colors.white12),
              Flexible(
                child: _buildBody(),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.symmetric(vertical: 42),
        child: Center(
          child: CircularProgressIndicator(),
        ),
      );
    }

    if (_candidates.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 36),
        child: Center(
          child: Text(
            _errorText ?? '暂无结果',
            textAlign: TextAlign.center,
            style: TextStyle(
              color: Colors.white.withValues(alpha: 0.6),
              fontSize: 14,
            ),
          ),
        ),
      );
    }

    return ListView.separated(
      shrinkWrap: true,
      itemCount: _candidates.length,
      separatorBuilder: (_, __) =>
          const Divider(height: 1, color: Colors.white10),
      itemBuilder: (_, i) {
        final c = _candidates[i];
        final isSaved = _savedMeta?.songId == c.id;
        final isThisDownloading = _downloading && _downloadingSongId == c.id;
        final metaParts = <String>[
          if (c.artistText.isNotEmpty) c.artistText,
          if (c.album.isNotEmpty) c.album,
          if (c.formattedDuration.isNotEmpty) c.formattedDuration,
        ];

        final pct = c.matchPercent;
        final badgeColor = pct >= 80
            ? Colors.greenAccent
            : (pct >= 55 ? Colors.amberAccent : Colors.white54);

        return ListTile(
          enabled: !_downloading,
          leading: isThisDownloading
              ? const SizedBox(
                  width: 22,
                  height: 22,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : Icon(
                  isSaved ? Icons.check_circle_rounded : Icons.music_note_rounded,
                  color: isSaved ? const Color(0xFF4F8EF7) : Colors.white60,
                ),
          title: Row(
            children: [
              Expanded(
                child: Text(
                  c.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: isSaved ? const Color(0xFF4F8EF7) : Colors.white,
                    fontWeight: isSaved ? FontWeight.w700 : FontWeight.w500,
                    fontSize: 14,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: badgeColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(4),
                  border: Border.all(color: badgeColor.withValues(alpha: 0.45)),
                ),
                child: Text(
                  '$pct%',
                  style: TextStyle(
                    color: badgeColor,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          subtitle: metaParts.isNotEmpty
              ? Text(
                  metaParts.join(' · '),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: Colors.white.withValues(alpha: 0.55),
                    fontSize: 12,
                  ),
                )
              : null,
          onTap: () => _pickCandidate(c),
        );
      },
    );
  }
}
