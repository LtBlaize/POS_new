// lib/core/services/sync_conflict_exception.dart
//
// Own file so samgyup_sync_ops.dart can throw it without importing
// sync_queue_service.dart (which imports samgyup_sync_ops.dart).
// sync_queue_service.dart re-exports it, so existing imports keep working.

/// Thrown when an offline edit loses a server-side version check. The queue
/// dead-letters it so the user sees it in Settings instead of it overwriting
/// newer server data.
class SyncConflictException implements Exception {
  final String message;
  const SyncConflictException(this.message);

  @override
  String toString() => 'SyncConflictException: $message';
}