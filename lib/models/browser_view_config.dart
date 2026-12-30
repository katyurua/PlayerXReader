/// 文件浏览器的排序、视图与筛选配置模型（从 `browser_screen.dart` 拆分）。
enum BrowserSortMode { name, size, date }

class BrowserDirSortConfig {
  final BrowserSortMode mode;
  final bool ascending;
  final bool foldersFirst;

  const BrowserDirSortConfig({
    this.mode = BrowserSortMode.name,
    this.ascending = true,
    this.foldersFirst = true,
  });

  BrowserDirSortConfig copyWith({
    BrowserSortMode? mode,
    bool? ascending,
    bool? foldersFirst,
  }) {
    return BrowserDirSortConfig(
      mode: mode ?? this.mode,
      ascending: ascending ?? this.ascending,
      foldersFirst: foldersFirst ?? this.foldersFirst,
    );
  }

  Map<String, dynamic> toJson() => {
        'mode': mode.name,
        'ascending': ascending,
        'foldersFirst': foldersFirst,
      };

  factory BrowserDirSortConfig.fromJson(Map<String, dynamic> json) {
    final modeStr = json['mode'] as String?;
    final mode = BrowserSortMode.values.firstWhere(
      (e) => e.name == modeStr,
      orElse: () => BrowserSortMode.name,
    );
    return BrowserDirSortConfig(
      mode: mode,
      ascending: json['ascending'] as bool? ?? (mode == BrowserSortMode.name),
      foldersFirst: json['foldersFirst'] as bool? ?? true,
    );
  }
}

enum BrowserViewMode { list, grid, bookshelf, album }

enum BrowserTypeFilter { all, folder, video, audio, comic, image }
