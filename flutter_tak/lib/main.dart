import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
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

  @override
  Widget build(BuildContext context) {
    final effectivePalette =
        _onionMode ? ThemeEngine.onionStealthTheme : _activePalette;
    return MaterialApp(
      title: 'TextTalk E2EE Mobile Chat',
      debugShowCheckedModeBanner: false,
      theme: ThemeEngine.buildTheme(effectivePalette),
      home: MainTabShell(
        activePalette: effectivePalette,
        onionMode: _onionMode,
        onThemeCityChanged: _changeThemeCity,
        onOnionModeChanged: _changeOnionMode,
      ),
    );
  }
}

class MainTabShell extends StatefulWidget {
  final DarkThemePalette activePalette;
  final bool onionMode;
  final Function(String city) onThemeCityChanged;
  final Function(bool enabled)? onOnionModeChanged;

  const MainTabShell({
    Key? key,
    required this.activePalette,
    this.onionMode = false,
    required this.onThemeCityChanged,
    this.onOnionModeChanged,
  }) : super(key: key);

  @override
  State<MainTabShell> createState() => _MainTabShellState();
}

class _MainTabShellState extends State<MainTabShell> {
  final GlobalKey<State<ConnectionScreen>> _connectionKey = GlobalKey();
  final GlobalKey<ChatScreenState> _chatKey = GlobalKey();
  final RoomTorrentManager _torrentManager = RoomTorrentManager();
  final Set<int> _visitedTabs = {0};
  int _currentIndex = 0;
  String _activeHandle = "";
  String _activeRoomPin = "";
  bool _inActiveChatSession = false;
  String _activeRelayUrl = ChatLogic.defaultRelay;

  @override
  void didUpdateWidget(covariant MainTabShell oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.onionMode != widget.onionMode && _inActiveChatSession) {
      unawaited(_torrentManager.clearSession());
      setState(() {
        _inActiveChatSession = false;
      });
    }
  }

  @override
  void dispose() {
    _torrentManager.dispose();
    super.dispose();
  }

  Future<void> _startChatSession(String handle, String pin) async {
    final activeRelay = await ChatLogic.loadActiveRelay();
    if (!mounted) return;
    if (_activeRoomPin != pin) {
      await _torrentManager.clearSession();
      if (!mounted) return;
    }
    setState(() {
      _activeHandle = handle;
      _activeRoomPin = pin;
      _activeRelayUrl = activeRelay['url'] ?? ChatLogic.defaultRelay;
      _inActiveChatSession = true;
      _visitedTabs.add(1);
      _currentIndex = 1; // Switch to Chat tab
    });
  }

  void _exitChatSession() {
    unawaited(_torrentManager.clearSession());
    setState(() {
      _inActiveChatSession = false;
      _currentIndex = 0; // Switch to Connect tab
    });
    dynamic state = _connectionKey.currentState;
    state?.refreshSavedData();
  }

  void _switchTab(int index) {
    setState(() {
      _visitedTabs.add(index);
      _currentIndex = index;
    });
    if (index == 0) {
      dynamic state = _connectionKey.currentState;
      state?.refreshSavedData();
    }
  }

  @override
  Widget build(BuildContext context) {
    final List<Widget> pages = [
      ConnectionScreen(
        key: _connectionKey,
        onionMode: widget.onionMode,
        onConnect: _startChatSession,
      ),
      _inActiveChatSession
          ? ChatScreen(
              key: _chatKey,
              handle: _activeHandle,
              roomPin: _activeRoomPin,
              relayUrl: _activeRelayUrl,
              onionMode: widget.onionMode,
              torrentManager: _torrentManager,
              onOpenTorrentsTab: () => _switchTab(2),
              onExit: _exitChatSession,
            )
          : Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  SvgPicture.asset(
                    'assets/logo.SVG',
                    width: 88,
                    height: 88,
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'No Active Chat Session',
                    style: TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 6),
                  const Text(
                    'Enter a Room PIN on the Connect tab to start chatting!',
                    style: TextStyle(color: Color(0xFF708090), fontSize: 13),
                  ),
                ],
              ),
            ),
      _visitedTabs.contains(2)
          ? TorrentsScreen(
              manager: _torrentManager,
              activeRoomPin: _activeRoomPin,
              inActiveSession: _inActiveChatSession,
              onSeedAdded: (torrent) async {
                _chatKey.currentState?.addLocalSeedMessage(torrent);
              },
            )
          : const SizedBox.shrink(),
      _visitedTabs.contains(3)
          ? SettingsScreen(
              onionMode: widget.onionMode,
              onOnionModeChanged: widget.onOnionModeChanged,
              onSettingsChanged: () {
                dynamic state = _connectionKey.currentState;
                state?.refreshSavedData();
                setState(() {});
              },
              onThemeCityChanged: widget.onThemeCityChanged,
            )
          : const SizedBox.shrink(),
      if (kTextTalkTestMode)
        _visitedTabs.contains(4)
            ? TestHarnessTab(
                onLaunchLoopbackDemoRoom: () {
                  _startChatSession('TestUser', '324842');
                },
              )
            : const SizedBox.shrink(),
    ];

    return Scaffold(
      body: IndexedStack(
        index: _currentIndex,
        children: pages,
      ),
      bottomNavigationBar: ListenableBuilder(
        listenable: _torrentManager,
        builder: (context, _) {
          final torrentCount = _torrentManager.torrents.length;
          final torrentsLabel = torrentCount > 0 ? '[TORRENTS ($torrentCount)]' : '[TORRENTS]';
          final inactiveButtonBg = Color.lerp(
            widget.activePalette.cardColor,
            widget.activePalette.backgroundColor,
            0.35,
          )!;
          return Container(
            height: 54,
            decoration: BoxDecoration(
              color: widget.activePalette.backgroundColor,
              border: Border(
                top: BorderSide(color: widget.activePalette.cardColor, width: 1),
              ),
            ),
            child: Row(
              children: [
                Expanded(
                  child: _buildDockButton(
                    label: '[CONNECT]',
                    index: 0,
                    activeColor: widget.activePalette.primaryAccent,
                    inactiveColor: inactiveButtonBg,
                  ),
                ),
                Expanded(
                  child: _buildDockButton(
                    label: '[CHAT]',
                    index: 1,
                    activeColor: widget.activePalette.primaryAccent,
                    inactiveColor: inactiveButtonBg,
                  ),
                ),
                Expanded(
                  child: _buildDockButton(
                    label: torrentsLabel,
                    index: 2,
                    activeColor: widget.activePalette.primaryAccent,
                    inactiveColor: inactiveButtonBg,
                  ),
                ),
                Expanded(
                  child: _buildDockButton(
                    label: '[SETTINGS]',
                    index: 3,
                    activeColor: widget.activePalette.primaryAccent,
                    inactiveColor: inactiveButtonBg,
                  ),
                ),
                if (kTextTalkTestMode)
                  Expanded(
                    child: _buildDockButton(
                      label: '[TEST]',
                      index: 4,
                      activeColor: const Color(0xFF9C27B0),
                      inactiveColor: inactiveButtonBg,
                    ),
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _buildDockButton({
    required String label,
    required int index,
    required Color activeColor,
    required Color inactiveColor,
  }) {
    final isSelected = _currentIndex == index;
    final fg = isSelected ? ThemeEngine.contrastForeground(activeColor) : Colors.white;
    return InkWell(
      onTap: () => _switchTab(index),
      child: Container(
        alignment: Alignment.center,
        margin: const EdgeInsets.all(4.0),
        decoration: BoxDecoration(
          color: isSelected ? activeColor : inactiveColor,
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          label,
          style: TextStyle(
            color: fg,
            fontSize: 12,
            fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
          ),
        ),
      ),
    );
  }
}
