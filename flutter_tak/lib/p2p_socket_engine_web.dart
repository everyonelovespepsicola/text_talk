import 'dart:async';

enum SocketConnectionType {
  localWifiSocket,
  cloudRelay,
}

/// Web implementation of P2pSocketEngine using cloud relay signaling only.
class P2pSocketEngine {
  static const int udpPort = 8888;
  static const int tcpPort = 8889;

  final StreamController<String> _statusController = StreamController<String>.broadcast();
  final StreamController<Map<String, dynamic>> _messageController = StreamController<Map<String, dynamic>>.broadcast();
  bool _disposed = false;

  SocketConnectionType get connectionType => SocketConnectionType.cloudRelay;
  bool get isDirectConnected => false;
  int get boundTcpPort => tcpPort;
  int get activePeerCount => 0;
  bool isOnionTargetConnected(String targetKey) => false;
  Set<String> get connectedLanClientIds => const <String>{};

  String get connectionStatusText => "🌐 E2EE CLOUD RELAY";

  Stream<String> get onStatusChanged => _statusController.stream;
  Stream<Map<String, dynamic>> get onP2pMessage => _messageController.stream;

  Future<String?> discoverPublicNatCandidate() async => null;

  List<String> getLocalCandidates() => const [];

  Future<bool> connectToPeerIp(
    String peerIp, [
    int port = tcpPort,
    bool allowSelf = false,
  ]) async =>
      false;

  Future<bool> connectToOnionPeer(
    String onionHost,
    int peerPort, {
    required int socksPort,
    String socksHost = '127.0.0.1',
    Duration timeout = const Duration(seconds: 40),
  }) async =>
      false;

  Future<void> initSession(
    String roomPin,
    String myHandle, {
    String? clientId,
    int? tcpPortOverride,
    int? udpPortOverride,
    bool enableBroadcast = true,
    bool enableStunProbe = true,
    bool loopbackOnly = false,
  }) async {}

  Future<bool> sendSocketData(Map<String, dynamic> packetDict) async => false;

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _statusController.close();
    _messageController.close();
  }
}
