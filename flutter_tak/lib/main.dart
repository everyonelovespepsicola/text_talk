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
    final onionMode = await ChatLogic.loadOnionMode();
    if (!mounted) return;
    setState(() {
      _activePalette = ThemeEngine.getThemeByName(city);
      _onionMode = onionMode;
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

class _MainTabShellState extends State<MainTabShell> {
  final GlobalKey<State<ConnectionScreen>> _connectionKey = GlobalKey();
  final GlobalKey<ChatScreenState> _chatKey = GlobalKey();
  final RoomTorrentManager _torrentManager = RoomTorrentManager();

  _AppView _view = _AppView.home;
  String _activeHandle = "";
  String _activeRoomPin = "";
  RoomTransportMode _activeRoomMode = RoomTransportMode.swarm;
  bool _inActiveChatSession = false;
  String _activeRelayUrl = ChatLogic.defaultRelay;

  @override
  void dispose() {
    _torrentManager.dispose();
    super.dispose();
  }

  Future<void> _startChatSession(
    String handle,
    String pin, [
    RoomTransportMode? explicitMode,
  ]) async {
    final activeRelay = await ChatLogic.loadActiveRelay();
    final mode = explicitMode ?? await ChatLogic.resolveEffectiveRoomMode(pin);
    if (!mounted) return;
    if (_activeRoomPin != pin) {
      await _torrentManager.clearSession();
      if (!mounted) return;
    }
    setState(() {
      _activeHandle = handle;
      _activeRoomPin = pin;
      _activeRoomMode = mode;
      _activeRelayUrl = activeRelay['url'] ?? ChatLogic.defaultRelay;
      _inActiveChatSession = true;
      _view = _AppView.chat;
    });
    widget.onActiveRoomOnionChanged?.call(mode == RoomTransportMode.onion);
  }

  void _exitChatSession() {
    unawaited(_torrentManager.clearSession());
    widget.onActiveRoomOnionChanged?.call(null);
    setState(() {
      _inActiveChatSession = false;
      _view = _AppView.home;
    });
    dynamic state = _connectionKey.currentState;
    state?.refreshSavedData();
  }

  void _handleSystemBack() {
    if (_view == _AppView.files) {
      setState(() => _view = _AppView.chat);
    } else if (_view == _AppView.chat) {
      _exitChatSession();
    } else if (_view == _AppView.settings || _view == _AppView.test) {
      setState(() => _view = _AppView.home);
      dynamic state = _connectionKey.currentState;
      state?.refreshSavedData();
    }
  }

  @override
  Widget build(BuildContext context) {
    final stackIndex = switch (_view) {
      _AppView.home => 0,
      _AppView.chat => _inActiveChatSession ? 1 : 0,
      _AppView.files => 2,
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
            onConnect: (h, p) => _startChatSession(h, p),
            onConnectWithMode: (h, p, m) => _startChatSession(h, p, m),
            onOpenSettings: () => setState(() => _view = _AppView.settings),
            onOpenTestHarness: kTextTalkTestMode
                ? () => setState(() => _view = _AppView.test)
                : null,
          ),
          _inActiveChatSession
              ? KeyedSubtree(
                  key: ValueKey('${_activeRoomPin}_${_activeRoomMode.name}'),
                  child: ChatScreen(
                    key: _chatKey,
                    handle: _activeHandle,
                    roomPin: _activeRoomPin,
                    relayUrl: _activeRelayUrl,
                    onionMode: _activeRoomMode == RoomTransportMode.onion,
                    transportMode: _activeRoomMode,
                    torrentManager: _torrentManager,
                    onOpenTorrentsTab: () => setState(() => _view = _AppView.files),
                    onExit: _exitChatSession,
                  ),
                )
              : const SizedBox.shrink(),
          TorrentsScreen(
            manager: _torrentManager,
            activeRoomPin: _activeRoomPin,
            inActiveSession: _inActiveChatSession,
            onBack: () => setState(() => _view = _AppView.chat),
            onSeedAdded: (torrent) async {
              _chatKey.currentState?.addLocalSeedMessage(torrent);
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
