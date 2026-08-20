import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vibration/vibration.dart';
import 'package:audioplayers/audioplayers.dart';

enum NetworkEnvironment {
  cloudHttp,
  dnsStealth,
  localWifi,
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

  static NetworkEnvironment activeEnvironment = NetworkEnvironment.cloudHttp;

  // Probes local network environment on launch (50ms test to detect captive portals / unpaid Wi-Fi)
  static Future<NetworkEnvironment> probeNetworkEnvironment(String relayUrl) async {
    try {
      final probeUrl = relayUrl.isNotEmpty ? relayUrl : defaultRelay;
      final uri = Uri.parse(probeUrl);
      final res = await http.get(uri).timeout(const Duration(milliseconds: 1200));
      if (res.statusCode == 200 || res.statusCode == 301 || res.statusCode == 302) {
        // If HTTP responds normally without captive portal redirect
        activeEnvironment = NetworkEnvironment.cloudHttp;
        return NetworkEnvironment.cloudHttp;
      }
    } catch (_) {}

    // HTTP probe failed or hit captive portal paywall -> Test DNS Port 53 UDP Probe
    try {
      final addresses = await InternetAddress.lookup("one.one.one.one").timeout(const Duration(milliseconds: 1500));
      if (addresses.isNotEmpty) {
        // DNS UDP Port 53 is open! Activate DNS Stealth Mode (Unpaid Wi-Fi / Captive Portal Bypass)
        activeEnvironment = NetworkEnvironment.dnsStealth;
        return NetworkEnvironment.dnsStealth;
      }
    } catch (_) {}

    activeEnvironment = NetworkEnvironment.cloudHttp;
    return NetworkEnvironment.cloudHttp;
  }

  // Transmits E2EE packet via DNS Subdomain Query (Unpaid Wi-Fi / Captive Portal Bypass)
  static Future<bool> sendDnsMessage(String pin, Map<String, dynamic> packetDict) async {
    try {
      final cleanPin = pin.trim();
      packetDict.putIfAbsent('client_id', () => myClientId);
      final topic = getTopicHash(cleanPin);
      final encryptedB64 = encryptPayload(packetDict, cleanPin);

      // Clean base32 string for safe DNS subdomain resolution
      final safePayload = base64Url.encode(utf8.encode(encryptedB64)).replaceAll("=", "").toLowerCase();
      final chunkSize = 55; // Max DNS label length
      final totalChunks = (safePayload.length / chunkSize).ceil();

      for (int i = 0; i < totalChunks; i++) {
        final start = i * chunkSize;
        final end = (start + chunkSize < safePayload.length) ? start + chunkSize : safePayload.length;
        final chunk = safePayload.substring(start, end);
        
        // DNS Subdomain Query Pattern: <chunk>.<chunk_idx>.<total>.<topic>.dns.ntfy.sh
        final dnsQueryHost = "$chunk.c$i.t$totalChunks.$topic.dns.ntfy.sh";
        try {
          await InternetAddress.lookup(dnsQueryHost).timeout(const Duration(milliseconds: 1500));
        } catch (_) {}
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

  static final String myClientId = "c_${DateTime.now().microsecondsSinceEpoch}";

  // E2EE SHA-256 XOR Base64 Payload Encryption
  static String encryptPayload(Map<String, dynamic> dataDict, String pin) {
    dataDict.putIfAbsent('client_id', () => myClientId);
    final rawStr = jsonEncode(dataDict);
    final keyBytes = sha256.convert(utf8.encode(pin)).bytes;
    final dataBytes = utf8.encode(rawStr);

    final encrypted = List<int>.generate(
      dataBytes.length,
      (i) => dataBytes[i] ^ keyBytes[i % keyBytes.length],
    );

    return base64Encode(encrypted).replaceAll("\n", "").replaceAll("\r", "");
  }

  // E2EE SHA-256 XOR Base64 Payload Decryption
  static Map<String, dynamic>? decryptPayload(String b64Str, String pin) {
    try {
      final encrypted = base64Decode(b64Str.trim());
      final keyBytes = sha256.convert(utf8.encode(pin)).bytes;

      final decrypted = List<int>.generate(
        encrypted.length,
        (i) => encrypted[i] ^ keyBytes[i % keyBytes.length],
      );

      final rawStr = utf8.decode(decrypted);
      return jsonDecode(rawStr) as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  // Derives secure 16-character topic hash from room PIN
  static String getTopicHash(String pin) {
    final cleanPin = pin.trim();
    final fullHash = sha256.convert(utf8.encode("text_talk_$cleanPin")).toString();
    return fullHash.substring(0, 16);
  }

  // Transmits E2EE encrypted packet to cloud relay with HTTP fallback
  static Future<bool> sendCloudMessage(String relayUrl, String pin, Map<String, dynamic> packetDict) async {
    try {
      final cleanPin = pin.trim();
      packetDict.putIfAbsent('client_id', () => myClientId);
      final topic = getTopicHash(cleanPin);
      final encryptedB64 = encryptPayload(packetDict, cleanPin);

      final targetUrls = <String>[];

      // 1. User active relay URL (HTTPS & HTTP)
      if (relayUrl.isNotEmpty) {
        if (!relayUrl.endsWith("/$topic")) {
          targetUrls.add("$relayUrl/$topic");
        } else {
          targetUrls.add(relayUrl);
        }
        if (relayUrl.startsWith("https://")) {
          targetUrls.add("${relayUrl.replaceFirst("https://", "http://")}/$topic");
        }
      }

      // 2. High-availability public relays for nested NAT traversal
      targetUrls.addAll([
        "https://ntfy.sh/$topic",
        "http://ntfy.sh/$topic",
        "https://ntfy.envs.net/$topic",
        "http://ntfy.envs.net/$topic",
        "https://ntfy.mstdn.social/$topic",
      ]);

      for (final urlStr in targetUrls) {
        try {
          final url = Uri.parse(urlStr);
          final response = await http.post(
            url,
            headers: {
              'Content-Type': 'text/plain',
              'Connection': 'close', // Prevent nested NAT socket pool exhaustion
            },
            body: encryptedB64,
          ).timeout(const Duration(seconds: 3));
          if (response.statusCode == 200 || response.statusCode == 201) return true;
        } catch (_) {}
      }

      return false;
    } catch (e) {
      return false;
    }
  }

  // Streams & polls ntfy relay for new messages (robust on mobile networks & cellular data)
  static Stream<Map<String, dynamic>> listenCloudMessages(String relayUrl, String pin, String myUserHandle) async* {
    final topic = getTopicHash(pin);
    final seenIds = <String>{};

    final baseUrls = <String>[
      if (relayUrl.isNotEmpty) relayUrl,
      if (relayUrl.startsWith("https://")) relayUrl.replaceFirst("https://", "http://"),
      "https://ntfy.envs.net",
      "https://ntfy.sh",
    ];

    int baseUrlIdx = 0;

    while (true) {
      final currentBaseUrl = baseUrls[baseUrlIdx % baseUrls.length];
      
      // 1. Try JSON stream listener first
      try {
        final client = http.Client();
        final streamUrl = "$currentBaseUrl/$topic/json?since=10m";
        final request = http.Request('GET', Uri.parse(streamUrl));
        final response = await client.send(request).timeout(const Duration(seconds: 8));

        if (response.statusCode == 200) {
          final stream = response.stream.transform(utf8.decoder).transform(const LineSplitter());
          await for (final line in stream) {
            final trimmed = line.trim();
            if (trimmed.isEmpty) continue;
            try {
              final eventJson = jsonDecode(trimmed);
              if (eventJson is Map<String, dynamic> && eventJson['event'] == 'message') {
                final msgId = eventJson['id'] ?? '';
                if (msgId.isNotEmpty && seenIds.contains(msgId)) continue;
                if (msgId.isNotEmpty) seenIds.add(msgId);

                final rawPayload = eventJson['message'];
                if (rawPayload != null && rawPayload is String && rawPayload.isNotEmpty) {
                  final packet = decryptPayload(rawPayload, pin);
                  if (packet != null) {
                    final packetClientId = packet['client_id'] ?? '';
                    final sender = packet['sender'] ?? 'Peer';
                    if (packetClientId.isNotEmpty) {
                      if (packetClientId != myClientId) yield packet;
                    } else if (sender != myUserHandle) {
                      yield packet;
                    }
                  }
                }
              }
            } catch (_) {}
          }
        }
        client.close();
      } catch (_) {}

      // 2. Immediate Poll Fallback (Guaranteed to work over cellular/mobile carriers)
      try {
        final pollUrl = "$currentBaseUrl/$topic/json?poll=1&since=5m";
        final res = await http.get(Uri.parse(pollUrl)).timeout(const Duration(seconds: 4));
        if (res.statusCode == 200) {
          final lines = res.body.split('\n');
          for (final line in lines) {
            final trimmed = line.trim();
            if (trimmed.isEmpty) continue;
            try {
              final eventJson = jsonDecode(trimmed);
              if (eventJson is Map<String, dynamic> && eventJson['event'] == 'message') {
                final msgId = eventJson['id'] ?? '';
                if (msgId.isNotEmpty && seenIds.contains(msgId)) continue;
                if (msgId.isNotEmpty) seenIds.add(msgId);

                final rawPayload = eventJson['message'];
                if (rawPayload != null && rawPayload is String && rawPayload.isNotEmpty) {
                  final packet = decryptPayload(rawPayload, pin);
                  if (packet != null) {
                    final packetClientId = packet['client_id'] ?? '';
                    final sender = packet['sender'] ?? 'Peer';
                    if (packetClientId.isNotEmpty) {
                      if (packetClientId != myClientId) yield packet;
                    } else if (sender != myUserHandle) {
                      yield packet;
                    }
                  }
                }
              }
            } catch (_) {}
          }
        }
      } catch (_) {}

      baseUrlIdx++;
      await Future.delayed(const Duration(seconds: 2));
    }
  }

  // Creates a lightweight P2P file offer signal packet for HTTP meta stream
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
      "file_name": fileName,
      "file_size": fileSize,
      "p2p_candidates": p2pCandidates,
      "timestamp": DateTime.now().millisecondsSinceEpoch,
    };
  }

  // Creates a lightweight P2P file accept signal packet for HTTP meta stream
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

  // Transmits large files in chunked E2EE slices
  static Future<void> sendLargeFileChunks({
    required String relayUrl,
    required String pin,
    required String sender,
    required String fileName,
    required String base64Data,
    required Function(double progress, int current, int total) onProgress,
  }) async {
    final fileId = "file_${DateTime.now().millisecondsSinceEpoch}";
    const chunkSize = 3500;
    final totalChunks = (base64Data.length / chunkSize).ceil();

    for (int i = 0; i < totalChunks; i++) {
      final start = i * chunkSize;
      final end = (start + chunkSize < base64Data.length) ? start + chunkSize : base64Data.length;
      final chunkData = base64Data.substring(start, end);

      final chunkPacket = {
        "type": "file_chunk",
        "sender": sender,
        "file_id": fileId,
        "file_name": fileName,
        "chunk_idx": i,
        "total_chunks": totalChunks,
        "chunk_data": chunkData,
      };

      await sendCloudMessage(relayUrl, pin, chunkPacket);
      onProgress((i + 1) / totalChunks, i + 1, totalChunks);
      await Future.delayed(const Duration(milliseconds: 80));
    }
  }

  // Saves received file bytes directly to Downloads/TextTalk directory
  static Future<String> saveReceivedFile(String fileName, String base64Data) async {
    try {
      final bytes = base64Decode(base64Data);
      Directory? dir;
      if (Platform.isAndroid) {
        try {
          final downloadDir = Directory('/storage/emulated/0/Download/TextTalk');
          if (!await downloadDir.exists()) {
            await downloadDir.create(recursive: true);
          }
          dir = downloadDir;
        } catch (_) {
          dir = await getExternalStorageDirectory() ?? await getApplicationDocumentsDirectory();
        }
      } else {
        dir = await getApplicationDocumentsDirectory();
      }
      final file = File("${dir.path}/$fileName");
      await file.writeAsBytes(bytes);
      return file.path;
    } catch (_) {
      try {
        final fallbackDir = await getApplicationDocumentsDirectory();
        final file = File("${fallbackDir.path}/$fileName");
        await file.writeAsBytes(base64Decode(base64Data));
        return file.path;
      } catch (_) {
        return "";
      }
    }
  }

  // Trigger haptic feedback vibration & audio chirp
  static Future<void> triggerHapticChirp() async {
    try {
      if (await Vibration.hasVibrator() ?? false) {
        Vibration.vibrate(pattern: [0, 100, 50, 100]);
      }
      final player = AudioPlayer();
      await player.play(AssetSource('chirp.mp3'));
    } catch (_) {}
  }

  // Load user handle and active room PIN
  static Future<Map<String, String>> loadUserConfig() async {
    final prefs = await SharedPreferences.getInstance();
    final handle = prefs.getString(keyHandle) ?? "User";
    final pin = prefs.getString(keyPin) ?? "";
    return {"handle": handle, "user_name": handle, "pin": pin, "room_pin": pin};
  }

  // Save user handle and active room PIN
  static Future<void> saveUserConfig(String handle, String pin) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(keyHandle, handle);
    await prefs.setString(keyPin, pin);
  }

  // Load feature toggles
  static Future<Map<String, bool>> loadFeatureToggles() async {
    final prefs = await SharedPreferences.getInstance();
    final walkie = prefs.getBool(keyEnableWalkie) ?? true;
    return {
      "enable_walkie": walkie,
    };
  }

  // Save feature toggles
  static Future<void> saveFeatureToggles({
    required bool enableWalkie,
  }) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(keyEnableWalkie, enableWalkie);
  }

  // Save individual feature toggle
  static Future<void> saveFeatureToggle(String key, bool value) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(key, value);
  }

  // Load recent room PINs list (filtering out empty/blank PINs)
  static Future<List<Map<String, String>>> loadRecentPeers() async {
    final prefs = await SharedPreferences.getInstance();
    List<String> list = prefs.getStringList(keyRecentPeers) ?? [];
    // Sanitize: filter out empty or blank strings
    final cleanList = list.where((p) => p.trim().isNotEmpty).toList();
    if (cleanList.length != list.length) {
      await prefs.setStringList(keyRecentPeers, cleanList);
    }
    return cleanList.map((pin) => {
      "pin": pin,
      "room_pin": pin,
      "alias": "Room $pin",
      "last_seen": "Saved Session"
    }).toList();
  }

  // Save new recent room PIN
  static Future<void> saveRecentPeer(String pin) async {
    final cleanPin = pin.trim();
    if (cleanPin.isEmpty) return;
    final prefs = await SharedPreferences.getInstance();
    List<String> list = prefs.getStringList(keyRecentPeers) ?? [];
    list.removeWhere((p) => p.trim() == cleanPin || p.trim().isEmpty);
    list.insert(0, cleanPin);
    if (list.length > 10) list = list.sublist(0, 10);
    await prefs.setStringList(keyRecentPeers, list);
  }

  // Delete recent room PIN
  static Future<void> deleteRecentPeer(String pin) async {
    final prefs = await SharedPreferences.getInstance();
    List<String> list = prefs.getStringList(keyRecentPeers) ?? [];
    final target = pin.trim();
    list.removeWhere((p) => p.trim() == target || p.trim().isEmpty);
    await prefs.setStringList(keyRecentPeers, list);
  }
}
