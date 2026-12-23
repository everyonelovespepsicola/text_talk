import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;
import 'chat_logic.dart';
import 'platform_io.dart';
import 'theme_engine.dart';

class SettingsScreen extends StatefulWidget {
  final VoidCallback? onSettingsChanged;
  final Function(String city)? onThemeCityChanged;

  const SettingsScreen({
    Key? key,
    this.onSettingsChanged,
    this.onThemeCityChanged,
  }) : super(key: key);

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final TextEditingController _hostController = TextEditingController();
  final TextEditingController _portController = TextEditingController(text: "21116");
  final TextEditingController _pubkeyController = TextEditingController();
  final TextEditingController _historySinceController = TextEditingController(text: ChatLogic.defaultHistorySince);
  String _pingStatus = "Click Ping to test relay";
  String _selectedPreset = ChatLogic.defaultRelayName;

  String _selectedCityTheme = "Tokyo Midnight";

  String _activeRelayUrl = ChatLogic.defaultRelay;
  String _activeRelayName = ChatLogic.defaultRelayName;
  String _selectedNetworkMode = "Auto"; // Options: Auto, HTTP, DNS, Local Wi-Fi

  @override
  void initState() {
    super.initState();
    _loadFeatureToggles();
  }

  @override
  void dispose() {
    _hostController.dispose();
    _portController.dispose();
    _pubkeyController.dispose();
    _historySinceController.dispose();
    super.dispose();
  }

  Future<void> _loadFeatureToggles() async {
    final activeRelay = await ChatLogic.loadActiveRelay();
    final themeCity = await ChatLogic.loadThemeCity();
    final historySince = await ChatLogic.loadHistorySince();
    if (!mounted) return;
    setState(() {
      _selectedCityTheme = themeCity;
      _historySinceController.text = historySince;
      _activeRelayName = activeRelay['name'] ?? ChatLogic.defaultRelayName;
      _activeRelayUrl = activeRelay['url'] ?? ChatLogic.defaultRelay;
      if (_pubkeyController.text.isEmpty && activeRelay['public_key'] != null) {
        _pubkeyController.text = activeRelay['public_key']!;
      }
      if (_selectedPreset != _activeRelayName) {
        _selectedPreset = _activeRelayName;
      }
    });
  }

  void _onNetworkModeChanged(String? val) {
    if (val == null) return;
    setState(() {
      _selectedNetworkMode = val;
    });
    if (val == "Auto") {
      ChatLogic.activeEnvironment = NetworkEnvironment.cloudHttp;
    } else if (val == "DNS") {
      // Dormant: DNS Stealth is hidden/disconnected unless enableDnsStealthMode is enabled.
      ChatLogic.activeEnvironment = ChatLogic.enableDnsStealthMode
          ? NetworkEnvironment.dnsStealth
          : NetworkEnvironment.cloudHttp;
    } else if (val == "Local Wi-Fi") {
      ChatLogic.activeEnvironment = NetworkEnvironment.localWifi;
    } else if (val == "HTTP") {
      ChatLogic.activeEnvironment = NetworkEnvironment.cloudHttp;
    }
    widget.onSettingsChanged?.call();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('📡 Network Mode Forced: $val')),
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

  Future<void> _pingRelay() async {
    final targetUrl = _activeRelayUrl.isNotEmpty ? _activeRelayUrl : ChatLogic.defaultRelay;
    setState(() {
      _pingStatus = "Pinging $targetUrl...";
    });
    try {
      final uri = Uri.parse(targetUrl);
      final res = await http.get(uri).timeout(const Duration(seconds: 4));
      if (!mounted) return;
      if (res.statusCode >= 200 && res.statusCode < 400) {
        setState(() {
          _pingStatus = "🟢 SUCCESS: $targetUrl (${res.statusCode} OK)";
        });
      } else {
        setState(() {
          _pingStatus = "🟢 REACHABLE: $targetUrl (HTTP ${res.statusCode})";
        });
      }
    } catch (_) {
      try {
        final uri = Uri.parse(targetUrl);
        String host = uri.host;
        if (host.isEmpty) {
          host = targetUrl.replaceAll("http://", "").replaceAll("https://", "").split(":")[0].split("/")[0];
        }
        int port = uri.port != 0 ? uri.port : 80;
        final reachable = await testTcpReachabilityImpl(host, port);
        if (!mounted) return;
        if (reachable) {
          setState(() {
            _pingStatus = "🟢 TCP SOCKET SUCCESS: $host:$port";
          });
        } else {
          setState(() {
            _pingStatus = "🔴 PING FAILED: $targetUrl";
          });
        }
      } catch (_) {
        if (!mounted) return;
        setState(() {
          _pingStatus = "🔴 PING FAILED: $targetUrl";
        });
      }
    }
  }

  Future<void> _saveCustomServer() async {
    final host = _hostController.text.trim();
    if (host.isEmpty) return;
    final port = _portController.text.trim().isEmpty ? "21116" : _portController.text.trim();
    final pubKey = _pubkeyController.text.trim();

    String formattedUrl = host;
    if (!formattedUrl.startsWith("http://") && !formattedUrl.startsWith("https://")) {
      formattedUrl = "http://$formattedUrl";
    }
    if (!formattedUrl.contains(":", formattedUrl.indexOf("//") + 2)) {
      formattedUrl = "$formattedUrl:$port";
    }

    final customName = "Custom ($host:$port)";

    setState(() {
      _selectedPreset = customName;
      _activeRelayName = customName;
      _activeRelayUrl = formattedUrl;
    });

    await ChatLogic.saveActiveRelay(customName, formattedUrl, pubKey);
    if (!mounted) return;
    widget.onSettingsChanged?.call();

    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('🟢 Saved Custom Server: $customName ($formattedUrl)')),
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
              const SizedBox(height: 8),
              const Text(
                'RELAY SERVER & PRIVACY CONTROLS',
                style: TextStyle(
                  color: Color(0xFF4DEAEA),
                  fontSize: 18,
                  fontWeight: FontWeight.bold,
                ),
              ),
              const SizedBox(height: 14),

              // 1. Live Relay Status Badge Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12.0),
                decoration: BoxDecoration(
                  color: const Color(0xFF12141F),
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
                  color: const Color(0xFF141D2D),
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: const Color(0xFF1E3A5F), width: 1),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'NETWORK TRANSPORT PIPELINE MODE:',
                      style: TextStyle(color: Color(0xFF4DEAEA), fontWeight: FontWeight.bold, fontSize: 12),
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
                            activeColor: const Color(0xFF4DEAEA),
                            contentPadding: EdgeInsets.zero,
                            title: const Text('⚡ Auto (Smart Network Probe)', style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.bold)),
                            subtitle: const Text('Probes network on launch & auto-selects optimal route', style: TextStyle(color: Color(0xFF8090A0), fontSize: 10)),
                            value: 'Auto',
                            groupValue: _selectedNetworkMode,
                            onChanged: _onNetworkModeChanged,
                          ),
                          RadioListTile<String>(
                            dense: true,
                            activeColor: const Color(0xFF2196F3),
                            contentPadding: EdgeInsets.zero,
                            title: const Text('🌐 HTTP / Cloud Relay', style: TextStyle(color: Colors.white, fontSize: 13)),
                            subtitle: const Text('Standard web stream over ports 80/443', style: TextStyle(color: Color(0xFF8090A0), fontSize: 10)),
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
                  color: const Color(0xFF12141F),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Active Relay Preset Profile:',
                      style: TextStyle(color: Color(0xFF90A0B0), fontSize: 12),
                    ),
                    const SizedBox(height: 6),
                    Builder(
                      builder: (context) {
                        final presetOptions = [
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
                          dropdownColor: const Color(0xFF1A1D28),
                          style: const TextStyle(color: Colors.white, fontSize: 14),
                          decoration: InputDecoration(
                            filled: true,
                            fillColor: const Color(0xFF0D0F16),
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

              // 3. Custom Private Server Setup Card
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12.0),
                decoration: BoxDecoration(
                  color: const Color(0xFF12141F),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'Custom Private Relay Setup:',
                      style: TextStyle(color: Color(0xFFFFB74D), fontWeight: FontWeight.bold, fontSize: 13),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _hostController,
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      decoration: InputDecoration(
                        hintText: 'Server IP / Host (e.g. 103.89.15.65)',
                        hintStyle: const TextStyle(color: Color(0xFF506070)),
                        filled: true,
                        fillColor: const Color(0xFF0D0F16),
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
                        hintText: 'Relay Port (Default: 21116)',
                        hintStyle: const TextStyle(color: Color(0xFF506070)),
                        filled: true,
                        fillColor: const Color(0xFF0D0F16),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                      ),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _pubkeyController,
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      decoration: InputDecoration(
                        hintText: 'Server Public Key (Optional)',
                        hintStyle: const TextStyle(color: Color(0xFF506070)),
                        filled: true,
                        fillColor: const Color(0xFF0D0F16),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                      ),
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(
                          backgroundColor: const Color(0xFF2196F3),
                          foregroundColor: Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                        ),
                        onPressed: _saveCustomServer,
                        child: const Text('Save Custom Relay', style: TextStyle(fontWeight: FontWeight.bold)),
                      ),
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
                  color: const Color(0xFF141A28),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text(
                      'FEATURE VISIBILITY & PRIVACY CONTROLS',
                      style: TextStyle(color: Color(0xFFFFB74D), fontWeight: FontWeight.bold, fontSize: 12),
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
                          ChoiceChip(
                            label: Text(
                              opt == 'all' ? 'all (Unlimited)' : opt,
                              style: const TextStyle(color: Colors.white, fontSize: 11),
                            ),
                            selected: _historySinceController.text.trim().toLowerCase() == opt,
                            selectedColor: const Color(0xFF1E6091),
                            backgroundColor: const Color(0xFF0D0F16),
                            onSelected: (_) => _saveHistorySince(opt),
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
                              fillColor: const Color(0xFF0D0F16),
                              contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                              border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        ElevatedButton(
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF2196F3),
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                          ),
                          onPressed: () => _saveHistorySince(),
                          child: const Text('Save', style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold)),
                        ),
                      ],
                    ),
                    const Divider(color: Color(0xFF202636), height: 22),
                    const Text(
                      'Active App Theme Palette:',
                      style: TextStyle(color: Color(0xFF90A0B0), fontSize: 12),
                    ),
                    const SizedBox(height: 6),
                    DropdownButtonFormField<String>(
                      value: _selectedCityTheme,
                      dropdownColor: const Color(0xFF1A1D28),
                      style: const TextStyle(color: Colors.white, fontSize: 14),
                      decoration: InputDecoration(
                        filled: true,
                        fillColor: const Color(0xFF0D0F16),
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8), borderSide: BorderSide.none),
                      ),
                      items: ThemeEngine.themes
                          .map((t) => DropdownMenuItem(
                                value: t.name,
                                child: Text('🏙️ ${t.name}'),
                              ))
                          .toList(),
                      onChanged: _onThemeCitySelected,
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
