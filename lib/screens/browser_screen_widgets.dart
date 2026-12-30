part of 'browser_screen.dart';

extension _BrowserScreenWidgets on _BrowserScreenState {
  Widget _buildFilterBar() {
    if (!_searchOpen && _typeFilter == _TypeFilter.all && _searchQuery.isEmpty) {
      return const SizedBox.shrink();
    }
    const labels = [
      (_TypeFilter.all, '全部'),
      (_TypeFilter.folder, '文件夹'),
      (_TypeFilter.video, '视频'),
      (_TypeFilter.audio, '音频'),
      (_TypeFilter.comic, '漫画'),
      (_TypeFilter.image, '图片'),
    ];
    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerHighest.withValues(alpha: 0.35),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (_searchOpen)
              TextField(
                controller: _searchCtrl,
                autofocus: true,
                onChanged: (v) => _setState(() => _searchQuery = v),
                decoration: InputDecoration(
                  hintText: '筛选当前目录文件名…',
                  isDense: true,
                  prefixIcon: const Icon(Icons.search_rounded, size: 18),
                  suffixIcon: _searchQuery.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.close_rounded, size: 18),
                          onPressed: () {
                            _searchCtrl.clear();
                            _setState(() => _searchQuery = '');
                          },
                        ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
              ),
            const SizedBox(height: 6),
            SizedBox(
              height: 32,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                itemCount: labels.length,
                separatorBuilder: (_, __) => const SizedBox(width: 6),
                itemBuilder: (_, i) {
                  final entry = labels[i];
                  final selected = _typeFilter == entry.$1;
                  return ChoiceChip(
                    label: Text(entry.$2, style: const TextStyle(fontSize: 12)),
                    selected: selected,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) => _setState(() => _typeFilter = entry.$1),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.error_outline, size: 48, color: Colors.redAccent),
              const SizedBox(height: 12),
              Text(_error!, textAlign: TextAlign.center),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: () => _loadDirectory(),
                child: const Text('重试'),
              ),
            ],
          ),
        ),
      );
    }
    if (_items.isEmpty) {
      return RefreshIndicator(
        onRefresh: () => _loadDirectory(isRefresh: true),
        child: ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          children: const [
            SizedBox(height: 160),
            Center(child: Text('当前目录为空')),
          ],
        ),
      );
    }

    final activeCtrl = _scrollController;
    final displayItems = _displayItems;
    if (displayItems.isEmpty) {
      return Center(
        child: Text('当前筛选条件下没有匹配项'),
      );
    }

    return RefreshIndicator(
      onRefresh: () => _loadDirectory(isRefresh: true),
      child: Scrollbar(
        controller: activeCtrl,
        thumbVisibility: false,
        trackVisibility: false,
        interactive: true,
        thickness: 6,
        radius: const Radius.circular(6),
        child: _viewMode == _ViewMode.album
          ? ListView.separated(
              controller: activeCtrl,
              physics: const AlwaysScrollableScrollPhysics(),
              itemCount: displayItems.length,
              separatorBuilder: (_, __) => const Divider(height: 1),
              itemBuilder: (_, i) => BrowserListItemTile(
                item: displayItems[i],
                refreshNonce: _refreshNonce,
                isHighlighted: _isItemHighlighted(displayItems[i]),
                browserSettings: _browserSettings,
                albumMode: true,
                folderKey: _folderKeyForItem(displayItems[i]),
                onTap: () => _openItem(displayItems[i]),
                onLongPress: () => _onItemLongPress(displayItems[i]),
              ),
            )
          : _viewMode == _ViewMode.bookshelf
              ? GridView.builder(
              controller: activeCtrl,
              physics: const AlwaysScrollableScrollPhysics(),
              padding: const EdgeInsets.all(8),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: 3,
                crossAxisSpacing: 8,
                mainAxisSpacing: 8,
                childAspectRatio: 0.54,
              ),
              itemCount: displayItems.length,
              itemBuilder: (_, i) => BrowserGridItemCard(
                item: displayItems[i],
                refreshNonce: _refreshNonce,
                isHighlighted: _isItemHighlighted(displayItems[i]),
                isBookshelf: true,
                folderKey: _folderKeyForItem(displayItems[i]),
                onTap: () => _openItem(displayItems[i]),
                onLongPress: () => _onItemLongPress(displayItems[i]),
              ),
            )
          : _viewMode == _ViewMode.grid
              ? GridView.builder(
                  controller: activeCtrl,
                  physics: const AlwaysScrollableScrollPhysics(),
                  padding: const EdgeInsets.all(8),
                  gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                    crossAxisCount: 2,
                    crossAxisSpacing: 8,
                    mainAxisSpacing: 8,
                    childAspectRatio: 1.02,
                  ),
                  itemCount: displayItems.length,
                  itemBuilder: (_, i) => BrowserGridItemCard(
                    item: displayItems[i],
                    refreshNonce: _refreshNonce,
                    isHighlighted: _isItemHighlighted(displayItems[i]),
                    isBookshelf: false,
                    folderKey: _folderKeyForItem(displayItems[i]),
                    onTap: () => _openItem(displayItems[i]),
                    onLongPress: () => _onItemLongPress(displayItems[i]),
                  ),
                )
              : ListView.separated(
                  controller: activeCtrl,
                  physics: const AlwaysScrollableScrollPhysics(),
                  itemCount: displayItems.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (_, i) => BrowserListItemTile(
                    item: displayItems[i],
                    refreshNonce: _refreshNonce,
                    isHighlighted: _isItemHighlighted(displayItems[i]),
                    browserSettings: _browserSettings,
                    folderKey: _folderKeyForItem(displayItems[i]),
                    onTap: () => _openItem(displayItems[i]),
                    onLongPress: () => _onItemLongPress(displayItems[i]),
                  ),
                ),
      ),
    );
  }
}
