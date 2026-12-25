import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart' hide Hmac;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'platform_io.dart';
import 'swarm_ws.dart';

enum NetworkEnvironment {
  cloudHttp,
  dnsStealth,
  localWifi,
}

enum RoomTransportMode {
  swarm,
  ntfy,
  onion,
}

extension RoomTransportModeX on RoomTransportMode {
  String get wireValue => name;

  String get label {
    switch (this) {
      case RoomTransportMode.swarm:
        return 'Torrent Swarm';
      case RoomTransportMode.ntfy:
        return 'Cloud Relay (ntfy)';
      case RoomTransportMode.onion:
        return 'Dark Web (.onion)';
    }
  }

  String get shortLabel {
    switch (this) {
      case RoomTransportMode.swarm:
        return 'Torrent';
      case RoomTransportMode.ntfy:
        return 'ntfy';
      case RoomTransportMode.onion:
        return 'Dark Web';
    }
  }

  static RoomTransportMode? fromWire(String? raw) {
    final clean = (raw ?? '').trim().toLowerCase();
    if (clean == 'auto') return RoomTransportMode.swarm;
    for (final mode in RoomTransportMode.values) {
      if (mode.name == clean) return mode;
    }
    return null;
  }
}

enum _RelayPostStatus {
  ok,
  rateLimited,
  unreachable,
}

/// Optional in-memory relay bus used by internal test harnesses and unit tests.
class InMemoryRelayBus {
  final Map<String, List<Map<String, dynamic>>> _topics = {};
  final Map<String, StreamController<Map<String, dynamic>>> _controllers = {};
  final Map<String, String> _attachments = {};
  final Map<String, Uint8List> _binaryAttachments = {};
  int _seq = 0;

  void clear() {
    _topics.clear();
    _attachments.clear();
    _binaryAttachments.clear();
    for (final c in _controllers.values) {
      c.close();
    }
    _controllers.clear();
    _seq = 0;
  }

  void publish(String topic, String encryptedPayload) {
    final event = <String, dynamic>{
      'id': 'mem_${++_seq}',
      'event': 'message',
      'message': encryptedPayload,
    };
    _pushEvent(topic, event);
  }

  void publishAttachment(String topic, String fileName, String encryptedPayload) {
    final id = 'mem_${++_seq}';
    final memUrl = 'mem://$id';
    _attachments[memUrl] = encryptedPayload;
    final event = <String, dynamic>{
      'id': id,
      'event': 'message',
      'message': 'You received a file: $fileName',
      'attachment': {
        'name': fileName,
        'url': memUrl,
        'size': utf8.encode(encryptedPayload).length,
      },
    };
    _pushEvent(topic, event);
  }

  void publishBinaryAttachment(String topic, String fileName, Uint8List encryptedBytes) {
    final id = 'mem_${++_seq}';
    final memUrl = 'membin://$id';
    _binaryAttachments[memUrl] = encryptedBytes;
    final event = <String, dynamic>{
      'id': id,
      'event': 'message',
      'message': 'You received a file: $fileName',
      'attachment': {
        'name': fileName,
        'url': memUrl,
        'size': encryptedBytes.length,
      },
    };
    _pushEvent(topic, event);
  }

  String? getAttachment(String url) => _attachments[url];
  Uint8List? getBinaryAttachment(String url) => _binaryAttachments[url];

  void _pushEvent(String topic, Map<String, dynamic> event) {
    final list = _topics.putIfAbsent(topic, () => []);
    list.add(event);
    if (list.length > 500) {
      list.removeAt(0);
    }
    final ctrl = _controllers[topic];
    if (ctrl != null && !ctrl.isClosed) {
      ctrl.add(event);
    }
  }

  List<Map<String, dynamic>> poll(String topic) {
    return List<Map<String, dynamic>>.from(_topics[topic] ?? const []);
  }

  Stream<Map<String, dynamic>> stream(String topic) {
    final ctrl = _controllers.putIfAbsent(
      topic,
      () => StreamController<Map<String, dynamic>>.broadcast(),
    );
    return ctrl.stream;
  }
}

class ChatLogic {
  static const String keyHandle = "user_handle";
  static const String keyPin = "room_pin";
  static const String keyRecentPeers = "recent_peers";
  static const String keyEnableQr = "enable_qr_scanner";
  static const String keySelectedCityTheme = "selected_city_theme";
  static const String keyActiveRelayName = "active_relay_name";
  static const String keyActiveRelayUrl = "active_relay_url";
  static const String keyActivePublicKey = "active_public_key";
  static const String keyRelayMigratedV2 = "relay_migrated_v2";
  static const String keyHistorySince = "cloud_history_since";
  static const String keyUseSwarmTrackers = "use_swarm_trackers";
  static const String keyCustomSwarmTrackers = "custom_swarm_trackers";
  static const String keyOnionMode = "dark_web_onion_mode";
  static const String _keyRoomOnionSeedPrefix = "room_onion_seed_v1_";
  static const String _keyRoomOnionPrivPrefix = "room_onion_priv_v1_";
  static const String _keyRoomTransportPrefix = "room_transport_v1_";
  static const String _keyRoomPreviewPrefix = "room_preview_v1_";
  static const String defaultRelay = "https://ntfy.sh";
  static const String defaultRelayName = "Public Relay (ntfy.sh)";
  static const String defaultPublicKey = "";
  static const String defaultHistorySince = "all";
  static const List<String> defaultSwarmTrackers = [
    "wss://tracker.openwebtorrent.com",
    "wss://tracker.webtorrent.dev",
  ];
  static const int _maxSeenIds = 500;

  static NetworkEnvironment activeEnvironment = NetworkEnvironment.cloudHttp;

  /// NOTE (Dormant Feature): DNS Stealth Mode is intentionally disabled and disconnected
  /// from Auto mode / Settings UI. Public `ntfy.sh` does not run an authoritative DNS
  /// bridge on `*.dns.ntfy.sh`, `base64Url(...).toLowerCase()` breaks case-sensitive
  /// decoding, and there is no DNS TXT receive path yet. Kept dormant here for future
  /// use with a self-hosted VPS authoritative DNS (`NS`) relay and Base32 + TXT polling.
  static bool enableDnsStealthMode = false;

  static InMemoryRelayBus? testRelayBus;

  static final AesGcm _aesGcm = AesGcm.with256bits();
  static final Random _secureRandom = Random.secure();

  /// Generates a random 6-digit numeric Secret PIN (100000–999999).
  static String generateSecretPin() {
    return (100000 + _secureRandom.nextInt(900000)).toString();
  }

  /// Generates a short default Room Name when the user taps Create Room with an empty field.
  static String generateRoomName() {
    return 'room-${1000 + _secureRandom.nextInt(9000)}';
  }

  /// Combines Room Name and Secret PIN into a single canonical room secret so
  /// changing either produces a completely separate relay topic and AES-GCM key.
  static String composeRoomKey(String roomName, String pin) {
    final cleanName = roomName.trim();
    final cleanPin = pin.trim();
    if (cleanName.isNotEmpty && cleanPin.isNotEmpty) {
      return '$cleanName:$cleanPin';
    }
    return cleanPin.isNotEmpty ? cleanPin : cleanName;
  }

  /// Splits a canonical room key into (roomName, pin). Legacy PIN-only keys have empty roomName.
  static ({String roomName, String pin}) splitRoomKey(String roomKey) {
    final clean = roomKey.trim();
    final sepIdx = clean.lastIndexOf(':');
    if (sepIdx > 0 && sepIdx < clean.length - 1) {
      return (
        roomName: clean.substring(0, sepIdx).trim(),
        pin: clean.substring(sepIdx + 1).trim(),
      );
    }
    return (roomName: '', pin: clean);
  }

  /// Formats a canonical room key cleanly for UI banners (e.g. `workshop (482910)` or `324842`).
  static String formatRoomDisplay(String roomKey) {
    final parts = splitRoomKey(roomKey);
    if (parts.roomName.isNotEmpty && parts.pin.isNotEmpty) {
      return '${parts.roomName} (${parts.pin})';
    }
    return roomKey.trim();
  }
  static final Pbkdf2 _pbkdf2 = Pbkdf2(
    macAlgorithm: Hmac.sha256(),
    iterations: 10000,
    bits: 256,
  );
  static final Map<String, SecretKey> _derivedKeyCache = {};

  static final String myClientId = "c_${DateTime.now().microsecondsSinceEpoch}";

  /// Probes local network environment on launch to detect captive portals / unpaid Wi-Fi.
  static Future<NetworkEnvironment> probeNetworkEnvironment(String relayUrl) async {
    // Browsers cannot probe root relay URLs without CORS headers and cannot send raw DNS packets.
    if (testRelayBus != null || kIsWeb) {
      activeEnvironment = NetworkEnvironment.cloudHttp;
      return activeEnvironment;
    }

    try {
      final probeUrl = relayUrl.isNotEmpty ? relayUrl : defaultRelay;
      final uri = Uri.parse(probeUrl);
      final res = await http.get(uri).timeout(const Duration(milliseconds: 1200));
      if (res.statusCode == 200 || res.statusCode == 301 || res.statusCode == 302) {
        activeEnvironment = NetworkEnvironment.cloudHttp;
        return NetworkEnvironment.cloudHttp;
      }
    } catch (_) {}

    // Dormant DNS Stealth probe: disconnected from Auto unless enableDnsStealthMode is enabled.
    if (enableDnsStealthMode && !kIsWeb) {
      try {
        await _sendRawDnsPacket("one.one.one.one");
        final ok = await probeDnsLookupImpl("one.one.one.one");
        if (ok) {
          activeEnvironment = NetworkEnvironment.dnsStealth;
          return NetworkEnvironment.dnsStealth;
        }
      } catch (_) {}
    }

    activeEnvironment = NetworkEnvironment.cloudHttp;
    return NetworkEnvironment.cloudHttp;
  }

  static final List<String> targetDnsServersIpv4 = [
    "75.75.75.75",
    "75.75.75.76",
    "1.1.1.1",
    "1.0.0.1",
    "8.8.8.8",
    "8.8.4.4",
    "9.9.9.9",
  ];

  static final List<String> targetDnsServersIpv6 = [
    "2001:558:feed::2",
    "2001:558:feed::1",
    "2606:4700:4700::1111",
    "2001:4860:4860::8888",
  ];

  static List<int> _buildDnsQueryPacket(String domain) {
    final buffer = <int>[];
    buffer.addAll([0x12, 0x34]);
    buffer.addAll([0x01, 0x00]);
    buffer.addAll([0x00, 0x01]);
    buffer.addAll([0x00, 0x00]);
    buffer.addAll([0x00, 0x00]);
    buffer.addAll([0x00, 0x00]);

    final labels = domain.split('.');
    for (final label in labels) {
      final bytes = utf8.encode(label);
      buffer.add(bytes.length);
      buffer.addAll(bytes);
    }
    buffer.add(0x00);

    buffer.addAll([0x00, 0x01]);
    buffer.addAll([0x00, 0x01]);
    return buffer;
  }

  static Future<void> _sendRawDnsPacket(String dnsQueryHost) async {
    final packet = _buildDnsQueryPacket(dnsQueryHost);
    await sendRawDnsPacketImpl(
      packet,
      dnsQueryHost,
      targetDnsServersIpv4,
      targetDnsServersIpv6,
    );
  }

  /// Dormant E2EE DNS subdomain transmitter (disabled while enableDnsStealthMode is false).
  static Future<bool> sendDnsMessage(String pin, Map<String, dynamic> packetDict) async {
    if (!enableDnsStealthMode || kIsWeb) return false;
    try {
      final cleanPin = pin.trim();
      packetDict.putIfAbsent('client_id', () => myClientId);
      final topic = getTopicHash(cleanPin);
      final encryptedPayload = await encryptPayload(packetDict, cleanPin);

      final safePayload = base64Url.encode(utf8.encode(encryptedPayload)).replaceAll("=", "").toLowerCase();
      const chunkSize = 55;
      final totalChunks = (safePayload.length / chunkSize).ceil();

      for (int i = 0; i < totalChunks; i++) {
        final start = i * chunkSize;
        final end = (start + chunkSize < safePayload.length) ? start + chunkSize : safePayload.length;
        final chunk = safePayload.substring(start, end);
        final dnsQueryHost = "$chunk.c$i.t$totalChunks.$topic.dns.ntfy.sh";
        await _sendRawDnsPacket(dnsQueryHost);
      }
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<String> loadThemeCity() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(keySelectedCityTheme) ?? "Tokyo Midnight";
  }

  static Future<void> saveThemeCity(String city) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(keySelectedCityTheme, city);
  }

  static Future<Map<String, String>> loadActiveRelay() async {
    final prefs = await SharedPreferences.getInstance();
    var name = prefs.getString(keyActiveRelayName) ?? defaultRelayName;
    var url = prefs.getString(keyActiveRelayUrl) ?? defaultRelay;
    final pubKey = prefs.getString(keyActivePublicKey) ?? defaultPublicKey;

    if (prefs.getBool(keyRelayMigratedV2) != true) {
      final cleanLower = url.trim().toLowerCase().replaceAll(RegExp(r'/+$'), '');
      final isStaleDefaultOrDead = cleanLower.isEmpty ||
          cleanLower == 'https://ntfy.envs.net' ||
          cleanLower == 'https://ntfy.de' ||
          cleanLower == 'https://ntfy.tchncs.de' ||
          cleanLower == 'https://ntfy.mstdn.social';
      if (isStaleDefaultOrDead) {
        name = defaultRelayName;
        url = defaultRelay;
        await prefs.setString(keyActiveRelayName, name);
        await prefs.setString(keyActiveRelayUrl, url);
      }
      await prefs.setBool(keyRelayMigratedV2, true);
    }

    return {"name": name, "url": url, "public_key": pubKey};
  }

  static Future<void> saveActiveRelay(String name, String url, [String? pubKey]) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(keyActiveRelayName, name);
    await prefs.setString(keyActiveRelayUrl, url);
    if (pubKey != null) {
      final cleanToken = pubKey.trim();
      if (cleanToken.isNotEmpty) {
        await prefs.setString(keyActivePublicKey, cleanToken);
      } else {
        await prefs.remove(keyActivePublicKey);
      }
    }
  }

  /// Normalizes a custom self-hosted `ntfy` HTTP/HTTPS relay URL + optional port.
  static String normalizeCustomRelayUrl(String rawHost, [String rawPort = '']) {
    final host = rawHost.trim().replaceAll(RegExp(r'/+$'), '');
    if (host.isEmpty) return '';
    final port = rawPort.trim();
    final portNum = int.tryParse(port);
    final hasExplicitScheme =
        host.startsWith('http://') || host.startsWith('https://');
    final isIpOrLocal = RegExp(r'^(\d{1,3}\.){3}\d{1,3}(:\d+)?$').hasMatch(host) ||
        host.toLowerCase().startsWith('localhost');
    final scheme = hasExplicitScheme
        ? ''
        : ((portNum == 443 || (port.isEmpty && !isIpOrLocal)) ? 'https://' : 'http://');
    var combined = '$scheme$host';
    final schemeEnd = combined.indexOf('//') + 2;
    if (portNum != null && !combined.contains(':', schemeEnd)) {
      combined = '$combined:$portNum';
    }
    return combined.replaceAll(RegExp(r'/+$'), '');
  }

  static Future<Map<String, String>> _relayAuthHeadersForUrl(String baseUrl) async {
    if (_isPublicNtfyRelay(baseUrl)) return const {};
    final prefs = await SharedPreferences.getInstance();
    final token = (prefs.getString(keyActivePublicKey) ?? '').trim();
    if (token.isEmpty) return const {};
    return {'Authorization': 'Bearer $token'};
  }

  /// Normalizes a cloud history `since` string: `"all"` (unlimited) or `<N><h|m|s>` (e.g. `12h`, `5m`, `5s`).
  static String normalizeHistorySince(String raw) {
    final clean = raw.trim().toLowerCase();
    if (clean.isEmpty || clean == 'all' || clean == 'unlimited') {
      return defaultHistorySince;
    }
    if (clean == 'none') return 'none';
    final match = RegExp(r'^(\d+)([hms])$').firstMatch(clean);
    if (match != null) {
      final numVal = int.tryParse(match.group(1)!) ?? 0;
      if (numVal > 0) {
        return '$numVal${match.group(2)!}';
      }
    }
    return defaultHistorySince;
  }

  static Future<String> loadHistorySince() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(keyHistorySince);
    if (saved == null) return defaultHistorySince;
    return normalizeHistorySince(saved);
  }

  static Future<void> saveHistorySince(String value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(keyHistorySince, normalizeHistorySince(value));
  }

  static Future<bool> loadUseSwarmTrackers() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(keyUseSwarmTrackers) ?? true;
  }

  static Future<void> saveUseSwarmTrackers(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(keyUseSwarmTrackers, enabled);
  }

  static Future<List<String>> loadSwarmTrackers() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getStringList(keyCustomSwarmTrackers);
    if (saved == null || saved.isEmpty) {
      return List<String>.from(defaultSwarmTrackers);
    }
    final normalized = <String>[];
    for (final raw in saved) {
      final clean = raw.trim().replaceAll(RegExp(r'/+$'), '');
      if (clean.startsWith('wss://') || clean.startsWith('ws://')) {
        if (!normalized.contains(clean)) normalized.add(clean);
      }
    }
    return normalized.isNotEmpty ? normalized : List<String>.from(defaultSwarmTrackers);
  }

  static Future<void> saveSwarmTrackers(List<String> trackers) async {
    final prefs = await SharedPreferences.getInstance();
    final clean = <String>[];
    for (final raw in trackers) {
      final trimmed = raw.trim().replaceAll(RegExp(r'/+$'), '');
      if ((trimmed.startsWith('wss://') || trimmed.startsWith('ws://')) &&
          !clean.contains(trimmed)) {
        clean.add(trimmed);
      }
    }
    await prefs.setStringList(
      keyCustomSwarmTrackers,
      clean.isNotEmpty ? clean : defaultSwarmTrackers,
    );
  }

  /// Whether Dark Web (.onion) mode is enabled (always false on Web builds).
  static Future<bool> loadOnionMode() async {
    if (kIsWeb) return false;
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(keyOnionMode) ?? false;
  }

  static Future<void> saveOnionMode(bool enabled) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(keyOnionMode, kIsWeb ? false : enabled);
  }

  /// Validates a v3 `.onion` hostname (56-char base32 + `.onion`).
  static bool isValidOnionHost(String host) {
    final clean = host.trim().toLowerCase();
    return RegExp(r'^[a-z2-7]{56}\.onion$').hasMatch(clean);
  }

  /// Parses `<host>.onion` or `<host>.onion:<port>` into host + port (default 8889).
  static ({String host, int port})? parseOnionEndpoint(String raw, {int defaultPort = 8889}) {
    final clean = raw.trim().toLowerCase();
    if (clean.isEmpty) return null;
    final parts = clean.split(':');
    if (parts.length > 2) return null;
    final host = parts[0].trim();
    if (!isValidOnionHost(host)) return null;
    final port = parts.length == 2 ? (int.tryParse(parts[1].trim()) ?? 0) : defaultPort;
    if (port <= 0 || port > 65535) return null;
    return (host: host, port: port);
  }

  /// Returns true if a custom HTTP/HTTPS URL points at an `.onion` hidden service host.
  static bool isOnionRelayUrl(String url) {
    final uri = Uri.tryParse(url.trim());
    return uri != null && uri.host.toLowerCase().endsWith('.onion');
  }

  /// Persists the most recent remote `.onion:port` peer endpoint discovered for a room.
  static Future<void> saveRoomOnionPeer(String roomKey, String? endpoint) async {
    final parsed = endpoint == null ? null : parseOnionEndpoint(endpoint);
    final prefs = await SharedPreferences.getInstance();
    final key = '$_keyRoomOnionSeedPrefix${getTopicHash(roomKey)}';
    if (parsed == null) {
      await prefs.remove(key);
      return;
    }
    await prefs.setString(key, '${parsed.host}:${parsed.port}');
  }

  static Future<String?> loadRoomOnionPeer(String roomKey) async {
    final prefs = await SharedPreferences.getInstance();
    final key = '$_keyRoomOnionSeedPrefix${getTopicHash(roomKey)}';
    final saved = (prefs.getString(key) ?? '').trim();
    final parsed = parseOnionEndpoint(saved);
    return parsed == null ? null : '${parsed.host}:${parsed.port}';
  }

  /// Persists the v3 ED25519 private key for a Dark Web room so its `.onion` address stays constant.
  static Future<void> saveRoomOnionPrivateKey(String roomKey, String? privateKey) async {
    final prefs = await SharedPreferences.getInstance();
    final key = '$_keyRoomOnionPrivPrefix${getTopicHash(roomKey)}';
    final clean = (privateKey ?? '').trim();
    if (clean.isEmpty) {
      await prefs.remove(key);
      return;
    }
    await prefs.setString(key, clean);
  }

  static Future<String?> loadRoomOnionPrivateKey(String roomKey) async {
    final prefs = await SharedPreferences.getInstance();
    final key = '$_keyRoomOnionPrivPrefix${getTopicHash(roomKey)}';
    final saved = (prefs.getString(key) ?? '').trim();
    return saved.isEmpty ? null : saved;
  }

  /// Persists the transport mode selected for a specific conversation.
  static Future<void> saveRoomTransportMode(String roomKey, RoomTransportMode mode) async {
    final prefs = await SharedPreferences.getInstance();
    final key = '$_keyRoomTransportPrefix${getTopicHash(roomKey)}';
    await prefs.setString(key, mode.wireValue);
  }

  static Future<RoomTransportMode?> loadRoomTransportMode(String roomKey) async {
    final prefs = await SharedPreferences.getInstance();
    final key = '$_keyRoomTransportPrefix${getTopicHash(roomKey)}';
    final mode = RoomTransportModeX.fromWire(prefs.getString(key));
    if (kIsWeb && mode == RoomTransportMode.onion) {
      return RoomTransportMode.swarm;
    }
    return mode;
  }

  static Future<RoomTransportMode> resolveEffectiveRoomMode(String roomKey) async {
    final perRoom = await loadRoomTransportMode(roomKey);
    if (perRoom != null) return perRoom;
    if (!kIsWeb && await loadOnionMode()) return RoomTransportMode.onion;
    final useSwarm = await loadUseSwarmTrackers();
    return useSwarm ? RoomTransportMode.swarm : RoomTransportMode.ntfy;
  }

  /// Updates an existing saved room's key and/or transport mode, migrating room metadata when the key changes.
  static Future<void> updateRecentRoom({
    required String oldRoomKey,
    required String newRoomKey,
    required RoomTransportMode mode,
  }) async {
    final cleanOld = oldRoomKey.trim();
    final cleanNew = newRoomKey.trim();
    if (cleanNew.isEmpty) return;
    if (cleanOld.isNotEmpty && cleanOld != cleanNew) {
      final oldOnionPeer = await loadRoomOnionPeer(cleanOld);
      final oldOnionPriv = await loadRoomOnionPrivateKey(cleanOld);
      final oldPreview = await loadRoomLastPreview(cleanOld);
      await deleteRecentPeer(cleanOld);
      await saveRecentPeer(cleanNew);
      if (oldOnionPeer != null) {
        await saveRoomOnionPeer(cleanNew, oldOnionPeer);
      }
      if (oldOnionPriv != null) {
        await saveRoomOnionPrivateKey(cleanNew, oldOnionPriv);
      }
      if (oldPreview != null && oldPreview.text.isNotEmpty) {
        await saveRoomLastPreview(
          cleanNew,
          text: oldPreview.text,
          timestamp: oldPreview.timestamp,
        );
      }
    } else {
      await saveRecentPeer(cleanNew);
    }
    await saveRoomTransportMode(cleanNew, mode);
  }

  static Future<void> saveRoomLastPreview(
    String roomKey, {
    required String text,
    required DateTime timestamp,
    bool incrementUnread = false,
  }) async {
    final cleanRoom = roomKey.trim();
    if (cleanRoom.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final key = '$_keyRoomPreviewPrefix${getTopicHash(cleanRoom)}';
    int unread = 0;
    if (incrementUnread) {
      final existing = await loadRoomLastPreview(cleanRoom);
      unread = (existing?.unreadCount ?? 0) + 1;
    }
    await prefs.setString(
      key,
      jsonEncode({
        'text': text.trim(),
        'ts': timestamp.millisecondsSinceEpoch,
        'unread': unread,
      }),
    );
  }

  static Future<void> clearRoomUnread(String roomKey) async {
    final existing = await loadRoomLastPreview(roomKey);
    if (existing == null || existing.unreadCount == 0) return;
    final prefs = await SharedPreferences.getInstance();
    final key = '$_keyRoomPreviewPrefix${getTopicHash(roomKey)}';
    await prefs.setString(
      key,
      jsonEncode({
        'text': existing.text,
        'ts': existing.timestamp.millisecondsSinceEpoch,
        'unread': 0,
      }),
    );
  }

  static Future<({String text, DateTime timestamp, int unreadCount})?> loadRoomLastPreview(
    String roomKey,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final key = '$_keyRoomPreviewPrefix${getTopicHash(roomKey)}';
    final raw = prefs.getString(key);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return null;
      final text = (decoded['text'] ?? '').toString();
      final tsMs = decoded['ts'] is int
          ? decoded['ts'] as int
          : int.tryParse('${decoded['ts']}') ?? 0;
      final unread = decoded['unread'] is int
          ? decoded['unread'] as int
          : int.tryParse('${decoded['unread']}') ?? 0;
      return (
        text: text,
        timestamp: tsMs > 0
            ? DateTime.fromMillisecondsSinceEpoch(tsMs).toLocal()
            : DateTime.now(),
        unreadCount: unread < 0 ? 0 : unread,
      );
    } catch (_) {
      return null;
    }
  }

  static Future<SecretKey> _deriveRoomKey(String pin) async {
    final cleanPin = pin.trim();
    final cached = _derivedKeyCache[cleanPin];
    if (cached != null) return cached;

    final salt = utf8.encode("text_talk_e2ee_v2:${getTopicHash(cleanPin)}");
    final key = await _pbkdf2.deriveKeyFromPassword(
      password: cleanPin,
      nonce: salt,
    );
    _derivedKeyCache[cleanPin] = key;
    return key;
  }

  /// Encrypts a JSON packet with AES-256-GCM using a PBKDF2-derived room key and random 12-byte nonce.
  static Future<String> encryptPayload(Map<String, dynamic> dataDict, String pin) async {
    final payloadMap = Map<String, dynamic>.from(dataDict);
    payloadMap.putIfAbsent('client_id', () => myClientId);
    final rawBytes = utf8.encode(jsonEncode(payloadMap));
    final secretKey = await _deriveRoomKey(pin);
    final nonce = _aesGcm.newNonce();
    final secretBox = await _aesGcm.encrypt(
      rawBytes,
      secretKey: secretKey,
      nonce: nonce,
    );
    final combined = Uint8List.fromList([
      ...secretBox.nonce,
      ...secretBox.cipherText,
      ...secretBox.mac.bytes,
    ]);
    return "v2:${base64Encode(combined)}";
  }

  static const List<int> _binaryFrameMagic = [0x54, 0x54, 0x46, 0x31]; // "TTF1"
  static const List<int> _binaryEncryptedMagic = [0x54, 0x54, 0x42, 0x31]; // "TTB1"

  static bool _hasMagic(Uint8List data, List<int> magic) {
    if (data.length < magic.length) return false;
    for (int i = 0; i < magic.length; i++) {
      if (data[i] != magic[i]) return false;
    }
    return true;
  }

  /// Packs a packet map containing raw `Uint8List file_bytes` into a compact binary frame (`TTF1`).
  static Uint8List encodeBinaryPacketFrame(Map<String, dynamic> packetDict) {
    final headerMap = Map<String, dynamic>.from(packetDict);
    final rawPayload = headerMap.remove('file_bytes');
    final payloadBytes = rawPayload is Uint8List
        ? rawPayload
        : (rawPayload is List<int> ? Uint8List.fromList(rawPayload) : Uint8List(0));
    final headerBytes = utf8.encode(jsonEncode(headerMap));

    final out = Uint8List(8 + headerBytes.length + payloadBytes.length);
    out.setRange(0, 4, _binaryFrameMagic);
    final bd = ByteData.sublistView(out);
    bd.setUint32(4, headerBytes.length, Endian.big);
    out.setRange(8, 8 + headerBytes.length, headerBytes);
    out.setRange(8 + headerBytes.length, out.length, payloadBytes);
    return out;
  }

  /// Unpacks a `TTF1` binary frame back into a packet map with `Uint8List file_bytes`.
  static Map<String, dynamic>? decodeBinaryPacketFrame(Uint8List frameBytes) {
    if (!_hasMagic(frameBytes, _binaryFrameMagic) || frameBytes.length < 8) {
      return null;
    }
    try {
      final bd = ByteData.sublistView(frameBytes);
      final headerLen = bd.getUint32(4, Endian.big);
      if (8 + headerLen > frameBytes.length) return null;
      final headerJson = utf8.decode(frameBytes.sublist(8, 8 + headerLen));
      final decoded = jsonDecode(headerJson);
      if (decoded is! Map<String, dynamic>) return null;
      decoded['file_bytes'] = Uint8List.fromList(frameBytes.sublist(8 + headerLen));
      return decoded;
    } catch (_) {
      return null;
    }
  }

  /// Encrypts a binary file packet directly with AES-256-GCM without Base64 expansion (`TTB1`).
  static Future<Uint8List> encryptBinaryFilePacket(
    Map<String, dynamic> packetDict,
    String pin,
  ) async {
    final payloadMap = Map<String, dynamic>.from(packetDict);
    payloadMap.putIfAbsent('client_id', () => myClientId);
    final plainFrame = encodeBinaryPacketFrame(payloadMap);
    final secretKey = await _deriveRoomKey(pin);
    final nonce = _aesGcm.newNonce();
    final secretBox = await _aesGcm.encrypt(
      plainFrame,
      secretKey: secretKey,
      nonce: nonce,
    );
    final out = Uint8List(4 + secretBox.nonce.length + secretBox.cipherText.length + secretBox.mac.bytes.length);
    out.setRange(0, 4, _binaryEncryptedMagic);
    var offset = 4;
    out.setRange(offset, offset + secretBox.nonce.length, secretBox.nonce);
    offset += secretBox.nonce.length;
    out.setRange(offset, offset + secretBox.cipherText.length, secretBox.cipherText);
    offset += secretBox.cipherText.length;
    out.setRange(offset, out.length, secretBox.mac.bytes);
    return out;
  }

  /// Authenticates and decrypts a `TTB1` binary AES-256-GCM attachment blob.
  static Future<Map<String, dynamic>?> decryptBinaryFilePacket(
    Uint8List encryptedBytes,
    String pin,
  ) async {
    if (!_hasMagic(encryptedBytes, _binaryEncryptedMagic) || encryptedBytes.length < 4 + 12 + 16) {
      return null;
    }
    try {
      final nonce = encryptedBytes.sublist(4, 16);
      final macBytes = encryptedBytes.sublist(encryptedBytes.length - 16);
      final cipherText = encryptedBytes.sublist(16, encryptedBytes.length - 16);
      final secretKey = await _deriveRoomKey(pin);
      final plain = await _aesGcm.decrypt(
        SecretBox(cipherText, nonce: nonce, mac: Mac(macBytes)),
        secretKey: secretKey,
      );
      return decodeBinaryPacketFrame(Uint8List.fromList(plain));
    } catch (_) {
      return null;
    }
  }

  /// Authenticates and decrypts an AES-256-GCM `"v2:"` payload. Returns null on tamper or wrong PIN.
  static Future<Map<String, dynamic>?> decryptPayload(String payloadStr, String pin) async {
    try {
      final trimmed = payloadStr.trim();
      if (!trimmed.startsWith("v2:")) return null;
      final combined = base64Decode(trimmed.substring(3));
      // Minimum length: 12-byte nonce + 16-byte GCM MAC
      if (combined.length < 28) return null;

      final nonce = combined.sublist(0, 12);
      final macBytes = combined.sublist(combined.length - 16);
      final cipherText = combined.sublist(12, combined.length - 16);

      final secretKey = await _deriveRoomKey(pin);
      final secretBox = SecretBox(cipherText, nonce: nonce, mac: Mac(macBytes));
      final clearBytes = await _aesGcm.decrypt(secretBox, secretKey: secretKey);
      final decoded = jsonDecode(utf8.decode(clearBytes));
      if (decoded is Map<String, dynamic>) {
        return decoded;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Derives a 16-character topic hash from a room PIN.
  static String getTopicHash(String pin) {
    final cleanPin = pin.trim();
    final fullHash = sha256.convert(utf8.encode("text_talk_$cleanPin")).toString();
    return fullHash.substring(0, 16);
  }

  /// Derives a fixed 40-char SHA-1 info_hash hex string for the room's BitTorrent/WebTorrent swarm.
  static String getSwarmInfoHashHex(String pin) {
    final cleanPin = pin.trim();
    return sha1.convert(utf8.encode("texttalk_swarm_v1:$cleanPin")).toString();
  }

  /// Derives an exact 20-char pure-ASCII Base32 info_hash safe for all WebTorrent JSON trackers.
  static String getSwarmInfoHash20(String pin) {
    const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZ234567';
    final digest = sha1.convert(utf8.encode("texttalk_swarm_v1:${pin.trim()}")).bytes;
    final out = StringBuffer();
    int buffer = 0;
    int bitsLeft = 0;
    for (final b in digest) {
      buffer = (buffer << 8) | (b & 0xFF);
      bitsLeft += 8;
      while (bitsLeft >= 5) {
        out.write(alphabet[(buffer >> (bitsLeft - 5)) & 0x1F]);
        bitsLeft -= 5;
        if (out.length == 20) return out.toString();
      }
    }
    while (out.length < 20) {
      out.write('A');
    }
    return out.toString();
  }

  static String _encodeReversedBase64Url(String raw) {
    final b64NoPad = base64UrlEncode(utf8.encode(raw)).replaceAll('=', '');
    return String.fromCharCodes(b64NoPad.codeUnits.reversed);
  }

  static String _decodeReversedBase64Url(String encoded) {
    if (encoded.isEmpty) return '';
    var b64 = String.fromCharCodes(encoded.codeUnits.reversed);
    final mod = b64.length % 4;
    if (mod != 0) {
      b64 = b64.padRight(b64.length + (4 - mod), '=');
    }
    return utf8.decode(base64Url.decode(b64));
  }

  static final String _magnetSecretParamKey = _encodeReversedBase64Url('x.tt');
  static final String _magnetOnionParamKey = _encodeReversedBase64Url('x.on');
  static final String _magnetDisplayLabel = _encodeReversedBase64Url('texttalk-room');

  static String _encodeMagnetRoomSecret(String roomKey) {
    return '~${_encodeReversedBase64Url(roomKey)}';
  }

  static String _decodeMagnetRoomSecret(String rawSecret) {
    final clean = rawSecret.trim();
    if (!clean.startsWith('~')) {
      return clean;
    }
    return _decodeReversedBase64Url(clean.substring(1));
  }

  /// Builds a shareable Magnet URI anchored to the fixed Room Name + Secret PIN swarm.
  static String buildMagnetUri(
    String roomKey, {
    List<String>? trackers,
    bool includeRoomSecret = true,
    bool includeTrackers = true,
    String? onionEndpoint,
  }) {
    final cleanKey = roomKey.trim();
    final hashHex = getSwarmInfoHashHex(cleanKey);
    final trList = includeTrackers
        ? ((trackers != null && trackers.isNotEmpty) ? trackers : defaultSwarmTrackers)
        : const <String>[];
    final parsedOnion =
        onionEndpoint == null ? null : parseOnionEndpoint(onionEndpoint);
    final params = <String>[
      'xt=urn:btih:$hashHex',
      'dn=$_magnetDisplayLabel',
      if (includeRoomSecret && cleanKey.isNotEmpty)
        '$_magnetSecretParamKey=${_encodeMagnetRoomSecret(cleanKey)}',
      if (parsedOnion != null)
        '$_magnetOnionParamKey=${_encodeMagnetRoomSecret("${parsedOnion.host}:${parsedOnion.port}")}',
      for (final tr in trList) 'tr=${Uri.encodeQueryComponent(tr)}',
    ];
    return 'magnet:?${params.join('&')}';
  }

  /// Parses a TextTalk Magnet URI. Returns null if not a room magnet URI.
  static ({
    String roomKey,
    String roomName,
    String pin,
    List<String> trackers,
    String? onionEndpoint,
  })?
      parseMagnetUri(String raw) {
    final magnetMatch = RegExp(r'magnet:\?[^\s]+', caseSensitive: false).firstMatch(raw);
    if (magnetMatch == null) return null;
    final trimmed = magnetMatch.group(0)!;
    try {
      final query = trimmed.substring('magnet:?'.length);
      final params = Uri.splitQueryString(query);
      final multi = Uri(query: query).queryParametersAll;
      final rawSecret =
          (params[_magnetSecretParamKey] ?? params['x.tt'] ?? '').trim();
      final rawOnion =
          (params[_magnetOnionParamKey] ?? params['x.on'] ?? '').trim();
      final dn = (params['dn'] ?? '').trim();
      final trackers = (multi['tr'] ?? const <String>[])
          .map((e) => e.trim())
          .where((e) => e.startsWith('wss://') || e.startsWith('ws://'))
          .toList();
      String? parsedOnion;
      if (rawOnion.isNotEmpty) {
        final decodedOnion = _decodeMagnetRoomSecret(rawOnion);
        final valid = parseOnionEndpoint(decodedOnion);
        if (valid != null) {
          parsedOnion = '${valid.host}:${valid.port}';
        }
      }
      if (rawSecret.isNotEmpty) {
        final secretKey = _decodeMagnetRoomSecret(rawSecret);
        if (secretKey.isEmpty) return null;
        final parts = splitRoomKey(secretKey);
        return (
          roomKey: secretKey,
          roomName: parts.roomName.isNotEmpty ? parts.roomName : dn,
          pin: parts.pin,
          trackers: trackers,
          onionEndpoint: parsedOnion,
        );
      }
      // File/Folder magnets carry xl= without a room secret x.tt= and must NOT open a fake chat room.
    } catch (_) {}
    return null;
  }

  /// Probes a WebTorrent `wss://` tracker with an actual announce handshake and returns latency + health.
  static Future<({String url, bool ok, int latencyMs, String detail})> probeSwarmTracker(
    String trackerUrl,
  ) async {
    final clean = trackerUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final sw = Stopwatch()..start();
    SwarmWebSocket? ws;
    try {
      ws = await SwarmWebSocket.connect(clean, timeout: const Duration(seconds: 5));
      final completer = Completer<String>();
      late final StreamSubscription<String> sub;
      sub = ws.messages.listen((msg) {
        if (!completer.isCompleted) completer.complete(msg);
      });
      final probeReq = jsonEncode({
        'action': 'announce',
        'info_hash': 'TTPROBE0000000000001',
        'peer_id': '-TT0100-PROBE0000001',
        'uploaded': 0,
        'downloaded': 0,
        'left': 1,
        'event': 'started',
        'numwant': 0,
      });
      ws.sendText(probeReq);
      final reply = await completer.future.timeout(const Duration(seconds: 4));
      await sub.cancel();
      sw.stop();
      final decoded = jsonDecode(reply);
      if (decoded is Map<String, dynamic> && decoded['failure reason'] == null) {
        return (
          url: clean,
          ok: true,
          latencyMs: sw.elapsedMilliseconds,
          detail: 'OK (${sw.elapsedMilliseconds}ms)',
        );
      }
      final reason = decoded is Map ? (decoded['failure reason'] ?? 'Invalid response') : 'Invalid response';
      return (url: clean, ok: false, latencyMs: sw.elapsedMilliseconds, detail: '$reason');
    } catch (e) {
      sw.stop();
      return (url: clean, ok: false, latencyMs: sw.elapsedMilliseconds, detail: '${e.runtimeType}');
    } finally {
      await ws?.close();
    }
  }

  /// Probes an HTTP ntfy relay poll endpoint so full-topic (`42904`) and `503`/SSL issues are caught accurately.
  static Future<({String url, bool ok, int latencyMs, String detail})> probeCloudRelay(
    String relayUrl,
  ) async {
    final clean = relayUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final sw = Stopwatch()..start();
    try {
      final uri = Uri.parse('$clean/tt_health_probe_9911/json?poll=1&since=5s');
      final authHeaders = await _relayAuthHeadersForUrl(clean);
      final res = await http.get(uri, headers: authHeaders).timeout(const Duration(seconds: 5));
      sw.stop();
      if (res.statusCode == 200) {
        return (url: clean, ok: true, latencyMs: sw.elapsedMilliseconds, detail: '200 OK (${sw.elapsedMilliseconds}ms)');
      }
      if (res.statusCode == 429) {
        final msg = _isTopicLimitFull429(res.body)
            ? '42904 Topic Limit Full'
            : '429 Rate Limited';
        return (url: clean, ok: false, latencyMs: sw.elapsedMilliseconds, detail: msg);
      }
      return (url: clean, ok: false, latencyMs: sw.elapsedMilliseconds, detail: 'HTTP ${res.statusCode}');
    } catch (e) {
      sw.stop();
      return (url: clean, ok: false, latencyMs: sw.elapsedMilliseconds, detail: '${e.runtimeType}');
    }
  }

  /// Strips path traversal and unsafe characters from incoming file names.
  static String sanitizeFileName(String fileName) {
    final stripped = fileName
        .replaceAll('\\', '/')
        .split('/')
        .last
        .replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '')
        .trim();
    if (stripped.isEmpty || stripped == '.' || stripped == '..') {
      return 'attachment.dat';
    }
    return stripped;
  }

  /// Builds a deduplicated ordered failover list of base relay URLs shared by send & listen.
  static List<String> buildRelayFailoverUrls(String relayUrl) {
    final urls = <String>[];
    void addUnique(String raw) {
      final normalized = raw.trim().replaceAll(RegExp(r'/+$'), '');
      if (normalized.isNotEmpty && !urls.contains(normalized)) {
        urls.add(normalized);
      }
    }

    if (relayUrl.trim().isNotEmpty) {
      addUnique(relayUrl);
    }
    addUnique("https://ntfy.sh");
    addUnique("https://ntfy.envs.net");
    addUnique("https://ntfy.mstdn.social");
    addUnique("https://ntfy.de");
    if (relayUrl.trim().startsWith("https://")) {
      addUnique(relayUrl.trim().replaceFirst("https://", "http://"));
    }
    return urls;
  }

  /// Returns ordered discovery relay URLs for Dark Web `.onion` peer rendezvous.
  /// Keeps custom self-hosted relays isolated, while pairing public relays with Tor-friendly mirrors.
  static List<String> buildOnionDiscoveryRelays(String relayUrl) {
    final normalized = relayUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final primary = normalized.isNotEmpty ? normalized : defaultRelay;
    if (!_isPublicNtfyRelay(primary)) {
      return [primary];
    }
    final relays = <String>[primary];
    const torFriendlyMirror = 'https://ntfy.envs.net';
    if (!relays.contains(torFriendlyMirror)) {
      relays.add(torFriendlyMirror);
    }
    if (!relays.contains(defaultRelay)) {
      relays.add(defaultRelay);
    }
    return relays;
  }

  static String _topicEndpoint(String baseRelayUrl, String topic) {
    if (baseRelayUrl.endsWith("/$topic")) return baseRelayUrl;
    return "$baseRelayUrl/$topic";
  }

  static String? lastCloudSendError;

  static bool _isTopicLimitFull429(String body) {
    final lower = body.toLowerCase();
    return lower.contains('42904') || lower.contains('total number of topics');
  }

  static Future<_RelayPostStatus> _postToSingleRelay(
    String baseUrl,
    String topic,
    String encryptedPayload, {
    int timeoutSeconds = 7,
    http.Client Function()? httpClientFactory,
  }) async {
    http.Client? customClient;
    try {
      final url = Uri.parse(_topicEndpoint(baseUrl, topic));
      final authHeaders = await _relayAuthHeadersForUrl(baseUrl);
      final headers = <String, String>{
        'Content-Type': 'text/plain',
        if (!kIsWeb) 'Connection': 'close',
        ...authHeaders,
      };
      customClient = httpClientFactory?.call();
      final effectiveTimeout = customClient != null && timeoutSeconds < 20
          ? 20
          : timeoutSeconds;
      final Future<http.Response> reqFuture = customClient != null
          ? customClient.post(url, headers: headers, body: encryptedPayload)
          : http.post(url, headers: headers, body: encryptedPayload);
      final response = await reqFuture.timeout(Duration(seconds: effectiveTimeout));
      if (response.statusCode == 200 || response.statusCode == 201) {
        lastCloudSendError = null;
        return _RelayPostStatus.ok;
      }
      lastCloudSendError = 'HTTP ${response.statusCode} from $baseUrl';
      if (response.statusCode == 429) {
        if (_isTopicLimitFull429(response.body)) {
          lastCloudSendError =
              'Relay topic limit full (42904) on $baseUrl — switch relay in Settings';
          return _RelayPostStatus.rateLimited;
        }
        final retryAfterSec = int.tryParse(response.headers['retry-after'] ?? '') ?? 5;
        final waitMs = (retryAfterSec * 1000).clamp(1500, 6000);
        await Future.delayed(Duration(milliseconds: waitMs));
        final Future<http.Response> retryFuture = customClient != null
            ? customClient.post(url, headers: headers, body: encryptedPayload)
            : http.post(url, headers: headers, body: encryptedPayload);
        final retryRes = await retryFuture.timeout(Duration(seconds: effectiveTimeout + 2));
        if (retryRes.statusCode == 200 || retryRes.statusCode == 201) {
          lastCloudSendError = null;
          return _RelayPostStatus.ok;
        }
        if (retryRes.statusCode == 429) {
          lastCloudSendError = _isTopicLimitFull429(retryRes.body)
              ? 'Relay topic limit full (42904) on $baseUrl — switch relay in Settings'
              : 'HTTP 429 rate-limited on $baseUrl (switch relay in Settings)';
          return _RelayPostStatus.rateLimited;
        }
      }
    } catch (e) {
      lastCloudSendError = '$baseUrl: ${e.runtimeType}';
    } finally {
      customClient?.close();
    }
    return _RelayPostStatus.unreachable;
  }

  /// Transmits an E2EE encrypted packet to cloud relays with consistent failover.
  static Future<bool> sendCloudMessage(
    String relayUrl,
    String pin,
    Map<String, dynamic> packetDict, {
    http.Client Function()? httpClientFactory,
  }) async {
    try {
      final cleanPin = pin.trim();
      final payloadMap = Map<String, dynamic>.from(packetDict);
      payloadMap.putIfAbsent('client_id', () => myClientId);
      final topic = getTopicHash(cleanPin);
      final encryptedPayload = await encryptPayload(payloadMap, cleanPin);

      if (testRelayBus != null) {
        testRelayBus!.publish(topic, encryptedPayload);
        return true;
      }

      final primaryRelay = buildRelayFailoverUrls(relayUrl).first;
      final retryTargets = <String>[primaryRelay];
      if (!_isPublicNtfyRelay(primaryRelay) && primaryRelay.startsWith('https://')) {
        retryTargets.add(primaryRelay.replaceFirst('https://', 'http://'));
      }

      // Retry the configured relay (up to 2 attempts) instead of jumping to unrelated public servers
      // where remote peers in the same room are not subscribed.
      for (int attempt = 0; attempt < 2; attempt++) {
        if (attempt > 0) {
          await Future.delayed(const Duration(milliseconds: 600));
        }
        for (final baseUrl in retryTargets) {
          final status = await _postToSingleRelay(
            baseUrl,
            topic,
            encryptedPayload,
            httpClientFactory: httpClientFactory,
          );
          if (status == _RelayPostStatus.ok) {
            return true;
          }
          if (status == _RelayPostStatus.rateLimited) {
            return false;
          }
        }
      }

      return false;
    } catch (_) {
      return false;
    }
  }

  static bool _isPublicNtfyRelay(String baseUrl) {
    final lower = baseUrl.toLowerCase();
    return lower.contains('ntfy.sh') ||
        lower.contains('ntfy.de') ||
        lower.contains('ntfy.envs.net') ||
        lower.contains('ntfy.mstdn.social') ||
        lower.contains('ntfy.tchncs.de');
  }

  /// Uploads an E2EE encrypted file packet as a single ntfy attachment (up to 2 MB on public ntfy).
  /// Uses zero-Base64 `TTB1` binary encryption when `file_bytes` is provided.
  /// Returns true if uploaded in one request, or false if too large / rejected so caller can fall back to chunks.
  static Future<bool> sendCloudAttachment({
    required String relayUrl,
    required String pin,
    required Map<String, dynamic> packetDict,
    String? fileIdHint,
  }) async {
    try {
      final cleanPin = pin.trim();
      final payloadMap = Map<String, dynamic>.from(packetDict);
      payloadMap.putIfAbsent('client_id', () => myClientId);
      final topic = getTopicHash(cleanPin);

      final isBinary = payloadMap['file_bytes'] is Uint8List;
      final Uint8List encryptedBytes = isBinary
          ? await encryptBinaryFilePacket(payloadMap, cleanPin)
          : Uint8List.fromList(utf8.encode(await encryptPayload(payloadMap, cleanPin)));

      final targetBase = buildRelayFailoverUrls(relayUrl).first;
      final maxBytes = _isPublicNtfyRelay(targetBase) ? 1950 * 1024 : 14 * 1024 * 1024;
      if (encryptedBytes.length > maxBytes) {
        return false;
      }

      final attName = '${fileIdHint ?? "file_${DateTime.now().millisecondsSinceEpoch}"}.ttenc';
      if (testRelayBus != null) {
        if (isBinary) {
          testRelayBus!.publishBinaryAttachment(topic, attName, encryptedBytes);
        } else {
          testRelayBus!.publishAttachment(topic, attName, utf8.decode(encryptedBytes));
        }
        return true;
      }

      final putHeaders = <String, String>{
        'Filename': attName,
        'Title': 'ttenc',
        if (!kIsWeb) 'Connection': 'close',
      };
      final url = Uri.parse(_topicEndpoint(targetBase, topic));
      final res = await http.put(
        url,
        headers: putHeaders,
        body: encryptedBytes,
      ).timeout(const Duration(seconds: 25));

      if (res.statusCode == 200 || res.statusCode == 201) return true;
      if (res.statusCode == 429) {
        if (_isTopicLimitFull429(res.body)) {
          lastCloudSendError =
              'Relay topic limit full (42904) on $targetBase — switch relay in Settings';
          return false;
        }
        final retryAfterSec = int.tryParse(res.headers['retry-after'] ?? '') ?? 2;
        final waitMs = (retryAfterSec * 1000).clamp(500, 5000);
        await Future.delayed(Duration(milliseconds: waitMs));
        final retryRes = await http.put(
          url,
          headers: putHeaders,
          body: encryptedBytes,
        ).timeout(const Duration(seconds: 25));
        if (retryRes.statusCode == 200 || retryRes.statusCode == 201) return true;
      }
      return false;
    } catch (_) {
      return false;
    }
  }

  static void _recordSeenId(Set<String> seenIds, String msgId) {
    if (msgId.isEmpty) return;
    seenIds.add(msgId);
    while (seenIds.length > _maxSeenIds) {
      seenIds.remove(seenIds.first);
    }
  }

  static Future<Map<String, dynamic>?> _decodeRelayLine(
    String line,
    String pin,
    String myUserHandle,
    Set<String> seenIds, {
    String? localClientId,
  }) async {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return null;
    try {
      final eventJson = jsonDecode(trimmed);
      if (eventJson is Map<String, dynamic> && eventJson['event'] == 'message') {
        final msgId = (eventJson['id'] ?? '').toString();
        if (msgId.isNotEmpty && seenIds.contains(msgId)) return null;
        _recordSeenId(seenIds, msgId);

        Map<String, dynamic>? packet;
        final rawPayload = eventJson['message'];
        if (rawPayload is String && rawPayload.isNotEmpty) {
          packet = await decryptPayload(rawPayload, pin);
        }

        if (packet == null && eventJson['attachment'] is Map<String, dynamic>) {
          final attachment = eventJson['attachment'] as Map<String, dynamic>;
          final attUrl = (attachment['url'] ?? '').toString().trim();
          if (attUrl.isNotEmpty) {
            Uint8List? attBytes;
            String? attBlob;
            if (attUrl.startsWith('membin://') && testRelayBus != null) {
              attBytes = testRelayBus!.getBinaryAttachment(attUrl);
            } else if (attUrl.startsWith('mem://') && testRelayBus != null) {
              attBlob = testRelayBus!.getAttachment(attUrl);
            } else {
              try {
                final attRes = await http.get(Uri.parse(attUrl)).timeout(const Duration(seconds: 25));
                if (attRes.statusCode == 200) {
                  attBytes = attRes.bodyBytes;
                }
              } catch (_) {}
            }
            if (attBytes != null && attBytes.isNotEmpty) {
              if (_hasMagic(attBytes, _binaryEncryptedMagic)) {
                packet = await decryptBinaryFilePacket(attBytes, pin);
              } else {
                attBlob = utf8.decode(attBytes, allowMalformed: true);
              }
            }
            if (packet == null && attBlob != null && attBlob.isNotEmpty) {
              packet = await decryptPayload(attBlob, pin);
            }
          }
        }

        if (packet != null) {
          if (eventJson['time'] is int) {
            packet['_relay_time'] = eventJson['time'];
          }
          final packetClientId = (packet['client_id'] ?? '').toString();
          final sender = (packet['sender'] ?? 'Peer').toString();
          final effectiveClientId = localClientId ?? myClientId;
          if (packetClientId.isNotEmpty) {
            if (packetClientId != effectiveClientId) return packet;
          } else if (sender != myUserHandle) {
            return packet;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  /// Streams & polls relays for incoming messages using the shared failover list.
  static Stream<Map<String, dynamic>> listenCloudMessages(
    String relayUrl,
    String pin,
    String myUserHandle, {
    String? localClientId,
    String? sinceOverride,
    http.Client Function()? httpClientFactory,
  }) {
    final topic = getTopicHash(pin);
    final seenIds = <String>{};
    bool cancelled = false;
    http.Client? activeHttpClient;
    StreamSubscription<Map<String, dynamic>>? busSub;
    Timer? catchUpPollTimer;

    late final StreamController<Map<String, dynamic>> controller;
    controller = StreamController<Map<String, dynamic>>(
      onListen: () async {
        final bus = testRelayBus;
        if (bus != null) {
          Future<void> chain = Future.value();
          void enqueueEvent(Map<String, dynamic> event) {
            chain = chain.then((_) async {
              if (cancelled || controller.isClosed) return;
              final packet = await _decodeRelayLine(
                jsonEncode(event),
                pin,
                myUserHandle,
                seenIds,
                localClientId: localClientId,
              );
              if (packet != null && !cancelled && !controller.isClosed) {
                controller.add(packet);
              }
            });
          }

          for (final backlogEvent in bus.poll(topic)) {
            enqueueEvent(backlogEvent);
          }
          busSub = bus.stream(topic).listen(
            enqueueEvent,
            onDone: () {
              if (!controller.isClosed) controller.close();
            },
          );
          return;
        }

        final configuredSince = normalizeHistorySince(sinceOverride ?? await loadHistorySince());
        if (cancelled || controller.isClosed) return;

        final primaryRelay = buildRelayFailoverUrls(relayUrl).first;
        final endpoint = _topicEndpoint(primaryRelay, topic);
        final int sessionStartUnix = (DateTime.now().millisecondsSinceEpoch ~/ 1000) - 5;
        DateTime lastStreamActivityAt = DateTime.fromMillisecondsSinceEpoch(0);
        bool streamOpen = false;
        bool pollInFlight = false;
        bool initialHistoryRequested = false;

        String reconnectSinceParam() {
          if (!initialHistoryRequested) {
            return configuredSince;
          }
          final twoMinAgo = (DateTime.now().millisecondsSinceEpoch ~/ 1000) - 120;
          final floorUnix = sessionStartUnix > twoMinAgo ? sessionStartUnix : twoMinAgo;
          return '$floorUnix';
        }

        Future<void> runCatchUpPoll() async {
          if (cancelled || controller.isClosed || pollInFlight) return;
          // Only poll when stream isn't open or missed an ~45s ntfy keepalive (saves 60-req burst quota).
          if (streamOpen && DateTime.now().difference(lastStreamActivityAt).inSeconds < 50) return;
          pollInFlight = true;
          try {
            final sinceParam = reconnectSinceParam();
            final pollUrl = "$endpoint/json?poll=1&since=$sinceParam";
            final authHeaders = await _relayAuthHeadersForUrl(primaryRelay);
            final pollClient = httpClientFactory?.call();
            try {
              final Future<http.Response> getFuture = pollClient != null
                  ? pollClient.get(Uri.parse(pollUrl), headers: authHeaders)
                  : http.get(Uri.parse(pollUrl), headers: authHeaders);
              final res = await getFuture.timeout(
                Duration(seconds: pollClient != null ? 20 : 6),
              );
              if (res.statusCode == 200 && !cancelled) {
                initialHistoryRequested = true;
                for (final line in res.body.split('\n')) {
                  if (cancelled || controller.isClosed) break;
                  final packet = await _decodeRelayLine(
                    line,
                    pin,
                    myUserHandle,
                    seenIds,
                    localClientId: localClientId,
                  );
                  if (packet != null && !cancelled && !controller.isClosed) {
                    controller.add(packet);
                  }
                }
              }
            } finally {
              pollClient?.close();
            }
          } catch (_) {
          } finally {
            pollInFlight = false;
          }
        }

        // Watchdog timer: only polls if the open stream failed or missed a keepalive.
        catchUpPollTimer = Timer.periodic(const Duration(seconds: 15), (_) {
          unawaited(runCatchUpPoll());
        });

        while (!cancelled && !controller.isClosed) {
          final client = httpClientFactory?.call() ?? http.Client();
          activeHttpClient = client;
          try {
            final sinceParam = reconnectSinceParam();
            final streamUrl = "$endpoint/json?since=$sinceParam";
            final authHeaders = await _relayAuthHeadersForUrl(primaryRelay);
            final request = http.Request('GET', Uri.parse(streamUrl));
            request.headers.addAll(authHeaders);
            final response = await client.send(request).timeout(
              Duration(seconds: httpClientFactory != null ? 20 : 10),
            );

            if (response.statusCode == 200 && !cancelled) {
              initialHistoryRequested = true;
              streamOpen = true;
              lastStreamActivityAt = DateTime.now();
              final stream = response.stream
                  .transform(utf8.decoder)
                  .transform(const LineSplitter())
                  .timeout(const Duration(seconds: 75));
              await for (final line in stream) {
                if (cancelled || controller.isClosed) break;
                lastStreamActivityAt = DateTime.now();
                final packet = await _decodeRelayLine(
                  line,
                  pin,
                  myUserHandle,
                  seenIds,
                  localClientId: localClientId,
                );
                if (packet != null && !cancelled && !controller.isClosed) {
                  controller.add(packet);
                }
              }
            } else {
              streamOpen = false;
              if (response.statusCode == 429) {
                await Future.delayed(const Duration(seconds: 8));
              } else {
                await runCatchUpPoll();
              }
            }
          } catch (_) {
            streamOpen = false;
            await runCatchUpPoll();
          } finally {
            streamOpen = false;
            client.close();
            if (identical(activeHttpClient, client)) {
              activeHttpClient = null;
            }
          }

          if (!cancelled) {
            await Future.delayed(const Duration(milliseconds: 1500));
          }
        }
      },
      onCancel: () async {
        cancelled = true;
        catchUpPollTimer?.cancel();
        catchUpPollTimer = null;
        activeHttpClient?.close();
        activeHttpClient = null;
        await busSub?.cancel();
        busSub = null;
      },
    );

    return controller.stream;
  }

  /// Creates a lightweight P2P file offer signal packet for HTTP meta stream.
  static Map<String, dynamic> buildFileOfferPacket({
    required String sender,
    required String fileName,
    required int fileSize,
    required String fileId,
    required List<String> p2pCandidates,
  }) {
    return {
      "type": "file_offer",
      "sender": sender,
      "file_id": fileId,
      "file_name": sanitizeFileName(fileName),
      "file_size": fileSize,
      "p2p_candidates": p2pCandidates,
      "timestamp": DateTime.now().millisecondsSinceEpoch,
    };
  }

  /// Creates a lightweight P2P file accept signal packet for HTTP meta stream.
  static Map<String, dynamic> buildFileAcceptPacket({
    required String sender,
    required String fileId,
    required List<String> receiverCandidates,
  }) {
    return {
      "type": "file_accept",
      "sender": sender,
      "file_id": fileId,
      "p2p_candidates": receiverCandidates,
      "timestamp": DateTime.now().millisecondsSinceEpoch,
    };
  }

  /// Transmits large files in chunked E2EE slices (via direct P2P sender if connected, else pinned relay).
  /// Returns true if all chunks succeeded, or false if any chunk failed after retries.
  static Future<bool> sendLargeFileChunks({
    required String relayUrl,
    required String pin,
    required String sender,
    required String fileName,
    required String base64Data,
    required Function(double progress, int current, int total) onProgress,
    Future<bool> Function(Map<String, dynamic> packet)? directSender,
    Future<bool> Function(Map<String, dynamic> packet)? Function()? directSenderProvider,
    String? fileIdOverride,
    int directChunkSize = 16384,
    int cloudChunkSize = 2200,
    void Function(int chunkIdx, Map<String, dynamic> packet)? onChunkBuilt,
  }) async {
    final fileId = fileIdOverride ?? "file_${DateTime.now().millisecondsSinceEpoch}";
    final safeName = sanitizeFileName(fileName);
    final initialDirect = directSenderProvider?.call() ?? directSender;
    // Direct P2P (LAN TCP / WebRTC) supports 16 KB chunks; inline ntfy must stay < 4096 bytes.
    final chunkSize = initialDirect != null ? directChunkSize : cloudChunkSize;
    final totalChunks = base64Data.isEmpty ? 1 : (base64Data.length / chunkSize).ceil();

    final cleanPin = pin.trim();
    final topic = getTopicHash(cleanPin);
    String? pinnedRelay;

    for (int i = 0; i < totalChunks; i++) {
      final start = i * chunkSize;
      final end = (start + chunkSize < base64Data.length) ? start + chunkSize : base64Data.length;
      final chunkData = base64Data.substring(start, end);

      final chunkPacket = {
        "type": "file_chunk",
        "msg_id": "${fileId}_chunk_$i",
        "sender": sender,
        "file_id": fileId,
        "file_name": safeName,
        "chunk_idx": i,
        "total_chunks": totalChunks,
        "chunk_data": chunkData,
        "client_id": myClientId,
      };
      onChunkBuilt?.call(i, chunkPacket);

      bool sentDirect = false;
      final activeDirect = directSenderProvider?.call() ?? directSender;
      if (activeDirect != null) {
        sentDirect = await activeDirect(chunkPacket);
      }

      if (sentDirect) {
        // Yield briefly on direct P2P so UI progress updates smoothly without blocking.
        if (i % 4 == 0) {
          await Future.delayed(const Duration(milliseconds: 2));
        }
      } else {
        bool sentCloud = false;
        if (testRelayBus != null) {
          sentCloud = await sendCloudMessage(relayUrl, pin, chunkPacket);
        } else {
          final encryptedPayload = await encryptPayload(chunkPacket, cleanPin);
          pinnedRelay ??= buildRelayFailoverUrls(relayUrl).first;

          // Retry on the SAME pinned relay so chunks never split-brain onto another relay
          // that the receiver isn't listening to.
          const retryDelaysMs = [0, 800, 2000, 4000];
          for (int attempt = 0; attempt < retryDelaysMs.length; attempt++) {
            if (retryDelaysMs[attempt] > 0) {
              await Future.delayed(Duration(milliseconds: retryDelaysMs[attempt]));
            }
            sentCloud = (await _postToSingleRelay(pinnedRelay, topic, encryptedPayload)) == _RelayPostStatus.ok;
            if (sentCloud) break;
          }

          // Only if chunk 0 failed completely on the primary relay, switch pinnedRelay once.
          if (!sentCloud && i == 0) {
            for (final candidate in buildRelayFailoverUrls(relayUrl).skip(1)) {
              sentCloud = (await _postToSingleRelay(candidate, topic, encryptedPayload)) == _RelayPostStatus.ok;
              if (sentCloud) {
                pinnedRelay = candidate;
                break;
              }
            }
          }
        }
        if (!sentCloud) {
          return false;
        }
        await Future.delayed(const Duration(milliseconds: 160));
      }
      onProgress((i + 1) / totalChunks, i + 1, totalChunks);
    }
    return true;
  }

  /// Streams raw `Uint8List` binary chunks over a direct P2P channel (WebRTC / LAN TCP) with zero Base64.
  static Future<bool> sendDirectBinaryFileChunks({
    required String sender,
    required String fileName,
    required Uint8List fileBytes,
    required Future<bool> Function(Map<String, dynamic> packet) directSender,
    required Function(double progress, int current, int total) onProgress,
    String? fileIdOverride,
    String? clientIdOverride,
    int chunkSize = 16384,
    void Function(int chunkIdx, Map<String, dynamic> packet)? onChunkBuilt,
  }) async {
    final fileId = fileIdOverride ?? "file_${DateTime.now().millisecondsSinceEpoch}";
    final safeName = sanitizeFileName(fileName);
    final totalChunks = fileBytes.isEmpty ? 1 : (fileBytes.length / chunkSize).ceil();

    for (int i = 0; i < totalChunks; i++) {
      final start = i * chunkSize;
      final end = (start + chunkSize < fileBytes.length) ? start + chunkSize : fileBytes.length;
      final slice = Uint8List.sublistView(fileBytes, start, end);

      final chunkPacket = {
        "type": "file_chunk",
        "msg_id": "${fileId}_chunk_$i",
        "sender": sender,
        "file_id": fileId,
        "file_name": safeName,
        "chunk_idx": i,
        "total_chunks": totalChunks,
        "file_bytes": slice,
        "client_id": clientIdOverride ?? myClientId,
      };
      onChunkBuilt?.call(i, chunkPacket);

      final ok = await directSender(chunkPacket);
      if (!ok) return false;

      if (i % 4 == 0) {
        await Future.delayed(const Duration(milliseconds: 2));
      }
      onProgress((i + 1) / totalChunks, i + 1, totalChunks);
    }
    return true;
  }

  /// Opens the platform file explorer / file manager to reveal the given file path.
  static Future<bool> openFileInExplorer(String filePath) {
    return openFileInExplorerImpl(filePath);
  }

  /// Saves received raw file bytes safely to Downloads/TextTalk using a sanitized filename.
  static Future<String> saveReceivedFileBytes(String fileName, Uint8List bytes) async {
    try {
      final safeName = sanitizeFileName(fileName);
      return await saveFileBytesImpl(safeName, bytes);
    } catch (_) {
      return "";
    }
  }

  /// Saves received Base64 file data safely to Downloads/TextTalk using a sanitized filename.
  static Future<String> saveReceivedFile(String fileName, String base64Data) async {
    try {
      return await saveReceivedFileBytes(fileName, base64Decode(base64Data));
    } catch (_) {
      return "";
    }
  }

  static Future<Map<String, String>> loadUserConfig() async {
    final prefs = await SharedPreferences.getInstance();
    final handle = prefs.getString(keyHandle) ?? "User";
    final savedKey = prefs.getString(keyPin) ?? "";
    final parts = splitRoomKey(savedKey);
    return {
      "handle": handle,
      "user_name": handle,
      "pin": parts.pin,
      "room_name": parts.roomName,
      "room_pin": savedKey,
    };
  }

  static Future<void> saveUserConfig(String handle, String pin) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(keyHandle, handle);
    await prefs.setString(keyPin, pin.trim());
  }

  static Future<List<Map<String, String>>> loadRecentPeers() async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList(keyRecentPeers) ?? [];
    final cleanList = list.where((p) => p.trim().isNotEmpty).toList();
    if (cleanList.length != list.length) {
      await prefs.setStringList(keyRecentPeers, cleanList);
    }
    return cleanList.map((rawKey) {
      final parts = splitRoomKey(rawKey);
      return {
        "pin": parts.pin,
        "room_name": parts.roomName,
        "room_pin": rawKey,
        "alias": parts.roomName.isNotEmpty ? "${parts.roomName} (${parts.pin})" : "Room $rawKey",
        "last_seen": "Saved Session",
      };
    }).toList();
  }

  static Future<void> saveRecentPeer(String pin) async {
    final cleanPin = pin.trim();
    if (cleanPin.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList(keyRecentPeers) ?? [];
    list.removeWhere((p) => p.trim() == cleanPin || p.trim().isEmpty);
    list.insert(0, cleanPin);
    if (list.length > 10) list.removeRange(10, list.length);
    await prefs.setStringList(keyRecentPeers, list);
  }

  static Future<void> deleteRecentPeer(String pin) async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList(keyRecentPeers) ?? [];
    final target = pin.trim();
    list.removeWhere((p) => p.trim() == target || p.trim().isEmpty);
    await prefs.setStringList(keyRecentPeers, list);
    if (target.isNotEmpty) {
      final topic = getTopicHash(target);
      await prefs.remove('$_keyRoomOnionSeedPrefix$topic');
      await prefs.remove('$_keyRoomOnionPrivPrefix$topic');
      await prefs.remove('$_keyRoomTransportPrefix$topic');
      await prefs.remove('$_keyRoomPreviewPrefix$topic');
    }
  }

  /// Encodes all room parameters (name, secret, transport mode, optional .onion, relay, trackers)
  /// into a single opaque, non-human-readable `tt1:...` invite token.
  static String encodeInviteToken(
    String roomKey, {
    RoomTransportMode? mode,
    String? onionEndpoint,
    String? relayUrl,
    List<String>? trackers,
  }) {
    final cleanKey = roomKey.trim();
    final parts = splitRoomKey(cleanKey);
    final parsedOnion =
        onionEndpoint == null ? null : parseOnionEndpoint(onionEndpoint);
    final payload = <String, dynamic>{
      'v': 1,
      'k': cleanKey,
      if (parts.roomName.isNotEmpty) 'n': parts.roomName,
      if (mode != null) 'm': mode.wireValue,
      if (parsedOnion != null) 'o': '${parsedOnion.host}:${parsedOnion.port}',
      if (relayUrl != null &&
          relayUrl.trim().isNotEmpty &&
          relayUrl.trim() != defaultRelay)
        'r': relayUrl.trim(),
      if (trackers != null && trackers.isNotEmpty) 't': trackers,
    };
    final b64 = base64UrlEncode(utf8.encode(jsonEncode(payload))).replaceAll('=', '');
    return 'tt1:$b64';
  }

  /// Decodes a unified `tt1:...` invite token (or `texttalk://join/<token>` or legacy `magnet:?...`).
  static ({
    String roomKey,
    String roomName,
    String pin,
    RoomTransportMode? mode,
    List<String> trackers,
    String? onionEndpoint,
    String? relayUrl,
  })?
      decodeInviteToken(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    final tokenMatch = RegExp(r'(?:texttalk://join/)?(tt1:[A-Za-z0-9_-]+)').firstMatch(trimmed);
    if (tokenMatch != null) {
      try {
        var encoded = tokenMatch.group(1)!.substring(4);
        final mod = encoded.length % 4;
        if (mod != 0) {
          encoded = encoded.padRight(encoded.length + (4 - mod), '=');
        }
        final decoded = jsonDecode(utf8.decode(base64Url.decode(encoded)));
        if (decoded is! Map<String, dynamic>) return null;
        final roomKey = (decoded['k'] ?? '').toString().trim();
        if (roomKey.isEmpty) return null;
        final parts = splitRoomKey(roomKey);
        final roomName = (decoded['n'] ?? '').toString().trim();
        final mode = RoomTransportModeX.fromWire(decoded['m']?.toString());
        final rawOnion = (decoded['o'] ?? '').toString().trim();
        final parsedOnion = rawOnion.isEmpty ? null : parseOnionEndpoint(rawOnion);
        final relayUrl = (decoded['r'] ?? '').toString().trim();
        final trackers = (decoded['t'] is List)
            ? (decoded['t'] as List)
                .map((e) => e.toString().trim())
                .where((e) => e.startsWith('wss://') || e.startsWith('ws://'))
                .toList()
            : const <String>[];
        return (
          roomKey: roomKey,
          roomName: roomName.isNotEmpty
              ? roomName
              : (parts.roomName.isNotEmpty ? parts.roomName : roomKey),
          pin: parts.pin,
          mode: mode,
          trackers: trackers,
          onionEndpoint:
              parsedOnion == null ? null : '${parsedOnion.host}:${parsedOnion.port}',
          relayUrl: relayUrl.isEmpty ? null : relayUrl,
        );
      } catch (_) {
        return null;
      }
    }

    final magnet = parseMagnetUri(trimmed);
    if (magnet != null) {
      return (
        roomKey: magnet.roomKey,
        roomName: magnet.roomName,
        pin: magnet.pin,
        mode: magnet.onionEndpoint != null ? RoomTransportMode.onion : null,
        trackers: magnet.trackers,
        onionEndpoint: magnet.onionEndpoint,
        relayUrl: null,
      );
    }
    return null;
  }

  /// Formats a chat message timestamp in local time:
  /// - Same calendar day -> time only (e.g. `8:23 AM`)
  /// - Yesterday or earlier this year -> date and time (e.g. `Dec 22, 8:23 AM`)
  /// - Previous year -> date with year and time (e.g. `Dec 22, 2025, 8:23 AM`)
  static String formatMessageTimestamp(DateTime timestamp, {DateTime? now}) {
    final localTs = timestamp.toLocal();
    final localNow = (now ?? DateTime.now()).toLocal();

    final period = localTs.hour >= 12 ? 'PM' : 'AM';
    final hour12 = localTs.hour % 12 == 0 ? 12 : localTs.hour % 12;
    final minute = localTs.minute.toString().padLeft(2, '0');
    final timePart = '$hour12:$minute $period';

    final isToday = localTs.year == localNow.year &&
        localTs.month == localNow.month &&
        localTs.day == localNow.day;
    if (isToday) {
      return timePart;
    }

    const months = [
      'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
      'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
    ];
    final monthLabel = months[localTs.month - 1];
    if (localTs.year == localNow.year) {
      return '$monthLabel ${localTs.day}, $timePart';
    }
    return '$monthLabel ${localTs.day}, ${localTs.year}, $timePart';
  }

  /// Extracts a local [DateTime] from a packet's `timestamp` or relay metadata.
  static DateTime extractPacketTimestamp(Map<String, dynamic> packet) {
    final rawTs = packet['timestamp'];
    final intTs = rawTs is int ? rawTs : int.tryParse(rawTs?.toString() ?? '');
    if (intTs != null && intTs > 1000000000000) {
      return DateTime.fromMillisecondsSinceEpoch(intTs).toLocal();
    }
    if (intTs != null && intTs > 1000000000) {
      return DateTime.fromMillisecondsSinceEpoch(intTs * 1000).toLocal();
    }
    final relayTime = packet['_relay_time'];
    final intRelay =
        relayTime is int ? relayTime : int.tryParse(relayTime?.toString() ?? '');
    if (intRelay != null && intRelay > 1000000000) {
      return DateTime.fromMillisecondsSinceEpoch(intRelay * 1000).toLocal();
    }
    return DateTime.now();
  }
}
