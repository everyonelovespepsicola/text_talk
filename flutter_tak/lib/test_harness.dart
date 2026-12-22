import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'chat_logic.dart';
import 'p2p_socket_engine.dart';
import 'platform_io.dart';

const bool kTextTalkTestMode = bool.fromEnvironment('TEXTTALK_TEST_MODE', defaultValue: false);
const bool kTextTalkAutoTest = bool.fromEnvironment('TEXTTALK_AUTO_TEST', defaultValue: false);
const String kTextTalkReportPath = String.fromEnvironment('TEXTTALK_REPORT_PATH', defaultValue: '');

class TestCaseResult {
  final String name;
  final bool passed;
  final int durationMs;
  final String details;

  const TestCaseResult({
    required this.name,
    required this.passed,
    required this.durationMs,
    required this.details,
  });

  String toReportLine() =>
      "${passed ? 'PASS' : 'FAIL'} | $name (${durationMs}ms) | $details";
}

class TestHarnessSuite {
  /// Runs inside-the-app integration & security checks and returns structured results.
  static Future<List<TestCaseResult>> runAll() async {
    final results = <TestCaseResult>[];
    results.add(await _runCase('aes_gcm_roundtrip_and_tamper', _testAesGcm));
    results.add(await _runCase('filename_sanitization', _testFilenameSanitization));
    results.add(await _runCase('relay_failover_consistency', _testRelayFailover));
    results.add(await _runCase('in_memory_relay_two_peer_exchange', _testInMemoryRelay));
    results.add(await _runCase('loopback_p2p_tcp_socket_handshake', _testLoopbackTcpP2p));
    results.add(await _runCase('chunked_file_transfer_reassembly', _testChunkedFileTransfer));
    results.add(await _runCase('cloud_attachment_single_request_roundtrip', _testCloudAttachmentRoundtrip));
    results.add(await _runCase('binary_cloud_attachment_zero_base64_roundtrip', _testBinaryCloudAttachment));
    return results;
  }

  static Future<TestCaseResult> _runCase(
    String name,
    Future<String> Function() fn,
  ) async {
    final sw = Stopwatch()..start();
    try {
      final details = await fn();
      sw.stop();
      return TestCaseResult(
        name: name,
        passed: true,
        durationMs: sw.elapsedMilliseconds,
        details: details,
      );
    } catch (e) {
      sw.stop();
      return TestCaseResult(
        name: name,
        passed: false,
        durationMs: sw.elapsedMilliseconds,
        details: e.toString(),
      );
    }
  }

  static Future<String> _testAesGcm() async {
    const pin = '324842';
    final original = {'type': 'text', 'sender': 'Alice', 'text': 'Secret E2EE payload'};
    final encrypted = await ChatLogic.encryptPayload(original, pin);
    if (!encrypted.startsWith('v2:')) {
      throw StateError('Expected v2 AES-GCM ciphertext prefix, got: $encrypted');
    }

    final decrypted = await ChatLogic.decryptPayload(encrypted, pin);
    if (decrypted == null || decrypted['text'] != 'Secret E2EE payload') {
      throw StateError('Failed to decrypt valid v2 payload');
    }

    final wrongPin = await ChatLogic.decryptPayload(encrypted, '000000');
    if (wrongPin != null) {
      throw StateError('Wrong PIN unexpectedly decrypted payload');
    }

    final rawBytes = base64Decode(encrypted.substring(3));
    rawBytes[rawBytes.length - 1] ^= 0xFF;
    final tampered = 'v2:${base64Encode(rawBytes)}';
    final tamperedResult = await ChatLogic.decryptPayload(tampered, pin);
    if (tamperedResult != null) {
      throw StateError('Tampered GCM ciphertext was not rejected');
    }

    return 'Verified v2 AES-256-GCM encryption, wrong-PIN rejection, and tamper rejection';
  }

  static Future<String> _testFilenameSanitization() async {
    final cases = <String, String>{
      '../../etc/passwd': 'passwd',
      r'..\evil\payload.exe': 'payload.exe',
      '..': 'attachment.dat',
      '.': 'attachment.dat',
      '   ': 'attachment.dat',
      'notes_final.pdf': 'notes_final.pdf',
    };
    for (final entry in cases.entries) {
      final actual = ChatLogic.sanitizeFileName(entry.key);
      if (actual != entry.value) {
        throw StateError('Expected "${entry.value}" for "${entry.key}", got "$actual"');
      }
    }
    return 'Sanitized ${cases.length} filename patterns safely';
  }

  static Future<String> _testRelayFailover() async {
    final urls = ChatLogic.buildRelayFailoverUrls('https://custom.relay.test/');
    if (urls.first != 'https://custom.relay.test') {
      throw StateError('Primary URL missing or not normalized: ${urls.first}');
    }
    if (!urls.contains('http://custom.relay.test') ||
        !urls.contains('https://ntfy.sh') ||
        !urls.contains('https://ntfy.envs.net') ||
        !urls.contains('https://ntfy.mstdn.social')) {
      throw StateError('Missing expected failover URLs: $urls');
    }
    if (urls.toSet().length != urls.length) {
      throw StateError('Duplicate URLs in failover list: $urls');
    }
    return 'Validated ${urls.length} deduplicated failover relays';
  }

  static Future<String> _testInMemoryRelay() async {
    final prevBus = ChatLogic.testRelayBus;
    final bus = InMemoryRelayBus();
    ChatLogic.testRelayBus = bus;
    try {
      const pin = '778899';
      final received = <Map<String, dynamic>>[];
      final completer = Completer<void>();

      final sub = ChatLogic.listenCloudMessages(
        ChatLogic.defaultRelay,
        pin,
        'Bob',
        localClientId: 'bob_client',
      ).listen((packet) {
        received.add(packet);
        if (!completer.isCompleted) completer.complete();
      });

      await Future.delayed(const Duration(milliseconds: 20));
      final sent = await ChatLogic.sendCloudMessage(ChatLogic.defaultRelay, pin, {
        'type': 'text',
        'msg_id': 'test_msg_1',
        'sender': 'Alice',
        'text': 'Hello through InMemoryRelayBus',
        'client_id': 'alice_client',
      });
      if (!sent) throw StateError('sendCloudMessage returned false');

      await completer.future.timeout(const Duration(seconds: 3));
      await sub.cancel();

      if (received.length != 1 || received.first['text'] != 'Hello through InMemoryRelayBus') {
        throw StateError('Unexpected relay output: $received');
      }
      return 'Encrypted packet delivered end-to-end across InMemoryRelayBus';
    } finally {
      bus.clear();
      ChatLogic.testRelayBus = prevBus;
    }
  }

  static Future<String> _testLoopbackTcpP2p() async {
    if (kIsWeb) {
      return 'Skipped raw TCP socket handshake on Web platform';
    }
    final peerA = P2pSocketEngine();
    final peerB = P2pSocketEngine();
    try {
      await peerB.initSession(
        '445566',
        'PeerB',
        clientId: 'peer_b_client',
        tcpPortOverride: 0,
        enableBroadcast: false,
        enableStunProbe: false,
      );
      await peerA.initSession(
        '445566',
        'PeerA',
        clientId: 'peer_a_client',
        tcpPortOverride: 0,
        enableBroadcast: false,
        enableStunProbe: false,
      );

      final receivedByB = Completer<Map<String, dynamic>>();
      final receivedBinByB = Completer<Map<String, dynamic>>();
      final subB = peerB.onP2pMessage.listen((pkt) {
        if (pkt['type'] == 'text' && !receivedByB.isCompleted) {
          receivedByB.complete(pkt);
        } else if (pkt['type'] == 'file' && !receivedBinByB.isCompleted) {
          receivedBinByB.complete(pkt);
        }
      });

      final connected = await peerA.connectToPeerIp('127.0.0.1', peerB.boundTcpPort, true);
      if (!connected || !peerA.isDirectConnected) {
        throw StateError('PeerA failed to connect to PeerB on 127.0.0.1:${peerB.boundTcpPort}');
      }

      final sent = await peerA.sendSocketData({'type': 'text', 'sender': 'PeerA', 'text': 'Loopback TCP OK'});
      if (!sent) throw StateError('PeerA.sendSocketData failed');

      final pkt = await receivedByB.future.timeout(const Duration(seconds: 3));
      if (pkt['text'] != 'Loopback TCP OK') {
        throw StateError('Unexpected TCP payload: $pkt');
      }
      if (!peerB.connectedLanClientIds.contains('peer_a_client') ||
          !peerA.connectedLanClientIds.contains('peer_b_client')) {
        throw StateError(
          'LAN hello client_id exchange failed: A=${peerA.connectedLanClientIds}, B=${peerB.connectedLanClientIds}',
        );
      }

      final rawBytes = Uint8List.fromList(List<int>.generate(2048, (i) => (i * 7) % 256));
      final sentBin = await peerA.sendSocketData({
        'type': 'file',
        'sender': 'PeerA',
        'file_id': 'tcp_bin_1',
        'file_name': 'raw.bin',
        'file_bytes': rawBytes,
      });
      if (!sentBin) throw StateError('PeerA binary sendSocketData failed');

      final binPkt = await receivedBinByB.future.timeout(const Duration(seconds: 3));
      await subB.cancel();
      final rxBytes = binPkt['file_bytes'];
      if (rxBytes is! Uint8List || rxBytes.length != rawBytes.length || rxBytes[1234] != rawBytes[1234]) {
        throw StateError('Unexpected TCP binary payload');
      }
      return 'Direct TCP JSON + binary TTFR exchange succeeded on 127.0.0.1:${peerB.boundTcpPort}';
    } finally {
      peerA.dispose();
      peerB.dispose();
    }
  }

  static Future<String> _testChunkedFileTransfer() async {
    final prevBus = ChatLogic.testRelayBus;
    final bus = InMemoryRelayBus();
    ChatLogic.testRelayBus = bus;
    try {
      const pin = '991122';
      final originalText = List.generate(300, (i) => 'TextTalkChunkLine_$i|').join();
      final originalB64 = base64Encode(utf8.encode(originalText));
      final chunks = <int, String>{};
      int? expectedTotal;
      final done = Completer<void>();

      final sub = ChatLogic.listenCloudMessages(
        ChatLogic.defaultRelay,
        pin,
        'Receiver',
        localClientId: 'rx_client',
      ).listen((pkt) {
        if (pkt['type'] == 'file_chunk') {
          final idx = pkt['chunk_idx'] as int;
          expectedTotal = pkt['total_chunks'] as int;
          chunks[idx] = pkt['chunk_data'] as String;
          if (chunks.length == expectedTotal && !done.isCompleted) {
            done.complete();
          }
        }
      });

      await Future.delayed(const Duration(milliseconds: 20));
      final ok = await ChatLogic.sendLargeFileChunks(
        relayUrl: ChatLogic.defaultRelay,
        pin: pin,
        sender: 'Sender',
        fileName: '../../safe_test.txt',
        base64Data: originalB64,
        onProgress: (_, __, ___) {},
      );
      if (!ok) {
        throw StateError('sendLargeFileChunks returned false');
      }

      await done.future.timeout(const Duration(seconds: 5));
      await sub.cancel();

      final buffer = StringBuffer();
      for (int i = 0; i < (expectedTotal ?? 0); i++) {
        buffer.write(chunks[i] ?? '');
      }
      final decoded = utf8.decode(base64Decode(buffer.toString()));
      if (decoded != originalText) {
        throw StateError('Reassembled payload did not match original bytes');
      }
      return 'Transferred & reassembled $expectedTotal encrypted chunks (${originalB64.length} B64 chars)';
    } finally {
      bus.clear();
      ChatLogic.testRelayBus = prevBus;
    }
  }

  static Future<String> _testCloudAttachmentRoundtrip() async {
    final prevBus = ChatLogic.testRelayBus;
    final bus = InMemoryRelayBus();
    ChatLogic.testRelayBus = bus;
    try {
      const pin = '554433';
      final sampleBytes = List<int>.generate(4096, (i) => i % 256);
      final sampleB64 = base64Encode(sampleBytes);
      final received = Completer<Map<String, dynamic>>();

      final sub = ChatLogic.listenCloudMessages(
        ChatLogic.defaultRelay,
        pin,
        'Receiver',
        localClientId: 'rx_att_client',
      ).listen((pkt) {
        if (pkt['type'] == 'file' && !received.isCompleted) {
          received.complete(pkt);
        }
      });

      await Future.delayed(const Duration(milliseconds: 20));
      final ok = await ChatLogic.sendCloudAttachment(
        relayUrl: ChatLogic.defaultRelay,
        pin: pin,
        fileIdHint: 'att_test_1',
        packetDict: {
          'type': 'file',
          'sender': 'Sender',
          'file_id': 'att_test_1',
          'file_name': 'sample.bin',
          'file_data': sampleB64,
          'client_id': 'tx_att_client',
        },
      );
      if (!ok) {
        throw StateError('sendCloudAttachment returned false');
      }

      final pkt = await received.future.timeout(const Duration(seconds: 3));
      await sub.cancel();
      if (pkt['file_data'] != sampleB64 || pkt['file_name'] != 'sample.bin') {
        throw StateError('Attachment payload mismatch');
      }
      return 'Delivered & decrypted single-request E2EE attachment (${sampleB64.length} B64 chars)';
    } finally {
      bus.clear();
      ChatLogic.testRelayBus = prevBus;
    }
  }

  static Future<String> _testBinaryCloudAttachment() async {
    final prevBus = ChatLogic.testRelayBus;
    final bus = InMemoryRelayBus();
    ChatLogic.testRelayBus = bus;
    try {
      const pin = '334455';
      final rawBytes = Uint8List.fromList(List<int>.generate(8192, (i) => (i * 13) % 256));
      final received = Completer<Map<String, dynamic>>();

      final sub = ChatLogic.listenCloudMessages(
        ChatLogic.defaultRelay,
        pin,
        'Receiver',
        localClientId: 'rx_bin_client',
      ).listen((pkt) {
        if (pkt['type'] == 'file' && !received.isCompleted) {
          received.complete(pkt);
        }
      });

      await Future.delayed(const Duration(milliseconds: 20));
      final ok = await ChatLogic.sendCloudAttachment(
        relayUrl: ChatLogic.defaultRelay,
        pin: pin,
        fileIdHint: 'bin_att_1',
        packetDict: {
          'type': 'file',
          'sender': 'Sender',
          'file_id': 'bin_att_1',
          'file_name': 'archive.7z',
          'file_bytes': rawBytes,
          'client_id': 'tx_bin_client',
        },
      );
      if (!ok) {
        throw StateError('Binary sendCloudAttachment returned false');
      }

      final pkt = await received.future.timeout(const Duration(seconds: 3));
      await sub.cancel();
      final rxBytes = pkt['file_bytes'];
      if (rxBytes is! Uint8List || rxBytes.length != rawBytes.length || pkt['file_name'] != 'archive.7z') {
        throw StateError('Binary attachment payload mismatch');
      }
      for (int i = 0; i < rawBytes.length; i += 257) {
        if (rxBytes[i] != rawBytes[i]) {
          throw StateError('Byte mismatch at offset $i');
        }
      }
      return 'Delivered & decrypted zero-Base64 TTB1 attachment (${rawBytes.length} raw bytes)';
    } finally {
      bus.clear();
      ChatLogic.testRelayBus = prevBus;
    }
  }

  /// Runs all checks, writes the report file if configured, and exits when requested.
  static Future<bool> runHeadlessAndReport({
    String? reportPathOverride,
    bool exitOnComplete = false,
  }) async {
    final results = await runAll();
    final passedCount = results.where((r) => r.passed).length;
    final allPassed = passedCount == results.length;

    final buffer = StringBuffer()
      ..writeln('TEXTTALK INTERNAL TEST HARNESS REPORT')
      ..writeln('Timestamp: ${DateTime.now().toIso8601String()}')
      ..writeln('Summary: $passedCount/${results.length} passed')
      ..writeln('---');
    for (final r in results) {
      buffer.writeln(r.toReportLine());
      // ignore: avoid_print
      print('[TEST_HARNESS] ${r.toReportLine()}');
    }

    final targetReport = (reportPathOverride != null && reportPathOverride.isNotEmpty)
        ? reportPathOverride
        : kTextTalkReportPath;
    await writeReportFileImpl(targetReport, buffer.toString());
    if (exitOnComplete || kTextTalkAutoTest) {
      exitProcessImpl(allPassed ? 0 : 1);
    }
    return allPassed;
  }
}

/// Interactive inside-the-app Test Harness tab shown only in TEXTTALK_TEST_MODE builds.
class TestHarnessTab extends StatefulWidget {
  final VoidCallback? onLaunchLoopbackDemoRoom;

  const TestHarnessTab({
    super.key,
    this.onLaunchLoopbackDemoRoom,
  });

  @override
  State<TestHarnessTab> createState() => _TestHarnessTabState();
}

class _TestHarnessTabState extends State<TestHarnessTab> {
  bool _running = false;
  bool _useInMemoryBus = ChatLogic.testRelayBus != null;
  List<TestCaseResult> _results = const [];

  Future<void> _runTests() async {
    setState(() => _running = true);
    final res = await TestHarnessSuite.runAll();
    if (!mounted) return;
    setState(() {
      _results = res;
      _running = false;
    });
  }

  void _toggleInMemoryBus(bool enabled) {
    setState(() {
      _useInMemoryBus = enabled;
      if (enabled) {
        ChatLogic.testRelayBus ??= InMemoryRelayBus();
      } else {
        ChatLogic.testRelayBus?.clear();
        ChatLogic.testRelayBus = null;
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final passedCount = _results.where((r) => r.passed).length;

    return Scaffold(
      backgroundColor: const Color(0xFF0B0C10),
      body: SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(14.0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'INTERNAL TEST HARNESS (TEXTTALK_TEST_MODE)',
                style: TextStyle(color: Color(0xFF4DEAEA), fontSize: 16, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 6),
              const Text(
                'Exercises live encryption, relay failover, TCP loopback P2P, and chunked transfers from inside the running app.',
                style: TextStyle(color: Color(0xFF90A0B0), fontSize: 12),
              ),
              const SizedBox(height: 12),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                activeThumbColor: const Color(0xFF4DEAEA),
                title: const Text('Use In-Memory Loopback Relay Bus', style: TextStyle(color: Colors.white, fontSize: 13)),
                subtitle: const Text('Routes cloud messages in-process for offline UI testing', style: TextStyle(color: Color(0xFF708090), fontSize: 11)),
                value: _useInMemoryBus,
                onChanged: _toggleInMemoryBus,
              ),
              Row(
                children: [
                  Expanded(
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF2196F3)),
                      onPressed: _running ? null : _runTests,
                      child: Text(_running ? 'Running Self-Tests...' : 'Run Inside-App Tests'),
                    ),
                  ),
                  if (widget.onLaunchLoopbackDemoRoom != null) ...[
                    const SizedBox(width: 10),
                    Expanded(
                      child: ElevatedButton(
                        style: ElevatedButton.styleFrom(backgroundColor: const Color(0xFF4CAF50)),
                        onPressed: () {
                          _toggleInMemoryBus(true);
                          widget.onLaunchLoopbackDemoRoom!.call();
                        },
                        child: const Text('Open Test Chat Room'),
                      ),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 12),
              if (_results.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 8.0),
                  child: Text(
                    'Results: $passedCount / ${_results.length} Passed',
                    style: TextStyle(
                      color: passedCount == _results.length ? const Color(0xFF00FF66) : const Color(0xFFFF5252),
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
              Expanded(
                child: ListView.builder(
                  itemCount: _results.length,
                  itemBuilder: (ctx, idx) {
                    final r = _results[idx];
                    return Card(
                      color: const Color(0xFF141824),
                      child: ListTile(
                        leading: Icon(
                          r.passed ? Icons.check_circle : Icons.error,
                          color: r.passed ? const Color(0xFF00FF66) : const Color(0xFFFF5252),
                        ),
                        title: Text(
                          '${r.name} (${r.durationMs}ms)',
                          style: const TextStyle(color: Colors.white, fontSize: 13, fontWeight: FontWeight.bold),
                        ),
                        subtitle: Text(r.details, style: const TextStyle(color: Color(0xFF90A0B0), fontSize: 11)),
                      ),
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
