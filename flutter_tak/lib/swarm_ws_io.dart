import 'dart:async';
import 'dart:io';

/// Cross-platform WebSocket client implementation for IO platforms (Windows, Android, iOS, Linux, macOS).
class SwarmWebSocket {
  final WebSocket _socket;
  final StreamController<String> _controller = StreamController<String>.broadcast();
  bool _closed = false;

  SwarmWebSocket._(this._socket) {
    _socket.pingInterval = const Duration(seconds: 25);
    _socket.listen(
      (data) {
        if (_closed || _controller.isClosed) return;
        if (data is String) {
          _controller.add(data);
        } else if (data is List<int>) {
          _controller.add(String.fromCharCodes(data));
        }
      },
      onError: (_) {
        unawaited(close());
      },
      onDone: () {
        unawaited(close());
      },
      cancelOnError: true,
    );
  }

  static Future<SwarmWebSocket> connect(
    String url, {
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final socket = await WebSocket.connect(url).timeout(timeout);
    return SwarmWebSocket._(socket);
  }

  Stream<String> get messages => _controller.stream;

  void sendText(String text) {
    if (_closed) return;
    try {
      _socket.add(text);
    } catch (_) {}
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await _socket.close();
    } catch (_) {}
    if (!_controller.isClosed) {
      await _controller.close();
    }
  }
}
