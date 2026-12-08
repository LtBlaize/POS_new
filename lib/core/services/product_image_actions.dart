// lib/core/services/product_image_actions.dart
//
// Removing a product photo for good: clears image_url (local row and
// Supabase), deletes the file saved on this device, and deletes the file in
// the cloud bucket. If Supabase cannot be reached, the cloud part is queued
// as a remove_product_image operation so it still happens later.

import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/auth/auth_provider.dart';
import 'image_storage_service.dart';
import 'local_db_service.dart';
import 'sync_queue_service.dart';

const _bucketMarker = '/product-images/';

/// "https://x.supabase.co/storage/v1/object/public/product-images/biz/p_1.jpg"
/// -> "biz/p_1.jpg". Returns null for anything that is not a bucket URL.
@visibleForTesting
String? objectPathFromUrl(String? url) {
  if (url == null || url.isEmpty) return null;
  final i = url.indexOf(_bucketMarker);
  if (i < 0) return null;
  final rest = url.substring(i + _bucketMarker.length).split('?').first;
  if (rest.isEmpty) return null;
  return Uri.decodeComponent(rest);
}

Future<void> removeProductImage(WidgetRef ref, String productId) async {
  final local = ref.read(localDbServiceProvider);
  final d = await local.db;
  final rows = await d.query(
    'products',
    columns: ['image_url', 'local_image_path'],
    where: 'id = ?',
    whereArgs: [productId],
    limit: 1,
  );
  final row = rows.isEmpty ? null : rows.first;
  final localPath = row?['local_image_path'] as String?;
  final objectPath = objectPathFromUrl(row?['image_url'] as String?);

  // 1. This device: clear the columns and delete the file.
  await d.update(
    'products',
    {'image_url': null, 'local_image_path': null},
    where: 'id = ?',
    whereArgs: [productId],
  );
  if (localPath != null && localPath.isNotEmpty) {
    try {
      final file = File(localPath);
      if (await file.exists()) await file.delete();
    } catch (e) {
      debugPrint('[ProductImage] could not delete local file: $e');
    }
  }

  // 2. Cloud: try now so a refresh cannot bring the old URL back.
  var cloudDone = false;
  try {
    final client = ref.read(supabaseClientProvider);
    await Future<void>(() async {
      await client.from('products').update({'image_url': null}).eq('id', productId);
    }).timeout(const Duration(seconds: 8));
    cloudDone = true;
  } catch (e) {
    debugPrint('[ProductImage] cloud clear failed, queuing: $e');
  }

  if (cloudDone) {
    if (objectPath != null) {
      try {
        await ref.read(imageStorageServiceProvider).delete(objectPath);
      } catch (e) {
        debugPrint('[ProductImage] cloud file not deleted: $e');
      }
    }
    return;
  }

  await ref.read(syncQueueServiceProvider).enqueue(
    operation: 'remove_product_image',
    tableName: 'products',
    recordId: productId,
    payload: {'object_path': objectPath},
  );
}