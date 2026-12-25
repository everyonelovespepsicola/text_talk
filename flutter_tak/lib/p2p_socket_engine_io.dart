import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'chat_logic.dart';
import 'tor_onion_engine_io.dart';

enum SocketConnectionType {
  localWifiSocket,
  cloudRelay,
}

class P2pSocketEngine {
  static const int udpPort = 8888;
  static const int tcpPort = 8889;

  RawDatagramSocket? _udpSocket;
  ServerSocket? _tcpServer;
  final List<Socket> _activePeerSockets = [];
  final Map<Socket, String> _socketToClientId = {};
  final Map<Socket, StreamSubscription<Uint8List>> _socketSubscriptions = {};
  final Map<String, Socket> _connectedOnionTargets = {};
  Timer? _beaconTimer;

  String? _myLocalIp;
  final Set<String> _allLocalIps = {};
  String _activeRoomPin = "";
  String _myHandle = "";
  String _myClientId = "";
  int _boundTcpPort = tcpPort;
  int _configuredUdpPort = udpPort;
  bool _loopbackOnlyMode = false;
  bool _disposed = false;

  SocketConnectionType _connectionType = SocketConnectionType.cloudRelay;

  final StreamController<String> _statusController = StreamController<String>.broadcast();
  final StreamController<Map<String, dynamic>> _messageController = StreamController<Map<String, dynamic>>.broadcast();

  SocketConnectionType get connectionType => _connectionType;
  bool get isDirectConnected => _activePeerSockets.isNotEmpty && _connectionType == SocketConnectionType.localWifiSocket;
  int get boundTcpPort => _boundTcpPort;
  int get activePeerCount => _activePeerSockets.length;
  bool isOnionTargetConnected(String targetKey) =>
      _connectedOnionTargets.containsKey(targetKey.trim().toLowerCase());
  Set<String> get connectedLanClientIds =>
      _socketToClientId.values.where((id) => id.isNotEmpty).toSet();

  String get connectionStatusText {
    switch (_connectionType) {
      case SocketConnectionType.localWifiSocket:
        return "⚡ DIRECT LOCAL WI-FI (${_activePeerSockets.length} PEERS)";
      case SocketConnectionType.cloudRelay:
        return "🌐 E2EE CLOUD RELAY";
    }
  }

  Stream<String> get onStatusChanged => _statusController.stream;
  Stream<Map<String, dynamic>> get onP2pMessage => _messageController.stream;

  String? _myPublicIpCandidate;

  void _emitStatus(String status) {
    if (!_disposed && !_statusController.isClosed) {
      _statusController.add(status);
    }
  }

  void _emitMessage(Map<String, dynamic> msg) {
    if (!_disposed && !_messageController.isClosed) {
      _messageController.add(msg);
    }
  }

  /// Resolves public NAT IP candidate using a lightweight RFC 5389 STUN Binding Request.
  Future<String?> discoverPublicNatCandidate() async {
    RawDatagramSocket? socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);

      final stunRequest = Uint8List.fromList([
        0x00, 0x01, // Type: Binding Request
        0x00, 0x00, // Length: 0
        0x21, 0x12, 0xA4, 0x42, // Magic Cookie
        0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C,
      ]);

      final stunServers = [
        "stun.l.google.com:19302",
        "stun1.l.google.com:19302",
      ];

      for (final serverStr in stunServers) {
        final parts = serverStr.split(':');
        final addresses = await InternetAddress.lookup(parts[0]).timeout(const Duration(seconds: 2));
        if (addresses.isNotEmpty) {
          socket.send(stunRequest, addresses.first, int.parse(parts[1]));
        }
      }

      final completer = Completer<String?>();
      late final StreamSubscription<RawSocketEvent> sub;
      final timer = Timer(const Duration(seconds: 2), () {
        if (!completer.isCompleted) completer.complete(null);
      });

      sub = socket.listen((event) {
        if (event == RawSocketEvent.read) {
          final datagram = socket?.receive();
          if (datagram != null && datagram.data.length > 20) {
            final data = datagram.data;
            for (int i = 20; i < data.length - 4;) {
              final attrType = (data[i] << 8) | data[i + 1];
              final attrLen = (data[i + 2] << 8) | data[i + 3];
              if (attrType == 0x0020 || attrType == 0x0001) {
                if (i + 4 + attrLen <= data.length && attrLen >= 8) {
                  final port = ((data[i + 6] ^ (attrType == 0x0020 ? 0x21 : 0x00)) << 8) |
                      (data[i + 7] ^ (attrType == 0x0020 ? 0x12 : 0x00));
                  final ipParts = [
                    data[i + 8] ^ (attrType == 0x0020 ? 0x21 : 0x00),
                    data[i + 9] ^ (attrType == 0x0020 ? 0x12 : 0x00),
                    data[i + 10] ^ (attrType == 0x0020 ? 0xA4 : 0x00),
                    data[i + 11] ^ (attrType == 0x0020 ? 0x42 : 0x00),
                  ];
                  final publicIpStr = "${ipParts.join('.')}:$port";
                  _myPublicIpCandidate = publicIpStr;
                  if (!completer.isCompleted) completer.complete(publicIpStr);
                  return;
                }
              }
              i += 4 + attrLen;
            }
          }
        }
      }, onError: (_) {
        if (!completer.isCompleted) completer.complete(null);
      });

      final result = await completer.future;
      timer.cancel();
      await sub.cancel();
      socket.close();
      return result;
    } catch (_) {
      socket?.close();
      return null;
    }
  }

  /// Returns available IPv4 local LAN and STUN public TCP candidates.
  List<String> getLocalCandidates() {
    final candidates = <String>[];
    if (_myLocalIp != null && _myLocalIp!.isNotEmpty) {
      candidates.add("$_myLocalIp:$_boundTcpPort");
    }
    if (_myPublicIpCandidate != null && _myPublicIpCandidate!.isNotEmpty) {
      final stunIp = _myPublicIpCandidate!.split(':').first;
      final publicTcpCandidate = "$stunIp:$_boundTcpPort";
      if (!candidates.contains(publicTcpCandidate)) {
        candidates.add(publicTcpCandidate);
      }
      if (!candidates.contains(_myPublicIpCandidate!)) {
        candidates.add(_myPublicIpCandidate!);
      }
    }
    return candidates;
  }

  /// Connects directly to target candidate IP and port using a 5-packet burst sequence.
  Future<bool> connectToPeerIp(
    String peerIp, [
    int port = tcpPort,
    bool allowSelf = false,
  ]) async {
    final cleanIp = peerIp.trim();
    if (cleanIp.isEmpty) return false;
    if (!allowSelf && (_allLocalIps.contains(cleanIp) || cleanIp == _myLocalIp || cleanIp == '127.0.0.1')) {
      return false;
    }

    for (int i = 0; i < 5; i++) {
      if (_disposed) return false;
      try {
        final socket = await Socket.connect(cleanIp, port, timeout: const Duration(seconds: 2));
        _handleNewSocketConnection(socket, allowDuplicateIp: allowSelf);
        return true;
      } catch (_) {}
      await Future.delayed(const Duration(milliseconds: 100));
    }
    return false;
  }

  /// Initializes local Wi-Fi direct socket server (or loopback-only TCP server for Tor Onion Mode).
  Future<void> initSession(
    String roomPin,
    String myHandle, {
    String? clientId,
    int? tcpPortOverride,
    int? udpPortOverride,
    bool enableBroadcast = true,
    bool enableStunProbe = true,
    bool loopbackOnly = false,
  }) async {
    _activeRoomPin = roomPin.trim();
    _myHandle = myHandle;
    _myClientId = (clientId ?? ChatLogic.myClientId).trim();
    _boundTcpPort = tcpPortOverride ?? tcpPort;
    _configuredUdpPort = udpPortOverride ?? udpPort;
    _loopbackOnlyMode = loopbackOnly;
    _myLocalIp = loopbackOnly ? '127.0.0.1' : await _getLocalIpAddress();

    if (enableStunProbe && !loopbackOnly) {
      unawaited(discoverPublicNatCandidate());
    }

    await _startTcpServer(shared: tcpPortOverride == null, loopbackOnly: loopbackOnly);
    if (enableBroadcast && !loopbackOnly) {
      await _startUdpBeaconListener();
      _startBeaconBroadcaster();
    }
  }

  /// Resolves local IPv4 network address and caches all interface IPs to avoid self-dialing.
  Future<String?> _getLocalIpAddress() async {
    _allLocalIps.clear();
    String? preferredIp;
    try {
      final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
      for (final interface in interfaces) {
        for (final addr in interface.addresses) {
          if (addr.isLoopback || addr.isLinkLocal) continue;
          _allLocalIps.add(addr.address);
          if (addr.address.startsWith("192.168.")) {
            preferredIp ??= addr.address;
          } else if (addr.address.startsWith("10.") || addr.address.startsWith("172.")) {
            preferredIp ??= addr.address;
          }
        }
      }
      if (preferredIp != null) return preferredIp;
      if (_allLocalIps.isNotEmpty) return _allLocalIps.first;
    } catch (_) {}
    return null;
  }

  Future<void> _startTcpServer({bool shared = true, bool loopbackOnly = false}) async {
    try {
      final bindAddr = loopbackOnly ? InternetAddress.loopbackIPv4 : InternetAddress.anyIPv4;
      try {
        _tcpServer = await ServerSocket.bind(bindAddr, _boundTcpPort, shared: false);
      } catch (_) {
        _tcpServer = await ServerSocket.bind(bindAddr, 0);
      }
      _boundTcpPort = _tcpServer!.port;
      _tcpServer?.listen((Socket clientSocket) {
        final allowLoopbackDup =
            _loopbackOnlyMode && clientSocket.remoteAddress.address == '127.0.0.1';
        _handleNewSocketConnection(clientSocket, allowDuplicateIp: allowLoopbackDup);
      });
    } catch (_) {}
  }

  Future<void> _startUdpBeaconListener() async {
    try {
      try {
        _udpSocket = await RawDatagramSocket.bind(
          InternetAddress.anyIPv4,
          _configuredUdpPort,
          reuseAddress: true,
          reusePort: true,
        );
      } catch (_) {
        _udpSocket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      }
      _udpSocket?.broadcastEnabled = true;
      _udpSocket?.listen((RawSocketEvent event) {
        if (event == RawSocketEvent.read) {
          final Datagram? dg = _udpSocket?.receive();
          if (dg != null) {
            final packetStr = utf8.decode(dg.data, allowMalformed: true);
            _processIncomingBeacon(packetStr, dg.address.address);
          }
        }
      });
    } catch (_) {}
  }

  void _startBeaconBroadcaster() {
    _beaconTimer?.cancel();
    int tickCount = 0;
    _beaconTimer = Timer.periodic(const Duration(milliseconds: 1500), (timer) async {
      if (_disposed || _activeRoomPin.isEmpty || _udpSocket == null) return;
      tickCount++;
      // Periodically refresh local IPv4 so 4G <-> Wi-Fi handoffs pick up the new LAN IP automatically.
      if (_myLocalIp == null || tickCount % 5 == 1) {
        _myLocalIp = await _getLocalIpAddress();
      }
      if (_disposed) return;
      try {
        // Broadcast only the room topic hash so plaintext Room Name / Secret PIN never leak on LAN,
        // and sanitize ':' in handle so beacon field parsing never breaks.
        final roomTag = ChatLogic.getTopicHash(_activeRoomPin);
        final safeHandle = _myHandle.replaceAll(':', '_');
        final beaconPayload = "TEXTTALK_BEACON:$roomTag:$safeHandle:${_myLocalIp ?? ''}:$_boundTcpPort";
        final bytes = utf8.encode(beaconPayload);
        _udpSocket?.send(bytes, InternetAddress("255.255.255.255"), _configuredUdpPort);
      } catch (_) {}
    });
  }

  void _processIncomingBeacon(String beaconStr, String peerIp) {
    if (!beaconStr.startsWith("TEXTTALK_BEACON:")) return;
    final parts = beaconStr.split(":");
    if (parts.length < 5) return;

    final peerTag = parts[1].trim();
    final declaredIp = parts[parts.length - 2].trim();
    final peerPort = int.tryParse(parts[parts.length - 1].trim()) ?? tcpPort;
    final expectedHash = ChatLogic.getTopicHash(_activeRoomPin);

    if ((peerTag == expectedHash || peerTag == _activeRoomPin) &&
        declaredIp != _myLocalIp &&
        !_allLocalIps.contains(declaredIp)) {
      final targetIp = declaredIp.isNotEmpty ? declaredIp : peerIp;
      _connectToPeerTcpSocket(targetIp, peerPort);
    }
  }

  Future<void> _connectToPeerTcpSocket(String peerIp, int port) async {
    try {
      final socket = await Socket.connect(peerIp, port, timeout: const Duration(seconds: 3));
      _handleNewSocketConnection(socket);
    } catch (_) {}
  }

  /// Dials a peer `.onion:port` through a local Tor SOCKS5 proxy and joins it to the P2P socket mesh.
  Future<bool> connectToOnionPeer(
    String onionHost,
    int peerPort, {
    required int socksPort,
    String socksHost = '127.0.0.1',
    Duration timeout = const Duration(seconds: 40),
  }) async {
    if (_disposed || socksPort <= 0) return false;
    final cleanHost = onionHost.trim().toLowerCase();
    final targetKey = '$cleanHost:$peerPort';
    if (_connectedOnionTargets.containsKey(targetKey)) {
      return true;
    }

    try {
      final conn = await TorOnionEngine.dialSocks5(
        proxyHost: socksHost,
        proxyPort: socksPort,
        targetHost: cleanHost,
        targetPort: peerPort,
        timeout: timeout,
      );
      if (_disposed) {
        await conn.subscription.cancel();
        conn.socket.destroy();
        return false;
      }
      _handleNewSocketConnection(
        conn.socket,
        allowDuplicateIp: true,
        existingSub: conn.subscription,
        initialBytes: conn.initialBytes,
        onionTargetKey: targetKey,
      );
      return true;
    } catch (_) {
      return false;
    }
  }

  void _handleNewSocketConnection(
    Socket socket, {
    bool allowDuplicateIp = false,
    StreamSubscription<Uint8List>? existingSub,
    List<int>? initialBytes,
    String? onionTargetKey,
  }) {
    if (_disposed) {
      unawaited(existingSub?.cancel());
      socket.destroy();
      return;
    }

    final remoteIp = socket.remoteAddress.address;
    final remotePort = socket.remotePort;
    final localPort = socket.port;
    final bool exists;
    if (onionTargetKey != null) {
      exists = _connectedOnionTargets.containsKey(onionTargetKey);
    } else if (allowDuplicateIp) {
      exists = _activePeerSockets.any(
        (s) =>
            s.remoteAddress.address == remoteIp &&
            s.remotePort == remotePort &&
            s.port == localPort,
      );
    } else {
      exists = _activePeerSockets.any((s) => s.remoteAddress.address == remoteIp);
    }
    if (exists) {
      unawaited(existingSub?.cancel());
      socket.destroy();
      return;
    }

    _activePeerSockets.add(socket);
    if (onionTargetKey != null) {
      _connectedOnionTargets[onionTargetKey] = socket;
    }
    _connectionType = SocketConnectionType.localWifiSocket;
    _emitStatus(connectionStatusText);

    if (_myClientId.isNotEmpty) {
      try {
        final hello = <String, dynamic>{
          'type': '_lan_hello',
          'sender': _myHandle,
          'client_id': _myClientId,
          if (_activeRoomPin.isNotEmpty)
            'room_tag': ChatLogic.getTopicHash(_activeRoomPin),
        };
        socket.add(utf8.encode('${jsonEncode(hello)}\n'));
      } catch (_) {}
    }

    final rxBytes = <int>[];
    void handleChunk(List<int> data) {
      try {
        rxBytes.addAll(data);
        while (rxBytes.isNotEmpty) {
          if (rxBytes.length >= 4 &&
              rxBytes[0] == 0x54 &&
              rxBytes[1] == 0x54 &&
              rxBytes[2] == 0x46 &&
              rxBytes[3] == 0x52) {
            if (rxBytes.length < 8) break;
            final header = Uint8List.fromList(rxBytes.sublist(4, 8));
            final frameLen = ByteData.sublistView(header).getUint32(0, Endian.big);
            if (rxBytes.length < 8 + frameLen) break;
            final frameBytes = Uint8List.fromList(rxBytes.sublist(8, 8 + frameLen));
            rxBytes.removeRange(0, 8 + frameLen);
            final decoded = ChatLogic.decodeBinaryPacketFrame(frameBytes);
            if (decoded != null) {
              final cid = (decoded['client_id'] ?? '').toString().trim();
              if (cid.isNotEmpty && cid != _myClientId && _socketToClientId[socket] != cid) {
                _socketToClientId[socket] = cid;
                _emitStatus(connectionStatusText);
              }
              _emitMessage(decoded);
            }
          } else {
            final nl = rxBytes.indexOf(0x0A);
            if (nl == -1) break;
            final lineBytes = rxBytes.sublist(0, nl);
            rxBytes.removeRange(0, nl + 1);
            final trimmed = utf8.decode(lineBytes, allowMalformed: true).trim();
            if (trimmed.isEmpty) continue;
            try {
              final jsonDict = jsonDecode(trimmed);
              if (jsonDict is Map<String, dynamic>) {
                if (jsonDict['type'] == '_lan_hello') {
                  final peerRoomTag = (jsonDict['room_tag'] ?? '').toString().trim();
                  if (_activeRoomPin.isNotEmpty &&
                      peerRoomTag.isNotEmpty &&
                      peerRoomTag != ChatLogic.getTopicHash(_activeRoomPin)) {
                    _handleSocketDisconnected(socket);
                    return;
                  }
                }
                final cid = (jsonDict['client_id'] ?? '').toString().trim();
                if (cid.isNotEmpty && cid != _myClientId && _socketToClientId[socket] != cid) {
                  _socketToClientId[socket] = cid;
                  _emitStatus(connectionStatusText);
                }
                if (jsonDict['type'] == '_lan_hello') continue;
                _emitMessage(jsonDict);
              }
            } catch (_) {}
          }
        }
      } catch (_) {}
    }

    if (existingSub != null) {
      _socketSubscriptions[socket] = existingSub;
      existingSub.onData(handleChunk);
      existingSub.onDone(() => _handleSocketDisconnected(socket));
      existingSub.onError((_) => _handleSocketDisconnected(socket));
      if (initialBytes != null && initialBytes.isNotEmpty) {
        handleChunk(initialBytes);
      }
    } else {
      final sub = socket.listen(
        handleChunk,
        onDone: () => _handleSocketDisconnected(socket),
        onError: (_) => _handleSocketDisconnected(socket),
      );
      _socketSubscriptions[socket] = sub;
    }
  }

  void _handleSocketDisconnected(Socket socket) {
    _activePeerSockets.remove(socket);
    _socketToClientId.remove(socket);
    _connectedOnionTargets.removeWhere((_, s) => s == socket);
    final sub = _socketSubscriptions.remove(socket);
    if (sub != null) {
      unawaited(sub.cancel());
    }
    try {
      socket.destroy();
    } catch (_) {}

    if (_activePeerSockets.isEmpty) {
      _connectionType = SocketConnectionType.cloudRelay;
    }
    _emitStatus(connectionStatusText);
  }

  /// Sends a JSON-line packet (or binary `TTFR` frame when `file_bytes` is present) over direct TCP sockets.
  Future<bool> sendSocketData(Map<String, dynamic> packetDict) async {
    if (_disposed || _activePeerSockets.isEmpty) return false;
    bool success = false;
    final Uint8List wireBytes;
    if (packetDict['file_bytes'] is Uint8List) {
      final frame = ChatLogic.encodeBinaryPacketFrame(packetDict);
      final out = Uint8List(8 + frame.length);
      out[0] = 0x54; // T
      out[1] = 0x54; // T
      out[2] = 0x46; // F
      out[3] = 0x52; // R
      ByteData.sublistView(out).setUint32(4, frame.length, Endian.big);
      out.setRange(8, out.length, frame);
      wireBytes = out;
    } else {
      wireBytes = Uint8List.fromList(utf8.encode('${jsonEncode(packetDict)}\n'));
    }
    final deadSockets = <Socket>[];
    final sentClientIds = <String>{};

    for (final socket in List<Socket>.from(_activePeerSockets)) {
      final cid = _socketToClientId[socket];
      if (cid != null && cid.isNotEmpty && !sentClientIds.add(cid)) {
        // Peer already has another open bidirectional socket (e.g. mutual .onion dial);
        // skip duplicate frame delivery over Tor/LAN.
        continue;
      }
      try {
        socket.add(wireBytes);
        success = true;
      } catch (_) {
        deadSockets.add(socket);
      }
    }

    for (final dead in deadSockets) {
      _handleSocketDisconnected(dead);
    }

    return success;
  }

  /// Disposes sockets, timers, and stream controllers cleanly.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _beaconTimer?.cancel();
    _udpSocket?.close();
    for (final sub in List<StreamSubscription<Uint8List>>.from(_socketSubscriptions.values)) {
      unawaited(sub.cancel());
    }
    _socketSubscriptions.clear();
    _connectedOnionTargets.clear();
    for (final s in List<Socket>.from(_activePeerSockets)) {
      try {
        s.destroy();
      } catch (_) {}
    }
    _activePeerSockets.clear();
    _tcpServer?.close();
    _statusController.close();
    _messageController.close();
  }
}
