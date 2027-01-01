import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../models/smb_server.dart';
import '../models/smb_settings.dart';
import 'app_logger.dart';

/// Owns native libsmb2 server configuration synchronization.
/// Filesystem I/O and FFmpeg AVIO extraction depend on this shared config
/// service rather than depending on each other.
class Smb2NativeConfigService {
  Smb2NativeConfigService._();
  static final Smb2NativeConfigService instance =
      Smb2NativeConfigService._();

  static const MethodChannel _channel = MethodChannel(
    'com.katyurua.playerxreader/smb2_avio',
  );

  int _timeoutSeconds = 30;
  final Map<String, String> _syncedFingerprints = {};
  final Map<String, Future<void>> _syncInFlight = {};

  Future<void> reloadSettings() async {
    final settings = await SmbSettings.load();
    _timeoutSeconds = settings.timeoutSeconds.clamp(5, 120).toInt();
  }

  Future<void> syncServerConfig(SmbServerConfig server) async {
    if (!Platform.isAndroid || server.isWebDav) return;

    final payload = <String, dynamic>{
      'id': server.id,
      'host': server.host,
      'port': server.port,
      'share': server.share,
      'username': server.username,
      'password': server.password,
      'domain': server.domain,
      'timeoutSec': _timeoutSeconds,
    };
    final fingerprint = jsonEncode(payload);
    if (_syncedFingerprints[server.id] == fingerprint) return;

    final pending = _syncInFlight[server.id];
    if (pending != null) {
      try {
        await pending;
      } catch (e) {
        AppLogger.instance.log('SMB2_NATIVE_CONFIG_SERVICE', '捕获异常(L51): $e');
      }
      if (_syncedFingerprints[server.id] == fingerprint) return;
    }

    final syncFuture = () async {
      await _channel.invokeMethod('syncSmbConfigs', {
        'configs': [payload],
      });
      _syncedFingerprints[server.id] = fingerprint;
    }();
    _syncInFlight[server.id] = syncFuture;
    try {
      await syncFuture;
    } catch (error) {
      AppLogger.instance.log(
        'SMB2_CONFIG',
        'native config sync failed (${server.id}): $error',
      );
    } finally {
      if (identical(_syncInFlight[server.id], syncFuture)) {
        _syncInFlight.remove(server.id);
      }
    }
  }

  Future<void> removeServerConfig(String serverId) async {
    if (!Platform.isAndroid || serverId.isEmpty) return;
    _syncedFingerprints.remove(serverId);
    _syncInFlight.remove(serverId);
    try {
      await _channel.invokeMethod('removeServerConfig', {
        'serverId': serverId,
      });
    } catch (error) {
      AppLogger.instance.log(
        'SMB2_CONFIG',
        'remove native config failed ($serverId): $error',
      );
    }
  }

  Future<void> clearServerConfigs() async {
    if (!Platform.isAndroid) return;
    _syncedFingerprints.clear();
    _syncInFlight.clear();
    try {
      await _channel.invokeMethod('clearServerConfigs');
    } catch (error) {
      AppLogger.instance.log('SMB2_CONFIG', 'clear native configs failed: $error');
    }
  }
}
