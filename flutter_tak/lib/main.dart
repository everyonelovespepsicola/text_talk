import 'dart:async';
import 'package:flutter/material.dart';
import 'theme_engine.dart';
import 'chat_logic.dart';
import 'connection_screen.dart';
import 'chat_screen.dart';
import 'room_torrent_manager.dart';
import 'torrents_screen.dart';
import 'settings_screen.dart';
import 'platform_io.dart';
import 'test_harness.dart';

void main(List<String> args) {
  WidgetsFlutterBinding.ensureInitialized();
  setupHttpOverrides();
  if (kTextTalkTestMode) {
    final autoTestArg = args.contains('--auto-test') || kTextTalkAutoTest;
    String reportPath = kTextTalkReportPath;
    for (final arg in args) {
      if (arg.startsWith('--report=')) {
        reportPath = arg.substring('--report='.length);
      }
    }
    if (autoTestArg) {
      TestHarnessSuite.runHeadlessAndReport(
        reportPathOverride: reportPath,
        exitOnComplete: true,
      );
      return;
    }
  }
  runApp(const TextTalkApp());
}

class TextTalkApp extends StatefulWidget {
  const TextTalkApp({Key? key}) : super(key: key);

  @override
  State<TextTalkApp> createState() => _TextTalkAppState();
}

class _TextTalkAppState extends State<TextTalkApp> {
  DarkThemePalette _activePalette = ThemeEngine.themes[0];
  bool _onionMode = false;
  bool? _activeRoomOnionOverride;

  @override
  void initState() {
    super.initState();
    _loadSavedTheme();
  }

  Future<void> _loadSavedTheme() async {
    final city = await ChatLogic.loadThemeCity();
    if (!mounted) return;
    setState(() {
      _activePalette = ThemeEngine.getThemeByName(city);
    });
  }

  void _changeThemeCity(String city) {
    setState(() {
      _activePalette = ThemeEngine.getThemeByName(city);
    });
    ChatLogic.saveThemeCity(city);
  }

  void _changeOnionMode(bool enabled) {
    setState(() {
      _onionMode = enabled;
    });
    ChatLogic.saveOnionMode(enabled);
  }

  void _changeActiveRoomOnion(bool? active) {
    if (_activeRoomOnionOverride == active) return;
    setState(() {
      _activeRoomOnionOverride = active;
    });
  }

  @override
  Widget build(BuildContext context) {
    final useOnionTheme = _activeRoomOnionOverride ?? _onionMode;
    final effectivePalette = useOnionTheme
        ? ThemeEngine.onionStealthTheme
        : _activePalette;
    return MaterialApp(
      title: 'TextTalk E2EE Mobile Chat',
      debugShowCheckedModeBanner: false,
      theme: ThemeEngine.buildTheme(effectivePalette),
      home: MainTabShell(
        activePalette: effectivePalette,
        onionMode: _onionMode,
        onThemeCityChanged: _changeThemeCity,
        onOnionModeChanged: _changeOnionMode,
        onActiveRoomOnionChanged: _changeActiveRoomOnion,
      ),
    );
  }
}

enum _AppView { home, chat, files, settings, test }

class MainTabShell extends StatefulWidget {
  final DarkThemePalette activePalette;
  final bool onionMode;
  final Function(String city) onThemeCityChanged;
  final Function(bool enabled)? onOnionModeChanged;
  final Function(bool? active)? onActiveRoomOnionChanged;

  const MainTabShell({
    Key? key,
    required this.activePalette,
    this.onionMode = false,
    required this.onThemeCityChanged,
    this.onOnionModeChanged,
    this.onActiveRoomOnionChanged,
  }) : super(key: key);

  @override
  State<MainTabShell> createState() => _MainTabShellState();
}

class _ActiveChatSession {
  final String handle;
  final String roomPin;
  final RoomTransportMode mode;
  final String relayUrl;
  final RoomTorrentManager torrentManager = RoomTorrentManager();
  final GlobalKey<ChatScreenState> chatKey = GlobalKey<ChatScreenState>();

  _ActiveChatSession({
    required this.handle,
    required this.roomPin,
    required this.mode,
    required this.relayUrl,
  });
}

class _MainTabShellState extends State<MainTabShell> {
  final GlobalKey<State<ConnectionScreen>> _connectionKey = GlobalKey();
  final RoomTorrentManager _idleTorrentManager = RoomTorrentManager();
  final Map<String, _ActiveChatSession> _activeSessions = {};

  _AppView _view = _AppView.home;
  String? _currentRoomKey;

  @override
  void dispose() {
    for (final session in _activeSessions.values) {
      unawaited(session.torrentManager.clearSession());
      session.torrentManager.dispose();
    }
    _activeSessions.clear();
    _idleTorrentManager.dispose();
    super.dispose();
  }

  _ActiveChatSession? get _currentSession =>
      _currentRoomKey == null ? null : _activeSessions[_currentRoomKey];

  Future<void> _startChatSession(
    String handle,
    String pin, [
    RoomTransportMode? explicitMode,
  ]) async {
    final activeRelay = await ChatLogic.loadActiveRelay();
    final mode = explicitMode ?? await ChatLogic.resolveEffectiveRoomMode(pin);
    if (!mounted) return;
    final relayUrl = activeRelay['url'] ?? ChatLogic.defaultRelay;

    final existing = _activeSessions[pin];
    if (existing != null &&
        existing.handle == handle &&
        existing.mode == mode &&
        existing.relayUrl == relayUrl) {
      await ChatLogic.clearRoomUnread(pin);
      if (!mounted) return;
      setState(() {
        _currentRoomKey = pin;
        _view = _AppView.chat;
      });
      widget.onActiveRoomOnionChanged?.call(mode == RoomTransportMode.onion);
      dynamic state = _connectionKey.currentState;
      state?.refreshSavedData();
      return;
    }

    if (existing != null) {
      _activeSessions.remove(pin);
      await existing.torrentManager.clearSession();
      existing.torrentManager.dispose();
      if (!mounted) return;
    }

    _activeSessions[pin] = _ActiveChatSession(
      handle: handle,
      roomPin: pin,
      mode: mode,
      relayUrl: relayUrl,
    );
    setState(() {
      _currentRoomKey = pin;
      _view = _AppView.chat;
    });
    widget.onActiveRoomOnionChanged?.call(mode == RoomTransportMode.onion);
  }

  void _minimizeChatSession() {
    widget.onActiveRoomOnionChanged?.call(null);
    setState(() {
      _view = _AppView.home;
    });
    dynamic state = _connectionKey.currentState;
    state?.refreshSavedData();
  }

  Future<void> _leaveChatSession(String roomKey) async {
    final session = _activeSessions.remove(roomKey);
    if (session != null) {
      await session.torrentManager.clearSession();
      session.torrentManager.dispose();
    }
    if (!mounted) return;
    final wasCurrent = _currentRoomKey == roomKey;
    if (wasCurrent) {
      widget.onActiveRoomOnionChanged?.call(null);
    }
    setState(() {
      if (wasCurrent) {
        _currentRoomKey = null;
        if (_view == _AppView.chat || _view == _AppView.files) {
          _view = _AppView.home;
        }
      }
    });
    dynamic state = _connectionKey.currentState;
    state?.refreshSavedData();
  }

  void _handleSystemBack() {
    if (_view == _AppView.files) {
      setState(() => _view = _AppView.chat);
    } else if (_view == _AppView.chat) {
      _minimizeChatSession();
    } else if (_view == _AppView.settings || _view == _AppView.test) {
      setState(() => _view = _AppView.home);
      dynamic state = _connectionKey.currentState;
      state?.refreshSavedData();
    }
  }

  @override
  Widget build(BuildContext context) {
    final sessions = _activeSessions.values.toList();
    final activeSessionIdx = _currentRoomKey == null
        ? -1
        : sessions.indexWhere((s) => s.roomPin == _currentRoomKey);
    final currentSession =
        activeSessionIdx >= 0 ? sessions[activeSessionIdx] : null;
    final stackIndex = switch (_view) {
      _AppView.home => 0,
      _AppView.chat => currentSession != null ? 1 : 0,
      _AppView.files => currentSession != null ? 2 : 0,
      _AppView.settings => 3,
      _AppView.test => kTextTalkTestMode ? 4 : 0,
    };

    return PopScope(
      canPop: _view == _AppView.home,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) {
          _handleSystemBack();
        }
      },
      child: IndexedStack(
        index: stackIndex,
        children: [
          ConnectionScreen(
            key: _connectionKey,
            onionMode: widget.onionMode,
            activeRoomKeys: _activeSessions.keys.toSet(),
            onLeaveRoom: _leaveChatSession,
            onConnect: (h, p) => _startChatSession(h, p),
            onConnectWithMode: (h, p, m) => _startChatSession(h, p, m),
            onOpenSettings: () => setState(() => _view = _AppView.settings),
            onOpenTestHarness: kTextTalkTestMode
                ? () => setState(() => _view = _AppView.test)
                : null,
          ),
          sessions.isNotEmpty
              ? IndexedStack(
                  index: activeSessionIdx >= 0 ? activeSessionIdx : 0,
                  children: [
                    for (final s in sessions)
                      KeyedSubtree(
                        key: ValueKey('session_${s.roomPin}_${s.mode.name}_${s.handle}'),
                        child: ChatScreen(
                          key: s.chatKey,
                          handle: s.handle,
                          roomPin: s.roomPin,
                          relayUrl: s.relayUrl,
                          onionMode: s.mode == RoomTransportMode.onion,
                          transportMode: s.mode,
                          isRoomVisible: _view == _AppView.chat && _currentRoomKey == s.roomPin,
                          onBackgroundActivity: () {
                            if (!mounted) return;
                            dynamic state = _connectionKey.currentState;
                            state?.refreshSavedData();
                          },
                          torrentManager: s.torrentManager,
                          onOpenTorrentsTab: () => setState(() => _view = _AppView.files),
                          onBackToChats: _minimizeChatSession,
                          onExit: () => unawaited(_leaveChatSession(s.roomPin)),
                        ),
                      ),
                  ],
                )
              : const SizedBox.shrink(),
          TorrentsScreen(
            manager: currentSession?.torrentManager ?? _idleTorrentManager,
            activeRoomPin: currentSession?.roomPin ?? '',
            inActiveSession: currentSession != null,
            onBack: () => setState(() => _view = _AppView.chat),
            onSeedAdded: (torrent) async {
              _currentSession?.chatKey.currentState?.addLocalSeedMessage(torrent);
            },
          ),
          SettingsScreen(
            onionMode: widget.onionMode,
            onOnionModeChanged: widget.onOnionModeChanged,
            onBack: () {
              setState(() => _view = _AppView.home);
              dynamic state = _connectionKey.currentState;
              state?.refreshSavedData();
            },
            onSettingsChanged: () {
              dynamic state = _connectionKey.currentState;
              state?.refreshSavedData();
              setState(() {});
            },
            onThemeCityChanged: widget.onThemeCityChanged,
          ),
          if (kTextTalkTestMode)
            Scaffold(
              appBar: AppBar(
                backgroundColor: widget.activePalette.cardColor,
                leading: IconButton(
                  icon: Icon(Icons.arrow_back, color: widget.activePalette.secondaryAccent),
                  onPressed: () => setState(() => _view = _AppView.home),
                ),
                title: Text(
                  'Internal Test Harness',
                  style: TextStyle(color: widget.activePalette.secondaryAccent),
                ),
              ),
              body: TestHarnessTab(
                onLaunchLoopbackDemoRoom: () {
                  _startChatSession('TestUser', '324842');
                },
              ),
            ),
        ],
      ),
    );
  }
}
