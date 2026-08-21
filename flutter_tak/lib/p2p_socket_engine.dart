import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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
  Timer? _beaconTimer;

  String? _myLocalIp;
  String _activeRoomPin = "";
  String _myHandle = "";

  SocketConnectionType _connectionType = SocketConnectionType.cloudRelay;

  final StreamController<String> _statusController = StreamController<String>.broadcast();
  final StreamController<Map<String, dynamic>> _messageController = StreamController<Map<String, dynamic>>.broadcast();

  SocketConnectionType get connectionType => _connectionType;
  bool get isDirectConnected => _activePeerSockets.isNotEmpty && _connectionType == SocketConnectionType.localWifiSocket;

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

  // Resolves public NAT IP candidate using lightweight STUN server request
  Future<String?> discoverPublicNatCandidate() async {
    try {
      final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      socket.timeout(const Duration(seconds: 2));

      // STUN Binding Request header bytes (RFC 5389)
      final stunRequest = Uint8List.fromList([
        0x00, 0x01, // Type: Binding Request
        0x00, 0x00, // Length: 0
        0x21, 0x12, 0xA4, 0x42, // Magic Cookie
        // 12-byte Transaction ID
        0x01, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B, 0x0C
      ]);

      // Public Google & Cloudflare STUN servers
      final stunServers = [
        "stun.l.google.com:19302",
        "stun1.l.google.com:19302",
      ];

      for (final serverStr in stunServers) {
        final parts = serverStr.split(':');
        final addresses = await InternetAddress.lookup(parts[0]);
        if (addresses.isNotEmpty) {
          socket.send(stunRequest, addresses.first, int.parse(parts[1]));
        }
      }

      await for (final event in socket) {
        if (event == RawSocketEvent.read) {
          final datagram = socket.receive();
          if (datagram != null && datagram.data.length > 20) {
            final data = datagram.data;
            // Parse XOR-MAPPED-ADDRESS or MAPPED-ADDRESS attribute from STUN response
            for (int i = 20; i < data.length - 4;) {
              final attrType = (data[i] << 8) | data[i + 1];
              final attrLen = (data[i + 2] << 8) | data[i + 3];
              if (attrType == 0x0020 || attrType == 0x0001) { // XOR-MAPPED-ADDRESS or MAPPED-ADDRESS
                if (i + 4 + attrLen <= data.length) {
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
                  socket.close();
                  return publicIpStr;
                }
              }
              i += 4 + attrLen;
            }
          }
        }
      }
      socket.close();
    } catch (_) {}
    return null;
  }

  // Returns list of available IPv4 local & public STUN candidates
  List<String> getLocalCandidates() {
    final candidates = <String>[];
    if (_myLocalIp != null && _myLocalIp!.isNotEmpty) {
      candidates.add("$_myLocalIp:$tcpPort");
    }
    if (_myPublicIpCandidate != null && _myPublicIpCandidate!.isNotEmpty) {
      candidates.add(_myPublicIpCandidate!);
    }
    return candidates;
  }

  // Connects directly to target candidate IP and port using RustDesk 5-packet probe sequence
  Future<void> connectToPeerIp(String peerIp, [int port = tcpPort]) async {
    if (peerIp == _myLocalIp || peerIp.isEmpty) return;
    
    // RustDesk 5-packet burst sequence spaced 100ms apart
    for (int i = 0; i < 5; i++) {
      try {
        final socket = await Socket.connect(peerIp, port, timeout: const Duration(seconds: 2));
        _handleNewSocketConnection(socket);
        break; // Socket connected cleanly! Stop probe sequence.
      } catch (_) {}
      await Future.delayed(const Duration(milliseconds: 100));
    }
  }

  // Initialize Local Wi-Fi Direct Socket Session & STUN NAT Probe
  Future<void> initSession(String roomPin, String myHandle) async {
    _activeRoomPin = roomPin.trim();
    _myHandle = myHandle;
    _myLocalIp = await _getLocalIpAddress();

    // Probe public STUN candidate asynchronously
    discoverPublicNatCandidate();

    await _startTcpServer();
    await _startUdpBeaconListener();
    _startBeaconBroadcaster();
  }

  // Resolves local IPv4 network address
  Future<String?> _getLocalIpAddress() async {
    try {
      final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
      for (var interface in interfaces) {
        for (var addr in interface.addresses) {
          if (!addr.isLoopback && !addr.isLinkLocal && addr.address.startsWith("192.168.")) {
            return addr.address;
          }
        }
      }
      for (var interface in interfaces) {
        for (var addr in interface.addresses) {
          if (!addr.isLoopback && !addr.isLinkLocal) {
            return addr.address;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  // Starts local TCP Server Socket (Port 8889)
  Future<void> _startTcpServer() async {
    try {
      _tcpServer = await ServerSocket.bind(InternetAddress.anyIPv4, tcpPort, shared: true);
      _tcpServer?.listen((Socket clientSocket) {
        _handleNewSocketConnection(clientSocket);
      });
    } catch (_) {}
  }

  // Listens for UDP Beacons (Port 8888)
  Future<void> _startUdpBeaconListener() async {
    try {
      _udpSocket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, udpPort, reuseAddress: true, reusePort: true);
      _udpSocket?.broadcastEnabled = true;
      _udpSocket?.listen((RawSocketEvent event) {
        if (event == RawSocketEvent.read) {
          Datagram? dg = _udpSocket?.receive();
          if (dg != null) {
            final packetStr = utf8.decode(dg.data);
            _processIncomingBeacon(packetStr, dg.address.address);
          }
        }
      });
    } catch (_) {}
  }

  // Periodically broadcasts UDP beacon to local network
  void _startBeaconBroadcaster() {
    _beaconTimer?.cancel();
    _beaconTimer = Timer.periodic(const Duration(milliseconds: 1500), (timer) {
      if (_activeRoomPin.isEmpty || _udpSocket == null) return;
      try {
        final beaconPayload = "TEXTTALK_BEACON:$_activeRoomPin:$_myHandle:${_myLocalIp ?? ''}:$tcpPort";
        final bytes = utf8.encode(beaconPayload);
        _udpSocket?.send(bytes, InternetAddress("255.255.255.255"), udpPort);
      } catch (_) {}
    });
  }

  // Processes received UDP beacon packet
  void _processIncomingBeacon(String beaconStr, String peerIp) {
    if (!beaconStr.startsWith("TEXTTALK_BEACON:")) return;
    final parts = beaconStr.split(":");
    if (parts.length < 5) return;

    final peerPin = parts[1].trim();
    final declaredIp = parts[3];

    // Check if peer is in the same room PIN and not self
    if (peerPin == _activeRoomPin && declaredIp != _myLocalIp) {
      final targetIp = declaredIp.isNotEmpty ? declaredIp : peerIp;
      _connectToPeerTcpSocket(targetIp);
    }
  }

  // Connects to peer's TCP Server Socket directly
  Future<void> _connectToPeerTcpSocket(String peerIp) async {
    try {
      final socket = await Socket.connect(peerIp, tcpPort, timeout: const Duration(seconds: 3));
      _handleNewSocketConnection(socket);
    } catch (_) {}
  }

  // Attaches event listeners to incoming / outgoing TCP socket
  void _handleNewSocketConnection(Socket socket) {
    // Avoid duplicate connections to same remote address
    final remoteIp = socket.remoteAddress.address;
    final exists = _activePeerSockets.any((s) => s.remoteAddress.address == remoteIp);
    if (exists) {
      socket.destroy();
      return;
    }

    _activePeerSockets.add(socket);
    _connectionType = SocketConnectionType.localWifiSocket;
    _statusController.add(connectionStatusText);

    socket.listen(
      (data) {
        try {
          final text = utf8.decode(data);
          final lines = text.split('\n');
          for (final line in lines) {
            final trimmed = line.trim();
            if (trimmed.isEmpty) continue;
            try {
              final jsonDict = jsonDecode(trimmed);
              if (jsonDict is Map<String, dynamic>) {
                _messageController.add(jsonDict);
              }
            } catch (_) {}
          }
        } catch (_) {}
      },
      onDone: () => _handleSocketDisconnected(socket),
      onError: (_) => _handleSocketDisconnected(socket),
    );
  }

  // Handles disconnection of local TCP socket
  void _handleSocketDisconnected(Socket socket) {
    _activePeerSockets.remove(socket);
    try {
      socket.destroy();
    } catch (_) {}

    if (_activePeerSockets.isEmpty) {
      _connectionType = SocketConnectionType.cloudRelay;
    }
    _statusController.add(connectionStatusText);
  }

  // Sends packet over direct TCP socket to all connected peers in room
  Future<bool> sendSocketData(Map<String, dynamic> packetDict) async {
    if (_activePeerSockets.isEmpty) return false;
    bool success = false;
    final jsonStr = jsonEncode(packetDict);
    final deadSockets = <Socket>[];

    for (final socket in _activePeerSockets) {
      try {
        socket.writeln(jsonStr);
        await socket.flush();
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

  // Disposes socket engine resources cleanly
  void dispose() {
    _beaconTimer?.cancel();
    _udpSocket?.close();
    for (final s in _activePeerSockets) {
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
