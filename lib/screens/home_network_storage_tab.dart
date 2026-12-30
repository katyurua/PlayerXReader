part of 'home_screen.dart';

class _NetworkStorageTab extends StatefulWidget {
  const _NetworkStorageTab();

  @override
  State<_NetworkStorageTab> createState() => _NetworkStorageTabState();
}

class _NetworkStorageTabState extends State<_NetworkStorageTab> {
  List<SmbServerConfig> _servers = [];
  List<QuickAccessRecord> _quickAccess = [];
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    AppDatabase.instance.quickAccessVersion.addListener(_loadQuickAccess);
    _loadServers();
  }

  @override
  void dispose() {
    AppDatabase.instance.quickAccessVersion.removeListener(_loadQuickAccess);
    super.dispose();
  }

  Future<void> _loadServers() async {
    final loaded = await RemoteServerRepository.instance.loadServers();
    final quick = await AppDatabase.instance.getQuickAccessItems();
    if (mounted) {
      setState(() {
        _servers = loaded;
        _quickAccess = quick;
        _loading = false;
      });
    }
  }

  Future<void> _loadQuickAccess() async {
    final quick = await AppDatabase.instance.getQuickAccessItems();
    if (mounted) {
      setState(() => _quickAccess = quick);
    }
  }

  Future<void> _openQuickAccess(QuickAccessRecord r) async {
    if (r.sourceType == 'local') {
      await Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => BrowserScreen(
            title: r.title.isEmpty ? context.l10n.localStorageTitle : r.title,
            sourceType: MediaSourceType.local,
            initialPath: r.dirPath.isEmpty ? '/storage/emulated/0' : r.dirPath,
          ),
        ),
      );
      return;
    }

    final server = await RemoteServerRepository.instance.resolveServer(
      r.smbServerId,
      r.smbShare,
    );
    if (!mounted) return;
    if (server == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(context.l10n.serverNotFound)),
      );
      return;
    }
    RemoteServerRepository.instance.prepareForUse(server);
    final hasShare = server.share.trim().isNotEmpty;
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => BrowserScreen(
          title: r.title.isNotEmpty
              ? r.title
              : (server.isWebDav || !hasShare
                  ? server.name
                  : '${server.name} (${server.share})'),
          sourceType:
              server.isWebDav ? MediaSourceType.webdav : MediaSourceType.smb,
          initialPath: r.dirPath,
          smbServer: server,
        ),
      ),
    );
  }

  Future<void> _removeQuickAccess(QuickAccessRecord r) async {
    await AppDatabase.instance.deleteQuickAccess(r.accessKey);
  }

  Future<void> _saveServers() async {
    await RemoteServerRepository.instance.saveServers(_servers);
  }

  void _openSmbServer(SmbServerConfig server) {
    RemoteServerRepository.instance.prepareForUse(server);
    final hasShare = server.share.trim().isNotEmpty;
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => BrowserScreen(
          title: server.isWebDav || !hasShare
              ? server.name
              : '${server.name} (${server.share})',
          sourceType:
              server.isWebDav ? MediaSourceType.webdav : MediaSourceType.smb,
          initialPath: '',
          smbServer: server,
        ),
      ),
    );
  }

  Future<void> _showServerDialog({SmbServerConfig? existing}) async {
    final saved = await showServerEditDialog(context, existing: existing);
    if (saved == null) return;
    setState(() {
      final idx = _servers.indexWhere((s) => s.id == saved.id);
      if (idx >= 0) {
        _servers[idx] = saved;
      } else {
        _servers.add(saved);
      }
    });
    await RemoteServerRepository.instance.disposeServer(saved.id);
    await _saveServers();
  }

  Future<void> _deleteServer(SmbServerConfig server) async {
    setState(() => _servers.removeWhere((s) => s.id == server.id));
    await RemoteServerRepository.instance.disposeServer(server.id);
    await _saveServers();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: Text('PlayerXReader · ${context.l10n.navNetwork}'),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListView(
              padding: const EdgeInsets.all(16),
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      context.l10n.networkStorageHeader,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    TextButton.icon(
                      onPressed: () => _showServerDialog(),
                      icon: const Icon(Icons.add, size: 18),
                      label: Text(context.l10n.addServer),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                if (_servers.isEmpty)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Column(
                        children: [
                          Icon(
                            Icons.dns_outlined,
                            size: 48,
                            color: Theme.of(context).colorScheme.outline,
                          ),
                          const SizedBox(height: 12),
                          Text(context.l10n.noServers),
                          const SizedBox(height: 8),
                          FilledButton.tonal(
                            onPressed: () => _showServerDialog(),
                            child: Text(context.l10n.addNow),
                          ),
                        ],
                      ),
                    ),
                  )
                else
                  ..._servers.map(
                    (s) => Card(
                      margin: const EdgeInsets.only(bottom: 10),
                      child: ListTile(
                        leading: CircleAvatar(
                          child: Icon(
                            s.isWebDav
                                ? Icons.cloud_outlined
                                : Icons.storage_rounded,
                          ),
                        ),
                        title: Row(
                          children: [
                            Flexible(
                              child: Text(
                                s.name,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: Theme.of(context)
                                    .colorScheme
                                    .secondaryContainer,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                s.isWebDav ? 'WebDAV' : 'SMB',
                                style: const TextStyle(fontSize: 11),
                              ),
                            ),
                          ],
                        ),
                        subtitle: Text(s.displayAddress),
                        onTap: () => _openSmbServer(s),
                        trailing: PopupMenuButton<String>(
                          onSelected: (v) {
                            if (v == 'edit') _showServerDialog(existing: s);
                            if (v == 'delete') _deleteServer(s);
                          },
                          itemBuilder: (_) => [
                            PopupMenuItem(value: 'edit', child: Text(context.l10n.edit)),
                            PopupMenuItem(value: 'delete', child: Text(context.l10n.delete)),
                          ],
                        ),
                      ),
                    ),
                  ),
                const SizedBox(height: 20),
                Row(
                  children: [
                    Text(
                      context.l10n.quickAccessTitle,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const Spacer(),
                    if (_quickAccess.isNotEmpty)
                      Text(
                        '${_quickAccess.length}',
                        style: Theme.of(context).textTheme.bodySmall?.copyWith(
                              color: Theme.of(context).colorScheme.outline,
                            ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                if (_quickAccess.isEmpty)
                  Card(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 16,
                        vertical: 20,
                      ),
                      child: Row(
                        children: [
                          Icon(
                            Icons.bookmark_border_rounded,
                            size: 24,
                            color: Theme.of(context).colorScheme.outline,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Text(
                              context.l10n.quickAccessEmptyHint,
                              style: Theme.of(context)
                                  .textTheme
                                  .bodySmall
                                  ?.copyWith(
                                    color:
                                        Theme.of(context).colorScheme.outline,
                                  ),
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                else
                  ..._quickAccess.map((q) {
                    final isSmb = q.sourceType == 'smb';
                    final isWebDav = q.sourceType == 'webdav';
                    final displayPath = isWebDav
                        ? (q.dirPath.isEmpty ? '/' : '/${q.dirPath}')
                        : isSmb
                            ? '/${q.smbShare ?? ''}${q.dirPath.isEmpty ? '' : '/${q.dirPath}'}'
                            : q.dirPath;
                    final sourceLabel =
                        isWebDav ? 'WebDAV' : (isSmb ? 'SMB' : context.l10n.localTag);
                    return Card(
                      margin: const EdgeInsets.only(bottom: 8),
                      child: ListTile(
                        leading: CircleAvatar(
                          backgroundColor: (Theme.of(context).brightness ==
                                      Brightness.dark
                                  ? const Color(0xFFFFC857)
                                  : const Color(0xFFE09F00))
                              .withValues(alpha: 0.16),
                          child: Icon(
                            isWebDav
                                ? Icons.cloud_outlined
                                : isSmb
                                    ? Icons.folder_shared_rounded
                                    : Icons.folder_rounded,
                            color: Theme.of(context).brightness ==
                                    Brightness.dark
                                ? const Color(0xFFFFC857)
                                : const Color(0xFFD99400),
                          ),
                        ),
                        title: Row(
                          children: [
                            Flexible(
                              child: Text(
                                q.title.isEmpty ? displayPath : q.title,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: Theme.of(context)
                                    .colorScheme
                                    .secondaryContainer,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                sourceLabel,
                                style: const TextStyle(fontSize: 11),
                              ),
                            ),
                          ],
                        ),
                        subtitle: Text(
                          displayPath,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        onTap: () => _openQuickAccess(q),
                        trailing: IconButton(
                          icon: const Icon(Icons.delete_outline_rounded, size: 20),
                          tooltip: context.l10n.quickAccessRemoveTooltip,
                          onPressed: () => _removeQuickAccess(q),
                        ),
                      ),
                    );
                  }),
              ],
            ),
    );
  }
}
