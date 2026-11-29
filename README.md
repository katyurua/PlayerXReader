# SMB Video Player (Flutter + media_kit + dart_smb2)

轻量级安卓视频播放器，内置本地与 **SMB 2.0 / 3.0 / 3.1.1** 文件浏览器、视频缩略图缓存及基于 **mpv (`media_kit`)** 的播放器。

## 核心技术栈
- **播放器**: `media_kit` + `media_kit_video` + `media_kit_libs_video`（基于 libmpv，硬解/软解、音轨字幕切换、倍速播放、断点续播）
- **SMB 3.0**: `dart_smb2`（基于 libsmb2 + OpenSSL AES-GCM，支持 SMB2/3/3.1.1 加密及多 Isolate 连接池）
- **流式代理**: 内置本地 Loopback HTTP Range 代理（`SmbStreamProxy`），支持视频边下边播与任意拖动进度条，无需下载整部视频
- **视频缩略图**: `fc_native_video_thumbnail`（调用 Android 原生 `MediaMetadataRetriever` 提取缩略图并做内存 + 磁盘缓存）

## 如何构建 APK

### 方式一：本地构建
确保已安装 Flutter SDK（建议 >= 3.38）与 Android SDK（API 35）：
```bash
flutter pub get
flutter build apk --release --split-per-abi --android-skip-build-dependency-validation
```
生成的 APK 位于 `build/app/outputs/flutter-apk/`（真机通常安装 `app-arm64-v8a-release.apk`）。

### 方式二：GitHub Actions 自动构建（无需本地环境）
项目已包含 `.github/workflows/build_apk.yml`：
1. 将本文件夹推送到 GitHub 仓库的 `main` 分支。
2. 在 GitHub 仓库 **Actions** 页面等待构建完成，即可直接下载 `smb-video-player-apk` 压缩包中的 APK 安装。
