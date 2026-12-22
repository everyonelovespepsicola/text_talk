import 'dart:async';
import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'chat_logic.dart';
import 'p2p_socket_engine.dart';
import 'platform_io.dart';

enum MessageStatus { sending, sent, delivered, failed }

class ChatMessage {
  final String id;
  final String sender;
  String text;
  final bool isMe;
  final bool isChirp;
  final bool isFile;
  final String? fileName;
  String? filePath;
  final DateTime timestamp;
  MessageStatus status;

  ChatMessage({
    String? id,
    required this.sender,
    required this.text,
    required this.isMe,
    this.isChirp = false,
    this.isFile = false,
    this.fileName,
    this.filePath,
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
  final String? localClientIdOverride;

  const ChatScreen({
    Key? key,
    required this.handle,
    required this.roomPin,
    this.relayUrl = ChatLogic.defaultRelay,
    required this.onExit,
    this.enableNetwork = true,
    this.socketEngineOverride,
    this.localClientIdOverride,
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

  late final P2pSocketEngine _p2pSocketEngine;
  late final bool _ownsSocketEngine;
  String _connectionStatusText = "🌐 E2EE CLOUD RELAY";

  final Map<String, Map<int, String>> _incomingFileChunks = {};
  final Map<String, String> _incomingFileNames = {};
  final Map<String, int> _incomingFileTotals = {};
  final Map<String, ChatMessage> _incomingMsgMap = {};

  bool _enableWalkie = true;
  bool _showEmojiBar = false;

  final List<String> _quickEmojis = ['👍', '🔥', '🔒', '🚀', '💬', '⚡', '🎧', '🔊', '❤️', '😊'];

  @override
  void initState() {
    super.initState();
    _ownsSocketEngine = widget.socketEngineOverride == null;
    _p2pSocketEngine = widget.socketEngineOverride ?? P2pSocketEngine();
    _loadFeatureToggles();
    if (widget.enableNetwork) {
      _initSocketEngine();
    }
    _startSession();
  }

  /// Exposes read-only snapshot of messages and pending ACK-ACK timers for internal test harnesses.
  List<ChatMessage> get debugMessages => List<ChatMessage>.unmodifiable(_messages);
  int get debugPendingAckAckCount => _pendingAckAckTimers.length;
  Future<void> debugProcessIncomingPacket(Map<String, dynamic> packet) => _processIncomingPacket(packet);

  void _initSocketEngine() {
    _socketStatusSub = _p2pSocketEngine.onStatusChanged.listen((status) {
      if (mounted) {
        setState(() {
          _connectionStatusText = status;
        });
      }
    });

    _socketMsgSub = _p2pSocketEngine.onP2pMessage.listen((packet) {
      _processIncomingPacket(packet);
    });

    _p2pSocketEngine.initSession(widget.roomPin, widget.handle);
    _runSmartEnvironmentProbe();
  }

  Future<void> _runSmartEnvironmentProbe() async {
    final env = await ChatLogic.probeNetworkEnvironment(widget.relayUrl);
    if (mounted) {
      setState(() {
        if (!_p2pSocketEngine.isDirectConnected) {
          // NOTE: DNS Stealth Mode is dormant (disconnected from Auto probe).
          if (ChatLogic.enableDnsStealthMode && env == NetworkEnvironment.dnsStealth) {
            _connectionStatusText = "🛡️ DNS STEALTH MODE (CAPTIVE PORTAL BYPASS)";
          } else {
            _connectionStatusText = "🌐 E2EE CLOUD RELAY";
          }
        }
      });
    }
  }

  Future<void> _loadFeatureToggles() async {
    final toggles = await ChatLogic.loadFeatureToggles();
    if (!mounted) return;
    setState(() {
      _enableWalkie = toggles['enable_walkie'] ?? true;
    });
  }

  void _startSession() {
    _messages.add(
      ChatMessage(
        sender: "System",
        text: "Connected to Room ${widget.roomPin}! E2EE Active. Press CHIRP for alert.",
        isMe: false,
      ),
    );

    if (!widget.enableNetwork) return;

    // Announce connection
    final joinPacket = {
      "type": "text",
      "sender": widget.handle,
      "text": "👋 Joined the chat room!",
      if (widget.localClientIdOverride != null) "client_id": widget.localClientIdOverride,
    };

    if (_p2pSocketEngine.isDirectConnected) {
      _p2pSocketEngine.sendSocketData(joinPacket);
    } else {
      ChatLogic.sendCloudMessage(widget.relayUrl, widget.roomPin, joinPacket);
    }

    // Listen to incoming remote peer cloud messages
    _subscription = ChatLogic.listenCloudMessages(
      widget.relayUrl,
      widget.roomPin,
      widget.handle,
      localClientId: widget.localClientIdOverride,
    ).listen((packet) {
      _processIncomingPacket(packet);
    });
  }

  final Set<String> _processedMeshFingerprints = {};
  final Map<String, Timer> _pendingAckAckTimers = {};

  Future<void> _processIncomingPacket(Map<String, dynamic> packet) async {
    if (!mounted) return;
    final sender = packet['sender'] ?? 'Peer';
    final type = packet['type'] ?? 'text';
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

    // Limit deduplication cache size to last 2000 packets
    if (_processedMeshFingerprints.length > 2000) {
      _processedMeshFingerprints.remove(_processedMeshFingerprints.first);
    }

    // MESH GOSSIP CHAINING: Re-broadcast new packet to all local P2P socket peers in room
    if (_p2pSocketEngine.isDirectConnected) {
      _p2pSocketEngine.sendSocketData(packet);
    }

    // 1. When receiving a non-chunk message (text/file/chirp), reply with reverse ACK confirmation packet
    if (type != 'ack' && type != 'ack_ack' && type != 'file_chunk' && msgId.toString().isNotEmpty) {
      final ackPacket = {
        "type": "ack",
        "sender": widget.handle,
        "msg_id": msgId,
        if (widget.localClientIdOverride != null) "client_id": widget.localClientIdOverride,
      };
      if (_p2pSocketEngine.isDirectConnected) {
        _p2pSocketEngine.sendSocketData(ackPacket);
      } else if (widget.enableNetwork) {
        ChatLogic.sendCloudMessage(widget.relayUrl, widget.roomPin, ackPacket);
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

        // Fire ACK-ACK return packet to confirm 2-way path open
        final ackAckPacket = {
          "type": "ack_ack",
          "sender": widget.handle,
          "msg_id": ackId,
          if (widget.localClientIdOverride != null) "client_id": widget.localClientIdOverride,
        };
        if (_p2pSocketEngine.isDirectConnected) {
          _p2pSocketEngine.sendSocketData(ackAckPacket);
        } else if (widget.enableNetwork) {
          ChatLogic.sendCloudMessage(widget.relayUrl, widget.roomPin, ackAckPacket);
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
      _addMessage(ChatMessage(sender: sender, text: text, isMe: false, status: MessageStatus.delivered));
    } else if (type == 'file_offer') {
      final fileId = packet['file_id'] ?? '';
      final name = ChatLogic.sanitizeFileName((packet['file_name'] ?? 'attachment.dat').toString());
      final size = packet['file_size'] as int? ?? 0;
      final candidates = List<String>.from(packet['p2p_candidates'] ?? []);

      final offerMsg = ChatMessage(
        sender: sender,
        text: "📥 P2P File Offer: $name (${(size / 1024).toStringAsFixed(1)} KB). Establishing direct P2P highway...",
        isMe: false,
        isFile: true,
        fileName: name,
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
    } else if (type == 'file_chunk') {
      final fileId = packet['file_id'] ?? '';
      final name = ChatLogic.sanitizeFileName((packet['file_name'] ?? 'attachment.dat').toString());
      final idx = packet['chunk_idx'] as int? ?? 0;
      final total = packet['total_chunks'] as int? ?? 1;
      final chunkData = packet['chunk_data'] ?? '';

      _incomingFileChunks.putIfAbsent(fileId, () => {});
      _incomingFileChunks[fileId]![idx] = chunkData.toString();
      _incomingFileNames[fileId] = name;
      _incomingFileTotals[fileId] = total;

      final currentReceived = _incomingFileChunks[fileId]!.length;
      final percent = ((currentReceived / total) * 100).toInt();

      if (!_incomingMsgMap.containsKey(fileId)) {
        final rxMsg = ChatMessage(
          sender: sender,
          text: "📥 Receiving $name ($percent%) [Chunk $currentReceived/$total]",
          isMe: false,
          isFile: true,
          fileName: name,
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
        final buffer = StringBuffer();
        for (int i = 0; i < total; i++) {
          buffer.write(_incomingFileChunks[fileId]![i] ?? '');
        }
        final fullBase64 = buffer.toString();
        final savedPath = await ChatLogic.saveReceivedFile(name, fullBase64);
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
        _incomingFileNames.remove(fileId);
        _incomingFileTotals.remove(fileId);
        _incomingMsgMap.remove(fileId);
      }
    } else if (type == 'file') {
      final fileId = packet['file_id'] ?? '';
      final name = ChatLogic.sanitizeFileName((packet['file_name'] ?? 'attachment.dat').toString());
      final fileData = packet['file_data'] ?? '';
      String savedPath = "";
      if (fileData.toString().isNotEmpty) {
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
            text: savedPath.isNotEmpty
                ? "📎 Received & saved file to Downloads/TextTalk/\n$name"
                : "📎 Received file: $name",
            isMe: false,
            isFile: true,
            fileName: name,
            filePath: savedPath.isNotEmpty ? savedPath : null,
          ),
        );
      }
    } else if (type == 'chirp') {
      _addMessage(
        ChatMessage(
          sender: sender,
          text: ">>> [AUDIO CHIRP ALERT RECEIVED!] <<<",
          isMe: false,
          isChirp: true,
        ),
      );
      ChatLogic.triggerHapticChirp();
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
    final msgId = "msg_${DateTime.now().microsecondsSinceEpoch}";
    final myMsg = ChatMessage(
      id: msgId,
      sender: widget.handle,
      text: text,
      isMe: true,
      status: MessageStatus.sending,
    );
    _addMessage(myMsg);

    final packet = {
      "type": "text",
      "msg_id": msgId,
      "sender": widget.handle,
      "text": text,
      "p2p_candidates": _p2pSocketEngine.getLocalCandidates(),
      if (widget.localClientIdOverride != null) "client_id": widget.localClientIdOverride,
    };

    bool sentDirect = false;
    if (_p2pSocketEngine.isDirectConnected) {
      sentDirect = await _p2pSocketEngine.sendSocketData(packet);
    }

    if (!sentDirect && widget.enableNetwork) {
      bool success = await ChatLogic.sendCloudMessage(widget.relayUrl, widget.roomPin, packet);

      // NOTE: DNS Stealth Mode is dormant and disconnected from Auto fallback.
      if (!success && ChatLogic.enableDnsStealthMode) {
        success = await ChatLogic.sendDnsMessage(widget.roomPin, packet);
        if (success && mounted) {
          setState(() {
            _connectionStatusText = "🛡️ DNS STEALTH MODE (CAPTIVE PORTAL BYPASS)";
          });
        }
      }

      if (!mounted) return;
      setState(() {
        myMsg.status = success ? MessageStatus.sent : MessageStatus.failed;
      });
    } else {
      if (!mounted) return;
      setState(() {
        myMsg.status = MessageStatus.sent;
      });
    }
  }

  void _sendChirp() async {
    _addMessage(
      ChatMessage(
        sender: widget.handle,
        text: "[You sent a CHIRP sound alert!]",
        isMe: true,
        isChirp: true,
      ),
    );

    final packet = {
      "type": "chirp",
      "sender": widget.handle,
    };

    bool sentDirect = false;
    if (_p2pSocketEngine.isDirectConnected) {
      sentDirect = await _p2pSocketEngine.sendSocketData(packet);
    }

    if (!sentDirect) {
      ChatLogic.sendCloudMessage(widget.relayUrl, widget.roomPin, packet);
    }
  }

  Future<void> _pickAndSendFile() async {
    try {
      final result = await FilePicker.platform.pickFiles(withData: true);
      if (result != null && result.files.single.name.isNotEmpty) {
        final file = result.files.single;
        final fileName = file.name;
        final fileSize = file.size;
        final bytes = file.bytes;

        String base64Str = "";
        if (bytes != null) {
          base64Str = base64Encode(bytes);
        } else if (file.path != null) {
          final readBytes = await readFileBytesFromPathImpl(file.path!);
          if (readBytes != null) {
            base64Str = base64Encode(readBytes);
          }
        }

        if (base64Str.isEmpty) return;

        final fileId = "file_${DateTime.now().millisecondsSinceEpoch}";
        final safeName = ChatLogic.sanitizeFileName(fileName);
        final txMsg = ChatMessage(
          sender: widget.handle,
          text: "📤 Initiating File Transfer ($safeName - ${(fileSize / 1024).toStringAsFixed(1)} KB)...",
          isMe: true,
          isFile: true,
          fileName: safeName,
          filePath: file.path,
        );
        _addMessage(txMsg);

        final filePacket = {
          "type": "file",
          "sender": widget.handle,
          "file_id": fileId,
          "file_name": safeName,
          "file_data": base64Str,
        };

        // 1. Send P2P signal offer over HTTP meta stream first
        final offerPacket = ChatLogic.buildFileOfferPacket(
          sender: widget.handle,
          fileName: safeName,
          fileSize: fileSize,
          fileId: fileId,
          p2pCandidates: _p2pSocketEngine.getLocalCandidates(),
        );
        await ChatLogic.sendCloudMessage(widget.relayUrl, widget.roomPin, offerPacket);

        // Give peer a brief window to respond with file_accept & open direct P2P TCP socket
        if (!_p2pSocketEngine.isDirectConnected) {
          for (int i = 0; i < 6; i++) {
            await Future.delayed(const Duration(milliseconds: 100));
            if (_p2pSocketEngine.isDirectConnected || !mounted) break;
          }
        }

        // 2. Transmit via direct P2P socket if connected; otherwise stream via chunked fallback
        bool sentDirect = false;
        if (_p2pSocketEngine.isDirectConnected) {
          sentDirect = await _p2pSocketEngine.sendSocketData(filePacket);
        }

        if (!mounted) return;
        if (sentDirect) {
          setState(() {
            txMsg.text = "⚡ Direct P2P File Transferred: $safeName";
            txMsg.status = MessageStatus.sent;
          });
        } else {
          final allChunksSent = await ChatLogic.sendLargeFileChunks(
            relayUrl: widget.relayUrl,
            pin: widget.roomPin,
            sender: widget.handle,
            fileName: safeName,
            base64Data: base64Str,
            directSender: _p2pSocketEngine.isDirectConnected ? _p2pSocketEngine.sendSocketData : null,
            fileIdOverride: fileId,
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
            if (allChunksSent) {
              txMsg.text = "📎 File Sent Successfully: $safeName";
              txMsg.status = MessageStatus.sent;
            } else {
              txMsg.text = "❌ File Transfer Failed (Relay rate-limited or offline): $safeName";
              txMsg.status = MessageStatus.failed;
            }
          });
        }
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

  @override
  void dispose() {
    for (final timer in _pendingAckAckTimers.values) {
      timer.cancel();
    }
    _pendingAckAckTimers.clear();
    _subscription?.cancel();
    _socketStatusSub?.cancel();
    _socketMsgSub?.cancel();
    if (_ownsSocketEngine) {
      _p2pSocketEngine.dispose();
    }
    _textController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Color _getSenderBubbleColor(String sender, bool isMe, bool isChirp) {
    if (isMe) return const Color(0xFF1E6091);
    if (isChirp) return const Color(0xFF8B268B);
    
    final palette = [
      const Color(0xFF1B5E20), // Emerald
      const Color(0xFFE65100), // Terracotta
      const Color(0xFF4A148C), // Violet
      const Color(0xFF006064), // Teal
      const Color(0xFF880E4F), // Crimson Rose
      const Color(0xFF827717), // Olive Gold
      const Color(0xFF1A237E), // Deep Indigo
    ];
    final hash = sender.hashCode.abs();
    return palette[hash % palette.length];
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF0A0C10),
      resizeToAvoidBottomInset: true, // Native Flutter IME keyboard viewport alignment
      appBar: AppBar(
        backgroundColor: const Color(0xFF11141A),
        elevation: 1,
        automaticallyImplyLeading: false,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              'PIN: ${widget.roomPin} | User: ${widget.handle}',
              style: const TextStyle(color: Color(0xFF4DEAEA), fontSize: 14, fontWeight: FontWeight.bold),
            ),
            Text(
              _connectionStatusText,
              style: TextStyle(
                color: _connectionStatusText.contains("DIRECT") ? const Color(0xFF00FF66) : const Color(0xFF4CAF50),
                fontSize: 10,
                fontWeight: FontWeight.bold,
              ),
            ),
          ],
        ),
        actions: [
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
                  final bubbleColor = _getSenderBubbleColor(msg.sender, msg.isMe, msg.isChirp);
                  final canOpenFile = msg.isFile && (msg.filePath?.isNotEmpty ?? false);

                  return Align(
                    alignment: msg.isMe ? Alignment.centerRight : Alignment.centerLeft,
                    child: GestureDetector(
                      onTap: canOpenFile ? () => _openFileMessage(msg) : null,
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
                                color: msg.isMe ? const Color(0xFF70D0FF) : const Color(0xFFFFD0FF),
                                fontSize: 11,
                                fontWeight: FontWeight.bold,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Flexible(
                                  child: Text(
                                    msg.text,
                                    style: const TextStyle(color: Colors.white, fontSize: 14),
                                  ),
                                ),
                                if (msg.isMe) ...[
                                  const SizedBox(width: 6),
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
                            if (canOpenFile) ...[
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
                color: const Color(0xFF141822),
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
              decoration: const BoxDecoration(
                color: Color(0xFF101218),
                border: Border(top: BorderSide(color: Color(0xFF1E222D), width: 1)),
              ),
              child: Row(
                children: [
                  IconButton(
                    icon: Icon(_showEmojiBar ? Icons.keyboard : Icons.sentiment_satisfied_alt, color: const Color(0xFF4DEAEA)),
                    onPressed: () => setState(() => _showEmojiBar = !_showEmojiBar),
                    tooltip: 'Emoji Quick Toolbar',
                  ),
                  IconButton(
                    icon: const Icon(Icons.attach_file, color: Color(0xFF2196F3)),
                    onPressed: _pickAndSendFile,
                    tooltip: 'Send Encrypted File',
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
                        fillColor: const Color(0xFF1A1D26),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(20),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  if (_enableWalkie)
                    GestureDetector(
                      onLongPressStart: (_) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('🎙️ Walkie-Talkie Recording Voice Note...')),
                        );
                      },
                      onLongPressEnd: (_) {
                        _sendChirp();
                      },
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF9C27B0),
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
                        ),
                        onPressed: _sendChirp,
                        child: const Text('CHIRP', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 11)),
                      ),
                    ),
                  const SizedBox(width: 4),
                  ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: const Color(0xFF2196F3),
                      foregroundColor: Colors.white,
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
