import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'chat_logic.dart';
import 'theme_engine.dart';

class ConnectionScreen extends StatefulWidget {
  final Function(String handle, String pin) onConnect;
  final bool onionMode;

  const ConnectionScreen({
    Key? key,
    required this.onConnect,
    this.onionMode = false,
  }) : super(key: key);

  @override
  State<ConnectionScreen> createState() => _ConnectionScreenState();
}

class _ConnectionScreenState extends State<ConnectionScreen> {
  final TextEditingController _handleController = TextEditingController();
  final TextEditingController _roomNameController = TextEditingController();
  final TextEditingController _pinController = TextEditingController();
  final TextEditingController _onionPeerController = TextEditingController();
  List<Map<String, String>> _recentPeers = [];
  String _lastSavedRoomKey = "";
  String _activeRelayName = ChatLogic.defaultRelayName;
  bool _useSwarmTrackers = true;
  bool _onionMode = false;
  List<String> _pendingMagnetTrackers = const [];
  String? _pendingMagnetOnionPeer;

  @override
  void initState() {
    super.initState();
    _loadSavedData();
  }

  @override
  void dispose() {
    _handleController.dispose();
    _roomNameController.dispose();
    _pinController.dispose();
    _onionPeerController.dispose();
    super.dispose();
  }

  Future<void> _loadSavedData() async {
    await refreshSavedData();
  }

  Future<void> refreshSavedData() async {
    final configFuture = ChatLogic.loadUserConfig();
    final relayFuture = ChatLogic.loadActiveRelay();
    final peersFuture = ChatLogic.loadRecentPeers();
    final swarmFuture = ChatLogic.loadUseSwarmTrackers();
    final onionFuture = ChatLogic.loadOnionMode();

    final savedConfig = await configFuture;
    final activeRelay = await relayFuture;
    final peers = await peersFuture;
    final useSwarm = await swarmFuture;
    final onionMode = widget.onionMode || await onionFuture;

    if (savedConfig['user_name'] != null && savedConfig['user_name']!.isNotEmpty) {
      if (_handleController.text.isEmpty) {
        _handleController.text = savedConfig['user_name']!;
      }
    }
    if (mounted) {
      setState(() {
        _recentPeers = peers;
        _activeRelayName = activeRelay['name'] ?? ChatLogic.defaultRelayName;
        _useSwarmTrackers = useSwarm;
        _onionMode = onionMode;
        _lastSavedRoomKey = (savedConfig['room_pin'] ?? '').trim();
      });
    }
  }

  Future<void> refreshRecentPeers() async {
    await refreshSavedData();
  }

  void _fillGeneratedPin() {
    setState(() {
      _pinController.text = ChatLogic.generateSecretPin();
    });
  }

  String _describeRejectedMagnet(String raw) {
    try {
      final query = raw.trim().substring('magnet:?'.length);
      final params = Uri.splitQueryString(query);
      final dn = (params['dn'] ?? '').trim();
      final xt = (params['xt'] ?? '').trim();
      final hash = xt.toLowerCase().startsWith('urn:btih:')
          ? xt.substring('urn:btih:'.length).trim()
          : '';
      final shortHash = hash.length >= 10 ? hash.substring(0, 10) : hash;
      if (dn.isNotEmpty && shortHash.isNotEmpty) {
        return '"$dn" (btih:$shortHash)';
      }
      if (dn.isNotEmpty) return '"$dn"';
      if (shortHash.isNotEmpty) return 'btih:$shortHash';
    } catch (_) {}
    return 'this magnet';
  }

  bool _tryApplyMagnetInput(String raw, {bool showFeedback = true}) {
    final magnetMatch = RegExp(r'magnet:\?[^\s]+', caseSensitive: false).firstMatch(raw);
    if (magnetMatch == null) {
      // If the user pasted a bare .onion[:port] into Room Name / PIN, route it into the Peer .onion field.
      final bareOnion = ChatLogic.parseOnionEndpoint(raw);
      if (bareOnion != null) {
        final formatted = '${bareOnion.host}:${bareOnion.port}';
        _pendingMagnetOnionPeer = formatted;
        setState(() {
          _onionPeerController.text = formatted;
          if (_roomNameController.text.trim().toLowerCase().contains('.onion')) {
            _roomNameController.clear();
          }
          if (_pinController.text.trim().toLowerCase().contains('.onion')) {
            _pinController.clear();
          }
        });
        if (showFeedback && mounted) {
          ScaffoldMessenger.of(context)
            ..clearSnackBars()
            ..showSnackBar(
              const SnackBar(
                content: Text(
                  '🧅 Moved .onion host to Peer .onion field — enter Room Name & PIN (or paste a 🔗 Room Magnet)!',
                ),
              ),
            );
        }
      }
      return false;
    }
    final trimmed = magnetMatch.group(0)!;
    final parsed = ChatLogic.parseMagnetUri(trimmed);
    if (parsed == null) {
      _pendingMagnetTrackers = const [];
      if (showFeedback && mounted) {
        final label = _describeRejectedMagnet(trimmed);
        ScaffoldMessenger.of(context)
          ..clearSnackBars()
          ..showSnackBar(
            SnackBar(
              content: Text(
                '⚠️ Clipboard has File/Folder torrent $label, not a Room Magnet. Clear & press Ctrl+V if using scrcpy!',
              ),
            ),
          );
      }
      return false;
    }

    final parts = ChatLogic.splitRoomKey(parsed.roomKey);
    _pendingMagnetTrackers = parsed.trackers;
    _pendingMagnetOnionPeer = parsed.onionEndpoint;
    setState(() {
      if (parts.roomName.isNotEmpty) {
        _roomNameController.text = parts.roomName;
        _pinController.text = parts.pin;
      } else {
        _roomNameController.text = parsed.roomName.isNotEmpty ? parsed.roomName : parsed.roomKey;
        _pinController.text = parts.pin.isNotEmpty ? parts.pin : parsed.roomKey;
      }
      if (parsed.onionEndpoint != null) {
        _onionPeerController.text = parsed.onionEndpoint!;
      }
      _roomNameController.selection = TextSelection.collapsed(
        offset: _roomNameController.text.length,
      );
    });
    if (showFeedback && mounted) {
      final hasOnion = parsed.onionEndpoint != null;
      ScaffoldMessenger.of(context)
        ..clearSnackBars()
        ..showSnackBar(
          SnackBar(
            content: Text(
              hasOnion
                  ? '🧅 Unpacked Room + .onion peer: ${ChatLogic.formatRoomDisplay(parsed.roomKey)}'
                  : '🧲 Unpacked Room: ${ChatLogic.formatRoomDisplay(parsed.roomKey)}',
            ),
          ),
        );
    }
    return true;
  }

  Future<void> _pasteRoomMagnet() async {
    final clip = await Clipboard.getData(Clipboard.kTextPlain);
    final raw = (clip?.text ?? '').trim();
    if (!mounted) return;
    if (raw.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Clipboard is empty.')),
      );
      return;
    }
    _roomNameController.text = raw;
    _tryApplyMagnetInput(raw, showFeedback: true);
  }

  Future<void> _handleCreateRoom() async {
    final rawRoomInput = _roomNameController.text.trim();
    if (rawRoomInput.toLowerCase().contains('magnet:?') ||
        _pinController.text.toLowerCase().contains('magnet:?')) {
      await _handleConnectRoom();
      return;
    }
    final handle = _handleController.text.trim().isEmpty ? "User" : _handleController.text.trim();
    final roomName = rawRoomInput.isEmpty
        ? ChatLogic.generateRoomName()
        : rawRoomInput;
    final pin = _pinController.text.trim().isEmpty
        ? ChatLogic.generateSecretPin()
        : _pinController.text.trim();

    _roomNameController.text = roomName;
    _pinController.text = pin;

    final roomKey = ChatLogic.composeRoomKey(roomName, pin);
    final explicitOnion = _onionPeerController.text.trim();
    if (explicitOnion.isNotEmpty) {
      await ChatLogic.saveRoomOnionPeer(roomKey, explicitOnion);
    } else if (_pendingMagnetOnionPeer != null) {
      await ChatLogic.saveRoomOnionPeer(roomKey, _pendingMagnetOnionPeer);
    }
    await ChatLogic.saveUserConfig(handle, roomKey);
    await ChatLogic.saveRecentPeer(roomKey);
    await refreshRecentPeers();
    if (!mounted) return;
    widget.onConnect(handle, roomKey);
  }

  Future<void> _handleConnectRoom([String? presetRoomKey]) async {
    final handle = _handleController.text.trim().isEmpty ? "User" : _handleController.text.trim();
    final String roomKey;
    if (presetRoomKey != null && presetRoomKey.trim().isNotEmpty) {
      roomKey = presetRoomKey.trim();
    } else {
      final rawRoomInput = _roomNameController.text.trim();
      final rawPinInput = _pinController.text.trim();
      final combinedRaw = rawRoomInput.toLowerCase().contains('magnet:?')
          ? rawRoomInput
          : (rawPinInput.toLowerCase().contains('magnet:?') ? rawPinInput : '');
      if (combinedRaw.isNotEmpty) {
        final parsedMagnet = ChatLogic.parseMagnetUri(combinedRaw);
        if (parsedMagnet == null) {
          if (mounted) {
            final label = _describeRejectedMagnet(combinedRaw);
            ScaffoldMessenger.of(context)
              ..clearSnackBars()
              ..showSnackBar(
                SnackBar(
                  content: Text(
                    '⚠️ Clipboard has File/Folder torrent $label, not a Room Magnet. Clear & press Ctrl+V if using scrcpy!',
                  ),
                ),
              );
          }
          return;
        }
        roomKey = parsedMagnet.roomKey;
        final parts = ChatLogic.splitRoomKey(roomKey);
        if (parts.roomName.isNotEmpty) {
          _roomNameController.text = parts.roomName;
          _pinController.text = parts.pin;
        }
        if (parsedMagnet.trackers.isNotEmpty) {
          await ChatLogic.saveSwarmTrackers(parsedMagnet.trackers);
        }
        if (parsedMagnet.onionEndpoint != null) {
          await ChatLogic.saveRoomOnionPeer(roomKey, parsedMagnet.onionEndpoint);
        } else if (_onionPeerController.text.trim().isNotEmpty) {
          await ChatLogic.saveRoomOnionPeer(roomKey, _onionPeerController.text.trim());
        }
      } else {
        final bareInRoom = ChatLogic.parseOnionEndpoint(rawRoomInput);
        if (bareInRoom != null) {
          _tryApplyMagnetInput(rawRoomInput, showFeedback: true);
          return;
        }
        final roomName = rawRoomInput;
        final pin = _pinController.text.trim();
        if (roomName.isEmpty || pin.isEmpty) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(
              content: Text('Please enter both Room Name and Secret PIN (or paste a Room Magnet / tap Create Room)!'),
            ),
          );
          return;
        }
        if (_pendingMagnetTrackers.isNotEmpty) {
          await ChatLogic.saveSwarmTrackers(_pendingMagnetTrackers);
        }
        roomKey = ChatLogic.composeRoomKey(roomName, pin);
        final onionText = _onionPeerController.text.trim();
        if (onionText.isNotEmpty) {
          await ChatLogic.saveRoomOnionPeer(roomKey, onionText);
        } else if (_pendingMagnetOnionPeer != null) {
          await ChatLogic.saveRoomOnionPeer(roomKey, _pendingMagnetOnionPeer);
        }
      }
    }
    _pendingMagnetTrackers = const [];
    _pendingMagnetOnionPeer = null;

    await ChatLogic.saveUserConfig(handle, roomKey);
    await ChatLogic.saveRecentPeer(roomKey);
    await refreshRecentPeers();
    if (!mounted) return;
    widget.onConnect(handle, roomKey);
  }

  void _confirmDeletePeer(String roomKey) {
    final display = ChatLogic.formatRoomDisplay(roomKey);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141824),
        title: const Text('Confirm Deletion', style: TextStyle(color: Colors.white)),
        content: Text(
          'Are you sure you want to delete saved room connection "$display"?',
          style: const TextStyle(color: Color(0xFF90A0B0)),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('Cancel', style: TextStyle(color: Colors.grey)),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFFD32F2F)),
            onPressed: () async {
              await ChatLogic.deleteRecentPeer(roomKey);
              if (ctx.mounted) {
                Navigator.of(ctx).pop();
              }
              await refreshRecentPeers();
            },
            child: const Text('Delete'),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final primaryAccent = theme.colorScheme.primary;
    final secondaryAccent = theme.colorScheme.secondary;
    final onPrimary = theme.colorScheme.onPrimary;
    final cardBg = theme.cardColor;
    final nestedBg = ThemeEngine.nestedSurface(context);
    final inputBg = ThemeEngine.inputSurface(context);
    final transportTag = (widget.onionMode || _onionMode)
        ? '[🧅 DARK WEB ONION P2P | NO WEBRTC]'
        : (_useSwarmTrackers
            ? '[SWARM P2P + LAN | RELAY BACKUP]'
            : '[ONLINE: ${_activeRelayName.toUpperCase()}]');

    return Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(14.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Header Title + Logo
              const SizedBox(height: 8),
              Row(
                children: [
                  Image.asset(
                    'assets/logo.png',
                    width: 38,
                    height: 38,
                    filterQuality: FilterQuality.medium,
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      'TextTalk E2EE',
                      style: TextStyle(
                        color: secondaryAccent,
                        fontSize: 22,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  if (_recentPeers.isEmpty)
                    Flexible(
                      child: Text(
                        transportTag,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Color(0xFF4CAF50),
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 14),

              // 2. Create or Join Encrypted Room Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(14.0),
                decoration: BoxDecoration(
                  color: nestedBg,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'CREATE OR JOIN ENCRYPTED ROOM',
                      style: TextStyle(
                        color: Color(0xFF90A0B0),
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _handleController,
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      decoration: InputDecoration(
                        hintText: 'Your Name / Handle (e.g. Alex)',
                        hintStyle: const TextStyle(color: Color(0xFF506070)),
                        filled: true,
                        fillColor: inputBg,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _roomNameController,
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => _handleConnectRoom(),
                      decoration: InputDecoration(
                        hintText: 'Room Name or Magnet (e.g. workshop or magnet:?...)',
                        hintStyle: const TextStyle(color: Color(0xFF506070)),
                        filled: true,
                        fillColor: inputBg,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: BorderSide.none,
                        ),
                        suffixIcon: IconButton(
                          tooltip: 'Paste Room Magnet',
                          icon: Icon(Icons.content_paste, color: secondaryAccent, size: 19),
                          onPressed: _pasteRoomMagnet,
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _pinController,
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => _handleConnectRoom(),
                      decoration: InputDecoration(
                        hintText: 'Secret PIN (e.g. 482910 or phrase)',
                        hintStyle: const TextStyle(color: Color(0xFF506070)),
                        filled: true,
                        fillColor: inputBg,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: BorderSide.none,
                        ),
                        suffixIcon: IconButton(
                          tooltip: 'Generate 6-digit Secret PIN',
                          icon: Icon(Icons.casino_outlined, color: secondaryAccent, size: 20),
                          onPressed: _fillGeneratedPin,
                        ),
                      ),
                    ),
                    if (widget.onionMode || _onionMode) ...[
                      const SizedBox(height: 10),
                      TextField(
                        controller: _onionPeerController,
                        style: const TextStyle(color: Colors.white, fontSize: 12),
                        decoration: InputDecoration(
                          hintText: 'Peer .onion Host (Optional — auto-found via Tor)',
                          hintStyle: const TextStyle(color: Color(0xFF506070)),
                          filled: true,
                          fillColor: inputBg,
                          contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(8),
                            borderSide: BorderSide.none,
                          ),
                          suffixIcon: IconButton(
                            tooltip: 'Paste Peer .onion',
                            icon: Icon(Icons.vpn_lock, color: secondaryAccent, size: 18),
                            onPressed: () async {
                              final clip = await Clipboard.getData(Clipboard.kTextPlain);
                              final raw = (clip?.text ?? '').trim();
                              if (raw.isEmpty || !mounted) return;
                              final parsed = ChatLogic.parseOnionEndpoint(raw);
                              if (parsed != null) {
                                _onionPeerController.text = '${parsed.host}:${parsed.port}';
                              } else {
                                _onionPeerController.text = raw;
                              }
                            },
                          ),
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    const Text(
                      'Both Room Name and Secret PIN lock the room. Changing either puts you in a separate room.',
                      style: TextStyle(
                        color: Color(0xFF708090),
                        fontSize: 11,
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: primaryAccent,
                              foregroundColor: onPrimary,
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(8),
                              ),
                            ),
                            onPressed: _handleCreateRoom,
                            child: const Text('Create Room', style: TextStyle(fontWeight: FontWeight.bold)),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF4CAF50),
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(8),
                              ),
                            ),
                            onPressed: () => _handleConnectRoom(),
                            child: const Text('Connect', style: TextStyle(fontWeight: FontWeight.bold)),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 18),

              // 3. Saved Rooms Section
              const Text(
                'RECENT ROOMS',
                style: TextStyle(
                  color: Color(0xFF90A0B0),
                  fontSize: 11,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 8),

              if (_recentPeers.isEmpty)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(14.0),
                  decoration: BoxDecoration(
                    color: nestedBg,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Text(
                    'No recent rooms. Enter a Room Name & Secret PIN above to connect!',
                    style: TextStyle(color: Color(0xFF708090), fontSize: 13),
                  ),
                )
              else
                ListView.builder(
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  itemCount: _recentPeers.length,
                  itemBuilder: (ctx, idx) {
                    final peer = _recentPeers[idx];
                    final rawKey = peer['room_pin'] ?? peer['pin'] ?? '';
                    final roomName = peer['room_name'] ?? '';
                    final pin = peer['pin'] ?? rawKey;
                    final seen = peer['last_seen'] ?? 'Saved Session';
                    final isPrimaryLastRoom = _lastSavedRoomKey.isNotEmpty
                        ? rawKey == _lastSavedRoomKey
                        : idx == 0;
                    final titleText = roomName.isNotEmpty ? 'Room: $roomName' : 'Room PIN: $pin';
                    final subtitleText = isPrimaryLastRoom
                        ? (roomName.isNotEmpty ? 'Secret PIN: $pin' : 'Legacy Room PIN')
                        : (roomName.isNotEmpty ? 'PIN: $pin • $seen' : 'Last active: $seen');

                    Widget buildActionButtons() {
                      return Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          IconButton(
                            tooltip: 'Copy Room Magnet Link',
                            padding: const EdgeInsets.all(6),
                            constraints: const BoxConstraints(),
                            icon: Icon(Icons.link, color: secondaryAccent, size: 19),
                            onPressed: () {
                              final magnet = ChatLogic.buildMagnetUri(rawKey);
                              Clipboard.setData(ClipboardData(text: magnet));
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    '🧲 Magnet link copied for ${roomName.isNotEmpty ? roomName : pin}!',
                                  ),
                                ),
                              );
                            },
                          ),
                          const SizedBox(width: 4),
                          ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: primaryAccent,
                              foregroundColor: onPrimary,
                              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            ),
                            onPressed: () => _handleConnectRoom(rawKey),
                            child: const Text('Join', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                          ),
                          const SizedBox(width: 8),
                          ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFFD32F2F),
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                            ),
                            onPressed: () => _confirmDeletePeer(rawKey),
                            child: const Text('Del', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                          ),
                        ],
                      );
                    }

                    Widget buildTransportBadge() {
                      return Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(
                          color: inputBg,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: Text(
                          transportTag,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Color(0xFF4CAF50),
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      );
                    }

                    return Card(
                      color: isPrimaryLastRoom ? cardBg : nestedBg,
                      margin: const EdgeInsets.only(bottom: 8.0),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12.0, vertical: 10.0),
                        child: LayoutBuilder(
                          builder: (context, constraints) {
                            final isWide = constraints.maxWidth >= 560;
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Expanded(
                                      child: Column(
                                        crossAxisAlignment: CrossAxisAlignment.start,
                                        children: [
                                          Wrap(
                                            crossAxisAlignment: WrapCrossAlignment.center,
                                            spacing: 8,
                                            runSpacing: 4,
                                            children: [
                                              Text(
                                                titleText,
                                                style: const TextStyle(
                                                  color: Colors.white,
                                                  fontWeight: FontWeight.bold,
                                                  fontSize: 14,
                                                ),
                                              ),
                                              if (isPrimaryLastRoom)
                                                Container(
                                                  padding: const EdgeInsets.symmetric(
                                                    horizontal: 7,
                                                    vertical: 2,
                                                  ),
                                                  decoration: BoxDecoration(
                                                    color: nestedBg,
                                                    borderRadius: BorderRadius.circular(5),
                                                  ),
                                                  child: const Text(
                                                    'ACTIVE RELAY & LAST ROOM',
                                                    style: TextStyle(
                                                      color: Color(0xFF90A0B0),
                                                      fontSize: 10,
                                                      fontWeight: FontWeight.bold,
                                                    ),
                                                  ),
                                                ),
                                            ],
                                          ),
                                          const SizedBox(height: 2),
                                          Text(
                                            subtitleText,
                                            style: TextStyle(
                                              color: isPrimaryLastRoom
                                                  ? const Color(0xFFB0C0D0)
                                                  : const Color(0xFF708090),
                                              fontSize: 11,
                                            ),
                                          ),
                                        ],
                                      ),
                                    ),
                                    if (isPrimaryLastRoom && isWide) ...[
                                      const SizedBox(width: 8),
                                      ConstrainedBox(
                                        constraints: const BoxConstraints(maxWidth: 260),
                                        child: buildTransportBadge(),
                                      ),
                                      const SizedBox(width: 4),
                                    ],
                                    buildActionButtons(),
                                  ],
                                ),
                                if (isPrimaryLastRoom && !isWide) ...[
                                  const SizedBox(height: 8),
                                  buildTransportBadge(),
                                ],
                              ],
                            );
                          },
                        ),
                      ),
                    );
                  },
                ),
            ],
          ),
        ),
      ),
    );
  }
}
