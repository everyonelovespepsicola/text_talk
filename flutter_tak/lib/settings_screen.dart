import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'chat_logic.dart';
import 'platform_io.dart';
import 'theme_engine.dart';

class SettingsScreen extends StatefulWidget {
  final VoidCallback? onSettingsChanged;
  final Function(String city)? onThemeCityChanged;
  final bool onionMode;
  final Function(bool enabled)? onOnionModeChanged;
  final VoidCallback? onBack;
  final bool initiallyExpandedAdvanced;

  const SettingsScreen({
    Key? key,
    this.onSettingsChanged,
    this.onThemeCityChanged,
    this.onionMode = false,
    this.onOnionModeChanged,
    this.onBack,
    this.initiallyExpandedAdvanced = false,
  }) : super(key: key);

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final TextEditingController _nameController = TextEditingController();
  final TextEditingController _hostController = TextEditingController();
  final TextEditingController _portController = TextEditingController();
  final TextEditingController _authTokenController = TextEditingController();
  final TextEditingController _customTrackersController = TextEditingController();
  final TextEditingController _historySinceController = TextEditingController(text: ChatLogic.defaultHistorySince);
  static const String _swarmAllPreset = "Torrent Swarm (All wss:// Trackers - Default)";
  static const String _swarmOpenWtPreset = "Torrent Tracker: OpenWebTorrent (wss://)";
  static const String _swarmDevWtPreset = "Torrent Tracker: WebTorrent Dev (wss://)";
  static const String _onionPreset = "Dark Web Tor Onion (.onion P2P)";

  String _pingStatus = "Click Ping to test relay";
  String _selectedPreset = _swarmAllPreset;
  bool _useSwarmTrackers = true;
  bool _onionMode = false;
  bool _isScanningNodes = false;
  final Map<String, ({bool ok, String detail})> _scanResults = {};

  String _selectedCityTheme = "Tokyo Midnight";

  String _activeRelayUrl = ChatLogic.defaultRelay;
  String _activeRelayName = ChatLogic.defaultRelayName;
  String _selectedNetworkMode = "Swarm"; // Options: Swarm, Auto, HTTP, DNS, Local Wi-Fi

  @override
  void initState() {
    super.initState();
    _loadFeatureToggles();
  }

  @override
  void dispose() {
    _nameController.dispose();
    _hostController.dispose();
    _portController.dispose();
    _authTokenController.dispose();
    _customTrackersController.dispose();
    _historySinceController.dispose();
    super.dispose();
  }

  Future<void> _loadFeatureToggles() async {
    final userConfig = await ChatLogic.loadUserConfig();
    final activeRelay = await ChatLogic.loadActiveRelay();
    final themeCity = await ChatLogic.loadThemeCity();
    final historySince = await ChatLogic.loadHistorySince();
    final useSwarm = await ChatLogic.loadUseSwarmTrackers();
    final trackers = await ChatLogic.loadSwarmTrackers();
    final onionMode = await ChatLogic.loadOnionMode();
    if (!mounted) return;
    setState(() {
      if (_nameController.text.isEmpty) {
        _nameController.text = userConfig['user_name'] ?? 'User';
      }
      _selectedCityTheme = themeCity;
      _useSwarmTrackers = useSwarm;
      _onionMode = widget.onionMode || onionMode;
      _selectedNetworkMode = _onionMode ? "Onion" : (useSwarm ? "Swarm" : "HTTP");
      _historySinceController.text = historySince;
      _activeRelayName = activeRelay['name'] ?? ChatLogic.defaultRelayName;
      _activeRelayUrl = activeRelay['url'] ?? ChatLogic.defaultRelay;
      _customTrackersController.text = trackers.join('\n');
      if (_authTokenController.text.isEmpty && activeRelay['public_key'] != null) {
        _authTokenController.text = activeRelay['public_key']!;
      }
      if (_hostController.text.isEmpty && _activeRelayName.startsWith('Custom (')) {
        _hostController.text = _activeRelayUrl;
      }
      if (_onionMode) {
        _selectedPreset = _onionPreset;
      } else if (useSwarm) {
        if (trackers.length == 1 && trackers.first.contains('openwebtorrent')) {
          _selectedPreset = _swarmOpenWtPreset;
        } else if (trackers.length == 1 && trackers.first.contains('webtorrent.dev')) {
          _selectedPreset = _swarmDevWtPreset;
        } else {
          _selectedPreset = _swarmAllPreset;
        }
      } else if (_selectedPreset != _activeRelayName) {
        _selectedPreset = _activeRelayName;
      }
    });
  }

  Future<void> _setOnionState(bool enabled) async {
    if (kIsWeb && enabled) return;
    if (_onionMode == enabled) return;
    setState(() {
      _onionMode = enabled;
      if (enabled) {
        _selectedNetworkMode = "Onion";
        _selectedPreset = _onionPreset;
      } else if (_selectedNetworkMode == "Onion") {
        _selectedNetworkMode = _useSwarmTrackers ? "Swarm" : "HTTP";
        _selectedPreset = _useSwarmTrackers ? _swarmAllPreset : _activeRelayName;
      }
    });
    await ChatLogic.saveOnionMode(enabled);
    if (mounted) {
      widget.onOnionModeChanged?.call(enabled);
    }
  }

  Future<void> _onNetworkModeChanged(String? val) async {
    if (val == null) return;
    if (val == "Onion") {
      await _toggleOnionMode(true);
      return;
    }
    await _setOnionState(false);
    if (!mounted) return;
    setState(() {
      _selectedNetworkMode = val;
    });
    if (val == "Swarm" || val == "Auto") {
      ChatLogic.activeEnvironment = NetworkEnvironment.cloudHttp;
      setState(() => _useSwarmTrackers = true);
      await ChatLogic.saveUseSwarmTrackers(true);
    } else if (val == "DNS") {
      // Dormant: DNS Stealth is hidden/disconnected unless enableDnsStealthMode is enabled.
      ChatLogic.activeEnvironment = ChatLogic.enableDnsStealthMode
          ? NetworkEnvironment.dnsStealth
          : NetworkEnvironment.cloudHttp;
    } else if (val == "Local Wi-Fi") {
      ChatLogic.activeEnvironment = NetworkEnvironment.localWifi;
    } else if (val == "HTTP") {
      ChatLogic.activeEnvironment = NetworkEnvironment.cloudHttp;
      setState(() {
        _useSwarmTrackers = false;
        _selectedPreset = _activeRelayName;
      });
      await ChatLogic.saveUseSwarmTrackers(false);
    }
    if (!mounted) return;
    widget.onSettingsChanged?.call();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('📡 Network Mode Set: $val')),
    );
  }

  Future<void> _saveHistorySince([String? preset]) async {
    final raw = preset ?? _historySinceController.text;
    final normalized = ChatLogic.normalizeHistorySince(raw);
    setState(() {
      _historySinceController.text = normalized;
    });
    await ChatLogic.saveHistorySince(normalized);
    if (!mounted) return;
    widget.onSettingsChanged?.call();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          normalized == 'all'
              ? '🕒 Cloud history set to Unlimited (all)'
              : '🕒 Cloud history set to: $normalized',
        ),
      ),
    );
  }

  Future<void> _onThemeCitySelected(String? city) async {
    if (city == null) return;
    setState(() => _selectedCityTheme = city);
    await ChatLogic.saveThemeCity(city);
    if (!mounted) return;
    widget.onThemeCityChanged?.call(city);
    widget.onSettingsChanged?.call();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('🌆 Theme set to $city')),
    );
  }

  Future<void> _onPresetSelected(String? val) async {
    if (val == null) return;
    if (val == _onionPreset) {
      await _toggleOnionMode(true);
      return;
    }
    await _setOnionState(false);
    if (!mounted) return;
    if (val == _swarmAllPreset || val == _swarmOpenWtPreset || val == _swarmDevWtPreset) {
      final trackers = val == _swarmOpenWtPreset
          ? ['wss://tracker.openwebtorrent.com']
          : (val == _swarmDevWtPreset
              ? ['wss://tracker.webtorrent.dev']
              : ChatLogic.defaultSwarmTrackers);
      setState(() {
        _selectedPreset = val;
        _useSwarmTrackers = true;
        _selectedNetworkMode = "Swarm";
      });
      await ChatLogic.saveUseSwarmTrackers(true);
      await ChatLogic.saveSwarmTrackers(trackers);
      await ChatLogic.saveActiveRelay(ChatLogic.defaultRelayName, ChatLogic.defaultRelay);
      if (!mounted) return;
      widget.onSettingsChanged?.call();
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('🧲 Active Transport Saved: $val')),
      );
      return;
    }

    String url = ChatLogic.defaultRelay;
    if (val.contains("ntfy.de")) {
      url = "https://ntfy.de";
    } else if (val.contains("tchncs.de")) {
      url = "https://ntfy.tchncs.de";
    } else if (val.contains("envs.net")) {
      url = "https://ntfy.envs.net";
    } else if (val.contains("ntfy.sh")) {
      url = "https://ntfy.sh";
    }

    setState(() {
      _selectedPreset = val;
      _activeRelayName = val;
      _activeRelayUrl = url;
    });

    await ChatLogic.saveActiveRelay(val, url);
    if (!mounted) return;
    widget.onSettingsChanged?.call();

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('🟢 Active Relay Saved: $val ($url)')),
    );
  }

  Future<void> _toggleOnionMode(bool enabled) async {
    if (kIsWeb && enabled) return;
    setState(() {
      _onionMode = enabled;
      if (enabled) {
        _selectedNetworkMode = "Onion";
        _selectedPreset = _onionPreset;
      } else {
        _selectedNetworkMode = _useSwarmTrackers ? "Swarm" : "HTTP";
        _selectedPreset = _useSwarmTrackers ? _swarmAllPreset : _activeRelayName;
      }
    });
    await ChatLogic.saveOnionMode(enabled);
    if (!mounted) return;
    widget.onOnionModeChanged?.call(enabled);
    widget.onSettingsChanged?.call();
    ScaffoldMessenger.of(context)
      ..clearSnackBars()
      ..showSnackBar(
        SnackBar(
          content: Text(
            enabled
                ? '🧅 Dark Web Onion Mode ON — Dark Stealth Theme active; reconnect room to use .onion P2P'
                : '🌐 Dark Web Onion Mode OFF — Restored $_selectedCityTheme theme',
          ),
        ),
      );
  }

  Future<void> _toggleSwarmTrackers(bool enabled) async {
    setState(() => _useSwarmTrackers = enabled);
    await ChatLogic.saveUseSwarmTrackers(enabled);
    if (!mounted) return;
    widget.onSettingsChanged?.call();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          enabled
              ? '🧲 Torrent Swarm Discovery enabled as primary WebRTC signaling'
              : '🌐 Torrent Swarm disabled — using Cloud Relay & LAN only',
        ),
      ),
    );
  }

  Future<void> _scanAllTrackersAndRelays() async {
    if (_isScanningNodes) return;
    final trackers = await ChatLogic.loadSwarmTrackers();
    final relays = <String>[
      if (_activeRelayUrl.isNotEmpty) _activeRelayUrl,
      'https://ntfy.sh',
      'https://ntfy.envs.net',
      'https://ntfy.de',
    ].toSet().toList();

    setState(() {
      _isScanningNodes = true;
      _scanResults.clear();
      for (final t in trackers) {
        _scanResults[t] = (ok: false, detail: 'Scanning...');
      }
      for (final r in relays) {
        _scanResults[r] = (ok: false, detail: 'Scanning...');
      }
    });

    final futures = <Future<void>>[];
    for (final tracker in trackers) {
      futures.add(() async {
        final res = await ChatLogic.probeSwarmTracker(tracker);
        if (!mounted) return;
        setState(() {
          _scanResults[tracker] = (ok: res.ok, detail: res.detail);
        });
      }());
    }
    for (final relay in relays) {
      futures.add(() async {
        final res = await ChatLogic.probeCloudRelay(relay);
        if (!mounted) return;
        setState(() {
          _scanResults[relay] = (ok: res.ok, detail: res.detail);
        });
      }());
    }

    await Future.wait(futures);
    if (!mounted) return;
    setState(() {
      _isScanningNodes = false;
    });
  }

  Future<void> _pingRelay() async {
    final targetUrl = _activeRelayUrl.isNotEmpty ? _activeRelayUrl : ChatLogic.defaultRelay;
    setState(() {
      _pingStatus = "Pinging $targetUrl...";
    });
    final probe = await ChatLogic.probeCloudRelay(targetUrl);
    if (!mounted) return;
    if (probe.ok) {
      setState(() {
        _pingStatus = "🟢 SUCCESS: $targetUrl (${probe.detail})";
      });
      return;
    }
    try {
      final uri = Uri.parse(targetUrl);
      String host = uri.host;
      if (host.isEmpty) {
        host = targetUrl.replaceAll("http://", "").replaceAll("https://", "").split(":")[0].split("/")[0];
      }
      int port = uri.port != 0 ? uri.port : 80;
      final reachable = await testTcpReachabilityImpl(host, port);
      if (!mounted) return;
      setState(() {
        _pingStatus = reachable
            ? "🟡 TCP REACHABLE BUT RELAY REPORTED: ${probe.detail}"
            : "🔴 PING FAILED ($targetUrl): ${probe.detail}";
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _pingStatus = "🔴 PING FAILED ($targetUrl): ${probe.detail}";
      });
    }
  }

  Future<void> _saveCustomServer() async {
    final host = _hostController.text.trim();
    if (host.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Enter a self-hosted ntfy server URL or IP first.')),
      );
      return;
    }
    final port = _portController.text.trim();
    final token = _authTokenController.text.trim();
    final formattedUrl = ChatLogic.normalizeCustomRelayUrl(host, port);
    if (formattedUrl.isEmpty) return;

    final uri = Uri.tryParse(formattedUrl);
    final labelHost = uri != null && uri.host.isNotEmpty ? uri.host : host;
    final customName = port.isNotEmpty
        ? "Custom ($labelHost:$port)"
        : "Custom ($labelHost)";

    setState(() {
      _selectedPreset = customName;
      _activeRelayName = customName;
      _activeRelayUrl = formattedUrl;
    });

    await ChatLogic.saveActiveRelay(customName, formattedUrl, token);
    if (!mounted) return;
    widget.onSettingsChanged?.call();

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('🟢 Saved Custom ntfy Relay: $formattedUrl')),
    );
  }

  Future<void> _saveCustomTrackers({bool resetDefaults = false}) async {
    final list = resetDefaults
        ? List<String>.from(ChatLogic.defaultSwarmTrackers)
        : _customTrackersController.text
            .split(RegExp(r'[\r\n,]+'))
            .map((e) => e.trim())
            .where((e) => e.startsWith('wss://') || e.startsWith('ws://'))
            .toList();
    if (list.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Enter at least one wss:// or ws:// WebTorrent tracker URL.')),
      );
      return;
    }
    await ChatLogic.saveSwarmTrackers(list);
    await ChatLogic.saveUseSwarmTrackers(true);
    final loaded = await ChatLogic.loadSwarmTrackers();
    if (!mounted) return;
    setState(() {
      _useSwarmTrackers = true;
      _selectedNetworkMode = 'Swarm';
      _customTrackersController.text = loaded.join('\n');
    });
    widget.onSettingsChanged?.call();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          resetDefaults
              ? '🧲 Restored default WebTorrent wss:// trackers'
              : '🧲 Saved ${loaded.length} Swarm tracker(s)',
        ),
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
    final borderAccent = ThemeEngine.accentBorder(context);

    return Scaffold(
      backgroundColor: theme.scaffoldBackgroundColor,
      appBar: AppBar(
        backgroundColor: cardBg,
        elevation: 1,
        automaticallyImplyLeading: false,
        leading: widget.onBack != null
            ? IconButton(
                tooltip: 'Back',
                icon: Icon(Icons.arrow_back, color: secondaryAccent),
                onPressed: widget.onBack,
              )
            : null,
        title: Text(
          'Settings',
          style: TextStyle(color: secondaryAccent, fontSize: 18, fontWeight: FontWeight.bold),
        ),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(14.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // 1. Simple Profile & Theme Card (Always visible)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12.0),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: borderAccent, width: 1),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Your Display Name:',
                      style: TextStyle(color: secondaryAccent, fontWeight: FontWeight.bold, fontSize: 12),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _nameController,
                            style: const TextStyle(color: Colors.white, fontSize: 14),
                            decoration: InputDecoration(
                              hintText: 'e.g. Mom or Alex',
                              hintStyle: const TextStyle(color: Color(0xFF506070)),
                              filled: true,
                              fillColor: inputBg,
                              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                              border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: primaryAccent,
                            foregroundColor: onPrimary,
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                          ),
                          onPressed: () async {
                            final name = _nameController.text.trim().isEmpty
                                ? 'User'
                                : _nameController.text.trim();
                            final existing = await ChatLogic.loadUserConfig();
                            await ChatLogic.saveUserConfig(name, existing['room_pin'] ?? '');
                            if (!context.mounted) return;
                            widget.onSettingsChanged?.call();
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(content: Text('Saved display name "$name"')),
                            );
                          },
                          child: const Text('Save', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                        ),
                      ],
                    ),
                    Divider(color: borderAccent, height: 22),
                    Text(
                      _onionMode
                          ? 'Active App Theme Palette (Overridden by Onion Dark):'
                          : 'Active App Theme Palette:',
                      style: const TextStyle(color: Color(0xFF90A0B0), fontSize: 12),
                    ),
                    const SizedBox(height: 6),
                    DropdownButtonFormField<String>(
                      value: _selectedCityTheme,
                      dropdownColor: cardBg,
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      decoration: InputDecoration(
                        filled: true,
                        fillColor: inputBg,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                      ),
                      items: ThemeEngine.themes
                          .map((t) => DropdownMenuItem(
                                value: t.name,
                                child: Text('🏙️ ${t.name}'),
                              ))
                          .toList(),
                      onChanged: _onionMode ? null : _onThemeCitySelected,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),

              // 2. Collapsible Power-User / Advanced Network Section
              Material(
                color: nestedBg,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(color: borderAccent, width: 1),
                ),
                clipBehavior: Clip.antiAlias,
                child: ExpansionTile(
                  initiallyExpanded: widget.initiallyExpandedAdvanced,
                  iconColor: secondaryAccent,
                  collapsedIconColor: const Color(0xFF90A0B0),
                  title: Text(
                    'Advanced Network & Relays',
                    style: TextStyle(
                      color: secondaryAccent,
                      fontSize: 14,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  subtitle: const Text(
                    'Tor Onion default, WebTorrent trackers, custom ntfy servers & history',
                    style: TextStyle(color: Color(0xFF8090A0), fontSize: 11),
                  ),
                  childrenPadding: const EdgeInsets.fromLTRB(10, 4, 10, 12),
                  children: [
                    // -1. Dark Web Tor Onion Mode & Stealth Theme Override Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12.0),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: _onionMode ? secondaryAccent : borderAccent,
                    width: _onionMode ? 1.5 : 1,
                  ),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '🧅 DARK WEB ONION MODE (TOR .ONION)',
                            style: TextStyle(
                              color: secondaryAccent,
                              fontWeight: FontWeight.bold,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            kIsWeb
                                ? 'Not available in Web browsers (requires Windows or Android)'
                                : 'Routes P2P over Tor v3 .onion sockets, blocks STUN/WebRTC leaks, and locks in the Dark-on-Dark Stealth Theme',
                            style: const TextStyle(color: Color(0xFF8090A0), fontSize: 11),
                          ),
                        ],
                      ),
                    ),
                    Switch(
                      value: kIsWeb ? false : _onionMode,
                      onChanged: kIsWeb ? null : _toggleOnionMode,
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),

              // 0. Torrent Swarm Trackers & Live Health Scanner Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12.0),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: borderAccent, width: 1),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '🧲 TORRENT SWARM SIGNALING (DEFAULT)',
                                style: TextStyle(color: secondaryAccent, fontWeight: FontWeight.bold, fontSize: 12),
                              ),
                              const SizedBox(height: 2),
                              const Text(
                                'Uses fixed Room info_hash on wss:// trackers to open direct P2P WebRTC without ntfy limits',
                                style: TextStyle(color: Color(0xFF8090A0), fontSize: 11),
                              ),
                            ],
                          ),
                        ),
                        Switch(
                          value: _useSwarmTrackers,
                          activeThumbColor: secondaryAccent,
                          onChanged: _toggleSwarmTrackers,
                        ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        ElevatedButton.icon(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: primaryAccent,
                            foregroundColor: onPrimary,
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                          ),
                          onPressed: _isScanningNodes ? null : _scanAllTrackersAndRelays,
                          icon: Icon(_isScanningNodes ? Icons.sync : Icons.radar, size: 16),
                          label: Text(
                            _isScanningNodes ? 'Scanning...' : 'Scan Trackers & Relays',
                            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
                          ),
                        ),
                      ],
                    ),
                    if (_scanResults.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      for (final entry in _scanResults.entries)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 4.0),
                          child: Row(
                            children: [
                              Icon(
                                entry.value.detail == 'Scanning...'
                                    ? Icons.hourglass_top
                                    : (entry.value.ok ? Icons.check_circle : Icons.error_outline),
                                size: 14,
                                color: entry.value.detail == 'Scanning...'
                                    ? const Color(0xFF4DEAEA)
                                    : (entry.value.ok ? const Color(0xFF00FF66) : const Color(0xFFFF7043)),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  entry.key,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(color: Colors.white, fontSize: 11),
                                ),
                              ),
                              Text(
                                entry.value.detail,
                                style: TextStyle(
                                  color: entry.value.ok ? const Color(0xFF00FF66) : const Color(0xFFFFB74D),
                                  fontSize: 11,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ],
                          ),
                        ),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 14),

              // 1. Live Relay Status Badge Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12.0),
                decoration: BoxDecoration(
                  color: nestedBg,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _activeRelayName,
                            style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold, fontSize: 14),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            _pingStatus,
                            style: const TextStyle(color: Color(0xFF4CAF50), fontSize: 12),
                          ),
                        ],
                      ),
                    ),
                    ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: const Color(0xFF4CAF50),
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                      ),
                      onPressed: _pingRelay,
                      child: const Text('Ping', style: TextStyle(fontWeight: FontWeight.bold)),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),

              // Network Transport Mode Radio Button Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12.0),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: borderAccent, width: 1),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'NETWORK TRANSPORT PIPELINE MODE:',
                      style: TextStyle(color: secondaryAccent, fontWeight: FontWeight.bold, fontSize: 12),
                    ),
                    const SizedBox(height: 4),
                    const Text(
                      'Force signaling method or leave Auto for smart network detection',
                      style: TextStyle(color: Color(0xFF708090), fontSize: 11),
                    ),
                    const SizedBox(height: 6),
                    Material(
                      color: Colors.transparent,
                      child: Column(
                        children: [
                          RadioListTile<String>(
                            dense: true,
                            activeColor: secondaryAccent,
                            contentPadding: EdgeInsets.zero,
                            title: const Text('🧲 Torrent Swarm (Default - WebTorrent + LAN)', style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.bold)),
                            subtitle: const Text('Decentralized wss:// trackers + LAN P2P + cloud fallback', style: TextStyle(color: Color(0xFF8090A0), fontSize: 10)),
                            value: 'Swarm',
                            groupValue: _selectedNetworkMode,
                            onChanged: _onNetworkModeChanged,
                          ),
                          RadioListTile<String>(
                            dense: true,
                            activeColor: secondaryAccent,
                            contentPadding: EdgeInsets.zero,
                            title: const Text('⚡ Auto (Smart Network Probe)', style: TextStyle(color: Colors.white, fontSize: 13)),
                            subtitle: const Text('Probes network on launch & auto-selects optimal route', style: TextStyle(color: Color(0xFF8090A0), fontSize: 10)),
                            value: 'Auto',
                            groupValue: _selectedNetworkMode,
                            onChanged: _onNetworkModeChanged,
                          ),
                          RadioListTile<String>(
                            dense: true,
                            activeColor: primaryAccent,
                            contentPadding: EdgeInsets.zero,
                            title: const Text('🌐 HTTP / Cloud Relay Only', style: TextStyle(color: Colors.white, fontSize: 13)),
                            subtitle: const Text('Disable Torrent Swarm & use HTTP ntfy relay below', style: TextStyle(color: Color(0xFF8090A0), fontSize: 10)),
                            value: 'HTTP',
                            groupValue: _selectedNetworkMode,
                            onChanged: _onNetworkModeChanged,
                          ),
                          // NOTE (Dormant): DNS Stealth UI option is hidden while enableDnsStealthMode is false.
                          if (ChatLogic.enableDnsStealthMode)
                            RadioListTile<String>(
                              dense: true,
                              activeColor: const Color(0xFF00FF66),
                              contentPadding: EdgeInsets.zero,
                              title: const Text('🛡️ DNS Stealth (Captive Portal / Unpaid Wi-Fi)', style: TextStyle(color: Colors.white, fontSize: 13)),
                              subtitle: const Text('UDP Port 53 query signaling for hotel/Xfinity bypass', style: TextStyle(color: Color(0xFF8090A0), fontSize: 10)),
                              value: 'DNS',
                              groupValue: _selectedNetworkMode,
                              onChanged: _onNetworkModeChanged,
                            ),
                          RadioListTile<String>(
                            dense: true,
                            activeColor: const Color(0xFFFFB74D),
                            contentPadding: EdgeInsets.zero,
                            title: const Text('🔌 Local Wi-Fi Socket Direct', style: TextStyle(color: Colors.white, fontSize: 13)),
                            subtitle: const Text('Direct LAN socket highway (ports 8888/8889)', style: TextStyle(color: Color(0xFF8090A0), fontSize: 10)),
                            value: 'Local Wi-Fi',
                            groupValue: _selectedNetworkMode,
                            onChanged: _onNetworkModeChanged,
                          ),
                          RadioListTile<String>(
                            dense: true,
                            activeColor: secondaryAccent,
                            contentPadding: EdgeInsets.zero,
                            title: const Text(
                              '🧅 Dark Web Tor Onion (.onion P2P)',
                              style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.bold),
                            ),
                            subtitle: Text(
                              kIsWeb
                                  ? 'Not supported in browsers (requires Windows or Android)'
                                  : 'Tor v3 .onion sockets, blocks WebRTC/STUN leaks, enables Dark-on-Dark theme',
                              style: const TextStyle(color: Color(0xFF8090A0), fontSize: 10),
                            ),
                            value: 'Onion',
                            groupValue: _selectedNetworkMode,
                            onChanged: kIsWeb ? null : _onNetworkModeChanged,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),

              // 2. Server Preset Profile Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12.0),
                decoration: BoxDecoration(
                  color: nestedBg,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Active Swarm / Relay Preset Profile:',
                      style: TextStyle(color: Color(0xFF90A0B0), fontSize: 12),
                    ),
                    const SizedBox(height: 6),
                    Builder(
                      builder: (context) {
                        final presetOptions = [
                          _swarmAllPreset,
                          _swarmOpenWtPreset,
                          _swarmDevWtPreset,
                          if (!kIsWeb) _onionPreset,
                          "Public Relay (ntfy.sh)",
                          "Public Relay Envs (ntfy.envs.net)",
                          "Public Relay Europe (ntfy.de)",
                          "Public Relay Community (ntfy.tchncs.de)",
                          "Custom Private Server...",
                        ];
                        if (!presetOptions.contains(_selectedPreset)) {
                          presetOptions.add(_selectedPreset);
                        }
                        return DropdownButtonFormField<String>(
                          value: _selectedPreset,
                          dropdownColor: cardBg,
                          style: const TextStyle(color: Colors.white, fontSize: 14),
                          decoration: InputDecoration(
                            filled: true,
                            fillColor: inputBg,
                            contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                            border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                          ),
                          items: presetOptions.map((opt) => DropdownMenuItem(value: opt, child: Text(opt))).toList(),
                          onChanged: _onPresetSelected,
                        );
                      },
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),

              // 3. Custom Self-Hosted Relay & Swarm Trackers Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12.0),
                decoration: BoxDecoration(
                  color: nestedBg,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'Custom Self-Hosted ntfy Relay:',
                      style: TextStyle(color: secondaryAccent, fontWeight: FontWeight.bold, fontSize: 13),
                    ),
                    const SizedBox(height: 2),
                    const Text(
                      'Connect to your own ntfy HTTP/HTTPS server (not RustDesk hbbs/hbbr)',
                      style: TextStyle(color: Color(0xFF8090A0), fontSize: 11),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _hostController,
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      decoration: InputDecoration(
                        hintText: 'ntfy URL or IP (e.g. https://ntfy.yourdomain.com)',
                        hintStyle: const TextStyle(color: Color(0xFF506070)),
                        filled: true,
                        fillColor: inputBg,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _portController,
                      keyboardType: TextInputType.number,
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      decoration: InputDecoration(
                        hintText: 'Port (Optional, e.g. 443 or 8080)',
                        hintStyle: const TextStyle(color: Color(0xFF506070)),
                        filled: true,
                        fillColor: inputBg,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _authTokenController,
                      obscureText: true,
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      decoration: InputDecoration(
                        hintText: 'ntfy Bearer Auth Token (Optional, tk_...)',
                        hintStyle: const TextStyle(color: Color(0xFF506070)),
                        filled: true,
                        fillColor: inputBg,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                      ),
                    ),
                    const SizedBox(height: 10),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: primaryAccent,
                          foregroundColor: onPrimary,
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        ),
                        onPressed: _saveCustomServer,
                        child: const Text('Save Custom ntfy Relay', style: TextStyle(fontWeight: FontWeight.bold)),
                      ),
                    ),
                    Divider(color: borderAccent, height: 22),
                    Text(
                      'Custom Swarm Trackers (wss://):',
                      style: TextStyle(color: secondaryAccent, fontWeight: FontWeight.bold, fontSize: 13),
                    ),
                    const SizedBox(height: 2),
                    const Text(
                      'One WebSocket tracker URL per line for WebRTC peer discovery',
                      style: TextStyle(color: Color(0xFF8090A0), fontSize: 11),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _customTrackersController,
                      maxLines: 3,
                      minLines: 2,
                      style: const TextStyle(color: Colors.white, fontSize: 12),
                      decoration: InputDecoration(
                        hintText: 'wss://tracker.openwebtorrent.com\nwss://tracker.yourdomain.com',
                        hintStyle: const TextStyle(color: Color(0xFF506070)),
                        filled: true,
                        fillColor: inputBg,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: ElevatedButton(
                            style: ElevatedButton.styleFrom(
                              backgroundColor: primaryAccent,
                              foregroundColor: onPrimary,
                              padding: const EdgeInsets.symmetric(vertical: 10),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                            ),
                            onPressed: () => _saveCustomTrackers(),
                            child: const Text('Save Trackers', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
                          ),
                        ),
                        const SizedBox(width: 8),
                        OutlinedButton(
                          style: OutlinedButton.styleFrom(
                            foregroundColor: secondaryAccent,
                            side: BorderSide(color: borderAccent),
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                          ),
                          onPressed: () => _saveCustomTrackers(resetDefaults: true),
                          child: const Text('Reset Defaults', style: TextStyle(fontSize: 12)),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 14),

              // 4. Feature Visibility & Privacy Controls Card (Moved below Custom Private Relay Setup)
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12.0),
                decoration: BoxDecoration(
                  color: cardBg,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: borderAccent, width: 1),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      'FEATURE VISIBILITY & PRIVACY CONTROLS',
                      style: TextStyle(color: secondaryAccent, fontWeight: FontWeight.bold, fontSize: 12),
                    ),
                    const SizedBox(height: 10),
                    const Text(
                      'Cloud Chat History on Join:',
                      style: TextStyle(color: Color(0xFF90A0B0), fontSize: 12, fontWeight: FontWeight.bold),
                    ),
                    const SizedBox(height: 4),
                    const Text(
                      'Use "all" (unlimited) or a number + h / m / s:\n'
                      '• h = hours (e.g. 12h)   • m = minutes (e.g. 5m)   • s = seconds (e.g. 5s)',
                      style: TextStyle(color: Color(0xFF8090A0), fontSize: 11),
                    ),
                    const SizedBox(height: 8),
                    Wrap(
                      spacing: 6,
                      runSpacing: 6,
                      children: [
                        for (final opt in const ['all', '12h', '5m', '5s'])
                          Builder(
                            builder: (context) {
                              final isChipSelected =
                                  _historySinceController.text.trim().toLowerCase() == opt;
                              return ChoiceChip(
                                label: Text(
                                  opt == 'all' ? 'all (Unlimited)' : opt,
                                  style: TextStyle(
                                    color: isChipSelected ? onPrimary : Colors.white,
                                    fontSize: 11,
                                    fontWeight: isChipSelected ? FontWeight.bold : FontWeight.normal,
                                  ),
                                ),
                                selected: isChipSelected,
                                selectedColor: primaryAccent,
                                backgroundColor: inputBg,
                                onSelected: (_) => _saveHistorySince(opt),
                              );
                            },
                          ),
                      ],
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: _historySinceController,
                            style: const TextStyle(color: Colors.white, fontSize: 13),
                            onSubmitted: (_) => _saveHistorySince(),
                            decoration: InputDecoration(
                              hintText: 'all, 12h, 5m, or 5s',
                              hintStyle: const TextStyle(color: Color(0xFF506070)),
                              filled: true,
                              fillColor: inputBg,
                              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                              border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: primaryAccent,
                            foregroundColor: onPrimary,
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                          ),
                          onPressed: () => _saveHistorySince(),
                          child: const Text('Save', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
