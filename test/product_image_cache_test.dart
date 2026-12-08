import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:fluxpoint/core/services/product_image_cache.dart';

void main() {
  late Directory dir;
  late int fetchCount;

  setUp(() async {
    ProductImageCache.resetForTests();
    dir = await Directory.systemTemp.createTemp('product_image_cache_test');
    fetchCount = 0;
    ProductImageCache.directoryProvider = () async => dir;
    ProductImageCache.fetcher = (uri) async {
      fetchCount++;
      return http.Response.bytes([1, 2, 3, 4], 200);
    };
  });

  tearDown(() async {
    ProductImageCache.resetForTests();
    if (await dir.exists()) await dir.delete(recursive: true);
  });

  test('downloads once and reuses the file', () async {
    final first = await ProductImageCache.fileForUrl('https://x.test/a.jpg');
    final second = await ProductImageCache.fileForUrl('https://x.test/a.jpg');

    expect(first, isNotNull);
    expect(await first!.readAsBytes(), [1, 2, 3, 4]);
    expect(second!.path, first.path);
    expect(fetchCount, 1);
  });

  test('different URLs get different files', () async {
    final a = await ProductImageCache.fileForUrl('https://x.test/a.jpg');
    final b = await ProductImageCache.fileForUrl('https://x.test/a.jpg?v=2');

    expect(a!.path, isNot(b!.path));
    expect(fetchCount, 2);
  });

  test('callers asking at the same time share one download', () async {
    final results = await Future.wait([
      ProductImageCache.fileForUrl('https://x.test/a.jpg'),
      ProductImageCache.fileForUrl('https://x.test/a.jpg'),
    ]);

    expect(results[0]!.path, results[1]!.path);
    expect(fetchCount, 1);
  });

  test('a failed download returns null and is not retried straight away',
      () async {
    ProductImageCache.fetcher = (uri) async {
      fetchCount++;
      throw const SocketException('offline');
    };

    expect(await ProductImageCache.fileForUrl('https://x.test/a.jpg'), isNull);
    expect(await ProductImageCache.fileForUrl('https://x.test/a.jpg'), isNull);
    expect(fetchCount, 1);
  });

  test('forgetFailures allows a retry', () async {
    var online = false;
    ProductImageCache.fetcher = (uri) async {
      fetchCount++;
      if (!online) throw const SocketException('offline');
      return http.Response.bytes([9, 9], 200);
    };

    expect(await ProductImageCache.fileForUrl('https://x.test/a.jpg'), isNull);

    online = true;
    ProductImageCache.forgetFailures();
    final file = await ProductImageCache.fileForUrl('https://x.test/a.jpg');

    expect(file, isNotNull);
    expect(fetchCount, 2);
  });

  test('a non-200 answer returns null and leaves no file behind', () async {
    ProductImageCache.fetcher = (uri) async {
      fetchCount++;
      return http.Response.bytes([1], 404);
    };

    expect(await ProductImageCache.fileForUrl('https://x.test/a.jpg'), isNull);
    expect(dir.listSync(), isEmpty);
  });

  test('empty and non-http URLs return null without any download', () async {
    expect(await ProductImageCache.fileForUrl(null), isNull);
    expect(await ProductImageCache.fileForUrl(''), isNull);
    expect(await ProductImageCache.fileForUrl('   '), isNull);
    expect(await ProductImageCache.fileForUrl('file:///etc/passwd'), isNull);
    expect(await ProductImageCache.fileForUrl('ftp://x.test/a.jpg'), isNull);
    expect(fetchCount, 0);
  });

  test('file names depend only on the URL', () {
    final a = ProductImageCache.fileNameFor('https://x.test/a.jpg');

    expect(ProductImageCache.fileNameFor('https://x.test/a.jpg'), a);
    expect(ProductImageCache.fileNameFor('https://x.test/b.jpg'), isNot(a));
    expect(a, endsWith('.jpg'));
    expect(a.length, 20);
  });
}