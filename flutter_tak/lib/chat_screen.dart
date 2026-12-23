import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:file_picker/file_picker.dart';
import 'chat_logic.dart';
import 'p2p_socket_engine.dart';
import 'rtc_p2p_engine.dart';
import 'room_torrent_manager.dart';
import 'swarm_tracker_engine.dart';
import 'platform_io.dart';
import 'theme_engine.dart';

enum MessageStatus { sending, sent, delivered, failed }

class ChatMessage {
  final String id;
  final String sender;
  final String? senderClientId;
  String text;
  final bool isMe;
  final bool isFile;
  final String? fileName;
  String? filePath;
  final String? torrentId;
  final DateTime timestamp;
  MessageStatus status;

  ChatMessage({
    String? id,
    required this.sender,
    this.senderClientId,
    required this.text,
    required this.isMe,
    this.isFile = false,
    this.fileName,
    this.filePath,
    this.torrentId,
    this.status = MessageStatus.delivered,
    DateTime? timestamp,
  })  : id = id ?? "msg_${DateTime.now().microsecondsSinceEpoch}",
        timestamp = timestamp ?? DateTime.now();
}

class ChatScreen extends StatefulWidget {
  final String handle;
  final String roomPin;
  final String relayUrl;
  final VoidCallback onExit;
  final bool enableNetwork;
  final P2pSocketEngine? socketEngineOverride;
  final RtcP2pEngine? rtcEngineOverride;
  final String? localClientIdOverride;
  final RoomTorrentManager? torrentManager;
  final VoidCallback? onOpenTorrentsTab;

  const ChatScreen({
    Key? key,
    required this.handle,
    required this.roomPin,
    this.relayUrl = ChatLogic.defaultRelay,
    required this.onExit,
    this.enableNetwork = true,
    this.socketEngineOverride,
    this.rtcEngineOverride,
    this.localClientIdOverride,
    this.torrentManager,
    this.onOpenTorrentsTab,
  }) : super(key: key);

  @override
  State<ChatScreen> createState() => ChatScreenState();
}

class ChatScreenState extends State<ChatScreen> {
  final List<ChatMessage> _messages = [];
  final TextEditingController _textController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  StreamSubscription<Map<String, dynamic>>? _subscription;
  StreamSubscription<String>? _socketStatusSub;
  StreamSubscription<Map<String, dynamic>>? _socketMsgSub;
  StreamSubscription<String>? _rtcStatusSub;
  StreamSubscription<Map<String, dynamic>>? _rtcMsgSub;
  StreamSubscription<String>? _swarmStatusSub;

  late final P2pSocketEngine _p2pSocketEngine;
  late final bool _ownsSocketEngine;
  late final bool _ownsRtcEngine;
  late final RoomTorrentManager _torrentManager;
  late final bool _ownsTorrentManager;
  RtcP2pEngine? _rtcP2pEngine;
  SwarmTrackerEngine? _swarmTrackerEngine;
  bool _useSwarmTrackers = true;
  String _connectionStatusText = "🧲 SEEKING SWARM PEERS";

  final Map<String, Map<int, String>> _incomingFileChunks = {};
  final Map<String, Map<int, Uint8List>> _incomingBinaryFileChunks = {};
  final Map<String, String> _incomingFileNames = {};
  final Map<String, int> _incomingFileTotals = {};
  final Map<String, ChatMessage> _incomingMsgMap = {};
  final Map<String, Timer> _chunkStallTimers = {};
  final Map<String, int> _chunkNackAttempts = {};
  final Map<String, Map<int, Map<String, dynamic>>> _recentSentFileChunks = {};
  final Set<String> _lanPeerClientIds = {};
  final Set<String> _cloudPeerClientIds = {};
  final Set<String> _gatewayRemotePeerIds = {};
  final Set<String> _gatewayRtcPeerIds = {};
  final Map<String, Set<String>> _rtcBridgedLanPeersByGateway = {};
  final Set<String> _rtcObservedBridgedPeerIds = {};
  final Map<String, Color> _assignedSenderColors = {};
  final Map<String, Map<int, Map<String, dynamic>>> _roomFeedLog = {};
  int _localFeedSeq = 0;
  Timer? _cloudJoinFallbackTimer;
  bool _wasLanGateway = true;

  void _recordFeedPacket(Map<String, dynamic> packet) {
    final type = (packet['type'] ?? '').toString();
    final msgId = (packet['msg_id'] ?? '').toString();
    if (type != 'text' || msgId.startsWith('join_')) return;
    final author = (packet['feed_author'] ?? packet['client_id'] ?? '').toString();
    final rawSeq = packet['feed_seq'];
    final seq = rawSeq is int ? rawSeq : int.tryParse('${rawSeq ?? ''}');
    if (author.isEmpty || seq == null || seq <= 0) return;

    final cleanCopy = Map<String, dynamic>.from(packet)..remove('_relay_time');
    final authorLog = _roomFeedLog.putIfAbsent(author, () => {});
    authorLog[seq] = cleanCopy;
    if (authorLog.length > 100) {
      final oldestKey = authorLog.keys.reduce((a, b) => a < b ? a : b);
      authorLog.remove(oldestKey);
    }
  }

  void _sendFeedHave() {
    if (!_hasAnyDirectP2p) return;
    final summary = <String, int>{};
    _roomFeedLog.forEach((author, entries) {
      if (entries.isNotEmpty) {
        summary[author] = entries.keys.reduce((a, b) => a > b ? a : b);
      }
    });
    if (summary.isEmpty) return;
    unawaited(_sendDirectAll({
      'type': '_feed_have',
      'client_id': _effectiveClientId,
      'feeds': summary,
    }));
  }

  void _cacheSentChunk(String fileId, int idx, Map<String, dynamic> pkt) {
    if (!_recentSentFileChunks.containsKey(fileId) && _recentSentFileChunks.length >= 2) {
      _recentSentFileChunks.remove(_recentSentFileChunks.keys.first);
    }
    _recentSentFileChunks.putIfAbsent(fileId, () => {})[idx] = pkt;
  }

  bool _showEmojiBar = false;

  final List<String> _quickEmojis = ['👍', '🔥', '🔒', '🚀', '💬', '⚡', '🎧', '🔊', '❤️', '😊'];

  @override
  void initState() {
    super.initState();
    _ownsSocketEngine = widget.socketEngineOverride == null;
    _ownsRtcEngine = widget.rtcEngineOverride == null;
    _ownsTorrentManager = widget.torrentManager == null;
    _torrentManager = widget.torrentManager ?? RoomTorrentManager();
    _p2pSocketEngine = widget.socketEngineOverride ?? P2pSocketEngine();
    _torrentManager.bindSession(
      roomPin: widget.roomPin,
      localClientId: _effectiveClientId,
      myHandle: widget.handle,
      sendDirectPacket: _sendDirectAll,
      sendControlPacket: (pkt) => _sendDirectOrCloud(pkt, alwaysIncludeCloud: false),
      onPeerTorrentAdded: (torrent) {
        if (!mounted) return;
        final isAlreadyVerified = torrent.state == RoomTorrentState.completed ||
            torrent.state == RoomTorrentState.seeding;
        final label = isAlreadyVerified
            ? '✅ Verified on disk (Seeding 100%): ${torrent.isFolder ? "${torrent.fileName}/ (${torrent.fileCount} files)" : torrent.fileName} (${RoomTorrent.formatBytes(torrent.fileSize)})'
            : (torrent.isFolder
                ? '📁 Shared Folder Torrent: ${torrent.fileName}/ (${torrent.fileCount} files • ${RoomTorrent.formatBytes(torrent.fileSize)})'
                : '🧲 Shared File Torrent: ${torrent.fileName} (${RoomTorrent.formatBytes(torrent.fileSize)})');
        _addMessage(ChatMessage(
          sender: torrent.ownerHandle,
          senderClientId: torrent.ownerClientId,
          text: label,
          isMe: false,
          isFile: true,
          fileName: torrent.fileName,
          torrentId: torrent.torrentId,
          timestamp: torrent.createdAt,
        ));
      },
    );
    if (widget.enableNetwork) {
      _initSocketEngine();
    } else {
      if (widget.rtcEngineOverride != null) {
        _rtcP2pEngine = widget.rtcEngineOverride;
        _attachRtcListeners();
        if (widget.socketEngineOverride == null) {
          _refreshConnectionStatusText();
        }
      }
      if (widget.socketEngineOverride != null) {
        _socketStatusSub = _p2pSocketEngine.onStatusChanged.listen((_) {
          _onLanTopologyChanged();
        });
        _socketMsgSub = _p2pSocketEngine.onP2pMessage.listen((packet) {
          final cid = (packet['client_id'] ?? '').toString();
          if (cid.isNotEmpty && cid != _effectiveClientId) {
            _lanPeerClientIds.add(cid);
          }
          _processIncomingPacket(packet, source: 'lan');
        });
        _onLanTopologyChanged();
      }
    }
    _startSession();
  }

  /// Exposes read-only snapshot of messages and pending ACK-ACK timers for internal test harnesses.
  List<ChatMessage> get debugMessages => List<ChatMessage>.unmodifiable(_messages);
  int get debugPendingAckAckCount => _pendingAckAckTimers.length;
  bool get debugIsLanGateway => _isLanGateway;
  String get debugConnectionStatusText => _connectionStatusText;
  Future<void> debugProcessIncomingPacket(
    Map<String, dynamic> packet, {
    String source = 'local',
  }) =>
      _processIncomingPacket(packet, source: source);

  String get _effectiveClientId => widget.localClientIdOverride ?? ChatLogic.myClientId;

  Set<String> get _activeLanPeerIds {
    if (!_p2pSocketEngine.isDirectConnected) return const <String>{};
    return _p2pSocketEngine.connectedLanClientIds.isNotEmpty
        ? _p2pSocketEngine.connectedLanClientIds
        : _lanPeerClientIds;
  }

  /// Deterministic LAN leader election: smallest client_id among connected LAN peers + self.
  bool get _isLanGateway {
    if (!_p2pSocketEngine.isDirectConnected) return true;
    final peers = _activeLanPeerIds;
    if (peers.isEmpty) return true;
    final all = {...peers, _effectiveClientId};
    final leaderId = all.reduce((a, b) => a.compareTo(b) < 0 ? a : b);
    return leaderId == _effectiveClientId;
  }

  bool get _hasAnyDirectP2p =>
      _p2pSocketEngine.isDirectConnected || (_rtcP2pEngine?.isConnected ?? false);

  bool get _hasCloudOnlyPeers {
    final lanIds = _activeLanPeerIds;
    if (!_isLanGateway) {
      return _gatewayRemotePeerIds.any(
        (id) => !lanIds.contains(id) && !_gatewayRtcPeerIds.contains(id),
      );
    }
    final rtcIds = _rtcP2pEngine?.openPeerIds ?? const <String>{};
    return _cloudPeerClientIds.any(
      (id) => !lanIds.contains(id) && !rtcIds.contains(id),
    );
  }

  Future<bool> _sendDirectAll(Map<String, dynamic> packet) async {
    final outbound = Map<String, dynamic>.from(packet);
    outbound.putIfAbsent('client_id', () => _effectiveClientId);
    bool sentAny = false;
    if (_p2pSocketEngine.isDirectConnected) {
      if (await _p2pSocketEngine.sendSocketData(outbound)) {
        sentAny = true;
      }
    }
    if (_isLanGateway && (_rtcP2pEngine?.isConnected ?? false)) {
      if (await _rtcP2pEngine!.sendPacket(outbound)) {
        sentAny = true;
      }
    }
    return sentAny;
  }

  Future<bool> Function(Map<String, dynamic> packet)? _getActiveDirectSender() {
    final hasLan = _p2pSocketEngine.isDirectConnected;
    final hasRtc = _isLanGateway && (_rtcP2pEngine?.isConnected ?? false);
    if (!hasLan && !hasRtc) return null;
    if (hasLan && hasRtc) return _sendDirectAll;
    if (hasLan) return _p2pSocketEngine.sendSocketData;
    return _rtcP2pEngine!.sendPacket;
  }

  Future<bool> _sendDirectOrCloud(
    Map<String, dynamic> packet, {
    bool alwaysIncludeCloud = false,
  }) async {
    final outbound = Map<String, dynamic>.from(packet);
    outbound.putIfAbsent('client_id', () => _effectiveClientId);

    final sentDirect = await _sendDirectAll(outbound);
    bool sentCloud = false;
    final allowCloud = _isLanGateway || !sentDirect;
    if (widget.enableNetwork && allowCloud && (alwaysIncludeCloud || !sentDirect || _hasCloudOnlyPeers)) {
      sentCloud = await ChatLogic.sendCloudMessage(widget.relayUrl, widget.roomPin, outbound);
    }
    return sentDirect || sentCloud;
  }

  void _broadcastGatewayState() {
    if (!_isLanGateway) return;
    final lanIds = _activeLanPeerIds;
    final remotePeers = _cloudPeerClientIds.where((id) => !lanIds.contains(id)).toList();
    final rtcPeers = _rtcP2pEngine?.openPeerIds.toList() ?? const <String>[];
    final payload = {
      'type': '_lan_state',
      'client_id': _effectiveClientId,
      'lan_peers': lanIds.toList(),
      'remote_peers': remotePeers,
      'rtc_peers': rtcPeers,
    };
    if (_p2pSocketEngine.isDirectConnected) {
      unawaited(_p2pSocketEngine.sendSocketData(payload));
    }
    if (_rtcP2pEngine?.isConnected ?? false) {
      unawaited(_rtcP2pEngine!.sendPacket(payload));
    }
  }

  void _onLanTopologyChanged() {
    if (!_p2pSocketEngine.isDirectConnected) {
      // Preserve former LAN peers as cloud-reachable candidates on 4G handoff before clearing LAN state.
      _cloudPeerClientIds.addAll(_lanPeerClientIds);
      _lanPeerClientIds.clear();
      _gatewayRemotePeerIds.clear();
      _gatewayRtcPeerIds.clear();
    } else if (_p2pSocketEngine.connectedLanClientIds.isNotEmpty) {
      final prevLan = Set<String>.from(_lanPeerClientIds);
      final currentLan = _p2pSocketEngine.connectedLanClientIds;
      for (final droppedId in prevLan.difference(currentLan)) {
        _cloudPeerClientIds.add(droppedId);
      }
      _lanPeerClientIds
        ..clear()
        ..addAll(currentLan);
    }

    final lanIds = _activeLanPeerIds;
    final nowGateway = _isLanGateway;

    if (!nowGateway) {
      // Non-leader delegates outside WebRTC/Swarm/ntfy to the elected LAN gateway leader.
      _cloudJoinFallbackTimer?.cancel();
      unawaited(_swarmTrackerEngine?.stop());
      if (_rtcP2pEngine != null &&
          (_rtcP2pEngine!.knownPeerIds.isNotEmpty || _rtcP2pEngine!.isConnected)) {
        unawaited(_rtcP2pEngine!.closeAll());
      }
    } else {
      if (_useSwarmTrackers && _swarmTrackerEngine != null) {
        unawaited(_swarmTrackerEngine!.start());
      }
      // Close any redundant WebRTC session for peers now directly reachable on LAN.
      for (final lanId in lanIds) {
        if (_rtcP2pEngine?.knownPeerIds.contains(lanId) ?? false) {
          unawaited(_rtcP2pEngine!.closePeer(lanId));
        }
      }
      // If we just became leader (failover or Wi-Fi -> 4G handoff), dial WebRTC to remote peers.
      if (!_wasLanGateway) {
        for (final remoteId in _cloudPeerClientIds) {
          if (!lanIds.contains(remoteId)) {
            unawaited(_rtcP2pEngine?.onPeerSeen(remoteId));
          }
        }
      }
      _broadcastGatewayState();
    }

    if (hasLanConnectedPeers) {
      _sendFeedHave();
      _torrentManager.broadcastLoadedTorrents();
    }

    _wasLanGateway = nowGateway;
    _refreshConnectionStatusText();
  }

  bool get hasLanConnectedPeers => _p2pSocketEngine.isDirectConnected;

  int _effectiveRtcTotalPeerCount() {
    final directRtcIds = _rtcP2pEngine?.openPeerIds ?? const <String>{};
    final lanIds = _activeLanPeerIds;
    final bridgedIds = <String>{};
    for (final gwId in directRtcIds) {
      final gwLan = _rtcBridgedLanPeersByGateway[gwId];
      if (gwLan != null) {
        for (final id in gwLan) {
          if (id != _effectiveClientId && !directRtcIds.contains(id) && !lanIds.contains(id)) {
            bridgedIds.add(id);
          }
        }
      }
    }
    for (final id in _rtcObservedBridgedPeerIds) {
      if (id != _effectiveClientId && !directRtcIds.contains(id) && !lanIds.contains(id)) {
        bridgedIds.add(id);
      }
    }
    final directCount = directRtcIds.isNotEmpty
        ? directRtcIds.length
        : (_rtcP2pEngine?.openChannelCount ?? 0);
    return directCount + bridgedIds.length;
  }

  void _refreshConnectionStatusText() {
    if (!mounted) return;
    setState(() {
      final hasLan = _p2pSocketEngine.isDirectConnected;
      final hasRtc = _isLanGateway && (_rtcP2pEngine?.isConnected ?? false);
      final lanIds = _activeLanPeerIds;
      final lanCount = lanIds.isNotEmpty ? lanIds.length : _p2pSocketEngine.activePeerCount;

      if (hasLan && !_isLanGateway) {
        final outsideIds = <String>{..._gatewayRemotePeerIds, ..._gatewayRtcPeerIds}
          ..remove(_effectiveClientId)
          ..removeAll(lanIds);
        final totalPeers = lanCount + outsideIds.length;
        _connectionStatusText =
            "⚡ VIA LAN GATEWAY ($totalPeers ${totalPeers == 1 ? 'PEER' : 'PEERS'})";
      } else if (hasLan && hasRtc) {
        final totalRtc = _effectiveRtcTotalPeerCount();
        _connectionStatusText =
            "⚡ LAN GATEWAY ($lanCount LAN + $totalRtc WEBRTC)";
      } else if (hasLan) {
        final cloudOnlyCount = _cloudPeerClientIds
            .where((id) => id != _effectiveClientId && !lanIds.contains(id))
            .length;
        if (cloudOnlyCount > 0) {
          _connectionStatusText =
              "⚡ LAN GATEWAY ($lanCount LAN + $cloudOnlyCount CLOUD)";
        } else {
          _connectionStatusText =
              "⚡ LAN GATEWAY ($lanCount ${lanCount == 1 ? 'PEER' : 'PEERS'})";
        }
      } else if (hasRtc) {
        final totalRtc = _effectiveRtcTotalPeerCount();
        _connectionStatusText =
            "⚡ DIRECT WEBRTC P2P ($totalRtc ${totalRtc == 1 ? 'PEER' : 'PEERS'})";
      } else {
        final swarmTrackers = _swarmTrackerEngine?.connectedTrackerCount ?? 0;
        final totalTrackers = _swarmTrackerEngine?.trackerUrls.length ?? 0;
        if (_useSwarmTrackers && swarmTrackers > 0) {
          final swarmPeers = _swarmTrackerEngine?.reportedSwarmPeerCount ?? 0;
          _connectionStatusText = swarmPeers > 1
              ? "🧲 SWARM TRACKER ($swarmPeers IN ROOM) - PUNCHING P2P"
              : "🧲 SWARM TRACKER READY ($swarmTrackers/$totalTrackers)";
        } else if (ChatLogic.enableDnsStealthMode &&
            ChatLogic.activeEnvironment == NetworkEnvironment.dnsStealth) {
          _connectionStatusText = "🛡️ DNS STEALTH MODE (CAPTIVE PORTAL BYPASS)";
        } else if (_useSwarmTrackers) {
          _connectionStatusText = "🧲 SEEKING SWARM PEERS / RELAY";
        } else {
          _connectionStatusText = "🌐 E2EE CLOUD RELAY";
        }
      }
    });
  }

  void _attachRtcListeners() {
    final rtc = _rtcP2pEngine;
    if (rtc == null) return;
    _rtcStatusSub = rtc.onStatusChanged.listen((_) {
      final openRtc = rtc.openPeerIds;
      _rtcBridgedLanPeersByGateway.removeWhere((gwId, _) => !openRtc.contains(gwId));
      if (openRtc.isEmpty) {
        _rtcObservedBridgedPeerIds.clear();
      } else {
        _sendFeedHave();
        _torrentManager.broadcastLoadedTorrents();
      }
      _broadcastGatewayState();
      _refreshConnectionStatusText();
    });
    _rtcMsgSub = rtc.onMessage.listen((packet) {
      _processIncomingPacket(packet, source: 'rtc');
    });
  }

  void _initSocketEngine() {
    _socketStatusSub = _p2pSocketEngine.onStatusChanged.listen((status) {
      _onLanTopologyChanged();
    });

    _socketMsgSub = _p2pSocketEngine.onP2pMessage.listen((packet) {
      final cid = (packet['client_id'] ?? '').toString();
      if (cid.isNotEmpty && cid != _effectiveClientId) {
        _lanPeerClientIds.add(cid);
      }
      _processIncomingPacket(packet, source: 'lan');
    });

    _rtcP2pEngine = widget.rtcEngineOverride ??
        RtcP2pEngine(
          localClientId: _effectiveClientId,
          myHandle: widget.handle,
          sendSignal: (signalPacket) =>
              ChatLogic.sendCloudMessage(widget.relayUrl, widget.roomPin, signalPacket),
        );
    _attachRtcListeners();

    unawaited(_initSwarmTrackerEngine());

    _p2pSocketEngine.initSession(
      widget.roomPin,
      widget.handle,
      clientId: _effectiveClientId,
    );
    _runSmartEnvironmentProbe();
  }

  Future<void> _initSwarmTrackerEngine() async {
    if (!widget.enableNetwork) return;
    final useSwarm = await ChatLogic.loadUseSwarmTrackers();
    final trackers = await ChatLogic.loadSwarmTrackers();
    if (!mounted || _rtcP2pEngine == null) return;
    _useSwarmTrackers = useSwarm;
    if (!useSwarm) {
      _refreshConnectionStatusText();
      return;
    }

    final engine = SwarmTrackerEngine(
      roomPin: widget.roomPin,
      localClientId: _effectiveClientId,
      myHandle: widget.handle,
      rtcEngine: _rtcP2pEngine!,
      trackerUrls: trackers,
      onPeerWebRtcTimeout: (peerId) {
        if (!mounted || _activeLanPeerIds.contains(peerId)) return;
        if (_cloudPeerClientIds.add(peerId)) {
          if (_isLanGateway) _broadcastGatewayState();
          _refreshConnectionStatusText();
        }
      },
    );
    _swarmTrackerEngine = engine;
    _swarmStatusSub = engine.onStatusChanged.listen((_) {
      _refreshConnectionStatusText();
    });
    if (_isLanGateway) {
      await engine.start();
    }
    _refreshConnectionStatusText();
  }

  Future<void> _runSmartEnvironmentProbe() async {
    final env = await ChatLogic.probeNetworkEnvironment(widget.relayUrl);
    if (mounted) {
      _refreshConnectionStatusText();
      if (ChatLogic.enableDnsStealthMode && env == NetworkEnvironment.dnsStealth && !_hasAnyDirectP2p) {
        setState(() {
          _connectionStatusText = "🛡️ DNS STEALTH MODE (CAPTIVE PORTAL BYPASS)";
        });
      }
    }
  }

  void _startSession() {
    _messages.add(
      ChatMessage(
        sender: "System",
        text: "Connected to Room ${ChatLogic.formatRoomDisplay(widget.roomPin)}! E2EE Active.",
        isMe: false,
      ),
    );

    if (!widget.enableNetwork) return;

    // Announce connection: send direct immediately; defer cloud ntfy join unless InMemoryRelayBus is active
    // or Swarm/LAN has not established direct P2P after 4 seconds (saves ntfy rate-limit quota).
    final joinMsgId = "join_${DateTime.now().microsecondsSinceEpoch}";
    final joinPacket = {
      "type": "text",
      "msg_id": joinMsgId,
      "sender": widget.handle,
      "text": "👋 Joined the chat room!",
      "timestamp": DateTime.now().millisecondsSinceEpoch,
      "client_id": _effectiveClientId,
    };
    _processedMeshFingerprints.add("text_$joinMsgId");
    if (ChatLogic.testRelayBus != null) {
      unawaited(_sendDirectOrCloud(joinPacket, alwaysIncludeCloud: true));
    } else {
      unawaited(_sendDirectAll(joinPacket));
      _cloudJoinFallbackTimer?.cancel();
      _cloudJoinFallbackTimer = Timer(const Duration(seconds: 4), () {
        if (!mounted || !_isLanGateway) return;
        if (!_hasAnyDirectP2p || _hasCloudOnlyPeers) {
          unawaited(ChatLogic.sendCloudMessage(widget.relayUrl, widget.roomPin, joinPacket));
        }
      });
    }

    // Listen to incoming remote peer cloud messages
    _subscription = ChatLogic.listenCloudMessages(
      widget.relayUrl,
      widget.roomPin,
      widget.handle,
      localClientId: widget.localClientIdOverride,
    ).listen((packet) {
      final cid = (packet['client_id'] ?? '').toString();
      final relayTime = packet['_relay_time'] is int ? packet['_relay_time'] as int : null;
      final isRecent = relayTime == null ||
          ((DateTime.now().millisecondsSinceEpoch ~/ 1000) - relayTime).abs() <= 45;
      if (isRecent && cid.isNotEmpty && cid != _effectiveClientId) {
        final added = _cloudPeerClientIds.add(cid);
        if (added) {
          if (_isLanGateway) {
            _broadcastGatewayState();
          }
          _refreshConnectionStatusText();
        }
      }
      _processIncomingPacket(packet, source: 'cloud');
    });
  }

  final Set<String> _processedMeshFingerprints = {};
  final Map<String, Timer> _pendingAckAckTimers = {};

  Future<void> _processIncomingPacket(
    Map<String, dynamic> packet, {
    String source = 'local',
  }) async {
    if (!mounted) return;
    final sender = packet['sender'] ?? 'Peer';
    final type = (packet['type'] ?? 'text').toString();
    final senderClientId = (packet['client_id'] ?? '').toString();

    // Never process packets originated by this client instance (prevents LAN mesh self-echo).
    if (senderClientId.isNotEmpty && senderClientId == _effectiveClientId) {
      return;
    }

    final relayTime = packet['_relay_time'] is int ? packet['_relay_time'] as int : null;
    final isRecent = relayTime == null ||
        ((DateTime.now().millisecondsSinceEpoch ~/ 1000) - relayTime).abs() <= 45;

    // Never replay stale cloud history for ephemeral peer-to-peer control, torrent, or LAN topology state.
    if (source == 'cloud' &&
        !isRecent &&
        (type.startsWith('_torrent_') || type.startsWith('_feed_') || type == '_lan_state')) {
      return;
    }

    if (type.startsWith('_torrent_')) {
      final targetId = (packet['target_id'] ?? '').toString();
      if (_isLanGateway && (targetId.isEmpty || targetId != _effectiveClientId)) {
        if (source == 'lan') {
          if (_p2pSocketEngine.activePeerCount > 1) {
            unawaited(_p2pSocketEngine.sendSocketData(packet));
          }
          if (_rtcP2pEngine?.isConnected ?? false) {
            unawaited(_rtcP2pEngine!.sendPacket(packet));
          }
          if (widget.enableNetwork && type != '_torrent_piece' && _hasCloudOnlyPeers) {
            unawaited(ChatLogic.sendCloudMessage(widget.relayUrl, widget.roomPin, packet));
          }
        } else if ((source == 'rtc' || source == 'cloud') && _p2pSocketEngine.isDirectConnected) {
          unawaited(_p2pSocketEngine.sendSocketData(packet));
        }
      }
      await _torrentManager.handleIncomingPacket(packet);
      return;
    }

    if (type == '_feed_have') {
      final rawFeeds = packet['feeds'];
      if (rawFeeds is! Map || _roomFeedLog.isEmpty) return;
      final peerFeeds = <String, int>{};
      rawFeeds.forEach((k, v) {
        final seq = v is int ? v : int.tryParse('$v') ?? 0;
        peerFeeds[k.toString()] = seq;
      });
      final missing = <Map<String, dynamic>>[];
      _roomFeedLog.forEach((author, entries) {
        final peerMax = peerFeeds[author] ?? 0;
        final sortedSeqs = entries.keys.where((s) => s > peerMax).toList()..sort();
        for (final seq in sortedSeqs) {
          final pkt = entries[seq];
          if (pkt != null) missing.add(pkt);
        }
      });
      for (final item in missing) {
        unawaited(_sendDirectAll({
          'type': '_feed_item',
          'client_id': _effectiveClientId,
          'item': item,
        }));
      }
      return;
    }

    if (type == '_feed_item') {
      final item = packet['item'];
      if (item is Map<String, dynamic>) {
        final replayed = Map<String, dynamic>.from(item);
        replayed['_relay_time'] = 0; // Suppress ACK flood timers on seeded feed replay.
        await _processIncomingPacket(replayed, source: source);
      }
      return;
    }

    if (type == '_lan_state') {
      final remote = packet['remote_peers'];
      final rtc = packet['rtc_peers'];
      final lan = packet['lan_peers'];
      if (source == 'rtc') {
        if (senderClientId.isNotEmpty) {
          final bridged = <String>{};
          if (lan is List) {
            for (final e in lan) {
              final id = e.toString();
              if (id.isNotEmpty && id != _effectiveClientId) {
                bridged.add(id);
              }
            }
          }
          _rtcBridgedLanPeersByGateway[senderClientId] = bridged;
        }
      } else {
        if (remote is List) {
          _gatewayRemotePeerIds
            ..clear()
            ..addAll(remote.map((e) => e.toString()));
        }
        if (rtc is List) {
          _gatewayRtcPeerIds
            ..clear()
            ..addAll(rtc.map((e) => e.toString()));
        }
      }
      _refreshConnectionStatusText();
      return;
    }

    if (source == 'rtc' &&
        isRecent &&
        senderClientId.isNotEmpty &&
        senderClientId != _effectiveClientId &&
        !(_rtcP2pEngine?.openPeerIds.contains(senderClientId) ?? false) &&
        !_activeLanPeerIds.contains(senderClientId)) {
      if (_rtcObservedBridgedPeerIds.add(senderClientId)) {
        _refreshConnectionStatusText();
      }
    }

    if (_isLanGateway &&
        isRecent &&
        senderClientId.isNotEmpty &&
        senderClientId != _effectiveClientId &&
        !_activeLanPeerIds.contains(senderClientId)) {
      unawaited(_rtcP2pEngine?.onPeerSeen(senderClientId));
    }

    if (type.startsWith('rtc_')) {
      if (!isRecent || !_isLanGateway) return;
      await _rtcP2pEngine?.handleSignalPacket(packet);
      return;
    }

    final msgId = packet['msg_id'] ?? '';
    final textContent = packet['text'] ?? '';
    final fileIdContent = packet['file_id'] ?? '';
    final chunkIdxContent = packet['chunk_idx'] ?? '';
    final timestampContent = packet['timestamp'] ?? '';

    // Include packet type and chunk index in fingerprint so messages, ACKs, and file chunks stay distinct.
    final fingerprint = msgId.toString().isNotEmpty
        ? "${type}_$msgId"
        : "${type}_${sender}_${textContent}_${fileIdContent}_${chunkIdxContent}_$timestampContent";

    // If packet has already been received & processed by this node, drop it to prevent loops
    if (_processedMeshFingerprints.contains(fingerprint)) return;
    _processedMeshFingerprints.add(fingerprint);

    if (type == 'text') {
      _recordFeedPacket(packet);
    }

    // Limit deduplication cache size to last 2000 packets
    if (_processedMeshFingerprints.length > 2000) {
      _processedMeshFingerprints.remove(_processedMeshFingerprints.first);
    }

    // LAN LEADER GATEWAY BRIDGING:
    // - Leader forwards LAN packets outward to WebRTC / Cloud (when cloud-only peers exist).
    // - Leader forwards outside (WebRTC / Cloud) packets inward to LAN peers.
    // - Non-leaders do not bridge back, preventing loops and duplicate cloud traffic.
    if (_isLanGateway && type != 'file_nack') {
      if (source == 'lan') {
        if (_p2pSocketEngine.activePeerCount > 1) {
          unawaited(_p2pSocketEngine.sendSocketData(packet));
        }
        if (_rtcP2pEngine?.isConnected ?? false) {
          unawaited(_rtcP2pEngine!.sendPacket(packet));
        }
        if (widget.enableNetwork && type != 'file_chunk' && _hasCloudOnlyPeers) {
          unawaited(ChatLogic.sendCloudMessage(widget.relayUrl, widget.roomPin, packet));
        }
      } else if (source == 'rtc' || source == 'cloud') {
        if (_p2pSocketEngine.isDirectConnected && isRecent) {
          unawaited(_p2pSocketEngine.sendSocketData(packet));
        }
      }
    }

    // 1. When receiving a recent non-chunk message (text/file), reply with reverse ACK over direct P2P only (avoids doubling ntfy requests).
    if (isRecent &&
        type != 'ack' &&
        type != 'ack_ack' &&
        type != 'file_chunk' &&
        type != 'file_nack' &&
        msgId.toString().isNotEmpty &&
        !msgId.toString().startsWith('join_') &&
        (_isLanGateway || source == 'lan')) {
      if (_hasAnyDirectP2p) {
        final ackPacket = {
          "type": "ack",
          "sender": widget.handle,
          "msg_id": msgId,
          "client_id": _effectiveClientId,
        };
        _sendDirectAll(ackPacket);
      }

      // Start a 3.5s detection timer for ACK-ACK confirmation
      _pendingAckAckTimers[msgId.toString()]?.cancel();
      _pendingAckAckTimers[msgId.toString()] = Timer(const Duration(milliseconds: 3500), () {
        _pendingAckAckTimers.remove(msgId.toString());
        if (!mounted) return;
        // If no ACK-ACK arrived in 3.5s, nested router double wall detected -> trigger outbound TCP connect
        final senderCandidates = List<String>.from(packet['p2p_candidates'] ?? []);
        for (final candidate in senderCandidates) {
          final parts = candidate.split(':');
          if (parts.length == 2) {
            _p2pSocketEngine.connectToPeerIp(parts[0], int.tryParse(parts[1]) ?? P2pSocketEngine.tcpPort);
          }
        }
      });
    }

    // 2. When receiving an ACK packet, mark message delivered & reply with ACK-ACK response
    if (type == 'ack') {
      final ackId = packet['msg_id'] ?? '';
      if (ackId.toString().isNotEmpty) {
        if (!mounted) return;
        setState(() {
          for (final msg in _messages) {
            if (msg.id == ackId) {
              msg.status = MessageStatus.delivered;
              break;
            }
          }
        });

        // Fire ACK-ACK return packet over direct P2P only to verify 2-way path (avoids doubling ntfy requests).
        if (_hasAnyDirectP2p) {
          final ackAckPacket = {
            "type": "ack_ack",
            "sender": widget.handle,
            "msg_id": ackId,
            "client_id": _effectiveClientId,
          };
          _sendDirectAll(ackAckPacket);
        }
      }
    } else if (type == 'ack_ack') {
      // 3. When receiving ACK-ACK, 2-way pipe is verified! Cancel nested router fallback timer
      final ackAckId = packet['msg_id'] ?? '';
      if (ackAckId.toString().isNotEmpty) {
        _pendingAckAckTimers[ackAckId.toString()]?.cancel();
        _pendingAckAckTimers.remove(ackAckId.toString());
      }
    } else if (type == 'text') {
      final text = packet['text'] ?? '';
      _addMessage(
        ChatMessage(
          sender: sender,
          senderClientId: senderClientId.isNotEmpty ? senderClientId : null,
          text: text,
          isMe: false,
          status: MessageStatus.delivered,
          timestamp: ChatLogic.extractPacketTimestamp(packet),
        ),
      );
    } else if (type == 'file_offer') {
      final fileId = packet['file_id'] ?? '';
      final name = ChatLogic.sanitizeFileName((packet['file_name'] ?? 'attachment.dat').toString());
      final size = packet['file_size'] as int? ?? 0;
      final candidates = List<String>.from(packet['p2p_candidates'] ?? []);

      final offerMsg = ChatMessage(
        sender: sender,
        senderClientId: senderClientId.isNotEmpty ? senderClientId : null,
        text: "📥 P2P File Offer: $name (${(size / 1024).toStringAsFixed(1)} KB). Establishing direct P2P highway...",
        isMe: false,
        isFile: true,
        fileName: name,
        timestamp: ChatLogic.extractPacketTimestamp(packet),
      );
      if (fileId.isNotEmpty) {
        _incomingMsgMap[fileId] = offerMsg;
      }
      _addMessage(offerMsg);

      for (final candidate in candidates) {
        final parts = candidate.split(':');
        if (parts.length == 2) {
          _p2pSocketEngine.connectToPeerIp(parts[0], int.tryParse(parts[1]) ?? P2pSocketEngine.tcpPort);
        }
      }
      if (senderClientId.isNotEmpty && !_lanPeerClientIds.contains(senderClientId)) {
        unawaited(_rtcP2pEngine?.ensureConnections(senderClientId));
      }

      if (widget.enableNetwork) {
        final acceptPacket = ChatLogic.buildFileAcceptPacket(
          sender: widget.handle,
          fileId: fileId,
          receiverCandidates: _p2pSocketEngine.getLocalCandidates(),
        );
        if (widget.localClientIdOverride != null) {
          acceptPacket['client_id'] = widget.localClientIdOverride;
        }
        ChatLogic.sendCloudMessage(widget.relayUrl, widget.roomPin, acceptPacket);
      }
    } else if (type == 'file_accept') {
      final candidates = List<String>.from(packet['p2p_candidates'] ?? []);

      for (final candidate in candidates) {
        final parts = candidate.split(':');
        if (parts.length == 2) {
          _p2pSocketEngine.connectToPeerIp(parts[0], int.tryParse(parts[1]) ?? P2pSocketEngine.tcpPort);
        }
      }
      if (senderClientId.isNotEmpty && !_lanPeerClientIds.contains(senderClientId)) {
        unawaited(_rtcP2pEngine?.ensureConnections(senderClientId));
      }
    } else if (type == 'file_nack') {
      final fileId = (packet['file_id'] ?? '').toString();
      final rawMissing = packet['missing_indices'];
      final cachedChunks = _recentSentFileChunks[fileId];
      if (fileId.isNotEmpty && rawMissing is List && cachedChunks != null) {
        for (final item in rawMissing.take(12)) {
          final idx = item is int ? item : int.tryParse('$item');
          if (idx == null) continue;
          final chunkPacket = cachedChunks[idx];
          if (chunkPacket != null) {
            await _sendDirectOrCloud(chunkPacket);
            await Future.delayed(const Duration(milliseconds: 120));
          }
        }
      }
    } else if (type == 'file_chunk') {
      final fileId = packet['file_id'] ?? '';
      final name = ChatLogic.sanitizeFileName((packet['file_name'] ?? 'attachment.dat').toString());
      final idx = packet['chunk_idx'] as int? ?? 0;
      final total = packet['total_chunks'] as int? ?? 1;
      final rawBinaryChunk = packet['file_bytes'];

      int currentReceived;
      if (rawBinaryChunk is Uint8List) {
        _incomingBinaryFileChunks.putIfAbsent(fileId, () => {});
        _incomingBinaryFileChunks[fileId]![idx] = rawBinaryChunk;
        currentReceived = _incomingBinaryFileChunks[fileId]!.length;
      } else {
        final chunkData = packet['chunk_data'] ?? '';
        _incomingFileChunks.putIfAbsent(fileId, () => {});
        _incomingFileChunks[fileId]![idx] = chunkData.toString();
        currentReceived = _incomingFileChunks[fileId]!.length;
      }

      _incomingFileNames[fileId] = name;
      _incomingFileTotals[fileId] = total;

      final percent = ((currentReceived / total) * 100).toInt();

      if (!_incomingMsgMap.containsKey(fileId)) {
        final rxMsg = ChatMessage(
          sender: sender,
          senderClientId: senderClientId.isNotEmpty ? senderClientId : null,
          text: "📥 Receiving $name ($percent%) [Chunk $currentReceived/$total]",
          isMe: false,
          isFile: true,
          fileName: name,
          timestamp: ChatLogic.extractPacketTimestamp(packet),
        );
        _incomingMsgMap[fileId] = rxMsg;
        _addMessage(rxMsg);
      } else if (mounted) {
        setState(() {
          _incomingMsgMap[fileId]!.text =
              "📥 Receiving $name ($percent%) [Chunk $currentReceived/$total]";
        });
      }

      if (currentReceived == total) {
        _chunkStallTimers.remove(fileId)?.cancel();
        _chunkNackAttempts.remove(fileId);

        final String savedPath;
        if (_incomingBinaryFileChunks.containsKey(fileId)) {
          final builder = BytesBuilder(copy: false);
          final map = _incomingBinaryFileChunks[fileId]!;
          for (int i = 0; i < total; i++) {
            final part = map[i];
            if (part != null) builder.add(part);
          }
          savedPath = await ChatLogic.saveReceivedFileBytes(name, builder.takeBytes());
        } else {
          final buffer = StringBuffer();
          for (int i = 0; i < total; i++) {
            buffer.write(_incomingFileChunks[fileId]![i] ?? '');
          }
          savedPath = await ChatLogic.saveReceivedFile(name, buffer.toString());
        }
        if (!mounted) return;

        final rxMsg = _incomingMsgMap[fileId];
        if (rxMsg != null) {
          setState(() {
            rxMsg.filePath = savedPath.isNotEmpty ? savedPath : null;
            rxMsg.text = savedPath.isNotEmpty
                ? "📎 Received & saved file:\n$name\nSaved to Downloads/TextTalk/"
                : "📎 Received file: $name";
          });
        }

        _incomingFileChunks.remove(fileId);
        _incomingBinaryFileChunks.remove(fileId);
        _incomingFileNames.remove(fileId);
        _incomingFileTotals.remove(fileId);
        _incomingMsgMap.remove(fileId);
      } else if (widget.enableNetwork && fileId.toString().isNotEmpty) {
        _scheduleMissingChunkNack(fileId.toString(), total);
      }
    } else if (type == 'file') {
      final fileId = packet['file_id'] ?? '';
      final name = ChatLogic.sanitizeFileName((packet['file_name'] ?? 'attachment.dat').toString());
      final rawBinaryFile = packet['file_bytes'];
      final fileData = packet['file_data'] ?? '';
      String savedPath = "";
      if (rawBinaryFile is Uint8List && rawBinaryFile.isNotEmpty) {
        savedPath = await ChatLogic.saveReceivedFileBytes(name, rawBinaryFile);
      } else if (fileData.toString().isNotEmpty) {
        savedPath = await ChatLogic.saveReceivedFile(name, fileData.toString());
      }
      if (!mounted) return;

      final existingMsg = fileId.isNotEmpty ? _incomingMsgMap[fileId] : null;
      if (existingMsg != null) {
        setState(() {
          existingMsg.filePath = savedPath.isNotEmpty ? savedPath : null;
          existingMsg.text = savedPath.isNotEmpty
              ? "📎 Received & saved file to Downloads/TextTalk/\n$name"
              : "📎 Received file: $name";
        });
        _incomingMsgMap.remove(fileId);
      } else {
        _addMessage(
          ChatMessage(
            sender: sender,
            senderClientId: senderClientId.isNotEmpty ? senderClientId : null,
            text: savedPath.isNotEmpty
                ? "📎 Received & saved file to Downloads/TextTalk/\n$name"
                : "📎 Received file: $name",
            isMe: false,
            isFile: true,
            fileName: name,
            filePath: savedPath.isNotEmpty ? savedPath : null,
            timestamp: ChatLogic.extractPacketTimestamp(packet),
          ),
        );
      }
    }
  }

  void _addMessage(ChatMessage message) {
    setState(() {
      _messages.add(message);
    });
    _scrollToBottom();
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scrollController.hasClients) {
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent,
          duration: const Duration(milliseconds: 200),
          curve: Curves.easeOut,
        );
      }
    });
  }

  void _sendText() async {
    final text = _textController.text.trim();
    if (text.isEmpty) return;

    _textController.clear();
    final sentAt = DateTime.now();
    final msgId = "msg_${sentAt.microsecondsSinceEpoch}";
    final myMsg = ChatMessage(
      id: msgId,
      sender: widget.handle,
      text: text,
      isMe: true,
      status: MessageStatus.sending,
      timestamp: sentAt,
    );
    _addMessage(myMsg);

    _processedMeshFingerprints.add("text_$msgId");
    final feedSeq = ++_localFeedSeq;
    final packet = {
      "type": "text",
      "msg_id": msgId,
      "sender": widget.handle,
      "text": text,
      "timestamp": sentAt.millisecondsSinceEpoch,
      "p2p_candidates": _p2pSocketEngine.getLocalCandidates(),
      "client_id": _effectiveClientId,
      "feed_author": _effectiveClientId,
      "feed_seq": feedSeq,
    };
    _recordFeedPacket(packet);

    // Send directly via LAN/WebRTC; non-leaders delegate outside delivery to the LAN gateway leader.
    final sentDirect = await _sendDirectAll(packet);
    final shouldUseCloud = widget.enableNetwork &&
        (!sentDirect || (_isLanGateway && _hasCloudOnlyPeers));
    bool sentCloud = false;
    if (shouldUseCloud) {
      sentCloud = await ChatLogic.sendCloudMessage(widget.relayUrl, widget.roomPin, packet);

      // NOTE: DNS Stealth Mode is dormant and disconnected from Auto fallback.
      if (!sentCloud && !sentDirect && ChatLogic.enableDnsStealthMode) {
        sentCloud = await ChatLogic.sendDnsMessage(widget.roomPin, packet);
        if (sentCloud && mounted) {
          setState(() {
            _connectionStatusText = "🛡️ DNS STEALTH MODE (CAPTIVE PORTAL BYPASS)";
          });
        }
      }
    }

    if (!mounted) return;
    final ok = sentDirect || sentCloud || !widget.enableNetwork;
    setState(() {
      // Do not overwrite double-check delivered status if a fast LAN/WebRTC ACK already arrived.
      if (myMsg.status != MessageStatus.delivered) {
        myMsg.status = ok ? MessageStatus.sent : MessageStatus.failed;
      }
    });
    if (shouldUseCloud && !sentCloud && ChatLogic.lastCloudSendError != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            sentDirect
                ? 'Cloud relay warning (4G peers may miss): ${ChatLogic.lastCloudSendError}'
                : 'Send failed (${ChatLogic.lastCloudSendError})',
          ),
        ),
      );
    }
  }

  Future<void> _showAttachmentPickerMenu() async {
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Theme.of(context).cardColor,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8.0),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ListTile(
                leading: const Icon(Icons.insert_drive_file, color: Color(0xFF2196F3)),
                title: const Text('Send File', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                subtitle: const Text('Direct P2P (<= 10 MB) or Room Torrent (> 10 MB)', style: TextStyle(color: Color(0xFF8090A0), fontSize: 12)),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(_pickAndSendFile());
                },
              ),
              ListTile(
                leading: const Icon(Icons.create_new_folder, color: Color(0xFF00BFA5)),
                title: const Text('Send Folder (Torrent Swarm)', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
                subtitle: const Text('Seed full subfolder tree on demand for the room', style: TextStyle(color: Color(0xFF8090A0), fontSize: 12)),
                onTap: () {
                  Navigator.of(ctx).pop();
                  unawaited(_pickAndSendFolder());
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _pickAndSendFolder() async {
    if (kIsWeb) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Folder torrent seeding is supported on Windows and Android.')),
      );
      return;
    }
    try {
      final dirPath = await FilePicker.platform.getDirectoryPath(
        dialogTitle: 'Select Folder to Seed',
      );
      if (dirPath == null || dirPath.trim().isEmpty) return;
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('📁 Scanning & hashing folder files...')),
      );
      final torrent = await _torrentManager.createLocalFolderSeed(dirPath: dirPath);
      if (!mounted) return;
      if (torrent == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Folder had no readable files (or access was denied).')),
        );
        return;
      }
      addLocalSeedMessage(torrent);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '📁 Seeding "${torrent.fileName}/" (${torrent.fileCount} files • ${RoomTorrent.formatBytes(torrent.fileSize)})',
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Folder seed error: $e')),
      );
    }
  }

  void addLocalSeedMessage(RoomTorrent torrent) {
    if (!mounted) return;
    final label = torrent.isFolder
        ? '📁 Seeding Folder Torrent: ${torrent.fileName}/ (${torrent.fileCount} files • ${RoomTorrent.formatBytes(torrent.fileSize)})'
        : '🧲 Seeding File Torrent: ${torrent.fileName} (${RoomTorrent.formatBytes(torrent.fileSize)})';
    _addMessage(ChatMessage(
      sender: widget.handle,
      senderClientId: _effectiveClientId,
      text: label,
      isMe: true,
      isFile: true,
      fileName: torrent.fileName,
      filePath: torrent.localPath,
      torrentId: torrent.torrentId,
      status: MessageStatus.sent,
      timestamp: torrent.createdAt,
    ));
  }

  Future<void> _pickAndSendFile() async {
    try {
      final result = await FilePicker.platform.pickFiles(withData: kIsWeb);
      if (result != null && result.files.single.name.isNotEmpty) {
        final file = result.files.single;
        final fileName = file.name;
        final fileSize = file.size;

        // Large files (> 10 MB) publish as on-demand disk-backed Room Torrents instead of loading into RAM.
        if (fileSize > RoomTorrentManager.autoTorrentThresholdBytes) {
          final torrent = await _torrentManager.createLocalSeed(
            fileName: fileName,
            fileSize: fileSize,
            filePath: kIsWeb ? null : file.path,
            bytes: file.bytes,
          );
          if (!mounted) return;
          if (torrent != null) {
            addLocalSeedMessage(torrent);
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(
                  '🧲 "${torrent.fileName}" added to [TORRENTS] (${RoomTorrent.formatBytes(torrent.fileSize)}). Peers can download on demand!',
                ),
              ),
            );
            return;
          }
        }

        Uint8List? fileBytes = file.bytes;
        if (fileBytes == null && file.path != null) {
          fileBytes = await readFileBytesFromPathImpl(file.path!);
        }

        if (fileBytes == null || fileBytes.isEmpty) return;

        final sentAt = DateTime.now();
        final fileId = "file_${sentAt.millisecondsSinceEpoch}";
        final safeName = ChatLogic.sanitizeFileName(fileName);
        final txMsg = ChatMessage(
          sender: widget.handle,
          text: "📤 Initiating File Transfer ($safeName - ${(fileSize / 1024).toStringAsFixed(1)} KB)...",
          isMe: true,
          isFile: true,
          fileName: safeName,
          filePath: file.path,
          timestamp: sentAt,
        );
        _addMessage(txMsg);

        final binaryFilePacket = {
          "type": "file",
          "sender": widget.handle,
          "file_id": fileId,
          "file_name": safeName,
          "file_bytes": fileBytes,
          "timestamp": sentAt.millisecondsSinceEpoch,
          "client_id": _effectiveClientId,
        };

        final offerPacket = ChatLogic.buildFileOfferPacket(
          sender: widget.handle,
          fileName: safeName,
          fileSize: fileSize,
          fileId: fileId,
          p2pCandidates: _p2pSocketEngine.getLocalCandidates(),
        );
        offerPacket['client_id'] = _effectiveClientId;

        if (!_hasAnyDirectP2p || (_isLanGateway && _hasCloudOnlyPeers)) {
          if (mounted) {
            setState(() {
              txMsg.text = "📡 Punching Direct P2P / WebRTC route ($safeName)...";
            });
          }
          await _sendDirectOrCloud(offerPacket, alwaysIncludeCloud: _isLanGateway);
          if (_isLanGateway) {
            for (final peerId in _cloudPeerClientIds) {
              if (!_activeLanPeerIds.contains(peerId)) {
                unawaited(_rtcP2pEngine?.ensureConnections(peerId));
              }
            }
          }

          // Give peers up to 3.0s to establish LAN TCP or WebRTC UDP hole-punch.
          for (int i = 0; i < 30; i++) {
            await Future.delayed(const Duration(milliseconds: 100));
            if ((_hasAnyDirectP2p && !_hasCloudOnlyPeers) || !mounted) break;
          }
        }

        if (!mounted) return;

        // 2. If direct LAN TCP or WebRTC DataChannel is open, send raw binary (zero Base64)!
        final directSender = _getActiveDirectSender();
        bool sentDirect = false;
        if (directSender != null) {
          final hasLan = _p2pSocketEngine.isDirectConnected;
          final hasRtc = _rtcP2pEngine?.isConnected ?? false;
          final routeLabel = (hasLan && hasRtc)
              ? 'LAN + WebRTC P2P'
              : (hasRtc ? 'WebRTC P2P' : 'Local Wi-Fi P2P');

          if (fileBytes.length <= 32768) {
            sentDirect = await directSender(binaryFilePacket);
          } else {
            sentDirect = await ChatLogic.sendDirectBinaryFileChunks(
              sender: widget.handle,
              fileName: safeName,
              fileBytes: fileBytes,
              directSender: directSender,
              fileIdOverride: fileId,
              clientIdOverride: _effectiveClientId,
              onChunkBuilt: (idx, pkt) => _cacheSentChunk(fileId, idx, pkt),
              onProgress: (progress, current, total) {
                if (!mounted) return;
                setState(() {
                  final percent = (progress * 100).toInt();
                  txMsg.text = "⚡ $routeLabel $safeName ($percent%) [Chunk $current/$total]";
                });
              },
            );
          }

          if (!mounted) return;
          if (sentDirect && !_hasCloudOnlyPeers) {
            setState(() {
              txMsg.text = "⚡ $routeLabel Transferred: $safeName";
              txMsg.status = MessageStatus.sent;
            });
            return;
          }
        }

        // 3. Send via 1-request zero-Base64 ntfy E2EE attachment if no direct path or cloud-only peers exist.
        if (mounted) {
          setState(() {
            txMsg.text = "☁️ Uploading Encrypted Attachment ($safeName)...";
          });
        }
        final uploadedAttachment = await ChatLogic.sendCloudAttachment(
          relayUrl: widget.relayUrl,
          pin: widget.roomPin,
          packetDict: binaryFilePacket,
          fileIdHint: fileId,
        );

        if (!mounted) return;
        if (uploadedAttachment) {
          setState(() {
            txMsg.text = sentDirect
                ? "⚡📎 Sent via P2P + 1-Request Attachment: $safeName"
                : "📎 File Sent (1-Request E2EE Attachment): $safeName";
            txMsg.status = MessageStatus.sent;
          });
          return;
        }

        // 4. Final fallback for oversized files (> ~1.95 MB on public ntfy): inline Base64 chunks + NACK recovery.
        final base64Str = base64Encode(fileBytes);
        final allChunksSent = await ChatLogic.sendLargeFileChunks(
          relayUrl: widget.relayUrl,
          pin: widget.roomPin,
          sender: widget.handle,
          fileName: safeName,
          base64Data: base64Str,
          directSenderProvider: _getActiveDirectSender,
          fileIdOverride: fileId,
          onChunkBuilt: (idx, pkt) => _cacheSentChunk(fileId, idx, pkt),
          onProgress: (progress, current, total) {
            if (!mounted) return;
            setState(() {
              final percent = (progress * 100).toInt();
              txMsg.text = "📤 Streaming $safeName ($percent%) [Chunk $current/$total]";
            });
          },
        );

        if (!mounted) return;
        setState(() {
          if (allChunksSent || sentDirect) {
            txMsg.text = "📎 File Sent Successfully: $safeName";
            txMsg.status = MessageStatus.sent;
          } else {
            txMsg.text = "❌ File Transfer Failed (${ChatLogic.lastCloudSendError ?? 'Offline'}): $safeName";
            txMsg.status = MessageStatus.failed;
          }
        });
      }
    } catch (_) {}
  }

  Future<void> _openFileMessage(ChatMessage msg) async {
    final path = msg.filePath;
    if (path == null || path.isEmpty) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('File path is not available on this platform.')),
      );
      return;
    }
    final opened = await ChatLogic.openFileInExplorer(path);
    if (!mounted) return;
    if (!opened) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not open file location: $path')),
      );
    }
  }

  void _appendEmoji(String emoji) {
    _textController.text += emoji;
    _textController.selection = TextSelection.fromPosition(
      TextPosition(offset: _textController.text.length),
    );
  }

  void _scheduleMissingChunkNack(String fileId, int total) {
    _chunkStallTimers.remove(fileId)?.cancel();
    _chunkStallTimers[fileId] = Timer(const Duration(seconds: 5), () {
      _chunkStallTimers.remove(fileId);
      if (!mounted) return;
      final received = _incomingFileChunks[fileId];
      if (received == null || received.length >= total) return;

      final attempts = _chunkNackAttempts[fileId] ?? 0;
      if (attempts >= 3) return;
      _chunkNackAttempts[fileId] = attempts + 1;

      final missing = <int>[];
      for (int i = 0; i < total; i++) {
        if (!received.containsKey(i)) {
          missing.add(i);
          if (missing.length >= 12) break;
        }
      }
      if (missing.isEmpty) return;

      _sendDirectOrCloud({
        "type": "file_nack",
        "msg_id": "nack_${fileId}_${DateTime.now().microsecondsSinceEpoch}",
        "sender": widget.handle,
        "file_id": fileId,
        "missing_indices": missing,
        if (widget.localClientIdOverride != null) "client_id": widget.localClientIdOverride,
      });
      _scheduleMissingChunkNack(fileId, total);
    });
  }

  @override
  void dispose() {
    for (final timer in _pendingAckAckTimers.values) {
      timer.cancel();
    }
    _pendingAckAckTimers.clear();
    for (final timer in _chunkStallTimers.values) {
      timer.cancel();
    }
    _chunkStallTimers.clear();
    _recentSentFileChunks.clear();
    _subscription?.cancel();
    _cloudJoinFallbackTimer?.cancel();
    _socketStatusSub?.cancel();
    _socketMsgSub?.cancel();
    _rtcStatusSub?.cancel();
    _rtcMsgSub?.cancel();
    _swarmStatusSub?.cancel();
    unawaited(_swarmTrackerEngine?.dispose());
    if (_ownsTorrentManager) {
      _torrentManager.dispose();
    }
    if (_ownsRtcEngine) {
      _rtcP2pEngine?.dispose();
    }
    if (_ownsSocketEngine) {
      _p2pSocketEngine.dispose();
    }
    _textController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  static const List<Color> _peerPalette = [
    Color(0xFF1B5E20), // Forest Emerald
    Color(0xFFD84315), // Burnt Orange
    Color(0xFF6A1B9A), // Royal Violet
    Color(0xFFAD1457), // Crimson Rose
    Color(0xFF827717), // Olive Gold
    Color(0xFF283593), // Deep Indigo
    Color(0xFF6D4C41), // Warm Espresso
    Color(0xFF00695C), // Pine Jade
    Color(0xFFC62828), // Brick Red
    Color(0xFF4527A0), // Deep Plum
    Color(0xFF558B2F), // Moss Green
    Color(0xFFEF6C00), // Amber Rust
    Color(0xFF880E4F), // Burgundy
    Color(0xFF37474F), // Steel Slate
  ];

  int _fnv1aHash(String input) {
    var hash = 0x811c9dc5;
    for (final unit in input.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x01000193) & 0x7fffffff;
    }
    return hash;
  }

  /// Exposes per-sender bubble color resolution for tests and UI rendering.
  Color debugColorForSender(String sender, {bool isMe = false, String? senderClientId}) {
    return _getSenderBubbleColor(sender, isMe, senderClientId: senderClientId);
  }

  Color _getSenderBubbleColor(
    String sender,
    bool isMe, {
    String? senderClientId,
    Color? primaryAccent,
  }) {
    if (isMe) {
      if (primaryAccent != null) {
        return Color.lerp(primaryAccent, Colors.black, 0.45)!;
      }
      return const Color(0xFF1E6091);
    }
    if (sender == 'System') return const Color(0xFF006064);

    final key = (senderClientId != null && senderClientId.isNotEmpty)
        ? senderClientId
        : sender;
    final existing = _assignedSenderColors[key];
    if (existing != null) return existing;

    final startIdx = _fnv1aHash(key) % _peerPalette.length;
    Color? chosen;
    for (int offset = 0; offset < _peerPalette.length; offset++) {
      final candidate = _peerPalette[(startIdx + offset) % _peerPalette.length];
      if (!_assignedSenderColors.values.contains(candidate)) {
        chosen = candidate;
        break;
      }
    }

    // Beyond 14 peers in one room, generate distinct dark-mode HSL colors avoiding blue/teal.
    if (chosen == null) {
      var step = _assignedSenderColors.length + 1;
      while (true) {
        final hue = (step * 137.508) % 360.0;
        step++;
        if (hue >= 175 && hue <= 220) continue;
        final candidate = HSLColor.fromAHSL(1.0, hue, 0.65, 0.28).toColor();
        if (!_assignedSenderColors.values.contains(candidate)) {
          chosen = candidate;
          break;
        }
      }
    }

    _assignedSenderColors[key] = chosen;
    return chosen;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final primaryAccent = theme.colorScheme.primary;
    final secondaryAccent = theme.colorScheme.secondary;
    final onPrimary = theme.colorScheme.onPrimary;
    final cardBg = theme.cardColor;
    final inputBarBg = ThemeEngine.nestedSurface(context);
    final inputFieldBg = ThemeEngine.inputSurface(context);

    return Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      resizeToAvoidBottomInset: true, // Native Flutter IME keyboard viewport alignment
      appBar: AppBar(
        backgroundColor: cardBg,
        elevation: 1,
        automaticallyImplyLeading: false,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'Room: ${ChatLogic.formatRoomDisplay(widget.roomPin)} | User: ${widget.handle}',
              style: TextStyle(color: secondaryAccent, fontSize: 14, fontWeight: FontWeight.bold),
            ),
            Text(
              _connectionStatusText,
              style: TextStyle(
                color: (_connectionStatusText.contains("DIRECT") ||
                        _connectionStatusText.contains("LAN") ||
                        _connectionStatusText.contains("SWARM TRACKER"))
                    ? const Color(0xFF00FF66)
                    : const Color(0xFF4CAF50),
                fontSize: 10,
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
        actions: [
          IconButton(
            tooltip: 'Copy Room Magnet Link',
            icon: Icon(Icons.link, color: secondaryAccent, size: 20),
            onPressed: () {
              final magnet = ChatLogic.buildMagnetUri(widget.roomPin);
              Clipboard.setData(ClipboardData(text: magnet));
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(
                  content: Text('🧲 Room Magnet link copied to clipboard!'),
                ),
              );
            },
          ),
          Padding(
            padding: const EdgeInsets.only(right: 8.0),
            child: ElevatedButton(
              style: ElevatedButton.styleFrom(
                backgroundColor: const Color(0xFFD32F2F),
                foregroundColor: Colors.white,
              ),
              onPressed: widget.onExit,
              child: const Text('Exit', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
            ),
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            // Message Log Viewport (Flexible scrollable area above input shelf)
            Expanded(
              child: ListView.builder(
                controller: _scrollController,
                padding: const EdgeInsets.all(10.0),
                itemCount: _messages.length,
                itemBuilder: (ctx, idx) {
                  final msg = _messages[idx];
                  final bubbleColor = _getSenderBubbleColor(
                    msg.sender,
                    msg.isMe,
                    senderClientId: msg.senderClientId,
                    primaryAccent: primaryAccent,
                  );
                  final canOpenFile = msg.isFile && (msg.filePath?.isNotEmpty ?? false);
                  final linkedTorrent = msg.torrentId != null
                      ? _torrentManager.getById(msg.torrentId!)
                      : null;

                  return Align(
                    alignment: msg.isMe ? Alignment.centerRight : Alignment.centerLeft,
                    child: GestureDetector(
                      onTap: () {
                        if (linkedTorrent != null) {
                          if (linkedTorrent.state == RoomTorrentState.available ||
                              linkedTorrent.state == RoomTorrentState.paused ||
                              linkedTorrent.state == RoomTorrentState.error) {
                            unawaited(_torrentManager.startDownload(linkedTorrent.torrentId));
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text('⬇️ Downloading ${linkedTorrent.fileName} — see [TORRENTS] tab'),
                              ),
                            );
                          } else if (linkedTorrent.state == RoomTorrentState.completed ||
                              linkedTorrent.state == RoomTorrentState.seeding) {
                            if (linkedTorrent.localPath?.isNotEmpty ?? false) {
                              unawaited(ChatLogic.openFileInExplorer(linkedTorrent.localPath!));
                            } else {
                              widget.onOpenTorrentsTab?.call();
                            }
                          } else {
                            widget.onOpenTorrentsTab?.call();
                          }
                          return;
                        }
                        if (canOpenFile) {
                          _openFileMessage(msg);
                        }
                      },
                      child: Container(
                        constraints: BoxConstraints(
                          maxWidth: MediaQuery.of(context).size.width * 0.75,
                        ),
                        margin: const EdgeInsets.symmetric(vertical: 4.0),
                        padding: const EdgeInsets.symmetric(horizontal: 12.0, vertical: 8.0),
                        decoration: BoxDecoration(
                          color: bubbleColor,
                          borderRadius: BorderRadius.only(
                            topLeft: const Radius.circular(14),
                            topRight: const Radius.circular(14),
                            bottomLeft: Radius.circular(msg.isMe ? 14 : 3),
                            bottomRight: Radius.circular(msg.isMe ? 3 : 14),
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment:
                              msg.isMe ? CrossAxisAlignment.end : CrossAxisAlignment.start,
                          children: [
                            Text(
                              msg.isMe ? "You" : msg.sender,
                              style: TextStyle(
                                color: msg.isMe ? secondaryAccent : const Color(0xFFFFD0FF),
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              msg.text,
                              style: const TextStyle(color: Colors.white, fontSize: 14),
                            ),
                            if (linkedTorrent != null) ...[
                              const SizedBox(height: 4),
                              ListenableBuilder(
                                listenable: _torrentManager,
                                builder: (context, _) => Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      linkedTorrent.state == RoomTorrentState.available ||
                                              linkedTorrent.state == RoomTorrentState.paused
                                          ? Icons.download
                                          : Icons.hub,
                                      size: 13,
                                      color: const Color(0xFF4DEAEA),
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      linkedTorrent.state == RoomTorrentState.available
                                          ? 'Tap to Download • [TORRENTS]'
                                          : (linkedTorrent.state == RoomTorrentState.downloading
                                              ? 'Downloading ${(linkedTorrent.progress * 100).toInt()}% • Tap for [TORRENTS]'
                                              : 'Open in Folder / [TORRENTS]'),
                                      style: const TextStyle(
                                        color: Color(0xFF4DEAEA),
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ] else if (canOpenFile) ...[
                              const SizedBox(height: 4),
                              const Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.folder_open, size: 13, color: Color(0xFF80E5FF)),
                                  SizedBox(width: 4),
                                  Text(
                                    'Tap to open in folder',
                                    style: TextStyle(
                                      color: Color(0xFF80E5FF),
                                      fontSize: 11,
                                      fontWeight: FontWeight.w500,
                                    ),
                                  ),
                                ],
                              ),
                            ],
                            const SizedBox(height: 3),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Flexible(
                                  child: Text(
                                    ChatLogic.formatMessageTimestamp(msg.timestamp),
                                    style: const TextStyle(
                                      color: Colors.white60,
                                      fontSize: 10,
                                    ),
                                  ),
                                ),
                                if (msg.isMe) ...[
                                  const SizedBox(width: 5),
                                  if (msg.status == MessageStatus.sending)
                                    const SizedBox(
                                      width: 10,
                                      height: 10,
                                      child: CircularProgressIndicator(strokeWidth: 1.5, color: Colors.white70),
                                    )
                                  else if (msg.status == MessageStatus.sent)
                                    const Icon(Icons.check, size: 14, color: Colors.white70)
                                  else if (msg.status == MessageStatus.delivered)
                                    const Icon(Icons.done_all, size: 14, color: Color(0xFF00FF66))
                                  else if (msg.status == MessageStatus.failed)
                                    const Icon(Icons.error_outline, size: 14, color: Color(0xFFFF5252)),
                                ],
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  );
                },
              ),
            ),

            // Emoji Quick Toolbar Bar (Collapsible)
            if (_showEmojiBar)
              Container(
                height: 42,
                color: cardBg,
                child: ListView.builder(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  itemCount: _quickEmojis.length,
                  itemBuilder: (ctx, idx) {
                    final emoji = _quickEmojis[idx];
                    return InkWell(
                      onTap: () => _appendEmoji(emoji),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 8.0, vertical: 6.0),
                        child: Text(emoji, style: const TextStyle(fontSize: 20)),
                      ),
                    );
                  },
                ),
              ),

            // Input Shelf Bar (Resting flush directly on top of the soft keyboard)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6.0, vertical: 6.0),
              decoration: BoxDecoration(
                color: inputBarBg,
                border: Border(top: BorderSide(color: cardBg, width: 1)),
              ),
              child: Row(
                children: [
                  IconButton(
                    icon: Icon(_showEmojiBar ? Icons.keyboard : Icons.sentiment_satisfied_alt, color: secondaryAccent),
                    onPressed: () => setState(() => _showEmojiBar = !_showEmojiBar),
                    tooltip: 'Emoji Quick Toolbar',
                  ),
                  IconButton(
                    icon: Icon(Icons.attach_file, color: primaryAccent),
                    onPressed: _showAttachmentPickerMenu,
                    tooltip: 'Send File or Folder',
                  ),
                  Expanded(
                    child: TextField(
                      controller: _textController,
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      textInputAction: TextInputAction.send,
                      onSubmitted: (_) => _sendText(),
                      decoration: InputDecoration(
                        hintText: 'Type message...',
                        hintStyle: const TextStyle(color: Color(0xFF607080)),
                        filled: true,
                        fillColor: inputFieldBg,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(20),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: primaryAccent,
                      foregroundColor: onPrimary,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
                    ),
                    onPressed: _sendText,
                    child: const Text('SEND', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 11)),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}
