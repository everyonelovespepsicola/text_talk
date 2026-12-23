import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'chat_logic.dart';

class ConnectionScreen extends StatefulWidget {
  final Function(String handle, String pin) onConnect;

  const ConnectionScreen({Key? key, required this.onConnect}) : super(key: key);

  @override
  State<ConnectionScreen> createState() => _ConnectionScreenState();
}

class _ConnectionScreenState extends State<ConnectionScreen> {
  final TextEditingController _handleController = TextEditingController();
  final TextEditingController _pinController = TextEditingController();
  List<Map<String, String>> _recentPeers = [];
  String _currentSessionPin = "198091";

  String _activeRelayName = ChatLogic.defaultRelayName;

  @override
  void initState() {
    super.initState();
    _loadSavedData();
  }

  @override
  void dispose() {
    _handleController.dispose();
    _pinController.dispose();
    super.dispose();
  }

  Future<void> _loadSavedData() async {
    await refreshSavedData();
  }

  Future<void> refreshSavedData() async {
    final savedConfig = await ChatLogic.loadUserConfig();
    final activeRelay = await ChatLogic.loadActiveRelay();
    final peers = await ChatLogic.loadRecentPeers();

    if (savedConfig['user_name'] != null && savedConfig['user_name']!.isNotEmpty) {
      _handleController.text = savedConfig['user_name']!;
    }
    if (mounted) {
      setState(() {
        _recentPeers = peers;
        _activeRelayName = activeRelay['name'] ?? ChatLogic.defaultRelayName;
        if (savedConfig['room_pin'] != null && savedConfig['room_pin']!.isNotEmpty) {
          _currentSessionPin = savedConfig['room_pin']!;
        }
      });
    }
  }

  Future<void> refreshRecentPeers() async {
    await refreshSavedData();
  }

  Future<void> _handleCreateRoom() async {
    final handle = _handleController.text.trim().isEmpty ? "User" : _handleController.text.trim();
    final pin = (DateTime.now().millisecondsSinceEpoch ~/ 1000).toString().substring(4);
    await ChatLogic.saveUserConfig(handle, pin);
    await ChatLogic.saveRecentPeer(pin);
    await refreshRecentPeers();
    if (!mounted) return;
    widget.onConnect(handle, pin);
  }

  Future<void> _handleConnectRoom([String? customPin]) async {
    final handle = _handleController.text.trim().isEmpty ? "User" : _handleController.text.trim();
    final pin = customPin ?? _pinController.text.trim();
    if (pin.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Please enter a 6-digit room PIN!')),
      );
      return;
    }
    await ChatLogic.saveUserConfig(handle, pin);
    await ChatLogic.saveRecentPeer(pin);
    await refreshRecentPeers();
    if (!mounted) return;
    widget.onConnect(handle, pin);
  }

  void _confirmDeletePeer(String pin) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: const Color(0xFF141824),
        title: const Text('Confirm Deletion', style: TextStyle(color: Colors.white)),
        content: Text(
          'Are you sure you want to delete saved room connection $pin?',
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
              await ChatLogic.deleteRecentPeer(pin);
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
    return Scaffold(
      backgroundColor: const Color(0xFF0B0C10),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(14.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // Header Title
              const SizedBox(height: 8),
              Row(
                children: [
                  SvgPicture.asset(
                    'assets/logo.SVG',
                    width: 38,
                    height: 38,
                  ),
                  const SizedBox(width: 10),
                  const Text(
                    'TextTalk E2EE',
                    style: TextStyle(
                      color: Color(0xFF4DEAEA),
                      fontSize: 22,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),

              // 1. RustDesk Top ID & Security PIN Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(14.0),
                decoration: BoxDecoration(
                  color: const Color(0xFF141A28),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      mainAxisAlignment: MainAxisAlignment.spaceBetween,
                      children: [
                        const Text(
                          'YOUR DESK ID & PIN',
                          style: TextStyle(
                            color: Color(0xFF90A0B0),
                            fontSize: 11,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                        Text(
                          '[ONLINE: ${_activeRelayName.toUpperCase()}]',
                          style: const TextStyle(
                            color: Color(0xFF4CAF50),
                            fontSize: 10,
                            fontWeight: FontWeight.bold,
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 6),
                    const Text(
                      '849 203 118',
                      style: TextStyle(
                        color: Colors.white,
                        fontSize: 24,
                        fontWeight: FontWeight.bold,
                        letterSpacing: 1.2,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'One-Time Security PIN: $_currentSessionPin',
                      style: const TextStyle(
                        color: Color(0xFFB0C0D0),
                        fontSize: 12,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),

              // 2. Control Remote Device Input Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(14.0),
                decoration: BoxDecoration(
                  color: const Color(0xFF12141F),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'CONTROL REMOTE DEVICE / ROOM',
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
                        hintText: 'Your Handle (e.g. Alex)',
                        hintStyle: const TextStyle(color: Color(0xFF506070)),
                        filled: true,
                        fillColor: const Color(0xFF0A0C12),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: _pinController,
                      keyboardType: TextInputType.number,
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      decoration: InputDecoration(
                        hintText: 'Remote Desk ID / 6-Digit PIN',
                        hintStyle: const TextStyle(color: Color(0xFF506070)),
                        filled: true,
                        fillColor: const Color(0xFF0A0C12),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(8),
                          borderSide: BorderSide.none,
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: const Color(0xFF2196F3),
                              foregroundColor: Colors.white,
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

              // 3. Saved Devices & Recent Connections Section
              const Text(
                'RECENT SESSIONS / SAVED PEERS',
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
                    color: const Color(0xFF11131B),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: const Text(
                    'No recent connections. Enter a PIN above to connect!',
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
                    final pin = peer['room_pin'] ?? peer['pin'] ?? '';
                    final seen = peer['last_seen'] ?? 'Saved Session';
                    return Card(
                      color: const Color(0xFF11131B),
                      margin: const EdgeInsets.only(bottom: 8.0),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12.0, vertical: 10.0),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'Room PIN: $pin',
                                    style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 14),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    'Last active: $seen',
                                    style: const TextStyle(color: Color(0xFF708090), fontSize: 11),
                                  ),
                                ],
                              ),
                            ),
                            ElevatedButton(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: const Color(0xFF2196F3),
                                foregroundColor: Colors.white,
                                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                              ),
                              onPressed: () => _handleConnectRoom(pin),
                              child: const Text('Join', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                            ),
                            const SizedBox(width: 8),
                            ElevatedButton(
                              style: ElevatedButton.styleFrom(
                                backgroundColor: const Color(0xFFD32F2F),
                                foregroundColor: Colors.white,
                                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                              ),
                              onPressed: () => _confirmDeletePeer(pin),
                              child: const Text('Del', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                            ),
                          ],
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
