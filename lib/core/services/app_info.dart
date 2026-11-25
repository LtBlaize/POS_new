import 'package:flutter/foundation.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

/// Build and device identity stamped on every order (FP-072).
/// Never throws: stamping must not be able to block a sale.
class AppInfo {
  AppInfo._();
  static String? _version;
  static String? _deviceId;

  static Future<String> version() async {
    if (_version != null) return _version!;
    try {
      final info = await PackageInfo.fromPlatform();
      _version = '${info.version}+${info.buildNumber}';
    } catch (e) {
      debugPrint('[AppInfo] version lookup failed: $e');
      _version = 'unknown';
    }
    return _version!;
  }

  /// Same SharedPreferences key the staff session and shifts already use.
  static Future<String?> deviceId() async {
    if (_deviceId != null) return _deviceId;
    try {
      final prefs = await SharedPreferences.getInstance();
      var id = prefs.getString('device_id');
      if (id == null) {
        id = const Uuid().v4();
        await prefs.setString('device_id', id);
      }
      _deviceId = id;
    } catch (e) {
      debugPrint('[AppInfo] device id lookup failed: $e');
    }
    return _deviceId;
  }

  static Future<Map<String, dynamic>> orderStamp() async {
    final v = await version();
    final d = await deviceId();
    return {'app_version': v, if (d != null) 'device_id': d};
  }
}