import 'dart:async';
import 'package:http/http.dart' as http;

enum TorBootstrapState {
  stopped,
  starting,
  bootstrapping,
  ready,
  error,
}

/// Web stub: raw Tor processes & SOCKS5 TCP sockets are not supported inside browsers.
class TorOnionEngine {
  TorOnionEngine({
    String? torBinaryOverride,
    int? socksPortOverride,
    int? controlPortOverride,
    int? httpTunnelPortOverride,
  });

  TorBootstrapState get state => TorBootstrapState.stopped;
  int get bootstrapPercent => 0;
  int get socksPort => 0;
  int get controlPort => 0;
  int get httpTunnelPort => 0;
  http.Client? createTorHttpClient() => null;
  String? get localOnionHost => null;
  int? get localVirtualPort => null;
  String? get localOnionEndpoint => null;
  String? get lastPrivateKey => null;
  String? get lastError => 'Tor .onion mode requires Windows or Android.';
  String get statusSummary => lastError!;
  bool get isSupported => false;
  bool get isReady => false;

  Stream<String> get onStatusChanged => const Stream<String>.empty();

  Future<bool> start({
    required int targetLocalTcpPort,
    int virtualPort = 8889,
    String? savedPrivateKey,
    String? dataDirTag,
  }) async =>
      false;

  Future<void> stop() async {}

  Future<void> dispose() async {}
}
