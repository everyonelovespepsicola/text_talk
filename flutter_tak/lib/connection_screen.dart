import 'dart:async';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'chat_logic.dart';
import 'theme_engine.dart';

class _ConversationItem {
  final String roomKey;
  final String displayName;
  final String pin;
  final RoomTransportMode mode;
  final String previewText;
  final DateTime? timestamp;
  final int unreadCount;

  const _ConversationItem({
    required this.roomKey,
    required this.displayName,
    required this.pin,
    required this.mode,
    required this.previewText,
    required this.timestamp,
    required this.unreadCount,
  });
}

class ConnectionScreen extends StatefulWidget {
  final Function(String handle, String pin) onConnect;
  final Function(String handle, String pin, RoomTransportMode mode)? onConnectWithMode;
  final Set<String> activeRoomKeys;
  final Future<void> Function(String roomKey)? onLeaveRoom;
  final VoidCallback? onOpenSettings;
  final VoidCallback? onOpenTestHarness;
  final bool onionMode;

  const ConnectionScreen({
    Key? key,
    required this.onConnect,
    this.onConnectWithMode,
    this.activeRoomKeys = const {},
    this.onLeaveRoom,
    this.onOpenSettings,
    this.onOpenTestHarness,
    this.onionMode = false,
  }) : super(key: key);

  @override
  State<ConnectionScreen> createState() => _ConnectionScreenState();
}

class _ConnectionScreenState extends State<ConnectionScreen> {
  final TextEditingController _handleController = TextEditingController();
  final TextEditingController _searchController = TextEditingController();

  List<_ConversationItem> _conversations = [];
  String _savedHandle = 'User';
  String _searchQuery = '';
  bool _showSearch = false;
  RoomTransportMode _defaultMode = RoomTransportMode.swarm;

  bool get _supportsCameraQr =>
      !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.android ||
          defaultTargetPlatform == TargetPlatform.iOS);

  @override
  void initState() {
    super.initState();
    _loadSavedData();
  }

  @override
  void dispose() {
    _handleController.dispose();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadSavedData() async {
    await refreshSavedData();
  }

  Future<void> refreshSavedData() async {
    final configFuture = ChatLogic.loadUserConfig();
    final peersFuture = ChatLogic.loadRecentPeers();
    final useSwarmFuture = ChatLogic.loadUseSwarmTrackers();

    final savedConfig = await configFuture;
    final peers = await peersFuture;
    final useSwarm = await useSwarmFuture;

    final items = <_ConversationItem>[];
    for (final peer in peers) {
      final rawKey = peer['room_pin'] ?? peer['pin'] ?? '';
      if (rawKey.trim().isEmpty) continue;
      final parts = ChatLogic.splitRoomKey(rawKey);
      final mode = await ChatLogic.resolveEffectiveRoomMode(rawKey);
      final preview = await ChatLogic.loadRoomLastPreview(rawKey);
      final displayName = parts.roomName.isNotEmpty
          ? parts.roomName
          : 'Chat ${parts.pin}';
      final fallbackPreview = switch (mode) {
        RoomTransportMode.onion => 'Private Dark Web encrypted chat',
        RoomTransportMode.ntfy => 'Cloud relay encrypted chat',
        RoomTransportMode.swarm => 'Torrent P2P encrypted chat',
      };
      items.add(
        _ConversationItem(
          roomKey: rawKey,
          displayName: displayName,
          pin: parts.pin,
          mode: mode,
          previewText: preview?.text.isNotEmpty == true ? preview!.text : fallbackPreview,
          timestamp: preview?.timestamp,
          unreadCount: preview?.unreadCount ?? 0,
        ),
      );
    }

    final handle = (savedConfig['user_name'] ?? 'User').trim();
    if (_handleController.text.isEmpty && handle.isNotEmpty && handle != 'User') {
      _handleController.text = handle;
    }

    if (!mounted) return;
    setState(() {
      _savedHandle = handle.isEmpty ? 'User' : handle;
      _conversations = items;
      _defaultMode = useSwarm ? RoomTransportMode.swarm : RoomTransportMode.ntfy;
    });
  }

  Future<void> refreshRecentPeers() async {
    await refreshSavedData();
  }

  Future<void> _connectToRoom(
    String handle,
    String roomKey,
    RoomTransportMode mode,
  ) async {
    final cleanHandle = handle.trim().isEmpty ? _savedHandle : handle.trim();
    final cleanKey = roomKey.trim();
    await ChatLogic.saveRoomTransportMode(cleanKey, mode);
    await ChatLogic.saveUserConfig(cleanHandle, cleanKey);
    await ChatLogic.saveRecentPeer(cleanKey);
    await ChatLogic.clearRoomUnread(cleanKey);
    await refreshSavedData();
    if (!mounted) return;
    if (widget.onConnectWithMode != null) {
      widget.onConnectWithMode!(cleanHandle, cleanKey, mode);
    } else {
      widget.onConnect(cleanHandle, cleanKey);
    }
  }

  Future<bool> _joinFromInviteString(
    String rawInput, {
    required String handle,
    String? manualOnion,
    bool showFeedback = true,
  }) async {
    final decoded = ChatLogic.decodeInviteToken(rawInput);
    if (decoded == null) {
      if (showFeedback && mounted) {
        ScaffoldMessenger.of(context)
          ..clearSnackBars()
          ..showSnackBar(
            const SnackBar(
              content: Text(
                'That does not look like a TextTalk invite code. Ask your friend to tap Share Invite.',
              ),
            ),
          );
      }
      return false;
    }

    final effectiveMode = decoded.mode ??
        (decoded.onionEndpoint != null ? RoomTransportMode.onion : _defaultMode);
    if (decoded.trackers.isNotEmpty) {
      await ChatLogic.saveSwarmTrackers(decoded.trackers);
    }
    if (decoded.relayUrl != null && decoded.relayUrl!.isNotEmpty) {
      await ChatLogic.saveActiveRelay('Custom (${decoded.relayUrl})', decoded.relayUrl!);
    }
    if (decoded.onionEndpoint != null) {
      await ChatLogic.saveRoomOnionPeer(decoded.roomKey, decoded.onionEndpoint);
    } else if (manualOnion != null && manualOnion.trim().isNotEmpty) {
      await ChatLogic.saveRoomOnionPeer(decoded.roomKey, manualOnion.trim());
    }

    await _connectToRoom(handle, decoded.roomKey, effectiveMode);
    return true;
  }

  Future<void> _showInviteSheet(_ConversationItem item) async {
    final savedOnion = await ChatLogic.loadRoomOnionPeer(item.roomKey);
    final relay = await ChatLogic.loadActiveRelay();
    final token = ChatLogic.encodeInviteToken(
      item.roomKey,
      mode: item.mode,
      onionEndpoint: item.mode == RoomTransportMode.onion ? savedOnion : null,
      relayUrl: relay['url'],
    );
    if (!mounted) return;
    final theme = Theme.of(context);
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: theme.cardColor,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(18)),
      ),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 22),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                'Invite to "${item.displayName}"',
                style: TextStyle(
                  color: theme.colorScheme.secondary,
                  fontSize: 17,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                item.mode == RoomTransportMode.onion
                    ? '🧅 Private Dark Web invite — includes encryption & transport'
                    : 'Mode: ${item.mode.label}',
                style: const TextStyle(color: Color(0xFF90A0B0), fontSize: 12),
              ),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(12),
                ),
                child: QrImageView(
                  data: token,
                  version: QrVersions.auto,
                  size: 168,
                  backgroundColor: Colors.white,
                ),
              ),
              const SizedBox(height: 14),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                decoration: BoxDecoration(
                  color: ThemeEngine.inputSurface(context),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: SelectableText(
                  token,
                  style: const TextStyle(color: Colors.white70, fontSize: 11),
                ),
              ),
              const SizedBox(height: 14),
              SizedBox(
                width: double.infinity,
                child: ElevatedButton.icon(
                  style: ElevatedButton.styleFrom(
                    backgroundColor: theme.colorScheme.primary,
                    foregroundColor: theme.colorScheme.onPrimary,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: token));
                    Navigator.of(ctx).pop();
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(content: Text('Invite code copied!')),
                    );
                  },
                  icon: const Icon(Icons.copy, size: 18),
                  label: const Text('Copy Invite Code', style: TextStyle(fontWeight: FontWeight.bold)),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<String?> _scanQrCode() async {
    if (!_supportsCameraQr) return null;
    bool popped = false;
    return showDialog<String>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Theme.of(context).cardColor,
        child: SizedBox(
          width: 320,
          height: 360,
          child: Column(
            children: [
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                child: Row(
                  children: [
                    const Expanded(
                      child: Text(
                        'Scan Invite QR Code',
                        style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold),
                      ),
                    ),
                    IconButton(
                      icon: const Icon(Icons.close, color: Colors.white70),
                      onPressed: () => Navigator.of(ctx).pop(),
                    ),
                  ],
                ),
              ),
              Expanded(
                child: ClipRRect(
                  borderRadius: const BorderRadius.vertical(bottom: Radius.circular(12)),
                  child: MobileScanner(
                    onDetect: (capture) {
                      if (popped) return;
                      for (final barcode in capture.barcodes) {
                        final val = barcode.rawValue;
                        if (val != null && val.trim().isNotEmpty) {
                          popped = true;
                          Navigator.of(ctx).pop(val.trim());
                          break;
                        }
                      }
                    },
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _openStartChatSheet() async {
    final initialName = _handleController.text.trim().isNotEmpty
        ? _handleController.text.trim()
        : (_savedHandle == 'User' ? '' : _savedHandle);
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Theme.of(context).cardColor,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => _StartChatSheet(
        initialName: initialName,
        savedHandle: _savedHandle,
        defaultMode: _defaultMode,
        supportsCameraQr: _supportsCameraQr,
        onScanQr: _scanQrCode,
        onJoinInvite: (handle, rawInvite) async {
          _handleController.text = handle;
          await _joinFromInviteString(rawInvite, handle: handle);
        },
        onCreateChat: (handle, roomKey, mode) async {
          _handleController.text = handle;
          await _connectToRoom(handle, roomKey, mode);
        },
      ),
    );
  }

  Future<void> _openEditRoomSheet(_ConversationItem item) async {
    final existingPeer = await ChatLogic.loadRoomOnionPeer(item.roomKey);
    if (!mounted) return;
    final parts = ChatLogic.splitRoomKey(item.roomKey);
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Theme.of(context).cardColor,
      isScrollControlled: true,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (ctx) => _EditChatSheet(
        item: item,
        initialRoomName: parts.roomName.isNotEmpty ? parts.roomName : item.displayName,
        initialPin: parts.pin,
        initialOnionPeer: existingPeer ?? '',
        onSave: (newRoomKey, newMode, onionPeer) async {
          if (widget.activeRoomKeys.contains(item.roomKey) &&
              (newRoomKey != item.roomKey || newMode != item.mode)) {
            await widget.onLeaveRoom?.call(item.roomKey);
          }
          await ChatLogic.updateRecentRoom(
            oldRoomKey: item.roomKey,
            newRoomKey: newRoomKey,
            mode: newMode,
          );
          if (newMode == RoomTransportMode.onion) {
            await ChatLogic.saveRoomOnionPeer(
              newRoomKey,
              onionPeer.trim().isEmpty ? null : onionPeer.trim(),
            );
          }
          await refreshSavedData();
          if (mounted) {
            final updatedParts = ChatLogic.splitRoomKey(newRoomKey);
            final updatedLabel = updatedParts.roomName.isNotEmpty
                ? updatedParts.roomName
                : updatedParts.pin;
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text('Updated "$updatedLabel" (${newMode.shortLabel})')),
            );
          }
        },
      ),
    );
  }

  Widget _buildNetworkBadge(RoomTransportMode mode) {
    final (String label, Color bg, Color border, Color fg) = switch (mode) {
      RoomTransportMode.swarm => (
          '🧲 Torrent',
          const Color(0xFF132634),
          const Color(0xFF284B66),
          const Color(0xFF81D4FA),
        ),
      RoomTransportMode.ntfy => (
          '☁️ ntfy',
          const Color(0xFF1E2038),
          const Color(0xFF3E426B),
          const Color(0xFFB39DDB),
        ),
      RoomTransportMode.onion => (
          '🧅 Dark Web',
          const Color(0xFF1C1824),
          const Color(0xFF473D5C),
          const Color(0xFFD0C4EC),
        ),
    };
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: border, width: 0.8),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: fg,
          fontSize: 10,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }

  void _confirmDeletePeer(_ConversationItem item) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: Theme.of(context).cardColor,
        title: const Text('Delete Conversation', style: TextStyle(color: Colors.white)),
        content: Text(
          'Remove "${item.displayName}" from your device?',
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
              if (widget.activeRoomKeys.contains(item.roomKey)) {
                await widget.onLeaveRoom?.call(item.roomKey);
              }
              await ChatLogic.deleteRecentPeer(item.roomKey);
              if (ctx.mounted) {
                Navigator.of(ctx).pop();
              }
              await refreshSavedData();
            },
            child: const Text('Delete'),
          ),
        ],
      ),
    );
  }

  Color _avatarColorFor(String seed, Color fallback) {
    const palette = [
      Color(0xFF2196F3),
      Color(0xFF00897B),
      Color(0xFF7E57C2),
      Color(0xFFE65100),
      Color(0xFF43A047),
      Color(0xFFD81B60),
    ];
    if (seed.isEmpty) return fallback;
    int hash = 0;
    for (final unit in seed.codeUnits) {
      hash = (hash * 31 + unit) & 0x7FFFFFFF;
    }
    return palette[hash % palette.length];
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final primaryAccent = theme.colorScheme.primary;
    final secondaryAccent = theme.colorScheme.secondary;
    final onPrimary = theme.colorScheme.onPrimary;
    final cardBg = theme.cardColor;
    final inputBg = ThemeEngine.inputSurface(context);

    final query = _searchQuery.trim().toLowerCase();
    final visibleConversations = query.isEmpty
        ? _conversations
        : _conversations
            .where((c) =>
                c.displayName.toLowerCase().contains(query) ||
                c.previewText.toLowerCase().contains(query))
            .toList();

    return Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      appBar: AppBar(
        backgroundColor: theme.scaffoldBackgroundColor,
        elevation: 0,
        titleSpacing: 14,
        title: _showSearch
            ? TextField(
                controller: _searchController,
                autofocus: true,
                style: const TextStyle(color: Colors.white, fontSize: 15),
                onChanged: (val) => setState(() => _searchQuery = val),
                decoration: const InputDecoration(
                  hintText: 'Search chats...',
                  hintStyle: TextStyle(color: Color(0xFF607080)),
                  border: InputBorder.none,
                ),
              )
            : Row(
                children: [
                  Image.asset(
                    'assets/logo.png',
                    width: 30,
                    height: 30,
                    filterQuality: FilterQuality.medium,
                  ),
                  const SizedBox(width: 10),
                  Text(
                    'TextTalk',
                    style: TextStyle(
                      color: secondaryAccent,
                      fontSize: 21,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
        actions: [
          IconButton(
            tooltip: _showSearch ? 'Close Search' : 'Search Chats',
            icon: Icon(_showSearch ? Icons.close : Icons.search, color: Colors.white70),
            onPressed: () {
              setState(() {
                _showSearch = !_showSearch;
                if (!_showSearch) {
                  _searchController.clear();
                  _searchQuery = '';
                }
              });
            },
          ),
          if (widget.onOpenTestHarness != null)
            IconButton(
              tooltip: 'Internal Test Harness',
              icon: const Icon(Icons.science_outlined, color: Color(0xFFCE93D8)),
              onPressed: widget.onOpenTestHarness,
            ),
          if (widget.onOpenSettings != null)
            Padding(
              padding: const EdgeInsets.only(right: 10.0),
              child: IconButton(
                tooltip: 'Settings & Profile',
                onPressed: widget.onOpenSettings,
                icon: CircleAvatar(
                  radius: 15,
                  backgroundColor: primaryAccent,
                  child: Text(
                    _savedHandle.isNotEmpty ? _savedHandle[0].toUpperCase() : 'U',
                    style: TextStyle(
                      color: onPrimary,
                      fontSize: 13,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
      body: SafeArea(
        child: visibleConversations.isEmpty
            ? Center(
                child: Padding(
                  padding: const EdgeInsets.all(28.0),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.chat_bubble_outline_rounded,
                        size: 56,
                        color: secondaryAccent.withValues(alpha: 0.7),
                      ),
                      const SizedBox(height: 14),
                      Text(
                        query.isNotEmpty ? 'No matching chats' : 'No conversations yet',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 18,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        query.isNotEmpty
                            ? 'Try a different search term.'
                            : 'Tap "Start chat" below to join with an invite code or start a new chat.',
                        textAlign: TextAlign.center,
                        style: const TextStyle(color: Color(0xFF8090A0), fontSize: 13),
                      ),
                    ],
                  ),
                ),
              )
            : ListView.separated(
                padding: const EdgeInsets.fromLTRB(8, 4, 8, 88),
                itemCount: visibleConversations.length,
                separatorBuilder: (_, __) => const SizedBox(height: 2),
                itemBuilder: (ctx, idx) {
                  final item = visibleConversations[idx];
                  final isActive = widget.activeRoomKeys.contains(item.roomKey);
                  final isOnion = item.mode == RoomTransportMode.onion;
                  final avatarColor = isOnion
                      ? const Color(0xFF23232E)
                      : _avatarColorFor(item.displayName, primaryAccent);
                  final initial = item.displayName.isNotEmpty
                      ? item.displayName[0].toUpperCase()
                      : 'C';

                  return Material(
                    color: Colors.transparent,
                    child: InkWell(
                      borderRadius: BorderRadius.circular(14),
                      onTap: () => _connectToRoom(_savedHandle, item.roomKey, item.mode),
                      onLongPress: () => _confirmDeletePeer(item),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                        child: Row(
                          children: [
                            Stack(
                              clipBehavior: Clip.none,
                              children: [
                                CircleAvatar(
                                  radius: 23,
                                  backgroundColor: avatarColor,
                                  child: Text(
                                    initial,
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 18,
                                      fontWeight: FontWeight.bold,
                                    ),
                                  ),
                                ),
                                if (isActive)
                                  Positioned(
                                    right: -2,
                                    top: -2,
                                    child: Semantics(
                                      label: 'Active room',
                                      child: Container(
                                        width: 12,
                                        height: 12,
                                        decoration: BoxDecoration(
                                          color: const Color(0xFF00E676),
                                          shape: BoxShape.circle,
                                          border: Border.all(color: cardBg, width: 2),
                                        ),
                                      ),
                                    ),
                                  ),
                                if (isOnion)
                                  Positioned(
                                    right: -3,
                                    bottom: -3,
                                    child: Container(
                                      padding: const EdgeInsets.all(2),
                                      decoration: BoxDecoration(
                                        color: cardBg,
                                        shape: BoxShape.circle,
                                      ),
                                      child: const Text('🧅', style: TextStyle(fontSize: 11)),
                                    ),
                                  ),
                              ],
                            ),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          item.displayName,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            color: Colors.white,
                                            fontSize: 16,
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                      if (item.timestamp != null) ...[
                                        const SizedBox(width: 8),
                                        Text(
                                          ChatLogic.formatMessageTimestamp(item.timestamp!),
                                          style: TextStyle(
                                            color: item.unreadCount > 0
                                                ? secondaryAccent
                                                : const Color(0xFF8090A0),
                                            fontSize: 11,
                                            fontWeight: item.unreadCount > 0
                                                ? FontWeight.bold
                                                : FontWeight.normal,
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                  const SizedBox(height: 3),
                                  Row(
                                    children: [
                                      _buildNetworkBadge(item.mode),
                                      const SizedBox(width: 6),
                                      Expanded(
                                        child: Text(
                                          item.previewText,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            color: item.unreadCount > 0
                                                ? Colors.white
                                                : const Color(0xFF8C9BAE),
                                            fontSize: 13,
                                            fontWeight: item.unreadCount > 0
                                                ? FontWeight.w600
                                                : FontWeight.normal,
                                          ),
                                        ),
                                      ),
                                      if (item.unreadCount > 0) ...[
                                        const SizedBox(width: 8),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 7,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: primaryAccent,
                                            borderRadius: BorderRadius.circular(12),
                                          ),
                                          child: Text(
                                            '${item.unreadCount}',
                                            style: TextStyle(
                                              color: onPrimary,
                                              fontSize: 11,
                                              fontWeight: FontWeight.bold,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            PopupMenuButton<String>(
                              tooltip: 'Chat options',
                              icon: const Icon(Icons.more_vert, color: Color(0xFF708090), size: 20),
                              color: inputBg,
                              onSelected: (action) {
                                if (action == 'edit') {
                                  _openEditRoomSheet(item);
                                } else if (action == 'share') {
                                  _showInviteSheet(item);
                                } else if (action == 'leave') {
                                  widget.onLeaveRoom?.call(item.roomKey);
                                } else if (action == 'delete') {
                                  _confirmDeletePeer(item);
                                }
                              },
                              itemBuilder: (ctx) => [
                                const PopupMenuItem(
                                  value: 'edit',
                                  child: Text('Edit Chat', style: TextStyle(color: Colors.white)),
                                ),
                                const PopupMenuItem(
                                  value: 'share',
                                  child: Text('Share Invite Code', style: TextStyle(color: Colors.white)),
                                ),
                                if (isActive && widget.onLeaveRoom != null)
                                  const PopupMenuItem(
                                    value: 'leave',
                                    child: Text('Leave Room', style: TextStyle(color: Color(0xFFFFB74D))),
                                  ),
                                const PopupMenuItem(
                                  value: 'delete',
                                  child: Text('Delete Chat', style: TextStyle(color: Color(0xFFFF7043))),
                                ),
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
      floatingActionButton: FloatingActionButton.extended(
        backgroundColor: primaryAccent,
        foregroundColor: onPrimary,
        onPressed: _openStartChatSheet,
        icon: const Icon(Icons.chat_bubble_outline),
        label: const Text('Start chat', style: TextStyle(fontWeight: FontWeight.bold)),
      ),
    );
  }
}

class _StartChatSheet extends StatefulWidget {
  final String initialName;
  final String savedHandle;
  final RoomTransportMode defaultMode;
  final bool supportsCameraQr;
  final Future<String?> Function() onScanQr;
  final Future<void> Function(String handle, String rawInvite) onJoinInvite;
  final Future<void> Function(String handle, String roomKey, RoomTransportMode mode) onCreateChat;

  const _StartChatSheet({
    required this.initialName,
    required this.savedHandle,
    required this.defaultMode,
    required this.supportsCameraQr,
    required this.onScanQr,
    required this.onJoinInvite,
    required this.onCreateChat,
  });

  @override
  State<_StartChatSheet> createState() => _StartChatSheetState();
}

class _StartChatSheetState extends State<_StartChatSheet> {
  late final TextEditingController _nameCtrl;
  final TextEditingController _inviteCtrl = TextEditingController();
  final TextEditingController _joinRoomCtrl = TextEditingController();
  final TextEditingController _joinPinCtrl = TextEditingController();
  final TextEditingController _newChatNameCtrl = TextEditingController();
  final TextEditingController _manualPinCtrl = TextEditingController();
  late RoomTransportMode _joinMode;
  late RoomTransportMode _selectedMode;
  bool _showManualPin = false;

  @override
  void initState() {
    super.initState();
    _nameCtrl = TextEditingController(text: widget.initialName);
    _joinMode = widget.defaultMode;
    _selectedMode = widget.defaultMode;
  }

  @override
  void dispose() {
    _nameCtrl.dispose();
    _inviteCtrl.dispose();
    _joinRoomCtrl.dispose();
    _joinPinCtrl.dispose();
    _newChatNameCtrl.dispose();
    _manualPinCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final primaryAccent = theme.colorScheme.primary;
    final secondaryAccent = theme.colorScheme.secondary;
    final onPrimary = theme.colorScheme.onPrimary;
    final inputBg = ThemeEngine.inputSurface(context);
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return Padding(
      padding: EdgeInsets.fromLTRB(18, 16, 18, 18 + bottomInset),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Start a Chat',
                    style: TextStyle(
                      color: secondaryAccent,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close, color: Color(0xFF90A0B0)),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _nameCtrl,
              style: const TextStyle(color: Colors.white, fontSize: 14),
              decoration: InputDecoration(
                labelText: 'Your Name',
                labelStyle: const TextStyle(color: Color(0xFF90A0B0), fontSize: 12),
                hintText: 'e.g. Mom or Alex',
                hintStyle: const TextStyle(color: Color(0xFF506070)),
                filled: true,
                fillColor: inputBg,
                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
            const SizedBox(height: 16),
            Text(
              'JOIN EXISTING CHAT',
              style: TextStyle(
                color: secondaryAccent,
                fontSize: 11,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _inviteCtrl,
              onChanged: (_) => setState(() {}),
              style: const TextStyle(color: Colors.white, fontSize: 13),
              decoration: InputDecoration(
                hintText: 'Paste invite code (tt1:...)',
                hintStyle: const TextStyle(color: Color(0xFF506070)),
                filled: true,
                fillColor: inputBg,
                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide.none,
                ),
                suffixIcon: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    IconButton(
                      tooltip: 'Paste Invite Code',
                      icon: Icon(Icons.content_paste, color: secondaryAccent, size: 19),
                      onPressed: () async {
                        final clip = await Clipboard.getData(Clipboard.kTextPlain);
                        final raw = (clip?.text ?? '').trim();
                        if (raw.isNotEmpty) {
                          setState(() {
                            _inviteCtrl.text = raw;
                          });
                        }
                      },
                    ),
                    if (widget.supportsCameraQr)
                      IconButton(
                        tooltip: 'Scan QR',
                        icon: Icon(Icons.qr_code_scanner, color: secondaryAccent, size: 20),
                        onPressed: () async {
                          final scanned = await widget.onScanQr();
                          if (scanned != null && scanned.isNotEmpty) {
                            setState(() {
                              _inviteCtrl.text = scanned;
                            });
                          }
                        },
                      ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            const Text(
              'Or enter Room Name & Secret Passkey:',
              style: TextStyle(color: Color(0xFF90A0B0), fontSize: 11),
            ),
            const SizedBox(height: 6),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _joinRoomCtrl,
                    onChanged: (_) => setState(() {}),
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                    decoration: InputDecoration(
                      hintText: 'Room name',
                      hintStyle: const TextStyle(color: Color(0xFF506070)),
                      filled: true,
                      fillColor: inputBg,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _joinPinCtrl,
                    onChanged: (_) => setState(() {}),
                    style: const TextStyle(color: Colors.white, fontSize: 13),
                    decoration: InputDecoration(
                      hintText: 'Secret passkey',
                      hintStyle: const TextStyle(color: Color(0xFF506070)),
                      filled: true,
                      fillColor: inputBg,
                      contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(10),
                        borderSide: BorderSide.none,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            if (_inviteCtrl.text.trim().isEmpty &&
                (_joinRoomCtrl.text.trim().isNotEmpty || _joinPinCtrl.text.trim().isNotEmpty)) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final mode in RoomTransportMode.values)
                    if (!kIsWeb || mode != RoomTransportMode.onion)
                      ChoiceChip(
                        label: Text(
                          mode == RoomTransportMode.onion ? '🧅 ${mode.shortLabel}' : mode.label,
                          style: TextStyle(
                            color: _joinMode == mode ? onPrimary : Colors.white,
                            fontSize: 11,
                            fontWeight: _joinMode == mode ? FontWeight.bold : FontWeight.normal,
                          ),
                        ),
                        selected: _joinMode == mode,
                        selectedColor: primaryAccent,
                        backgroundColor: inputBg,
                        onSelected: (_) {
                          setState(() {
                            _joinMode = mode;
                          });
                        },
                      ),
                ],
              ),
            ],
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: const Color(0xFF4CAF50),
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                onPressed: () async {
                  final rawInvite = _inviteCtrl.text.trim();
                  final handle = _nameCtrl.text.trim().isEmpty
                      ? widget.savedHandle
                      : _nameCtrl.text.trim();
                  if (rawInvite.isNotEmpty) {
                    Navigator.of(context).pop();
                    await widget.onJoinInvite(handle, rawInvite);
                    return;
                  }
                  final joinRoom = _joinRoomCtrl.text.trim();
                  final joinPin = _joinPinCtrl.text.trim();
                  if (joinRoom.isEmpty && joinPin.isEmpty) return;
                  if (joinPin.isEmpty) {
                    ScaffoldMessenger.of(context)
                      ..clearSnackBars()
                      ..showSnackBar(
                        const SnackBar(
                          content: Text('Enter the secret passkey for this room.'),
                        ),
                      );
                    return;
                  }
                  final roomKey = joinRoom.isEmpty
                      ? joinPin
                      : ChatLogic.composeRoomKey(joinRoom, joinPin);
                  Navigator.of(context).pop();
                  await widget.onCreateChat(handle, roomKey, _joinMode);
                },
                child: const Text('Join Chat', style: TextStyle(fontWeight: FontWeight.bold)),
              ),
            ),
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 14),
              child: Row(
                children: [
                  Expanded(child: Divider(color: Color(0xFF2A3244))),
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: 10),
                    child: Text(
                      'or create a new chat',
                      style: TextStyle(color: Color(0xFF708090), fontSize: 11),
                    ),
                  ),
                  Expanded(child: Divider(color: Color(0xFF2A3244))),
                ],
              ),
            ),
            Text(
              'CREATE NEW CHAT',
              style: TextStyle(
                color: secondaryAccent,
                fontSize: 11,
                fontWeight: FontWeight.bold,
              ),
            ),
            const SizedBox(height: 6),
            TextField(
              controller: _newChatNameCtrl,
              style: const TextStyle(color: Colors.white, fontSize: 14),
              decoration: InputDecoration(
                hintText: 'Chat Name (e.g. Family Chat)',
                hintStyle: const TextStyle(color: Color(0xFF506070)),
                filled: true,
                fillColor: inputBg,
                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
            const SizedBox(height: 10),
            const Text(
              'Connection Type:',
              style: TextStyle(color: Color(0xFF90A0B0), fontSize: 11, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final mode in RoomTransportMode.values)
                  if (!kIsWeb || mode != RoomTransportMode.onion)
                    ChoiceChip(
                      label: Text(
                        mode == RoomTransportMode.onion ? '🧅 ${mode.shortLabel}' : mode.label,
                        style: TextStyle(
                          color: _selectedMode == mode ? onPrimary : Colors.white,
                          fontSize: 11,
                          fontWeight: _selectedMode == mode ? FontWeight.bold : FontWeight.normal,
                        ),
                      ),
                      selected: _selectedMode == mode,
                      selectedColor: primaryAccent,
                      backgroundColor: inputBg,
                      onSelected: (_) {
                        setState(() {
                          _selectedMode = mode;
                        });
                      },
                    ),
              ],
            ),
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                style: TextButton.styleFrom(padding: EdgeInsets.zero),
                onPressed: () => setState(() => _showManualPin = !_showManualPin),
                child: Text(
                  _showManualPin
                      ? 'Hide custom secret passkey'
                      : 'Use custom secret passkey (optional)',
                  style: const TextStyle(color: Color(0xFF8090A0), fontSize: 11),
                ),
              ),
            ),
            if (_showManualPin) ...[
              TextField(
                controller: _manualPinCtrl,
                style: const TextStyle(color: Colors.white, fontSize: 13),
                decoration: InputDecoration(
                  hintText: 'Secret passkey (leave blank for random)',
                  hintStyle: const TextStyle(color: Color(0xFF506070)),
                  filled: true,
                  fillColor: inputBg,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
              const SizedBox(height: 10),
            ],
            const SizedBox(height: 6),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: primaryAccent,
                  foregroundColor: onPrimary,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                onPressed: () async {
                  final handle = _nameCtrl.text.trim().isEmpty
                      ? widget.savedHandle
                      : _nameCtrl.text.trim();
                  final roomName = _newChatNameCtrl.text.trim().isEmpty
                      ? ChatLogic.generateRoomName()
                      : _newChatNameCtrl.text.trim();
                  final pin = _manualPinCtrl.text.trim().isEmpty
                      ? ChatLogic.generateSecretPin()
                      : _manualPinCtrl.text.trim();
                  final roomKey = ChatLogic.composeRoomKey(roomName, pin);
                  Navigator.of(context).pop();
                  await widget.onCreateChat(handle, roomKey, _selectedMode);
                },
                child: const Text('Create Chat', style: TextStyle(fontWeight: FontWeight.bold)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EditChatSheet extends StatefulWidget {
  final _ConversationItem item;
  final String initialRoomName;
  final String initialPin;
  final String initialOnionPeer;
  final Future<void> Function(
    String newRoomKey,
    RoomTransportMode newMode,
    String onionPeer,
  ) onSave;

  const _EditChatSheet({
    required this.item,
    required this.initialRoomName,
    required this.initialPin,
    required this.initialOnionPeer,
    required this.onSave,
  });

  @override
  State<_EditChatSheet> createState() => _EditChatSheetState();
}

class _EditChatSheetState extends State<_EditChatSheet> {
  late final TextEditingController _roomNameCtrl;
  late final TextEditingController _pinCtrl;
  late final TextEditingController _onionCtrl;
  late RoomTransportMode _selectedMode;

  @override
  void initState() {
    super.initState();
    _roomNameCtrl = TextEditingController(text: widget.initialRoomName);
    _pinCtrl = TextEditingController(text: widget.initialPin);
    _onionCtrl = TextEditingController(text: widget.initialOnionPeer);
    _selectedMode = widget.item.mode;
  }

  @override
  void dispose() {
    _roomNameCtrl.dispose();
    _pinCtrl.dispose();
    _onionCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final primaryAccent = theme.colorScheme.primary;
    final secondaryAccent = theme.colorScheme.secondary;
    final onPrimary = theme.colorScheme.onPrimary;
    final inputBg = ThemeEngine.inputSurface(context);
    final bottomInset = MediaQuery.of(context).viewInsets.bottom;

    return Padding(
      padding: EdgeInsets.fromLTRB(18, 16, 18, 18 + bottomInset),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    'Edit "${widget.item.displayName}"',
                    style: TextStyle(
                      color: secondaryAccent,
                      fontSize: 18,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                IconButton(
                  icon: const Icon(Icons.close, color: Color(0xFF90A0B0)),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _roomNameCtrl,
              style: const TextStyle(color: Colors.white, fontSize: 14),
              decoration: InputDecoration(
                labelText: 'Chat Name',
                labelStyle: const TextStyle(color: Color(0xFF90A0B0), fontSize: 12),
                filled: true,
                fillColor: inputBg,
                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _pinCtrl,
              style: const TextStyle(color: Colors.white, fontSize: 14),
              decoration: InputDecoration(
                labelText: 'Secret Passkey',
                labelStyle: const TextStyle(color: Color(0xFF90A0B0), fontSize: 12),
                filled: true,
                fillColor: inputBg,
                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide.none,
                ),
              ),
            ),
            const SizedBox(height: 12),
            const Text(
              'Network:',
              style: TextStyle(color: Color(0xFF90A0B0), fontSize: 11, fontWeight: FontWeight.bold),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final mode in RoomTransportMode.values)
                  if (!kIsWeb || mode != RoomTransportMode.onion)
                    ChoiceChip(
                      label: Text(
                        mode == RoomTransportMode.onion ? '🧅 ${mode.shortLabel}' : mode.label,
                        style: TextStyle(
                          color: _selectedMode == mode ? onPrimary : Colors.white,
                          fontSize: 11,
                          fontWeight: _selectedMode == mode ? FontWeight.bold : FontWeight.normal,
                        ),
                      ),
                      selected: _selectedMode == mode,
                      selectedColor: primaryAccent,
                      backgroundColor: inputBg,
                      onSelected: (_) {
                        setState(() {
                          _selectedMode = mode;
                        });
                      },
                    ),
              ],
            ),
            if (_selectedMode == RoomTransportMode.onion) ...[
              const SizedBox(height: 10),
              TextField(
                controller: _onionCtrl,
                style: const TextStyle(color: Colors.white, fontSize: 12),
                decoration: InputDecoration(
                  labelText: 'Peer .onion Address (optional)',
                  labelStyle: const TextStyle(color: Color(0xFF90A0B0), fontSize: 12),
                  hintText: 'abcd...onion:8889',
                  hintStyle: const TextStyle(color: Color(0xFF506070)),
                  filled: true,
                  fillColor: inputBg,
                  contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(10),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
            ],
            const SizedBox(height: 14),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                style: ElevatedButton.styleFrom(
                  backgroundColor: primaryAccent,
                  foregroundColor: onPrimary,
                  padding: const EdgeInsets.symmetric(vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                ),
                onPressed: () async {
                  final nextPin = _pinCtrl.text.trim().isEmpty
                      ? widget.initialPin
                      : _pinCtrl.text.trim();
                  final nextName = _roomNameCtrl.text.trim();
                  final newKey = nextName.isEmpty
                      ? nextPin
                      : ChatLogic.composeRoomKey(nextName, nextPin);
                  Navigator.of(context).pop();
                  await widget.onSave(newKey, _selectedMode, _onionCtrl.text.trim());
                },
                child: const Text('Save Changes', style: TextStyle(fontWeight: FontWeight.bold)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
