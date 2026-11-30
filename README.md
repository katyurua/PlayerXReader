# PlayerXReader (Flutter + media_kit + SMB / WebDAV)

轻量级安卓多媒体与漫画播放器，支持 **SMB 2.0 / 3.0 / 3.1.1**、**WebDAV (HTTP/HTTPS)** 与本地存储浏览，内置流式 HTTP Range 代理、视频与漫画缩略图缓存、流式 CBZ/ZIP 漫画阅读器以及基于 **libmpv (`media_kit`)** 的高清视频播放器。

## 核心功能

### 1. 网络存储与文件浏览器
- **多协议支持**：
  - **SMB 3.0 (`dart_smb2`)**：支持 SMB 2.0 / 3.0 / 3.1.1、AES-GCM 传输加密（Seal）、多 Worker 连接池，共享名留空时自动列出共享目录。
  - **WebDAV (`WebDavService`)**：支持 HTTP / HTTPS（可选允许自签名证书）、Basic 认证、基础路径与完整 URL 自动解析。
  - **本地存储**：支持浏览 Android 设备本地媒体与压缩包文件。
- **智能排序与视图**：
  - 支持列表、双列网格、三列书架视图切换。
  - 每个目录独立记忆排序配置：按**名称 / 大小 / 修改日期**排序，支持**升序 / 降序**切换与**文件夹始终置顶**勾选项。
  - 列表大小行右侧同步显示文件修改日期（`YYYY-MM-DD HH:mm`）。
- **高亮与历史入口**：
  - **最近播放定位高亮**：在当前目录高亮最近播放过的视频，并在全路径所有祖先文件夹（不含顶级根目录）自动高亮最近一次播放的文件所在路径。
  - **首页快捷记录**：提供**最近播放**与**最近访问**（仅记录实际播放媒体所在的目录）入口，支持点击直达/续播、单条删除与多选批量删除。
- **系统隐藏目录过滤**：自动过滤 Windows 与 NAS 默认隐藏的系统目录（如 `$RECYCLE.BIN`、`System Volume Information`、`@eaDir`、`#recycle` 等）。

### 2. 视频播放器 (`media_kit` / libmpv)
- **解码与倍速**：支持 Android `MediaCodec` 硬解与软解一键无缝切换并自动记忆；提供 `0.5x ~ 8.0x` 11 档倍速与高倍速分级跳帧优化。
- **音轨与字幕**：双栏独立滚动音轨/字幕选择面板，支持单视频轨道记忆以及兼容 MKVToolNix / ISO-639 的全局首选音轨与字幕语言自动匹配。
- **手势与状态记忆**：支持左右滑动快进退（带防误触阈值与拖动自动暂停/恢复）、上下滑动调节亮度与音量、长按倍速及下滑锁定倍速，并自动记忆横屏/竖屏状态与断点续播进度。

### 3. 流式漫画阅读器 (`.cbz` / `.zip`)
- 无需下载整包，通过 HTTP Range / SMB Range 流式读取 ZIP 中央目录并按页按需解码，支持单页/双页/条漫阅读模式、预加载缓存与页码记忆。

### 4. 三层本地持久化架构
1. **加密存储 (`flutter_secure_storage`)**：安全保存 SMB / WebDAV 服务器配置与凭据。
2. **SQLite (`sqflite`)**：存储媒体播放进度与音轨字幕记忆、最近访问目录、漫画阅读进度、压缩包元数据与键值配置。
3. **文件缓存**：独立管理视频与漫画缩略图磁盘缓存（支持长路径哈希命名与队列尾部重试）、漫画分页缓存以及运行日志导出。

## 核心技术栈
- **播放器**: `media_kit` + `media_kit_video` + `media_kit_libs_video` (libmpv)
- **网络协议**: `dart_smb2` (SMB2/3/3.1.1) + 内置 `WebDavService` (`dart:io` `HttpClient`) + `SmbStreamProxy` (本地 Loopback HTTP Range 代理)
- **缩略图与媒体提取**: `ffmpeg_kit_flutter_new` (FFmpeg 8.1) + `fc_native_video_thumbnail`
- **持久化存储**: `sqflite` + `flutter_secure_storage`
- **压缩与图像处理**: `archive` + `image`

## 项目结构 (`lib/`)
- `models/`: 数据模型与设置项（`smb_server.dart`、`browser_item.dart`、`playback_settings.dart`、`gesture_settings.dart`、`comic_settings.dart`、`browser_settings.dart`、`smb_settings.dart`）
- `services/`: 核心服务层（`remote_server_repository.dart`、`smb_service.dart`、`webdav_service.dart`、`smb_stream_proxy.dart`、`thumbnail_service.dart`、`streaming_zip_reader.dart`、`media_history_service.dart`、`app_database.dart`、`secure_storage_service.dart`、`app_logger.dart`）
- `screens/`: 主页、文件浏览器、播放器、漫画阅读器、最近历史页及 `settings/` 各设置子页面
- `widgets/`: 独立复用组件（`server_edit_dialog.dart`、`browser_item_cards.dart`、`player_sheets.dart`）
- `utils/`: 通用工具（`cache_key_utils.dart`）

## 如何构建 APK

### 方式一：本地构建
确保已安装 Flutter SDK（建议 >= 3.38）与 Android SDK：
```bash
flutter pub get
flutter build apk --release --split-per-abi
```
生成的 APK 位于 `build/app/outputs/flutter-apk/`（真机通常安装 `app-arm64-v8a-release.apk`）。

### 方式二：GitHub Actions 自动构建（无需本地环境）
项目已包含 `.github/workflows/build_apk.yml`：
1. 将代码推送到 GitHub 仓库的 `main` 分支。
2. 在 GitHub 仓库 **Actions** 页面等待构建完成，即可直接下载产物中的 APK 安装。
