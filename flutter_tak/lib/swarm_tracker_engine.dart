import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'chat_logic.dart';
import 'rtc_p2p_engine.dart';
import 'swarm_ws.dart';

typedef SwarmSocketConnector = Future<SwarmWebSocket> Function(String url);

/// Connects to decentralized WebTorrent (`wss://`) trackers under the room's fixed
/// `info_hash` so peers discover each other and trade E2EE-encrypted WebRTC offers/answers
/// without relying on `ntfy` servers.
class SwarmTrackerEngine {
  final String roomPin;
  final String localClientId;
  final String myHandle;
  final RtcP2pEngine rtcEngine;
  final List<String> trackerUrls;
  final void Function(String peerClientId, String trackerUrl)? onPeerDiscovered;
  final void Function(String peerClientId)? onPeerWebRtcTimeout;
  final Future<SwarmWebSocket> Function(String url) _connector;

  late final String infoHash20;
  late final String myPeerId20;

  final Map<String, SwarmWebSocket> _sockets = {};
  final Map<String, StreamSubscription<String>> _subs = {};
  final Map<String, String> _trackerStatuses = {};
  final Map<String, int> _trackerSwarmCounts = {};
  final Map<String, Timer> _reconnectTimers = {};
  final Map<String, Timer> _rtcTimeoutTimers = {};
  final Set<String> _handledOfferKeys = {};
  Timer? _keepaliveTimer;
  DateTime _lastOfferBurstAt = DateTime.fromMillisecondsSinceEpoch(0);
  bool _started = false;
  bool _disposed = false;
  int _offerSeq = 0;

  final StreamController<String> _statusController = StreamController<String>.broadcast();

  SwarmTrackerEngine({
    required this.roomPin,
    required this.localClientId,
    required this.myHandle,
    required this.rtcEngine,
    List<String>? trackerUrls,
    this.onPeerDiscovered,
    this.onPeerWebRtcTimeout,
    SwarmSocketConnector? socketConnector,
  })  : trackerUrls = List<String>.unmodifiable(
          (trackerUrls != null && trackerUrls.isNotEmpty)
              ? trackerUrls
              : ChatLogic.defaultSwarmTrackers,
        ),
        _connector = socketConnector ?? ((url) => SwarmWebSocket.connect(url)) {
    infoHash20 = ChatLogic.getSwarmInfoHash20(roomPin);
    myPeerId20 = _buildPeerId20(localClientId);
  }

  Stream<String> get onStatusChanged => _statusController.stream;

  Map<String, String> get trackerStatuses => Map<String, String>.unmodifiable(_trackerStatuses);

  int get connectedTrackerCount =>
      _sockets.length;

  int get reportedSwarmPeerCount =>
      _trackerSwarmCounts.values.fold(0, (best, val) => val > best ? val : best);

  /// Wraps an encrypted `"v2:..."` payload in minimal valid SDP headers so strict
  /// WebTorrent trackers accept and route it without seeing plaintext WebRTC IPs.
  static String wrapEncryptedSdp(String encryptedBlob) {
    return 'v=0\r\no=- 0 0 IN IP4 127.0.0.1\r\ns=-\r\nt=0 0\r\na=texttalk:$encryptedBlob\r\n';
  }

  /// Extracts the `"v2:..."` ciphertext blob from an incoming tracker SDP envelope.
  static String unwrapEncryptedSdp(String rawSdp) {
    final trimmed = rawSdp.trim();
    if (trimmed.startsWith('v2:')) return trimmed;
    for (final line in rawSdp.split(RegExp(r'\r?\n'))) {
      final t = line.trim();
      if (t.startsWith('a=texttalk:')) {
        return t.substring('a=texttalk:'.length).trim();
      }
    }
    return trimmed;
  }

  static String _buildPeerId20(String seed) {
    final clean = seed.replaceAll(RegExp(r'[^A-Za-z0-9]'), '');
    final rand = Random.secure();
    const chars = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789';
    final buf = StringBuffer('-TT0100-');
    if (clean.length >= 12) {
      buf.write(clean.substring(clean.length - 12));
    } else {
      buf.write(clean);
      while (buf.length < 20) {
        buf.write(chars[rand.nextInt(chars.length)]);
      }
    }
    return buf.toString().substring(0, 20);
  }

  String _nextOfferId20() {
    _offerSeq++;
    final seqStr = _offerSeq.toRadixString(36).padLeft(4, '0');
    final stamp = (DateTime.now().microsecondsSinceEpoch & 0xFFFFFFFF).toRadixString(36).padLeft(7, '0');
    final raw = 'OFR$seqStr${stamp}TT0000000';
    return raw.substring(0, 20);
  }

  Future<void> start() async {
    if (_disposed || _started) return;
    _started = true;

    for (final url in trackerUrls) {
      _trackerStatuses[url] = 'Connecting';
    }
    _emitStatus();

    for (final url in trackerUrls) {
      unawaited(_connectTracker(url));
    }

    _keepaliveTimer = Timer.periodic(const Duration(seconds: 25), (_) {
      if (_disposed || !_started) return;
      unawaited(_reannounceIfNeeded());
    });
  }

  Future<void> _connectTracker(String trackerUrl) async {
    if (_disposed || !_started) return;
    try {
      final ws = await _connector(trackerUrl);
      if (_disposed || !_started) {
        await ws.close();
        return;
      }

      await _subs[trackerUrl]?.cancel();
      await _sockets[trackerUrl]?.close();

      _sockets[trackerUrl] = ws;
      _trackerStatuses[trackerUrl] = 'Connected';
      _emitStatus();

      _subs[trackerUrl] = ws.messages.listen(
        (raw) => unawaited(_handleTrackerMessage(trackerUrl, ws, raw)),
        onError: (_) => _scheduleReconnect(trackerUrl),
        onDone: () => _scheduleReconnect(trackerUrl),
      );

      final offers = await _buildEncryptedOffers(count: 3);
      if (_disposed || !_started || _sockets[trackerUrl] != ws) return;
      if (offers.isNotEmpty) {
        _lastOfferBurstAt = DateTime.now();
      }

      ws.sendText(jsonEncode({
        'action': 'announce',
        'info_hash': infoHash20,
        'peer_id': myPeerId20,
        'uploaded': 0,
        'downloaded': 0,
        'left': 1,
        'event': 'started',
        'numwant': 5,
        if (offers.isNotEmpty) 'offers': offers,
      }));
    } catch (_) {
      _trackerStatuses[trackerUrl] = 'Offline / Retry';
      _emitStatus();
      _scheduleReconnect(trackerUrl);
    }
  }

  void _scheduleReconnect(String trackerUrl) {
    _sockets.remove(trackerUrl);
    unawaited(_subs.remove(trackerUrl)?.cancel());
    if (_disposed || !_started) return;
    _trackerStatuses[trackerUrl] = 'Reconnecting';
    _emitStatus();
    _reconnectTimers[trackerUrl]?.cancel();
    _reconnectTimers[trackerUrl] = Timer(const Duration(seconds: 6), () {
      if (_disposed || !_started) return;
      unawaited(_connectTracker(trackerUrl));
    });
  }

  Future<List<Map<String, dynamic>>> _buildEncryptedOffers({required int count}) async {
    final offers = <Map<String, dynamic>>[];
    for (int i = 0; i < count; i++) {
      if (_disposed || !_started) break;
      final offerId = _nextOfferId20();
      final offerData = await rtcEngine.createSwarmOffer(offerId);
      if (offerData == null) continue;
      final sdp = offerData['sdp'];
      if (sdp == null || sdp.isEmpty) continue;
      final encrypted = await ChatLogic.encryptPayload({
        'type': 'wt_offer',
        'sender': myHandle,
        'client_id': localClientId,
        'sdp': sdp,
      }, roomPin);
      offers.add({
        'offer_id': offerId,
        'offer': {
          'type': 'offer',
          'sdp': wrapEncryptedSdp(encrypted),
        },
      });
    }
    return offers;
  }

  Future<void> _reannounceIfNeeded() async {
    if (_disposed || !_started || _sockets.isEmpty) return;
    final knownOthers = (reportedSwarmPeerCount - 1).clamp(0, 12);
    final needsPeers = !rtcEngine.isConnected || rtcEngine.openChannelCount < knownOthers;
    final offerCount = !rtcEngine.isConnected
        ? 2
        : (knownOthers - rtcEngine.openChannelCount + 1).clamp(2, 4);
    final offers = needsPeers
        ? await _buildEncryptedOffers(count: offerCount)
        : const <Map<String, dynamic>>[];
    if (_disposed || !_started) return;
    if (offers.isNotEmpty) {
      _lastOfferBurstAt = DateTime.now();
    }
    for (final ws in List<SwarmWebSocket>.from(_sockets.values)) {
      ws.sendText(jsonEncode({
        'action': 'announce',
        'info_hash': infoHash20,
        'peer_id': myPeerId20,
        'uploaded': 0,
        'downloaded': 0,
        'left': 1,
        'numwant': 5,
        if (offers.isNotEmpty) 'offers': offers,
      }));
    }
  }

  Future<void> _handleTrackerMessage(
    String trackerUrl,
    SwarmWebSocket ws,
    String rawText,
  ) async {
    if (_disposed || !_started) return;
    try {
      final decoded = jsonDecode(rawText);
      if (decoded is! Map<String, dynamic>) return;

      final failure = decoded['failure reason'];
      if (failure != null) {
        _trackerStatuses[trackerUrl] = 'Error: $failure';
        _emitStatus();
        return;
      }

      if (decoded['incomplete'] is int) {
        final nextCount = decoded['incomplete'] as int;
        _trackerSwarmCounts[trackerUrl] = nextCount;
        _emitStatus();
        if (decoded['offer'] == null &&
            decoded['answer'] == null &&
            nextCount > rtcEngine.openChannelCount + 1 &&
            DateTime.now().difference(_lastOfferBurstAt).inSeconds >= 6) {
          _lastOfferBurstAt = DateTime.now();
          unawaited(_reannounceIfNeeded());
        }
      }

      final remoteTrackerPeerId = (decoded['peer_id'] ?? '').toString();
      if (remoteTrackerPeerId == myPeerId20) return;

      final offerObj = decoded['offer'];
      final offerId = (decoded['offer_id'] ?? '').toString();
      if (offerObj is Map && offerId.isNotEmpty && remoteTrackerPeerId.isNotEmpty) {
        final dedupKey = '$remoteTrackerPeerId:$offerId';
        if (_handledOfferKeys.contains(dedupKey)) return;
        _handledOfferKeys.add(dedupKey);
        if (_handledOfferKeys.length > 200) {
          _handledOfferKeys.remove(_handledOfferKeys.first);
        }

        final wrappedSdp = (offerObj['sdp'] ?? '').toString();
        final blob = unwrapEncryptedSdp(wrappedSdp);
        final payload = await ChatLogic.decryptPayload(blob, roomPin);
        if (payload == null) return;

        final remoteClientId = (payload['client_id'] ?? '').toString().trim();
        final remoteSdp = (payload['sdp'] ?? '').toString();
        if (remoteClientId.isEmpty || remoteClientId == localClientId || remoteSdp.isEmpty) {
          return;
        }

        _markPeerDiscovered(remoteClientId, trackerUrl);

        final answerSdp = await rtcEngine.acceptSwarmOffer(
          peerClientId: remoteClientId,
          sdp: remoteSdp,
        );
        if (answerSdp == null || answerSdp.isEmpty || _disposed || !_started) return;

        final encryptedAnswer = await ChatLogic.encryptPayload({
          'type': 'wt_answer',
          'sender': myHandle,
          'client_id': localClientId,
          'sdp': answerSdp,
        }, roomPin);
        ws.sendText(jsonEncode({
          'action': 'announce',
          'info_hash': infoHash20,
          'peer_id': myPeerId20,
          'to_peer_id': remoteTrackerPeerId,
          'offer_id': offerId,
          'answer': {
            'type': 'answer',
            'sdp': wrapEncryptedSdp(encryptedAnswer),
          },
        }));
        return;
      }

      final answerObj = decoded['answer'];
      if (answerObj is Map && offerId.isNotEmpty) {
        final wrappedSdp = (answerObj['sdp'] ?? '').toString();
        final blob = unwrapEncryptedSdp(wrappedSdp);
        final payload = await ChatLogic.decryptPayload(blob, roomPin);
        if (payload == null) return;

        final remoteClientId = (payload['client_id'] ?? '').toString().trim();
        final remoteSdp = (payload['sdp'] ?? '').toString();
        if (remoteClientId.isEmpty || remoteClientId == localClientId || remoteSdp.isEmpty) {
          return;
        }

        _markPeerDiscovered(remoteClientId, trackerUrl);

        await rtcEngine.completeSwarmOffer(
          offerId: offerId,
          peerClientId: remoteClientId,
          sdp: remoteSdp,
        );
      }
    } catch (_) {}
  }

  void _markPeerDiscovered(String remoteClientId, String trackerUrl) {
    onPeerDiscovered?.call(remoteClientId, trackerUrl);
    _rtcTimeoutTimers[remoteClientId]?.cancel();
    _rtcTimeoutTimers[remoteClientId] = Timer(const Duration(seconds: 7), () {
      _rtcTimeoutTimers.remove(remoteClientId);
      if (_disposed || !_started) return;
      if (!rtcEngine.openPeerIds.contains(remoteClientId)) {
        onPeerWebRtcTimeout?.call(remoteClientId);
      }
    });
  }

  void _emitStatus() {
    if (_disposed || _statusController.isClosed) return;
    _statusController.add('Swarm trackers: $connectedTrackerCount/${trackerUrls.length}');
  }

  Future<void> stop() async {
    _started = false;
    _keepaliveTimer?.cancel();
    _keepaliveTimer = null;
    for (final t in _reconnectTimers.values) {
      t.cancel();
    }
    _reconnectTimers.clear();
    for (final t in _rtcTimeoutTimers.values) {
      t.cancel();
    }
    _rtcTimeoutTimers.clear();
    for (final sub in _subs.values) {
      await sub.cancel();
    }
    _subs.clear();
    for (final ws in _sockets.values) {
      await ws.close();
    }
    _sockets.clear();
    _emitStatus();
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    await stop();
    if (!_statusController.isClosed) {
      await _statusController.close();
    }
  }
}
