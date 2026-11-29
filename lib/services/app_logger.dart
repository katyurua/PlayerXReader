import 'dart:collection';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class AppLogger {
  AppLogger._();
  static final AppLogger instance = AppLogger._();

  static const _prefsKey = 'debug_logging_enabled_v1';
  static const int _maxLines = 2000;

  bool _enabled = false;
  bool get enabled => _enabled;

  final ListQueue<String> _lines = ListQueue<String>(_maxLines);

  Future<void> init() async {
    final prefs = await SharedPreferences.getInstance();
    _enabled = prefs.getBool(_prefsKey) ?? false;
  }

  Future<void> setEnabled(bool value) async {
    _enabled = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_prefsKey, value);
    if (value) {
      log('LOG', '调试日志已开启');
    }
  }

  void log(String tag, String message) {
    if (!_enabled) return;
    final now = DateTime.now();
    final ts =
        '${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}:${now.second.toString().padLeft(2, '0')}.${now.millisecond.toString().padLeft(3, '0')}';
    final line = '[$ts] [$tag] $message';
    if (_lines.length >= _maxLines) {
      _lines.removeFirst();
    }
    _lines.addLast(line);
  }

  List<String> get lines => _lines.toList(growable: false);
  String get fullText => _lines.join('\n');

  void clear() {
    _lines.clear();
  }

  Future<String> exportToTxtFile() async {
    final now = DateTime.now();
    final stamp =
        '${now.year}${now.month.toString().padLeft(2, '0')}${now.day.toString().padLeft(2, '0')}_${now.hour.toString().padLeft(2, '0')}${now.minute.toString().padLeft(2, '0')}${now.second.toString().padLeft(2, '0')}';
    final fileName = 'smb_player_log_$stamp.txt';
    final content = _lines.isEmpty ? '(当前无日志记录)' : fullText;

    // Prefer Android public Download folder if writable; fallback to app external/temp dir.
    if (Platform.isAndroid) {
      try {
        final dlDir = Directory('/storage/emulated/0/Download');
        if (await dlDir.exists()) {
          final f = File(p.join(dlDir.path, fileName));
          await f.writeAsString(content);
          return f.path;
        }
      } catch (_) {}
      try {
        final ext = await getExternalStorageDirectory();
        if (ext != null) {
          final f = File(p.join(ext.path, fileName));
          await f.writeAsString(content);
          return f.path;
        }
      } catch (_) {}
    }

    final tmp = await getTemporaryDirectory();
    final f = File(p.join(tmp.path, fileName));
    await f.writeAsString(content);
    return f.path;
  }
}
