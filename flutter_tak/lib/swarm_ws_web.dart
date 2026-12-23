import 'dart:async';
import 'dart:js_interop';
import 'package:web/web.dart' as web;

/// Cross-platform WebSocket client implementation for Flutter Web.
class SwarmWebSocket {
  final web.WebSocket _socket;
  final StreamController<String> _controller = StreamController<String>.broadcast();
  bool _closed = false;

  SwarmWebSocket._(this._socket);

  static Future<SwarmWebSocket> connect(
    String url, {
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final ws = web.WebSocket(url);
    final wrapper = SwarmWebSocket._(ws);
    final openCompleter = Completer<void>();

    ws.onopen = ((web.Event _) {
      if (!openCompleter.isCompleted) openCompleter.complete();
    }).toJS;

    ws.onerror = ((web.Event _) {
      if (!openCompleter.isCompleted) {
        openCompleter.completeError(StateError('WebSocket connection error: $url'));
      }
      unawaited(wrapper.close());
    }).toJS;

    ws.onclose = ((web.CloseEvent _) {
      if (!openCompleter.isCompleted) {
        openCompleter.completeError(StateError('WebSocket closed before opening: $url'));
      }
      unawaited(wrapper.close());
    }).toJS;

    ws.onmessage = ((web.MessageEvent event) {
      if (wrapper._closed || wrapper._controller.isClosed) return;
      final data = event.data;
      if (data.isA<JSString>()) {
        wrapper._controller.add((data as JSString).toDart);
      }
    }).toJS;

    await openCompleter.future.timeout(timeout);
    return wrapper;
  }

  Stream<String> get messages => _controller.stream;

  void sendText(String text) {
    if (_closed) return;
    try {
      _socket.send(text.toJS);
    } catch (_) {}
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      _socket.close();
    } catch (_) {}
    if (!_controller.isClosed) {
      await _controller.close();
    }
  }
}
