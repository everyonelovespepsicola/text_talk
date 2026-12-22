import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:crypto/crypto.dart' hide Hmac;
import 'package:cryptography/cryptography.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vibration/vibration.dart';
import 'package:audioplayers/audioplayers.dart';
import 'platform_io.dart';

enum NetworkEnvironment {
  cloudHttp,
  dnsStealth,
  localWifi,
}

/// Optional in-memory relay bus used by internal test harnesses and unit tests.
class InMemoryRelayBus {
  final Map<String, List<Map<String, dynamic>>> _topics = {};
  final Map<String, StreamController<Map<String, dynamic>>> _controllers = {};
  int _seq = 0;

  void clear() {
    _topics.clear();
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
  static const String keyEnableWalkie = "enable_walkie_talkie";
  static const String keySelectedCityTheme = "selected_city_theme";
  static const String keyActiveRelayName = "active_relay_name";
  static const String keyActiveRelayUrl = "active_relay_url";
  static const String keyActivePublicKey = "active_public_key";
  static const String defaultRelay = "https://ntfy.sh";
  static const String defaultPublicKey = "";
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
  static final Pbkdf2 _pbkdf2 = Pbkdf2(
    macAlgorithm: Hmac.sha256(),
    iterations: 10000,
    bits: 256,
  );
  static final Map<String, SecretKey> _derivedKeyCache = {};
  static AudioPlayer? _sharedAudioPlayer;

  static final String myClientId = "c_${DateTime.now().microsecondsSinceEpoch}";

  /// Probes local network environment on launch to detect captive portals / unpaid Wi-Fi.
  static Future<NetworkEnvironment> probeNetworkEnvironment(String relayUrl) async {
    if (testRelayBus != null) {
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
    final name = prefs.getString(keyActiveRelayName) ?? "Public Relay (ntfy.sh)";
    final url = prefs.getString(keyActiveRelayUrl) ?? defaultRelay;
    final pubKey = prefs.getString(keyActivePublicKey) ?? defaultPublicKey;
    return {"name": name, "url": url, "public_key": pubKey};
  }

  static Future<void> saveActiveRelay(String name, String url, [String? pubKey]) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(keyActiveRelayName, name);
    await prefs.setString(keyActiveRelayUrl, url);
    if (pubKey != null && pubKey.isNotEmpty) {
      await prefs.setString(keyActivePublicKey, pubKey);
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
      if (relayUrl.startsWith("https://")) {
        addUnique(relayUrl.replaceFirst("https://", "http://"));
      }
    }
    addUnique("https://ntfy.sh");
    addUnique("https://ntfy.envs.net");
    addUnique("https://ntfy.mstdn.social");
    return urls;
  }

  static String _topicEndpoint(String baseRelayUrl, String topic) {
    if (baseRelayUrl.endsWith("/$topic")) return baseRelayUrl;
    return "$baseRelayUrl/$topic";
  }

  /// Transmits an E2EE encrypted packet to cloud relays with consistent failover.
  static Future<bool> sendCloudMessage(String relayUrl, String pin, Map<String, dynamic> packetDict) async {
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

      for (final baseUrl in buildRelayFailoverUrls(relayUrl)) {
        try {
          final url = Uri.parse(_topicEndpoint(baseUrl, topic));
          final response = await http.post(
            url,
            headers: {
              'Content-Type': 'text/plain',
              'Connection': 'close',
            },
            body: encryptedPayload,
          ).timeout(const Duration(seconds: 3));
          if (response.statusCode == 200 || response.statusCode == 201) return true;
          if (response.statusCode == 429) {
            final retryAfterSec = int.tryParse(response.headers['retry-after'] ?? '') ?? 2;
            final waitMs = (retryAfterSec * 1000).clamp(500, 5000);
            await Future.delayed(Duration(milliseconds: waitMs));
            final retryRes = await http.post(
              url,
              headers: {
                'Content-Type': 'text/plain',
                'Connection': 'close',
              },
              body: encryptedPayload,
            ).timeout(const Duration(seconds: 4));
            if (retryRes.statusCode == 200 || retryRes.statusCode == 201) return true;
          }
        } catch (_) {}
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

        final rawPayload = eventJson['message'];
        if (rawPayload is String && rawPayload.isNotEmpty) {
          final packet = await decryptPayload(rawPayload, pin);
          if (packet != null) {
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
  }) {
    final topic = getTopicHash(pin);
    final seenIds = <String>{};
    bool cancelled = false;
    http.Client? activeHttpClient;
    StreamSubscription<Map<String, dynamic>>? busSub;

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

        final relayCandidates = buildRelayFailoverUrls(relayUrl);
        int relayIndex = 0;

        while (!cancelled && !controller.isClosed) {
          final activeRelay = relayCandidates[relayIndex % relayCandidates.length];
          final endpoint = _topicEndpoint(activeRelay, topic);
          bool relayResponded = false;

          final client = http.Client();
          activeHttpClient = client;
          try {
            final streamUrl = "$endpoint/json?since=10m";
            final request = http.Request('GET', Uri.parse(streamUrl));
            final response = await client.send(request).timeout(const Duration(seconds: 10));

            if (response.statusCode == 200 && !cancelled) {
              relayResponded = true;
              final stream = response.stream.transform(utf8.decoder).transform(const LineSplitter());
              await for (final line in stream) {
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
          } catch (_) {
          } finally {
            client.close();
            if (identical(activeHttpClient, client)) {
              activeHttpClient = null;
            }
          }

          if (!relayResponded && !cancelled) {
            for (int offset = 0; offset < relayCandidates.length; offset++) {
              if (cancelled || controller.isClosed) break;
              final fallbackBase = relayCandidates[(relayIndex + offset) % relayCandidates.length];
              final fallbackEndpoint = _topicEndpoint(fallbackBase, topic);
              try {
                final pollUrl = "$fallbackEndpoint/json?poll=1&since=5m";
                final res = await http.get(Uri.parse(pollUrl)).timeout(const Duration(seconds: 4));
                if (res.statusCode == 200 && !cancelled) {
                  relayIndex = (relayIndex + offset) % relayCandidates.length;
                  relayResponded = true;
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
                  break;
                }
              } catch (_) {}
            }
          }

          if (!relayResponded) {
            relayIndex = (relayIndex + 1) % relayCandidates.length;
          }

          if (!cancelled) {
            await Future.delayed(const Duration(milliseconds: 1500));
          }
        }
      },
      onCancel: () async {
        cancelled = true;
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

  /// Transmits large files in chunked E2EE slices (via direct P2P sender if connected, else relay).
  /// Returns true if all chunks succeeded, or false if any chunk failed after retries.
  static Future<bool> sendLargeFileChunks({
    required String relayUrl,
    required String pin,
    required String sender,
    required String fileName,
    required String base64Data,
    required Function(double progress, int current, int total) onProgress,
    Future<bool> Function(Map<String, dynamic> packet)? directSender,
    String? fileIdOverride,
  }) async {
    final fileId = fileIdOverride ?? "file_${DateTime.now().millisecondsSinceEpoch}";
    final safeName = sanitizeFileName(fileName);
    // Keep encrypted JSON + AES-GCM Base64 below ntfy's 4096-byte inline message limit.
    const chunkSize = 2200;
    final totalChunks = base64Data.isEmpty ? 1 : (base64Data.length / chunkSize).ceil();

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
      };

      bool sentDirect = false;
      if (directSender != null) {
        sentDirect = await directSender(chunkPacket);
      }

      if (!sentDirect) {
        bool sentCloud = false;
        const retryDelaysMs = [0, 600, 1500, 3000];
        for (int attempt = 0; attempt < retryDelaysMs.length; attempt++) {
          if (retryDelaysMs[attempt] > 0) {
            await Future.delayed(Duration(milliseconds: retryDelaysMs[attempt]));
          }
          sentCloud = await sendCloudMessage(relayUrl, pin, chunkPacket);
          if (sentCloud) break;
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

  /// Opens the platform file explorer / file manager to reveal the given file path.
  static Future<bool> openFileInExplorer(String filePath) {
    return openFileInExplorerImpl(filePath);
  }

  /// Saves received file bytes safely to Downloads/TextTalk using a sanitized filename.
  static Future<String> saveReceivedFile(String fileName, String base64Data) async {
    try {
      final safeName = sanitizeFileName(fileName);
      final bytes = base64Decode(base64Data);
      return await saveFileBytesImpl(safeName, bytes);
    } catch (_) {
      return "";
    }
  }

  /// Triggers haptic vibration and audio chirp using a single reusable AudioPlayer.
  static Future<void> triggerHapticChirp() async {
    if (kIsWeb) return;
    try {
      if (await Vibration.hasVibrator()) {
        Vibration.vibrate(pattern: [0, 100, 50, 100]);
      }
      _sharedAudioPlayer ??= AudioPlayer();
      await _sharedAudioPlayer!.stop();
      await _sharedAudioPlayer!.play(AssetSource('chirp.mp3'));
    } catch (_) {}
  }

  /// Disposes cached audio resources.
  static Future<void> disposeResources() async {
    try {
      await _sharedAudioPlayer?.dispose();
      _sharedAudioPlayer = null;
    } catch (_) {}
  }

  static Future<Map<String, String>> loadUserConfig() async {
    final prefs = await SharedPreferences.getInstance();
    final handle = prefs.getString(keyHandle) ?? "User";
    final pin = prefs.getString(keyPin) ?? "";
    return {"handle": handle, "user_name": handle, "pin": pin, "room_pin": pin};
  }

  static Future<void> saveUserConfig(String handle, String pin) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(keyHandle, handle);
    await prefs.setString(keyPin, pin);
  }

  static Future<Map<String, bool>> loadFeatureToggles() async {
    final prefs = await SharedPreferences.getInstance();
    final walkie = prefs.getBool(keyEnableWalkie) ?? true;
    return {
      "enable_walkie": walkie,
    };
  }

  static Future<void> saveFeatureToggles({
    required bool enableWalkie,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(keyEnableWalkie, enableWalkie);
  }

  static Future<void> saveFeatureToggle(String key, bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(key, value);
  }

  static Future<List<Map<String, String>>> loadRecentPeers() async {
    final prefs = await SharedPreferences.getInstance();
    final list = prefs.getStringList(keyRecentPeers) ?? [];
    final cleanList = list.where((p) => p.trim().isNotEmpty).toList();
    if (cleanList.length != list.length) {
      await prefs.setStringList(keyRecentPeers, cleanList);
    }
    return cleanList
        .map((pin) => {
              "pin": pin,
              "room_pin": pin,
              "alias": "Room $pin",
              "last_seen": "Saved Session"
            })
        .toList();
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
  }
}
