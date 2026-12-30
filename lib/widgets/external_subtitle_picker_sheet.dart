part of 'player_sheets.dart';

/// 手动选择外挂字幕弹窗：保持与音轨字幕弹窗一致的深色抽屉风格，支持浏览当前目录及子目录文件。
Future<BrowserItem?> showExternalSubtitlePickerSheet({
  required BuildContext context,
  required List<BrowserItem> initialItems,
  required MediaSourceType sourceType,
  required String initialDirPath,
  SmbServerConfig? smbServer,
}) async {
  String currentPath = initialDirPath;
  SmbServerConfig? activeServer = smbServer;
  List<BrowserItem> items = List<BrowserItem>.from(initialItems);
  final history =
      <({String path, SmbServerConfig? server, List<BrowserItem> items})>[];
  bool loading = false;
  String? error;

  void sortPickerItems(List<BrowserItem> list) {
    list.sort((a, b) {
      if (a.isDirectory != b.isDirectory) return a.isDirectory ? -1 : 1;
      if (a.isSubtitle != b.isSubtitle) return a.isSubtitle ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
  }

  sortPickerItems(items);
  final screenSize = MediaQuery.of(context).size;

  return showModalBottomSheet<BrowserItem>(
    context: context,
    backgroundColor: const Color(0xFF141923),
    isScrollControlled: true,
    shape: const RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
    ),
    constraints: BoxConstraints(
      maxHeight: screenSize.height * 0.86,
      maxWidth: 780,
    ),
    builder: (ctx) {
      return StatefulBuilder(
        builder: (ctx, setSheetState) {
          Future<void> loadDir(
              String targetPath, SmbServerConfig? targetSrv) async {
            setSheetState(() {
              loading = true;
              error = null;
            });
            try {
              List<BrowserItem> loaded;
              if (sourceType == MediaSourceType.local) {
                final dir = Directory(targetPath);
                final entities = await dir.list().toList();
                loaded = [];
                for (final entity in entities) {
                  final name = entity.path.split('/').last;
                  final stat = await entity.stat();
                  final isDir = stat.type == FileSystemEntityType.directory;
                  final it = BrowserItem(
                    name: name,
                    path: entity.path,
                    isDirectory: isDir,
                    size: isDir ? 0 : stat.size,
                    modified: stat.modified,
                    sourceType: MediaSourceType.local,
                  );
                  if (it.isVisibleInBrowser) loaded.add(it);
                }
              } else if (targetSrv != null) {
                loaded = await RemoteServerRepository.instance.listDirectory(
                  targetSrv,
                  targetPath,
                );
              } else {
                loaded = [];
              }
              sortPickerItems(loaded);
              setSheetState(() {
                currentPath = targetPath;
                activeServer = targetSrv;
                items = loaded;
                loading = false;
              });
            } catch (e) {
              setSheetState(() {
                error = e.toString();
                loading = false;
              });
            }
          }

          return SafeArea(
            top: false,
            child: SizedBox(
              height: screenSize.height * 0.82,
              child: Column(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 6, 8, 6),
                    child: Row(
                      children: [
                        if (history.isNotEmpty)
                          IconButton(
                            onPressed: () {
                              final prev = history.removeLast();
                              setSheetState(() {
                                currentPath = prev.path;
                                activeServer = prev.server;
                                items = prev.items;
                                error = null;
                              });
                            },
                            icon: const Icon(Icons.arrow_back_rounded,
                                size: 18, color: Colors.white70),
                            padding: EdgeInsets.zero,
                            constraints: const BoxConstraints.tightFor(
                                width: 30, height: 30),
                            tooltip: '返回上一级',
                          )
                        else
                          const Padding(
                            padding: EdgeInsets.only(right: 6),
                            child: Icon(Icons.subtitles_rounded,
                                size: 16, color: Color(0xFF4F8EF7)),
                          ),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              const Text(
                                '选择外挂字幕',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w600,
                                  color: Colors.white,
                                ),
                              ),
                              Text(
                                currentPath.isEmpty ? '/' : currentPath,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 11,
                                  color: Colors.white54,
                                ),
                              ),
                            ],
                          ),
                        ),
                        IconButton(
                          onPressed: () => Navigator.pop(ctx),
                          icon: const Icon(Icons.close_rounded,
                              size: 18, color: Colors.white70),
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints.tightFor(
                              width: 30, height: 30),
                          tooltip: '关闭',
                        ),
                      ],
                    ),
                  ),
                  const Divider(height: 1, color: Colors.white12),
                  Expanded(
                    child: loading
                        ? const Center(child: CircularProgressIndicator())
                        : error != null
                            ? Center(
                                child: Padding(
                                  padding: const EdgeInsets.all(20),
                                  child: Text(
                                    error!,
                                    style:
                                        const TextStyle(color: Colors.white70),
                                    textAlign: TextAlign.center,
                                  ),
                                ),
                              )
                            : items.isEmpty
                                ? const Center(
                                    child: Text(
                                      '当前目录为空',
                                      style: TextStyle(color: Colors.white54),
                                    ),
                                  )
                                : ListView.builder(
                                    padding: EdgeInsets.zero,
                                    itemCount: items.length,
                                    itemBuilder: (_, i) {
                                      final item = items[i];
                                      final isSub = item.isSubtitle;
                                      return InkWell(
                                        onTap: () async {
                                          if (item.isDirectory) {
                                            history.add((
                                              path: currentPath,
                                              server: activeServer,
                                              items: items,
                                            ));
                                            if (sourceType ==
                                                    MediaSourceType.smb &&
                                                activeServer != null &&
                                                activeServer!.share.isEmpty) {
                                              final base = activeServer!;
                                              final nextSrv = SmbServerConfig(
                                                id: '${base.id}_${item.name}',
                                                name: base.name,
                                                protocol: base.protocol,
                                                host: base.host,
                                                port: base.port,
                                                share: item.name,
                                                username: base.username,
                                                password: base.password,
                                                domain: base.domain,
                                                requireEncryption:
                                                    base.requireEncryption,
                                                useHttps: base.useHttps,
                                                allowInsecureCert:
                                                    base.allowInsecureCert,
                                              );
                                              await loadDir('', nextSrv);
                                            } else {
                                              await loadDir(
                                                  item.path, activeServer);
                                            }
                                            return;
                                          }
                                          Navigator.pop(ctx, item);
                                        },
                                        child: Container(
                                          padding: const EdgeInsets.symmetric(
                                              horizontal: 12, vertical: 9),
                                          decoration: const BoxDecoration(
                                            border: Border(
                                              bottom: BorderSide(
                                                color: Colors.white10,
                                                width: 0.5,
                                              ),
                                            ),
                                          ),
                                          child: Row(
                                            children: [
                                              Icon(
                                                item.isDirectory
                                                    ? Icons.folder_rounded
                                                    : isSub
                                                        ? Icons.subtitles_rounded
                                                        : Icons
                                                            .insert_drive_file_outlined,
                                                size: 16,
                                                color: item.isDirectory
                                                    ? const Color(0xFFFFC857)
                                                    : isSub
                                                        ? const Color(0xFF4F8EF7)
                                                        : Colors.white54,
                                              ),
                                              const SizedBox(width: 8),
                                              Expanded(
                                                child: Text(
                                                  item.name,
                                                  maxLines: 1,
                                                  overflow:
                                                      TextOverflow.ellipsis,
                                                  style: TextStyle(
                                                    fontSize: 12.5,
                                                    color: isSub
                                                        ? const Color(
                                                            0xFF8AB4FF)
                                                        : Colors.white,
                                                    fontWeight: isSub
                                                        ? FontWeight.w600
                                                        : FontWeight.normal,
                                                  ),
                                                ),
                                              ),
                                              if (!item.isDirectory) ...[
                                                const SizedBox(width: 8),
                                                Text(
                                                  item.formattedSize,
                                                  style: const TextStyle(
                                                    fontSize: 11,
                                                    color: Colors.white54,
                                                  ),
                                                ),
                                              ],
                                            ],
                                          ),
                                        ),
                                      );
                                    },
                                  ),
                  ),
                ],
              ),
            ),
          );
        },
      );
    },
  );
}
