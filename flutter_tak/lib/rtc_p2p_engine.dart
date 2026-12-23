import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter_webrtc/flutter_webrtc.dart';
import 'chat_logic.dart';

class _RtcPeerSession {
  final String peerClientId;
  RTCPeerConnection? pc;
  RTCDataChannel? dataChannel;
  bool makingOffer = false;
  bool remoteDescriptionSet = false;
  bool disposed = false;
  final DateTime createdAt = DateTime.now();
  final List<RTCIceCandidate> pendingRemoteIce = [];
  final List<Map<String, dynamic>> pendingOutgoingIce = [];
  Timer? iceFlushTimer;

  _RtcPeerSession(this.peerClientId);

  bool get isChannelOpen =>
      !disposed &&
      dataChannel != null &&
      dataChannel!.state == RTCDataChannelState.RTCDataChannelOpen;

  Future<void> dispose() async {
    if (disposed) return;
    disposed = true;
    iceFlushTimer?.cancel();
    iceFlushTimer = null;
    pendingRemoteIce.clear();
    pendingOutgoingIce.clear();
    try {
      await dataChannel?.close();
    } catch (_) {}
    dataChannel = null;
    try {
      await pc?.close();
      await pc?.dispose();
    } catch (_) {}
    pc = null;
  }
}

/// Manages WebRTC DataChannel peer-to-peer connections across the internet
/// using STUN NAT hole-punching and encrypted cloud signaling.
class RtcP2pEngine {
  static const List<Map<String, dynamic>> defaultIceServers = [
    {'urls': 'stun:stun.l.google.com:19302'},
    {'urls': 'stun:stun1.l.google.com:19302'},
    {'urls': 'stun:stun.cloudflare.com:3478'},
  ];

  final String localClientId;
  final String myHandle;
  final Future<bool> Function(Map<String, dynamic> packet) sendSignal;

  final Map<String, _RtcPeerSession> _sessions = {};
  final Set<String> _helloSentTo = {};
  final StreamController<Map<String, dynamic>> _messageController =
      StreamController<Map<String, dynamic>>.broadcast();
  final StreamController<String> _statusController =
      StreamController<String>.broadcast();
  bool _disposed = false;

  RtcP2pEngine({
    required this.localClientId,
    required this.myHandle,
    required this.sendSignal,
  });

  Stream<Map<String, dynamic>> get onMessage => _messageController.stream;
  Stream<String> get onStatusChanged => _statusController.stream;

  int get openChannelCount =>
      _sessions.values.where((s) => s.isChannelOpen).length;

  bool get isConnected => openChannelCount > 0;

  Set<String> get openPeerIds => _sessions.values
      .where((s) => s.isChannelOpen)
      .map((s) => s.peerClientId)
      .toSet();

  List<String> get knownPeerIds => List<String>.unmodifiable(_sessions.keys);

  String get connectionStatusText =>
      "⚡ DIRECT WEBRTC P2P ($openChannelCount PEER${openChannelCount == 1 ? '' : 'S'})";

  bool _isPolite(String peerClientId) => localClientId.compareTo(peerClientId) > 0;

  void _emitStatus() {
    if (_disposed || _statusController.isClosed) return;
    _statusController.add(connectionStatusText);
  }

  /// Called whenever any packet from a remote peer is observed in the room.
  Future<void> onPeerSeen(String peerClientId) async {
    if (_disposed) return;
    final cleanPeer = peerClientId.trim();
    if (cleanPeer.isEmpty || cleanPeer == localClientId) return;

    final existing = _sessions[cleanPeer];
    if (existing != null && !existing.disposed) {
      if (existing.isChannelOpen) return;
      // Avoid spamming duplicate offers while an ICE handshake is already fresh.
      if (DateTime.now().difference(existing.createdAt).inSeconds < 12) return;
    }

    if (!_isPolite(cleanPeer)) {
      await _startOffer(cleanPeer);
    } else if (!_helloSentTo.contains(cleanPeer)) {
      _helloSentTo.add(cleanPeer);
      await sendSignal({
        'type': 'rtc_hello',
        'sender': myHandle,
        'client_id': localClientId,
        'target_id': cleanPeer,
      });
    }
  }

  /// Ensures a WebRTC handshake is started with all known peers (or a specific peer).
  Future<void> ensureConnections([String? targetPeerClientId]) async {
    if (_disposed) return;
    final targets = targetPeerClientId != null && targetPeerClientId.isNotEmpty
        ? [targetPeerClientId]
        : _sessions.keys.toList();

    for (final peerId in targets) {
      if (peerId == localClientId) continue;
      final s = _sessions[peerId];
      if (s != null && s.isChannelOpen) continue;
      if (s != null && DateTime.now().difference(s.createdAt).inSeconds < 8) continue;
      await _startOffer(peerId);
    }
  }

  Future<_RtcPeerSession> _createSession(String peerClientId) async {
    final old = _sessions.remove(peerClientId);
    if (old != null) {
      await old.dispose();
    }

    final session = _RtcPeerSession(peerClientId);
    _sessions[peerClientId] = session;

    final pc = await createPeerConnection({
      'iceServers': defaultIceServers,
      'sdpSemantics': 'unified-plan',
    });
    if (_disposed || session.disposed) {
      await pc.close();
      await pc.dispose();
      return session;
    }

    session.pc = pc;

    pc.onIceCandidate = (RTCIceCandidate candidate) {
      if (_disposed || session.disposed) return;
      final candStr = candidate.candidate;
      if (candStr == null || candStr.isEmpty) return;
      session.pendingOutgoingIce.add({
        'candidate': candStr,
        'sdpMid': candidate.sdpMid,
        'sdpMLineIndex': candidate.sdpMLineIndex,
      });
      _scheduleIceFlush(session);
    };

    pc.onDataChannel = (RTCDataChannel channel) {
      if (_disposed || session.disposed) return;
      _attachDataChannel(session, channel);
    };

    pc.onIceConnectionState = (RTCIceConnectionState state) {
      if (_disposed || session.disposed) return;
      if (state == RTCIceConnectionState.RTCIceConnectionStateFailed ||
          state == RTCIceConnectionState.RTCIceConnectionStateClosed) {
        _closeSession(peerClientId);
      }
    };

    pc.onConnectionState = (RTCPeerConnectionState state) {
      if (_disposed || session.disposed) return;
      if (state == RTCPeerConnectionState.RTCPeerConnectionStateFailed ||
          state == RTCPeerConnectionState.RTCPeerConnectionStateClosed) {
        _closeSession(peerClientId);
      }
    };

    return session;
  }

  void _attachDataChannel(_RtcPeerSession session, RTCDataChannel channel) {
    session.dataChannel = channel;
    channel.onDataChannelState = (RTCDataChannelState state) {
      if (_disposed || session.disposed) return;
      if (state == RTCDataChannelState.RTCDataChannelOpen) {
        _emitStatus();
      } else if (state == RTCDataChannelState.RTCDataChannelClosed) {
        _emitStatus();
      }
    };
    channel.onMessage = (RTCDataChannelMessage msg) {
      if (_disposed || session.disposed) return;
      try {
        Map<String, dynamic>? decoded;
        if (msg.isBinary) {
          decoded = ChatLogic.decodeBinaryPacketFrame(msg.binary);
        } else {
          final obj = jsonDecode(msg.text);
          if (obj is Map<String, dynamic>) decoded = obj;
        }
        if (decoded != null && !_messageController.isClosed) {
          _messageController.add(decoded);
        }
      } catch (_) {}
    };
    if (channel.state == RTCDataChannelState.RTCDataChannelOpen) {
      _emitStatus();
    }
  }

  void _scheduleIceFlush(_RtcPeerSession session) {
    if (session.pendingOutgoingIce.length >= 24) {
      session.iceFlushTimer?.cancel();
      session.iceFlushTimer = null;
      unawaited(_flushIceBatch(session));
      return;
    }
    // 800ms batch window bundles host + STUN candidates into ~1 signaling POST per peer.
    session.iceFlushTimer ??= Timer(const Duration(milliseconds: 800), () {
      session.iceFlushTimer = null;
      unawaited(_flushIceBatch(session));
    });
  }

  Future<void> _flushIceBatch(_RtcPeerSession session) async {
    if (_disposed || session.disposed || session.pendingOutgoingIce.isEmpty) return;
    final batch = List<Map<String, dynamic>>.from(session.pendingOutgoingIce);
    session.pendingOutgoingIce.clear();
    await sendSignal({
      'type': 'rtc_ice',
      'sender': myHandle,
      'client_id': localClientId,
      'target_id': session.peerClientId,
      'candidates': batch,
    });
  }

  Future<void> _startOffer(String peerClientId) async {
    if (_disposed) return;
    try {
      final session = await _createSession(peerClientId);
      if (_disposed || session.disposed || session.pc == null) return;

      session.makingOffer = true;
      final channel = await session.pc!.createDataChannel(
        'texttalk-p2p',
        RTCDataChannelInit()..ordered = true,
      );
      _attachDataChannel(session, channel);

      final offer = await session.pc!.createOffer();
      await session.pc!.setLocalDescription(offer);
      session.makingOffer = false;

      if (_disposed || session.disposed || offer.sdp == null) return;
      await sendSignal({
        'type': 'rtc_offer',
        'sender': myHandle,
        'client_id': localClientId,
        'target_id': peerClientId,
        'sdp': offer.sdp,
      });
    } catch (_) {
      await _closeSession(peerClientId);
    }
  }

  /// Processes incoming WebRTC signaling packets (`rtc_hello`, `rtc_offer`, `rtc_answer`, `rtc_ice`).
  /// Returns true if the packet was a signaling packet handled by WebRTC.
  Future<bool> handleSignalPacket(Map<String, dynamic> packet) async {
    if (_disposed) return false;
    final type = (packet['type'] ?? '').toString();
    if (!type.startsWith('rtc_')) return false;

    final peerClientId = (packet['client_id'] ?? '').toString().trim();
    final targetId = (packet['target_id'] ?? '').toString().trim();
    if (peerClientId.isEmpty || peerClientId == localClientId) return true;
    if (targetId.isNotEmpty && targetId != localClientId) return true;

    try {
      if (type == 'rtc_hello') {
        final existing = _sessions[peerClientId];
        if (!_isPolite(peerClientId) &&
            (existing == null || existing.disposed || (!existing.isChannelOpen && DateTime.now().difference(existing.createdAt).inSeconds >= 8))) {
          await _startOffer(peerClientId);
        }
        return true;
      }

      if (type == 'rtc_offer') {
        final sdp = (packet['sdp'] ?? '').toString();
        if (sdp.isEmpty) return true;

        var session = _sessions[peerClientId];
        final signalingState = session?.pc?.signalingState;
        final collision = session != null &&
            !session.disposed &&
            (session.makingOffer ||
                (signalingState != null &&
                    signalingState != RTCSignalingState.RTCSignalingStateStable));

        if (collision && !_isPolite(peerClientId)) {
          // Impolite peer keeps its own offer and ignores the colliding offer.
          return true;
        }

        if (session == null || session.disposed || collision) {
          session = await _createSession(peerClientId);
        }
        if (_disposed || session.disposed || session.pc == null) return true;

        await session.pc!.setRemoteDescription(
          RTCSessionDescription(sdp, 'offer'),
        );
        session.remoteDescriptionSet = true;
        await _flushPendingRemoteIce(session);

        final answer = await session.pc!.createAnswer();
        await session.pc!.setLocalDescription(answer);
        if (_disposed || session.disposed || answer.sdp == null) return true;

        await sendSignal({
          'type': 'rtc_answer',
          'sender': myHandle,
          'client_id': localClientId,
          'target_id': peerClientId,
          'sdp': answer.sdp,
        });
        return true;
      }

      if (type == 'rtc_answer') {
        final sdp = (packet['sdp'] ?? '').toString();
        final session = _sessions[peerClientId];
        if (sdp.isEmpty || session == null || session.disposed || session.pc == null) {
          return true;
        }
        await session.pc!.setRemoteDescription(
          RTCSessionDescription(sdp, 'answer'),
        );
        session.remoteDescriptionSet = true;
        await _flushPendingRemoteIce(session);
        return true;
      }

      if (type == 'rtc_ice') {
        final rawList = packet['candidates'];
        if (rawList is! List) return true;
        final session = _sessions[peerClientId] ?? await _createSession(peerClientId);
        if (_disposed || session.disposed || session.pc == null) return true;

        for (final item in rawList) {
          if (item is! Map) continue;
          final cand = RTCIceCandidate(
            item['candidate']?.toString(),
            item['sdpMid']?.toString(),
            item['sdpMLineIndex'] is int ? item['sdpMLineIndex'] as int : int.tryParse('${item['sdpMLineIndex']}'),
          );
          if (session.remoteDescriptionSet) {
            try {
              await session.pc!.addCandidate(cand);
            } catch (_) {}
          } else {
            session.pendingRemoteIce.add(cand);
          }
        }
        return true;
      }
    } catch (_) {}
    return true;
  }

  Future<void> _flushPendingRemoteIce(_RtcPeerSession session) async {
    if (session.pc == null || session.pendingRemoteIce.isEmpty) return;
    final list = List<RTCIceCandidate>.from(session.pendingRemoteIce);
    session.pendingRemoteIce.clear();
    for (final cand in list) {
      try {
        await session.pc!.addCandidate(cand);
      } catch (_) {}
    }
  }

  Future<void> _closeSession(String peerClientId) async {
    final s = _sessions.remove(peerClientId);
    if (s != null) {
      await s.dispose();
      _emitStatus();
    }
  }

  /// Closes a specific peer's WebRTC session (e.g., when that peer is reached on local LAN).
  Future<void> closePeer(String peerClientId) => _closeSession(peerClientId);

  /// Closes all WebRTC sessions (e.g., when delegating outside bridging to a LAN gateway leader).
  Future<void> closeAll() async {
    if (_sessions.isEmpty) return;
    final sessions = List<_RtcPeerSession>.from(_sessions.values);
    _sessions.clear();
    _helloSentTo.clear();
    for (final s in sessions) {
      await s.dispose();
    }
    _emitStatus();
  }

  /// Sends a JSON packet (or raw binary frame when `file_bytes` is present) over open DataChannels.
  Future<bool> sendPacket(Map<String, dynamic> packetDict) async {
    if (_disposed) return false;
    final openSessions = _sessions.values.where((s) => s.isChannelOpen).toList();
    if (openSessions.isEmpty) return false;

    final isBinary = packetDict['file_bytes'] is Uint8List;
    final RTCDataChannelMessage outgoing = isBinary
        ? RTCDataChannelMessage.fromBinary(ChatLogic.encodeBinaryPacketFrame(packetDict))
        : RTCDataChannelMessage(jsonEncode(packetDict));
    bool sentAny = false;

    for (final session in openSessions) {
      final dc = session.dataChannel;
      if (dc == null || session.disposed) continue;
      try {
        // Simple SCTP backpressure guard so large file chunks do not overflow buffer.
        int buffered = dc.bufferedAmount ?? 0;
        if (buffered == 0) {
          try {
            buffered = await dc.getBufferedAmount();
          } catch (_) {}
        }
        if (buffered > 512 * 1024) {
          await Future.delayed(const Duration(milliseconds: 25));
        }
        await dc.send(outgoing);
        sentAny = true;
      } catch (_) {}
    }

    return sentAny;
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    final sessions = List<_RtcPeerSession>.from(_sessions.values);
    _sessions.clear();
    for (final s in sessions) {
      await s.dispose();
    }
    if (!_statusController.isClosed) await _statusController.close();
    if (!_messageController.isClosed) await _messageController.close();
  }
}
