import 'package:shared_preferences/shared_preferences.dart';

class MediaProgress {
  final int positionMs;
  final int durationMs;

  const MediaProgress({required this.positionMs, required this.durationMs});

  String get displayText {
    if (durationMs <= 0) return '--:--';
    final posStr = formatMs(positionMs);
    final durStr = formatMs(durationMs);
    return '$posStr / $durStr';
  }

  static String formatMs(int ms) {
    if (ms <= 0) return '0:00';
    final d = Duration(milliseconds: ms);
    final h = d.inHours;
    final m = d.inMinutes.remainder(60);
    final s = d.inSeconds.remainder(60).toString().padLeft(2, '0');
    if (h > 0) {
      return '$h:${m.toString().padLeft(2, '0')}:$s';
    }
    return '$m:$s';
  }
}


class SavedTrackSelection {
  final String id;
  final String? language;
  final String? title;

  const SavedTrackSelection({
    required this.id,
    this.language,
    this.title,
  });
}

class MediaHistoryService {
  MediaHistoryService._();
  static final MediaHistoryService instance = MediaHistoryService._();

  Future<MediaProgress> getProgress(String cacheKey) async {
    final prefs = await SharedPreferences.getInstance();
    final pos = prefs.getInt('pos_$cacheKey') ?? 0;
    final dur = prefs.getInt('dur_$cacheKey') ?? 0;
    return MediaProgress(positionMs: pos, durationMs: dur);
  }

  Future<void> savePosition(String cacheKey, int positionMs) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('pos_$cacheKey', positionMs);
    await prefs.setInt('last_at_$cacheKey', DateTime.now().millisecondsSinceEpoch);
  }

  Future<String?> getLatestPlayedKey(Iterable<String> cacheKeys) async {
    final prefs = await SharedPreferences.getInstance();
    String? latestKey;
    int latestTs = 0;
    for (final k in cacheKeys) {
      final ts = prefs.getInt('last_at_$k') ?? 0;
      if (ts > latestTs) {
        latestTs = ts;
        latestKey = k;
      }
    }
    return latestKey;
  }

  Future<void> saveDuration(String cacheKey, int durationMs) async {
    if (durationMs <= 0) return;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt('dur_$cacheKey', durationMs);
  }

  Future<void> saveAudioTrack(
    String cacheKey, {
    required String id,
    String? language,
    String? title,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('audio_id_$cacheKey', id);
    if (language != null) {
      await prefs.setString('audio_lang_$cacheKey', language);
    } else {
      await prefs.remove('audio_lang_$cacheKey');
    }
    if (title != null) {
      await prefs.setString('audio_title_$cacheKey', title);
    } else {
      await prefs.remove('audio_title_$cacheKey');
    }
  }

  Future<void> saveSubtitleTrack(
    String cacheKey, {
    required String id,
    String? language,
    String? title,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('sub_id_$cacheKey', id);
    if (language != null) {
      await prefs.setString('sub_lang_$cacheKey', language);
    } else {
      await prefs.remove('sub_lang_$cacheKey');
    }
    if (title != null) {
      await prefs.setString('sub_title_$cacheKey', title);
    } else {
      await prefs.remove('sub_title_$cacheKey');
    }
  }

  Future<SavedTrackSelection?> getAudioTrack(String cacheKey) async {
    final prefs = await SharedPreferences.getInstance();
    final id = prefs.getString('audio_id_$cacheKey');
    if (id == null || id.isEmpty) return null;
    return SavedTrackSelection(
      id: id,
      language: prefs.getString('audio_lang_$cacheKey'),
      title: prefs.getString('audio_title_$cacheKey'),
    );
  }

  Future<SavedTrackSelection?> getSubtitleTrack(String cacheKey) async {
    final prefs = await SharedPreferences.getInstance();
    final id = prefs.getString('sub_id_$cacheKey');
    if (id == null || id.isEmpty) return null;
    return SavedTrackSelection(
      id: id,
      language: prefs.getString('sub_lang_$cacheKey'),
      title: prefs.getString('sub_title_$cacheKey'),
    );
  }
}
