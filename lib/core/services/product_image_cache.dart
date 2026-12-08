// lib/core/services/product_image_cache.dart
//
// Downloads a cloud image once and keeps it on disk, so product photos show
// offline and are never fetched twice. The file name comes from a hash of the
// URL: a new URL is a new file, so a replaced photo can never show as a stale
// copy, and no database column is needed.

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class ProductImageCache {
  ProductImageCache._();

  static const _maxBytes = 2 * 1024 * 1024;
  static const _timeout = Duration(seconds: 8);
  static const _retryAfter = Duration(seconds: 60);

  /// Where cached files live. Replaced in tests.
  @visibleForTesting
  static Future<Directory> Function() directoryProvider = _defaultDirectory;

  /// How a URL is downloaded. Replaced in tests.
  @visibleForTesting
  static Future<http.Response> Function(Uri uri) fetcher = http.get;

  static final Map<String, Future<File?>> _inflight = {};
  static final Map<String, DateTime> _failedAt = {};
  static Directory? _directory;

  static Future<Directory> _defaultDirectory() async {
    final docs = await getApplicationDocumentsDirectory();
    return Directory(p.join(docs.path, 'image_cache'));
  }

  static Future<Directory> _ensureDirectory() async {
    final cached = _directory;
    if (cached != null) return cached;
    final dir = await directoryProvider();
    if (!await dir.exists()) await dir.create(recursive: true);
    _directory = dir;
    return dir;
  }

  /// 16 hex characters from two 32-bit hashes of the URL, plus .jpg.
  @visibleForTesting
  static String fileNameFor(String url) {
    var a = 0x811c9dc5;
    var b = 0x2f0b4d1d;
    for (final c in url.codeUnits) {
      a = ((a ^ c) * 0x01000193) & 0xFFFFFFFF;
      b = (((b + c) * 0x85ebca6b) ^ (b >> 13)) & 0xFFFFFFFF;
    }
    return '${a.toRadixString(16).padLeft(8, '0')}'
        '${b.toRadixString(16).padLeft(8, '0')}.jpg';
  }

  /// Returns the cached file for [url], downloading it first if needed.
  /// Returns null when there is no URL, the device is offline, or the
  /// download failed. Callers asking for the same URL share one download.
  static Future<File?> fileForUrl(String? url) {
    if (url == null || url.trim().isEmpty) return Future.value(null);
    final key = url.trim();
    final running = _inflight[key];
    if (running != null) return running;
    final future = _load(key).whenComplete(() {
      // A block body on purpose: an arrow body would return the Future
      // from remove(), and whenComplete would then wait on itself forever.
      _inflight.remove(key);
    });
    _inflight[key] = future;
    return future;
  }

  /// Call when the device comes back online so failed URLs are tried again.
  static void forgetFailures() => _failedAt.clear();

  static Future<File?> _load(String url) async {
    try {
      final dir = await _ensureDirectory();
      final file = File(p.join(dir.path, fileNameFor(url)));
      if (await file.exists() && await file.length() > 0) return file;

      final failed = _failedAt[url];
      if (failed != null && DateTime.now().difference(failed) < _retryAfter) {
        return null;
      }

      final uri = Uri.tryParse(url);
      if (uri == null || !(uri.isScheme('http') || uri.isScheme('https'))) {
        return null;
      }

      final res = await fetcher(uri).timeout(_timeout);
      final bytes = res.bodyBytes;
      if (res.statusCode != 200 || bytes.isEmpty || bytes.length > _maxBytes) {
        _failedAt[url] = DateTime.now();
        return null;
      }

      // Write to a temp name first so a half-written file is never shown.
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsBytes(bytes, flush: true);
      if (await file.exists()) await file.delete();
      await tmp.rename(file.path);
      _failedAt.remove(url);
      return file;
    } catch (e) {
      _failedAt[url] = DateTime.now();
      debugPrint('[ProductImageCache] download failed: $e');
      return null;
    }
  }

  @visibleForTesting
  static void resetForTests() {
    _inflight.clear();
    _failedAt.clear();
    _directory = null;
    directoryProvider = _defaultDirectory;
    fetcher = http.get;
  }
}