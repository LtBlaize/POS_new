// lib/core/services/lan_server_service.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:uuid/uuid.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';
import 'package:shelf_web_socket/shelf_web_socket.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/order.dart';
import 'event_bus.dart';
import 'local_db_service.dart';
import 'connectivity_service.dart';
import 'sync_queue_service.dart';

final lanServerServiceProvider = Provider<LanServerService>((ref) {
  final s = LanServerService(ref); // pass ref instead of just localDb
  ref.onDispose(s.stop);
  return s;
});

class LanServerService {
  final Ref _ref; // ← was just LocalDbService
  LocalDbService get _local => _ref.read(localDbServiceProvider);
  static const int port = 8080;

  HttpServer? _server;
  final Set<WebSocketChannel> _clients = {};
  // Injected from outside (see featureManagerProvider in auth_provider.dart)
  // so this core service never imports a feature-layer provider directly.
  // null = unlimited / not yet known.
  int? _maxTerminals;
  int? get maxTerminals => _maxTerminals;

  /// Lowering the cap (e.g. Growth -> Starter) used to leave already-connected
  /// devices attached. Now the newest connections beyond the cap are closed
  /// with the same 4001 code the connect-time check uses. The main POS is
  /// terminal #1, so LAN clients are allowed up to cap - 1.
  set maxTerminals(int? cap) {
    _maxTerminals = cap;
    if (cap == null) return;
    final allowed = cap < 1 ? 0 : cap - 1;
    while (_clients.length > allowed) {
      final extra = _clients.last; // Set keeps insertion order: last = newest
      _clients.remove(extra);
      extra.sink.close(4001, 'Terminal limit reached for your plan');
    }
  }

  LanServerService(this._ref);

  Future<void> start() async {
    if (_server != null) return;

    final router =
        Router()
          ..get('/ping', _ping)
          ..get('/ws', _handleWs) // ← NEW: WebSocket upgrade endpoint
          ..get('/orders/pending', _getPendingOrders)
          ..patch('/orders/<orderId>/status', _updateOrderStatus)
          ..patch(
            '/orders/<orderId>/rounds/<round>/status',
            _updateRoundStatus,
          );

    final handler = Pipeline()
        .addMiddleware(_corsMiddleware())
        .addHandler(router.call);

    _server = await shelf_io.serve(handler, InternetAddress.anyIPv4, port);

    // Listen for new orders on the EventBus and push to all WS clients
    EventBus.instance.on(AppEvents.orderPlaced).listen((event) {
      _broadcast({'type': 'order_placed', 'payload': event.payload});
    });

    // Also push status changes so kitchen sees POS-side updates
    EventBus.instance.on(AppEvents.orderStatusChanged).listen((event) {
      _broadcast({'type': 'order_status_changed', 'payload': event.payload});
    });
  }

  Future<void> stop() async {
    for (final c in _clients) {
      c.sink.close();
    }
    _clients.clear();
    await _server?.close(force: true);
    _server = null;
  }

  bool get isRunning => _server != null;

  /// Number of kitchen/LAN devices currently connected over WebSocket.
  int get connectedClients => _clients.length;

  // Shared secret negotiated at pairing time and stored in SharedPreferences.
  // Kitchen devices read this from the pairing QR code or manual entry.
  static String? _posKey;

  /// Call this once at boot with the key loaded from SharedPreferences.
  static void setPosKey(String key) => _posKey = key;

  /// Returns the current key, generating one if none exists yet.
  static String getPosKey() => _posKey ??= _generateKey();

  static String _generateKey() {
    return const Uuid().v4();
  }

  // ── WebSocket handler ──────────────────────────────────────────────────────
  //
  // FIX: this endpoint previously accepted any connection with no auth
  // check at all — unlike every REST handler below, which validates
  // x-pos-key. webSocketHandler's inner callback doesn't receive the
  // original Request, so the key can't be checked there; instead we wrap
  // the upgrade itself and reject before ever calling into webSocketHandler.
  // WebSocketChannel.connect() (the client) can't set custom headers, so
  // the key travels as a query param on the /ws URL instead — see the
  // matching change in lan_client_service.dart's _wsUrl getter.
  Handler get _handleWs {
    final upgrade = webSocketHandler((WebSocketChannel ws, _) {
      // Main POS device is terminal #1; connected LAN clients are capped
      // at maxTerminals - 1. null = unlimited (Pro).
      final cap = maxTerminals;
      if (cap != null && _clients.length >= cap - 1) {
        ws.sink.close(4001, 'Terminal limit reached for your plan');
        return;
      }
      _clients.add(ws);
      // Remove client when it disconnects
      ws.stream.listen(
        (_) {}, // kitchen doesn't send via WS (uses HTTP PATCH instead)
        onDone: () => _clients.remove(ws),
        onError: (_) => _clients.remove(ws),
        cancelOnError: true,
      );
    });

    return (Request req) {
      final key = req.url.queryParameters['key'];
      if (key == null || key != _posKey) {
        return Response.forbidden(
          jsonEncode({'error': 'unauthorized'}),
          headers: {'content-type': 'application/json'},
        );
      }
      return upgrade(req);
    };
  }

  /// Called by ParkedOrderService to push park/restore events to LAN clients.
  void broadcastParkedOrderEvent(String type, Map<String, dynamic> payload) {
    _broadcast({'type': type, 'payload': payload});
  }

  void _broadcast(Map<String, dynamic> message) {
    if (_clients.isEmpty) return;
    final encoded = jsonEncode(message);
    final dead = <WebSocketChannel>[];
    for (final c in _clients) {
      try {
        c.sink.add(encoded);
      } catch (_) {
        dead.add(c);
      }
    }
    _clients.removeAll(dead);
  }

  // ── REST handlers (unchanged) ──────────────────────────────────────────────

  Response _ping(Request req) {
    // Same auth check as /orders/pending and the status PATCH — a caller
    // that can reach this box but doesn't have the right key should get a
    // distinct 403, not a 200. Previously /ping had no auth at all, so
    // "Test Connection" could report success even with a wrong/blank key,
    // and the real failure only surfaced later as an empty kitchen screen.
    final key = req.headers['x-pos-key'];
    if (key == null || key != _posKey) {
      return Response.forbidden(
        jsonEncode({'error': 'unauthorized'}),
        headers: {'content-type': 'application/json'},
      );
    }
    return Response.ok(
      jsonEncode({'status': 'ok', 'ts': DateTime.now().toIso8601String()}),
      headers: {'content-type': 'application/json'},
    );
  }

  Future<Response> _getPendingOrders(Request req) async {
    final key = req.headers['x-pos-key'];
    if (key == null || key != _posKey) {
      return Response.forbidden(
        '{"error":"unauthorized"}',
        headers: {'content-type': 'application/json'},
      );
    }
    try {
      final businessId = req.url.queryParameters['business_id'] ?? '';
      final orders = await _local.getActiveKitchenOrders(businessId);
      final pending =
          orders
              .where(
                (o) =>
                    o.status == OrderStatus.pending ||
                    o.status == OrderStatus.preparing ||
                    o.status == OrderStatus.ready,
              )
              .toList();

      final json =
          pending
              .map(
                (o) => {
                  'id': o.id,
                  'order_number': o.orderNumber,
                  'table_id': o.tableId,
                  'order_type': o.orderType.value,
                  'customer_name': o.customerName,
                  'status': o.status.value,
                  'created_at': o.createdAt.toIso8601String(),
                  'items':
                      o.items
                          .where((i) => i.hasKitchenWork)
                          .map(
                            (i) => {
                              'product_name': i.product.name,
                              'quantity': i.quantity,
                              'round': i.round,
                              'kitchen_status': i.kitchenStatus,
                              'notes': i.notes,
                              if (i.isPromo) ...{
                                'promo_id': i.promoId,
                                'unit_price': i.effectivePrice,
                                'components': [
                                  for (final c in i.promoComponents!)
                                    {
                                      'product_id': c.productId,
                                      'variant_id': c.variantId,
                                      'product_name': c.productName,
                                      'variant_name': c.variantName,
                                      'quantity': c.quantity, // per unit
                                      'send_to_kitchen': c.sendToKitchen,
                                      'track_inventory': c.trackInventory,
                                    },
                                ],
                              },
                            },
                          )
                          .toList(),
                },
              )
              .toList();

      return Response.ok(
        jsonEncode(json),
        headers: {'content-type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': '$e'}));
    }
  }

  Future<Response> _updateOrderStatus(Request req, String orderId) async {
    // Auth check — reject requests that don't carry the shared secret
    final key = req.headers['x-pos-key'];
    if (key == null || key != _posKey) {
      return Response.forbidden(
        jsonEncode({'error': 'unauthorized'}),
        headers: {'content-type': 'application/json'},
      );
    }
    try {
      final body = jsonDecode(await req.readAsString()) as Map<String, dynamic>;
      final statusStr = body['status'] as String?;
      if (statusStr == null) {
        return Response.badRequest(
          body: jsonEncode({'error': 'status required'}),
        );
      }

      final status = OrderStatusX.fromString(statusStr);

      // 1. Update local DB (same as before)
      await _local.markOrderStatus(orderId, status);

      // 2. FIX: enqueue to Supabase so the status isn't lost when internet returns
      await _ref
          .read(syncQueueServiceProvider)
          .enqueue(
            operation: 'update_order_status',
            tableName: 'orders',
            recordId: orderId,
            payload: {'status': statusStr},
          );

      // 3. If online right now, flush immediately — no need to wait for next reconnect
      if (_ref.read(isOnlineProvider)) {
        _ref.read(syncQueueServiceProvider).flushQueue();
      }

      // 4. Broadcast to other WS clients (same as before)
      _broadcast({
        'type': 'order_status_changed',
        'payload': {'order_id': orderId, 'status': statusStr},
      });

      return Response.ok(
        jsonEncode({'success': true}),
        headers: {'content-type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': '$e'}));
    }
  }

  Future<Response> _updateRoundStatus(
    Request req,
    String orderId,
    String round,
  ) async {
    final key = req.headers['x-pos-key'];
    if (key == null || key != _posKey) {
      return Response.forbidden(
        jsonEncode({'error': 'unauthorized'}),
        headers: {'content-type': 'application/json'},
      );
    }
    try {
      final body = jsonDecode(await req.readAsString()) as Map<String, dynamic>;
      final status = body['status'] as String?;
      final r = int.tryParse(round);
      const valid = {'pending', 'preparing', 'ready', 'served'};
      if (status == null || !valid.contains(status) || r == null) {
        return Response.badRequest(
          body: jsonEncode({'error': 'status and round required'}),
        );
      }
      final derived = await _local.setRoundStatus(orderId, r, status);
      await _ref
          .read(syncQueueServiceProvider)
          .enqueue(
            operation: 'update_round_status',
            tableName: 'order_items',
            recordId: orderId,
            payload: {'order_id': orderId, 'round': r, 'status': status},
          );
      if (_ref.read(isOnlineProvider)) {
        _ref.read(syncQueueServiceProvider).flushQueue();
      }
      _broadcast({
        'type': 'order_status_changed',
        'payload': {'order_id': orderId, 'status': derived},
      });
      return Response.ok(
        jsonEncode({'success': true}),
        headers: {'content-type': 'application/json'},
      );
    } catch (e) {
      return Response.internalServerError(body: jsonEncode({'error': '$e'}));
    }
  }

  Middleware _corsMiddleware() =>
      (Handler handler) => (Request req) async {
        if (req.method == 'OPTIONS') {
          return Response.ok('', headers: _corsHeaders);
        }
        return (await handler(req)).change(headers: _corsHeaders);
      };

  static const _corsHeaders = {
    'Access-Control-Allow-Origin': '*',
    'Access-Control-Allow-Methods': 'GET, POST, PATCH, OPTIONS',
    'Access-Control-Allow-Headers': 'Content-Type, X-POS-Key',
  };
}
