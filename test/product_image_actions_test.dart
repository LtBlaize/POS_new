import 'package:flutter_test/flutter_test.dart';
import 'package:fluxpoint/core/services/product_image_actions.dart';

void main() {
  const base =
      'https://abc.supabase.co/storage/v1/object/public/product-images/';

  test('extracts the object path from a public URL', () {
    expect(objectPathFromUrl('${base}biz-1/prod-1_123.jpg'), 'biz-1/prod-1_123.jpg');
  });

  test('ignores a query string', () {
    expect(objectPathFromUrl('${base}biz-1/p.jpg?v=2'), 'biz-1/p.jpg');
  });

  test('decodes encoded characters', () {
    expect(objectPathFromUrl('${base}biz-1/a%20b.jpg'), 'biz-1/a b.jpg');
  });

  test('returns null for other URLs, empty and null', () {
    expect(objectPathFromUrl(null), isNull);
    expect(objectPathFromUrl(''), isNull);
    expect(objectPathFromUrl('https://example.com/a.jpg'), isNull);
    expect(objectPathFromUrl(base), isNull);
  });
}