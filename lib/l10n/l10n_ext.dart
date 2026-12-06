import 'package:flutter/widgets.dart';

import '../models/comic_settings.dart';
import '../models/gesture_settings.dart';
import '../models/playback_settings.dart';
import '../services/playlist_controller.dart';
import 'generated/app_localizations.dart';

extension AppL10nContext on BuildContext {
  AppLocalizations get l10n => AppLocalizations.of(this)!;
}

extension ComicVerticalEngineL10n on ComicVerticalEngine {
  String l10nLabel(AppLocalizations l) {
    switch (this) {
      case ComicVerticalEngine.native:
        return l.verticalEngineNative;
      case ComicVerticalEngine.webview:
        return l.verticalEngineWebview;
    }
  }

  String l10nDesc(AppLocalizations l) {
    switch (this) {
      case ComicVerticalEngine.native:
        return l.verticalEngineNativeDesc;
      case ComicVerticalEngine.webview:
        return l.verticalEngineWebviewDesc;
    }
  }
}

extension ComicDownscaleAlgorithmL10n on ComicDownscaleAlgorithm {
  String l10nLabel(AppLocalizations l) {
    switch (this) {
      case ComicDownscaleAlgorithm.nearest:
        return l.downscaleAlgoNearest;
      case ComicDownscaleAlgorithm.linear:
        return l.downscaleAlgoLinear;
      case ComicDownscaleAlgorithm.bicubic:
        return l.downscaleAlgoBicubic;
      case ComicDownscaleAlgorithm.lanczos:
        return l.downscaleAlgoLanczos;
    }
  }

  String l10nDesc(AppLocalizations l) {
    switch (this) {
      case ComicDownscaleAlgorithm.nearest:
        return l.downscaleAlgoNearestDesc;
      case ComicDownscaleAlgorithm.linear:
        return l.downscaleAlgoLinearDesc;
      case ComicDownscaleAlgorithm.bicubic:
        return l.downscaleAlgoBicubicDesc;
      case ComicDownscaleAlgorithm.lanczos:
        return l.downscaleAlgoLanczosDesc;
    }
  }
}

extension ComicDownscaleFormatL10n on ComicDownscaleFormat {
  String l10nLabel(AppLocalizations l) {
    switch (this) {
      case ComicDownscaleFormat.jpeg:
        return l.downscaleFmtJpeg;
      case ComicDownscaleFormat.png:
        return l.downscaleFmtPng;
      case ComicDownscaleFormat.auto:
        return l.downscaleFmtAuto;
    }
  }

  String l10nDesc(AppLocalizations l) {
    switch (this) {
      case ComicDownscaleFormat.jpeg:
        return l.downscaleFmtJpegDesc;
      case ComicDownscaleFormat.png:
        return l.downscaleFmtPngDesc;
      case ComicDownscaleFormat.auto:
        return l.downscaleFmtAutoDesc;
    }
  }
}

extension ComicSharpenFilterL10n on ComicSharpenFilter {
  String l10nLabel(AppLocalizations l) {
    switch (this) {
      case ComicSharpenFilter.standard:
        return l.sharpenStandard;
      case ComicSharpenFilter.strong:
        return l.sharpenStrong;
      case ComicSharpenFilter.detail:
        return l.sharpenDetail;
    }
  }
}

extension SeekPreviewLevelL10n on SeekPreviewLevel {
  String l10nTitle(AppLocalizations l) {
    switch (this) {
      case SeekPreviewLevel.off:
        return l.seekLevelOff;
      case SeekPreviewLevel.conservative:
        return l.seekLevelConservative;
      case SeekPreviewLevel.balanced:
        return l.seekLevelBalanced;
      case SeekPreviewLevel.aggressive:
        return l.seekLevelAggressive;
      case SeekPreviewLevel.test4:
        return l.seekLevelTest4;
      case SeekPreviewLevel.test5:
        return l.seekLevelTest5;
      case SeekPreviewLevel.test6:
        return l.seekLevelTest6;
    }
  }

  String l10nDesc(AppLocalizations l) {
    switch (this) {
      case SeekPreviewLevel.off:
        return l.seekLevelOffDesc;
      case SeekPreviewLevel.conservative:
        return l.seekLevelConservativeDesc;
      case SeekPreviewLevel.balanced:
        return l.seekLevelBalancedDesc;
      case SeekPreviewLevel.aggressive:
        return l.seekLevelAggressiveDesc;
      case SeekPreviewLevel.test4:
        return l.seekLevelTest4Desc;
      case SeekPreviewLevel.test5:
        return l.seekLevelTest5Desc;
      case SeekPreviewLevel.test6:
        return l.seekLevelTest6Desc;
    }
  }
}

extension SeekPreviewQualityL10n on SeekPreviewQuality {
  String l10nTitle(AppLocalizations l) {
    switch (this) {
      case SeekPreviewQuality.accurate:
        return l.seekQualityAccurate;
      case SeekPreviewQuality.balanced:
        return l.seekQualityBalanced;
      case SeekPreviewQuality.performance:
        return l.seekQualityPerformance;
    }
  }

  String l10nDesc(AppLocalizations l) {
    switch (this) {
      case SeekPreviewQuality.accurate:
        return l.seekQualityAccurateDesc;
      case SeekPreviewQuality.balanced:
        return l.seekQualityBalancedDesc;
      case SeekPreviewQuality.performance:
        return l.seekQualityPerformanceDesc;
    }
  }
}

extension PlayLoopModeL10n on PlayLoopMode {
  String l10nLabel(AppLocalizations l) {
    switch (this) {
      case PlayLoopMode.listLoop:
        return l.loopList;
      case PlayLoopMode.singleLoop:
        return l.loopSingle;
      case PlayLoopMode.sequential:
        return l.loopSequential;
      case PlayLoopMode.shuffle:
        return l.loopShuffle;
    }
  }
}

extension GestureActionL10n on GestureAction {
  String l10nLabel(AppLocalizations l) {
    switch (this) {
      case GestureAction.none:
        return l.gestureActNone;
      case GestureAction.toggleControls:
        return l.gestureActToggleControls;
      case GestureAction.playPause:
        return l.gestureActPlayPause;
      case GestureAction.seekBackward10:
        return l.gestureActSeekBack;
      case GestureAction.seekForward10:
        return l.gestureActSeekForward;
      case GestureAction.speed2x:
        return l.gestureActSpeed2x;
      case GestureAction.speed1_5x:
        return l.gestureActSpeed15x;
      case GestureAction.brightness:
        return l.gestureActBrightness;
      case GestureAction.volume:
        return l.gestureActVolume;
      case GestureAction.seekTimeline:
        return l.gestureActSeekDrag;
    }
  }
}

extension SeekPreviewEngineL10n on SeekPreviewEngine {
  String l10nTitle(AppLocalizations l) {
    switch (this) {
      case SeekPreviewEngine.ffmpeg:
        return l.seekEngineFfmpeg;
      case SeekPreviewEngine.nativeRetriever:
        return l.seekEngineNative;
      case SeekPreviewEngine.ffmpegHybrid:
        return l.seekEngineFfmpegHybrid;
      case SeekPreviewEngine.nativeHybrid:
        return l.seekEngineNativeHybrid;
    }
  }

  String l10nDesc(AppLocalizations l) {
    switch (this) {
      case SeekPreviewEngine.ffmpeg:
        return l.seekEngineFfmpegDesc;
      case SeekPreviewEngine.nativeRetriever:
        return l.seekEngineNativeDesc;
      case SeekPreviewEngine.ffmpegHybrid:
        return l.seekEngineFfmpegHybridDesc;
      case SeekPreviewEngine.nativeHybrid:
        return l.seekEngineNativeHybridDesc;
    }
  }
}
