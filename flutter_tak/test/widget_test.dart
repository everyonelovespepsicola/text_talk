import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:text_talk_flutter/main.dart';
import 'package:text_talk_flutter/chat_logic.dart';
import 'package:text_talk_flutter/chat_screen.dart';
import 'package:text_talk_flutter/connection_screen.dart';
import 'package:text_talk_flutter/emoji_suite.dart';
import 'package:text_talk_flutter/p2p_socket_engine.dart';
import 'package:text_talk_flutter/room_torrent_manager.dart';
import 'package:text_talk_flutter/rtc_p2p_engine.dart';
import 'package:text_talk_flutter/settings_screen.dart';
import 'package:text_talk_flutter/swarm_tracker_engine.dart';
import 'package:text_talk_flutter/swarm_ws.dart';
import 'package:text_talk_flutter/theme_engine.dart';
import 'package:text_talk_flutter/tor_onion_engine.dart';
import 'package:text_talk_flutter/tor_onion_engine_io.dart' as tor_io;
import 'package:text_talk_flutter/torrents_screen.dart';
import 'package:text_talk_flutter/test_harness.dart';

void main() {
  testWidgets('TextTalk app smoke test', (WidgetTester tester) async {
    await tester.pumpWidget(const TextTalkApp());
    await tester.pump();
    expect(find.byType(Image), findsOneWidget);
    expect(find.text('TextTalk'), findsOneWidget);
    expect(find.text('Start chat'), findsOneWidget);
    expect(find.byTooltip('Settings & Profile'), findsOneWidget);

    await tester.tap(find.text('Start chat'));
    await tester.pumpAndSettle();
    expect(find.text('Start a Chat'), findsOneWidget);
    expect(find.text('Join Chat'), findsOneWidget);
    expect(find.text('Create Chat'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ChatScreen long system message wraps without RenderFlex overflow', (WidgetTester tester) async {
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(360, 640)),
        child: MaterialApp(
          home: ChatScreen(
            handle: 'Tester',
            roomPin: '324842',
            onExit: () {},
            enableNetwork: false,
          ),
        ),
      ),
    );
    await tester.pump();

    expect(
      find.text('Connected to Room 324842! E2EE Active.'),
      findsOneWidget,
    );
    expect(find.text('CHIRP'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ChatScreen ACK and ACK-ACK deduplication clears pending fallback timer', (WidgetTester tester) async {
    final chatKey = GlobalKey<ChatScreenState>();
    await tester.pumpWidget(
      MaterialApp(
        home: ChatScreen(
          key: chatKey,
          handle: 'Bob',
          roomPin: '123456',
          onExit: () {},
          enableNetwork: false,
        ),
      ),
    );
    await tester.pump();

    final state = chatKey.currentState!;
    await state.debugProcessIncomingPacket({
      'type': 'text',
      'msg_id': 'msg_999',
      'sender': 'Alice',
      'text': 'Ping',
    });
    await tester.pump();

    expect(state.debugMessages.any((m) => m.text == 'Ping'), isTrue);
    expect(state.debugPendingAckAckCount, 1);

    await state.debugProcessIncomingPacket({
      'type': 'ack_ack',
      'msg_id': 'msg_999',
      'sender': 'Alice',
    });
    await tester.pump();

    expect(state.debugPendingAckAckCount, 0);
    expect(tester.takeException(), isNull);
  });

  test('Internal TestHarnessSuite passes all self-tests', () async {
    final results = await TestHarnessSuite.runAll();
    expect(results.length, 8);
    for (final r in results) {
      // ignore: avoid_print
      print('  -> ${r.toReportLine()}');
      expect(r.passed, isTrue, reason: '${r.name} failed: ${r.details}');
    }
  });

  testWidgets('TestHarnessTab runs inside-app tests via UI', (WidgetTester tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: TestHarnessTab(),
      ),
    );

    await tester.tap(find.text('Run Inside-App Tests'));
    for (int i = 0; i < 40; i++) {
      await tester.pump(const Duration(milliseconds: 100));
      await tester.runAsync(() => Future.delayed(const Duration(milliseconds: 50)));
      if (find.textContaining('Results: 8 / 8 Passed').evaluate().isNotEmpty) break;
    }

    expect(find.textContaining('Results: 8 / 8 Passed'), findsOneWidget);
  });

  testWidgets('DNS Stealth is dormant and hidden in SettingsScreen', (WidgetTester tester) async {
    expect(ChatLogic.enableDnsStealthMode, isFalse);
    expect(await ChatLogic.sendDnsMessage('123456', {'type': 'text', 'text': 'hi'}), isFalse);

    await tester.pumpWidget(const MaterialApp(home: SettingsScreen(initiallyExpandedAdvanced: true)));
    await tester.pump();
    expect(find.textContaining('DNS Stealth'), findsNothing);
    expect(find.textContaining('CHIRP'), findsNothing);
  });

  testWidgets('ChatScreen receives all file chunks without duplicate drop and renders tap-to-open hint', (WidgetTester tester) async {
    final chatKey = GlobalKey<ChatScreenState>();
    await tester.pumpWidget(
      MaterialApp(
        home: ChatScreen(
          key: chatKey,
          handle: 'Receiver',
          roomPin: '324842',
          onExit: () {},
          enableNetwork: false,
        ),
      ),
    );
    await tester.pump();

    final state = chatKey.currentState!;
    final b64 = base64Encode(utf8.encode('HelloMultiChunkFilePayload!'));
    final p0 = b64.substring(0, 12);
    final p1 = b64.substring(12, 24);
    final p2 = b64.substring(24);

    // Deliberately omit msg_id on chunks to verify chunk_idx deduplication works.
    await state.debugProcessIncomingPacket({
      'type': 'file_chunk',
      'sender': 'Alice',
      'file_id': 'file_test_1',
      'file_name': 'photo.jpg',
      'chunk_idx': 0,
      'total_chunks': 3,
      'chunk_data': p0,
    });
    await tester.pump();
    expect(find.textContaining('[Chunk 1/3]', findRichText: true), findsOneWidget);

    await state.debugProcessIncomingPacket({
      'type': 'file_chunk',
      'sender': 'Alice',
      'file_id': 'file_test_1',
      'file_name': 'photo.jpg',
      'chunk_idx': 1,
      'total_chunks': 3,
      'chunk_data': p1,
    });
    await tester.pump();
    expect(find.textContaining('[Chunk 2/3]', findRichText: true), findsOneWidget);

    await tester.runAsync(() async {
      await state.debugProcessIncomingPacket({
        'type': 'file_chunk',
        'sender': 'Alice',
        'file_id': 'file_test_1',
        'file_name': 'photo.jpg',
        'chunk_idx': 2,
        'total_chunks': 3,
        'chunk_data': p2,
      });
    });
    await tester.pump();
    expect(find.textContaining('photo.jpg', findRichText: true), findsOneWidget);
    expect(find.textContaining('[Chunk 2/3]', findRichText: true), findsNothing);

    // Verify file message with filePath displays tap-to-open hint.
    await tester.runAsync(() async {
      await state.debugProcessIncomingPacket({
        'type': 'file',
        'sender': 'Alice',
        'file_id': 'file_test_2',
        'file_name': 'doc.txt',
        'file_data': '',
      });
    });
    state.debugMessages.last.filePath = 'C:/temp/doc.txt';
    // Trigger rebuild via another incoming text message
    await state.debugProcessIncomingPacket({
      'type': 'text',
      'sender': 'Alice',
      'text': 'check the file',
    });
    await tester.pump();
    expect(find.text('Tap to open in folder'), findsOneWidget);
  });

  test('sendLargeFileChunks switches to directSenderProvider mid-transfer', () async {
    final prevBus = ChatLogic.testRelayBus;
    final bus = InMemoryRelayBus();
    ChatLogic.testRelayBus = bus;
    try {
      final directPackets = <Map<String, dynamic>>[];
      bool directReady = false;
      final b64 = base64Encode(List<int>.generate(6000, (i) => i % 256));

      final ok = await ChatLogic.sendLargeFileChunks(
        relayUrl: ChatLogic.defaultRelay,
        pin: '667788',
        sender: 'Alice',
        fileName: 'mid_switch.bin',
        base64Data: b64,
        directSenderProvider: () {
          if (!directReady) return null;
          return (pkt) async {
            directPackets.add(pkt);
            return true;
          };
        },
        onProgress: (_, current, __) {
          if (current >= 1) {
            directReady = true;
          }
        },
      );
      expect(ok, isTrue);
      expect(directPackets.isNotEmpty, isTrue);
    } finally {
      bus.clear();
      ChatLogic.testRelayBus = prevBus;
    }
  });

  test('RtcP2pEngine polite peer emits rtc_hello without throwing when peer seen', () async {
    final sentSignals = <Map<String, dynamic>>[];
    final rtc = RtcP2pEngine(
      localClientId: 'client_z',
      myHandle: 'Bob',
      sendSignal: (pkt) async {
        sentSignals.add(pkt);
        return true;
      },
    );

    await rtc.onPeerSeen('client_a');
    expect(sentSignals.length, 1);
    expect(sentSignals.first['type'], 'rtc_hello');
    expect(sentSignals.first['target_id'], 'client_a');
    expect(await rtc.handleSignalPacket({'type': 'text', 'client_id': 'client_a'}), isFalse);
    await rtc.dispose();
  });

  testWidgets('ChatScreen reassembles zero-Base64 binary chunks via direct stream', (WidgetTester tester) async {
    final chatKey = GlobalKey<ChatScreenState>();
    await tester.pumpWidget(
      MaterialApp(
        home: ChatScreen(
          key: chatKey,
          handle: 'Receiver',
          roomPin: '445566',
          onExit: () {},
          enableNetwork: false,
        ),
      ),
    );
    await tester.pump();

    final raw = Uint8List.fromList(List<int>.generate(40000, (i) => i % 251));
    final state = chatKey.currentState!;

    final ok = await tester.runAsync(() async {
      return await ChatLogic.sendDirectBinaryFileChunks(
        sender: 'Alice',
        fileName: 'bundle.zip',
        fileBytes: raw,
        chunkSize: 16384,
        clientIdOverride: 'alice_client',
        onProgress: (_, __, ___) {},
        directSender: (pkt) async {
          final frame = ChatLogic.encodeBinaryPacketFrame(pkt);
          final decoded = ChatLogic.decodeBinaryPacketFrame(frame)!;
          await state.debugProcessIncomingPacket(decoded);
          return true;
        },
      );
    });
    await tester.pump();

    expect(ok, isTrue);
    expect(find.textContaining('bundle.zip', findRichText: true), findsOneWidget);
    expect(find.textContaining('[Chunk', findRichText: true), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ChatScreen drops self-echoed packets with matching client_id', (WidgetTester tester) async {
    final chatKey = GlobalKey<ChatScreenState>();
    await tester.pumpWidget(
      MaterialApp(
        home: ChatScreen(
          key: chatKey,
          handle: 'PCUser',
          roomPin: '324842',
          onExit: () {},
          enableNetwork: false,
          localClientIdOverride: 'pc_client_1',
        ),
      ),
    );
    await tester.pump();

    final state = chatKey.currentState!;
    final initialCount = state.debugMessages.length;

    await state.debugProcessIncomingPacket({
      'type': 'text',
      'msg_id': 'msg_echo_1',
      'sender': 'PCUser',
      'text': 'test 1 pc',
      'client_id': 'pc_client_1',
    });
    await tester.pump();

    expect(state.debugMessages.length, initialCount);
    expect(find.text('test 1 pc'), findsNothing);
  });

  testWidgets('ChatScreen assigns unique distinct colors to every sender', (WidgetTester tester) async {
    final chatKey = GlobalKey<ChatScreenState>();
    await tester.pumpWidget(
      MaterialApp(
        home: ChatScreen(
          key: chatKey,
          handle: 'Me',
          roomPin: '324842',
          onExit: () {},
          enableNetwork: false,
        ),
      ),
    );
    await tester.pump();

    final state = chatKey.currentState!;
    final colors = <Color>{
      state.debugColorForSender('Me', isMe: true),
      state.debugColorForSender('System'),
      state.debugColorForSender('User', senderClientId: 'c_1'),
      state.debugColorForSender('Userjggjhh', senderClientId: 'c_2'),
      state.debugColorForSender('Userbhgvgh', senderClientId: 'c_3'),
      state.debugColorForSender('User', senderClientId: 'c_4'), // same name, different client_id
    };

    for (int i = 5; i <= 20; i++) {
      colors.add(state.debugColorForSender('Peer$i', senderClientId: 'c_$i'));
    }

    // All 22 entries (Me, System, plus 20 peers) must have distinct colors.
    expect(colors.length, 22);
    // Repeated lookups return the same stable color.
    expect(
      state.debugColorForSender('Userjggjhh', senderClientId: 'c_2'),
      state.debugColorForSender('Userjggjhh', senderClientId: 'c_2'),
    );
  });

  testWidgets('ChatScreen skips ACK flood on join packets and keeps delivered checkmark on ACK', (WidgetTester tester) async {
    final chatKey = GlobalKey<ChatScreenState>();
    await tester.pumpWidget(
      MaterialApp(
        home: ChatScreen(
          key: chatKey,
          handle: 'Me',
          roomPin: '324842',
          onExit: () {},
          enableNetwork: false,
          localClientIdOverride: 'me_1',
        ),
      ),
    );
    await tester.pump();

    final state = chatKey.currentState!;
    await state.debugProcessIncomingPacket({
      'type': 'text',
      'msg_id': 'join_12345',
      'sender': 'Peer',
      'text': '👋 Joined the chat room!',
      'client_id': 'peer_1',
    });
    await tester.pump();

    expect(state.debugPendingAckAckCount, 0);
    expect(find.text('👋 Joined the chat room!', findRichText: true), findsOneWidget);
  });

  test('ChatLogic.normalizeHistorySince parses all, h, m, s and defaults to all', () {
    expect(ChatLogic.defaultHistorySince, 'all');
    expect(ChatLogic.normalizeHistorySince(''), 'all');
    expect(ChatLogic.normalizeHistorySince('unlimited'), 'all');
    expect(ChatLogic.normalizeHistorySince('12H'), '12h');
    expect(ChatLogic.normalizeHistorySince(' 5m '), '5m');
    expect(ChatLogic.normalizeHistorySince('5s'), '5s');
    expect(ChatLogic.normalizeHistorySince('invalid'), 'all');
  });

  testWidgets('SettingsScreen exposes Cloud Chat History with H/M/S note and preset chips', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const MaterialApp(home: SettingsScreen(initiallyExpandedAdvanced: true)));
    await tester.pumpAndSettle();

    expect(find.text('Cloud Chat History on Join:'), findsOneWidget);
    expect(find.textContaining('h = hours'), findsOneWidget);
    expect(find.text('all (Unlimited)'), findsOneWidget);
    expect(find.text('12h'), findsOneWidget);
    expect(find.text('5m'), findsOneWidget);
    expect(find.text('5s'), findsOneWidget);

    await tester.ensureVisible(find.text('5m'));
    await tester.tap(find.text('5m'));
    await tester.pump();
    final saved = await tester.runAsync(() => ChatLogic.loadHistorySince());
    expect(saved, '5m');
  });

  testWidgets('ChatScreen displays stale replayed history without starting ACK timers', (WidgetTester tester) async {
    final chatKey = GlobalKey<ChatScreenState>();
    await tester.pumpWidget(
      MaterialApp(
        home: ChatScreen(
          key: chatKey,
          handle: 'Me',
          roomPin: '324842',
          onExit: () {},
          enableNetwork: false,
          localClientIdOverride: 'me_1',
        ),
      ),
    );
    await tester.pump();

    final oneHourAgo = (DateTime.now().millisecondsSinceEpoch ~/ 1000) - 3600;
    final state = chatKey.currentState!;
    await state.debugProcessIncomingPacket({
      'type': 'text',
      'msg_id': 'old_msg_1',
      'sender': 'OldPeer',
      'text': 'from 1 hour ago',
      'client_id': 'old_peer_1',
      '_relay_time': oneHourAgo,
    });
    await tester.pump();

    expect(find.text('from 1 hour ago'), findsOneWidget);
    expect(state.debugPendingAckAckCount, 0);
  });

  testWidgets('LAN leader election elects lowest client_id, bridges outside packet to LAN, and fails over', (WidgetTester tester) async {
    final leaderEngine = P2pSocketEngine();
    final followerEngine = P2pSocketEngine();

    await tester.runAsync(() async {
      await leaderEngine.initSession(
        '324842',
        'PC',
        clientId: 'c_100',
        tcpPortOverride: 0,
        enableBroadcast: false,
        enableStunProbe: false,
      );
      await followerEngine.initSession(
        '324842',
        'Phone1',
        clientId: 'c_200',
        tcpPortOverride: 0,
        enableBroadcast: false,
        enableStunProbe: false,
      );
      final ok = await followerEngine.connectToPeerIp('127.0.0.1', leaderEngine.boundTcpPort, true);
      expect(ok, isTrue);
      // Wait briefly for _lan_hello exchange on loopback TCP.
      for (int i = 0; i < 20; i++) {
        if (leaderEngine.connectedLanClientIds.contains('c_200') &&
            followerEngine.connectedLanClientIds.contains('c_100')) {
          break;
        }
        await Future.delayed(const Duration(milliseconds: 25));
      }
    });

    final leaderKey = GlobalKey<ChatScreenState>();
    final followerKey = GlobalKey<ChatScreenState>();

    await tester.pumpWidget(
      MaterialApp(
        home: Column(
          children: [
            Expanded(
              child: ChatScreen(
                key: leaderKey,
                handle: 'PC',
                roomPin: '324842',
                onExit: () {},
                enableNetwork: false,
                socketEngineOverride: leaderEngine,
                localClientIdOverride: 'c_100',
              ),
            ),
            Expanded(
              child: ChatScreen(
                key: followerKey,
                handle: 'Phone1',
                roomPin: '324842',
                onExit: () {},
                enableNetwork: false,
                socketEngineOverride: followerEngine,
                localClientIdOverride: 'c_200',
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();

    final leaderState = leaderKey.currentState!;
    final followerState = followerKey.currentState!;

    expect(leaderState.debugIsLanGateway, isTrue);
    expect(followerState.debugIsLanGateway, isFalse);

    // Simulate an outside 4G packet arriving at the LAN Leader -> bridged onto LAN TCP to Follower.
    await tester.runAsync(() async {
      await leaderState.debugProcessIncomingPacket({
        'type': 'text',
        'msg_id': '4g_msg_1',
        'sender': 'Phone4G',
        'text': 'from 4g bridged by leader',
        'client_id': 'c_999',
      }, source: 'rtc');
      for (int i = 0; i < 20; i++) {
        if (followerState.debugMessages.any((m) => m.text == 'from 4g bridged by leader')) break;
        await Future.delayed(const Duration(milliseconds: 25));
      }
    });
    await tester.pump();

    expect(followerState.debugMessages.any((m) => m.text == 'from 4g bridged by leader'), isTrue);

    // Failover: when Leader disconnects, Follower automatically promotes itself to LAN Gateway!
    await tester.runAsync(() async {
      leaderEngine.dispose();
      for (int i = 0; i < 20; i++) {
        if (followerState.debugIsLanGateway) break;
        await Future.delayed(const Duration(milliseconds: 25));
      }
    });
    await tester.pump();

    expect(followerState.debugIsLanGateway, isTrue);
    expect(followerState.debugConnectionStatusText, contains('SEEKING SWARM PEERS / RELAY'));
    followerEngine.dispose();
  });

  testWidgets('3-way LAN + WebRTC peer counts include bridged peers on both follower and WebRTC client', (WidgetTester tester) async {
    final leaderEngine = P2pSocketEngine();
    final followerEngine = P2pSocketEngine();
    final leaderRtc = _FakeRtcP2pEngine(localClientId: 'c_100', myHandle: 'PC');
    final peer4gRtc = _FakeRtcP2pEngine(localClientId: 'c_999', myHandle: 'Phone4G');

    // Wire leaderRtc <-> peer4gRtc in-memory so _broadcastGatewayState reaches Phone4G over WebRTC.
    leaderRtc.peerMirror = peer4gRtc;
    peer4gRtc.peerMirror = leaderRtc;

    await tester.runAsync(() async {
      await leaderEngine.initSession('324842', 'PC', clientId: 'c_100', tcpPortOverride: 0, enableBroadcast: false, enableStunProbe: false);
      await followerEngine.initSession('324842', 'Phone1', clientId: 'c_200', tcpPortOverride: 0, enableBroadcast: false, enableStunProbe: false);
      await followerEngine.connectToPeerIp('127.0.0.1', leaderEngine.boundTcpPort, true);
      for (int i = 0; i < 20; i++) {
        if (leaderEngine.connectedLanClientIds.contains('c_200') &&
            followerEngine.connectedLanClientIds.contains('c_100')) {
          break;
        }
        await Future.delayed(const Duration(milliseconds: 25));
      }
    });

    final leaderKey = GlobalKey<ChatScreenState>();
    final followerKey = GlobalKey<ChatScreenState>();
    final phone4gKey = GlobalKey<ChatScreenState>();

    await tester.pumpWidget(
      MaterialApp(
        home: Column(
          children: [
            Expanded(
              child: ChatScreen(
                key: leaderKey,
                handle: 'PC',
                roomPin: '324842',
                onExit: () {},
                enableNetwork: false,
                socketEngineOverride: leaderEngine,
                rtcEngineOverride: leaderRtc,
                localClientIdOverride: 'c_100',
              ),
            ),
            Expanded(
              child: ChatScreen(
                key: followerKey,
                handle: 'Phone1',
                roomPin: '324842',
                onExit: () {},
                enableNetwork: false,
                socketEngineOverride: followerEngine,
                localClientIdOverride: 'c_200',
              ),
            ),
            Expanded(
              child: ChatScreen(
                key: phone4gKey,
                handle: 'Phone4G',
                roomPin: '324842',
                onExit: () {},
                enableNetwork: false,
                rtcEngineOverride: peer4gRtc,
                localClientIdOverride: 'c_999',
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();

    final leaderState = leaderKey.currentState!;
    final followerState = followerKey.currentState!;
    final phone4gState = phone4gKey.currentState!;

    // Simulate WebRTC DataChannel opening between Gateway PC (c_100) and Phone4G (c_999).
    await tester.runAsync(() async {
      leaderRtc.setFakeOpenPeers({'c_999'});
      peer4gRtc.setFakeOpenPeers({'c_100'});
      await Future.delayed(const Duration(milliseconds: 100));
    });
    await tester.pump();

    expect(leaderState.debugConnectionStatusText, '⚡ LAN GATEWAY (1 LAN + 1 WEBRTC)');
    expect(followerState.debugConnectionStatusText, '⚡ VIA LAN GATEWAY (2 PEERS)');
    expect(phone4gState.debugConnectionStatusText, '⚡ DIRECT WEBRTC P2P (2 PEERS)');

    // Closing the WebRTC peer drops bridged counts back cleanly.
    await tester.runAsync(() async {
      peer4gRtc.setFakeOpenPeers({});
      leaderRtc.setFakeOpenPeers({});
      await Future.delayed(const Duration(milliseconds: 100));
    });
    await tester.pump();

    expect(followerState.debugConnectionStatusText, '⚡ VIA LAN GATEWAY (1 PEER)');
    expect(phone4gState.debugConnectionStatusText, '🧲 SEEKING SWARM PEERS / RELAY');

    leaderEngine.dispose();
    followerEngine.dispose();
    leaderRtc.dispose();
    peer4gRtc.dispose();
  });

  test('Room Name + Secret PIN isolates relay topics and E2EE keys', () async {
    final roomA = ChatLogic.composeRoomKey('workshop', '111111');
    final roomB = ChatLogic.composeRoomKey('workshop', '222222');
    final roomC = ChatLogic.composeRoomKey('garage', '111111');

    expect(roomA, 'workshop:111111');
    expect(ChatLogic.formatRoomDisplay(roomA), 'workshop (111111)');
    expect(ChatLogic.formatRoomDisplay('324842'), '324842');
    expect(ChatLogic.getTopicHash(roomA), isNot(equals(ChatLogic.getTopicHash(roomB))));
    expect(ChatLogic.getTopicHash(roomA), isNot(equals(ChatLogic.getTopicHash(roomC))));

    final enc = await ChatLogic.encryptPayload({'type': 'text', 'text': 'secret'}, roomA);
    final decOk = await ChatLogic.decryptPayload(enc, roomA);
    final decWrongPin = await ChatLogic.decryptPayload(enc, roomB);
    expect(decOk?['text'], 'secret');
    expect(decWrongPin, isNull);
  });

  testWidgets('ConnectionScreen uses Start chat sheet without Desk ID labels', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    String? connectedHandle;
    String? connectedRoomKey;
    RoomTransportMode? connectedMode;

    await tester.pumpWidget(
      MaterialApp(
        home: ConnectionScreen(
          onConnect: (handle, roomKey) {
            connectedHandle = handle;
            connectedRoomKey = roomKey;
          },
          onConnectWithMode: (handle, roomKey, mode) {
            connectedHandle = handle;
            connectedRoomKey = roomKey;
            connectedMode = mode;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('YOUR DESK ID'), findsNothing);
    expect(find.textContaining('849 203 118'), findsNothing);
    expect(find.textContaining('One-Time Security PIN'), findsNothing);

    await tester.tap(find.text('Start chat'));
    await tester.pumpAndSettle();

    expect(find.text('Auto / Fast (Recommended)'), findsNothing);
    expect(find.text('Torrent Swarm'), findsOneWidget);

    await tester.enterText(find.widgetWithText(TextField, 'e.g. Mom or Alex'), 'Alex');
    await tester.enterText(find.widgetWithText(TextField, 'Chat Name (e.g. Family Chat)'), 'workshop');
    await tester.tap(find.text('Use custom secret passkey (optional)'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(
      find.widgetWithText(TextField, 'Secret passkey (leave blank for random)'),
    );
    await tester.enterText(
      find.widgetWithText(TextField, 'Secret passkey (leave blank for random)'),
      '482910',
    );
    await tester.ensureVisible(find.text('Create Chat'));
    await tester.tap(find.text('Create Chat'));
    await tester.pumpAndSettle();

    expect(connectedHandle, 'Alex');
    expect(connectedRoomKey, 'workshop:482910');
    expect(connectedMode, RoomTransportMode.swarm);
  });

  test('loadActiveRelay migrates stale ntfy.envs.net default to ntfy.sh once', () async {
    SharedPreferences.setMockInitialValues({
      ChatLogic.keyActiveRelayName: 'Public Relay Envs (ntfy.envs.net)',
      ChatLogic.keyActiveRelayUrl: 'https://ntfy.envs.net',
    });

    final migrated = await ChatLogic.loadActiveRelay();
    expect(migrated['url'], 'https://ntfy.sh');
    expect(migrated['name'], 'Public Relay (ntfy.sh)');

    // Subsequent manual override by the user is preserved.
    await ChatLogic.saveActiveRelay('Custom Private', 'https://my-ntfy.example.com');
    final custom = await ChatLogic.loadActiveRelay();
    expect(custom['url'], 'https://my-ntfy.example.com');
    expect(custom['name'], 'Custom Private');
  });

  test('Swarm info_hash and Magnet URI round-trip isolates rooms cleanly', () {
    final hash1 = ChatLogic.getSwarmInfoHash20('familyline:121231');
    final hash2 = ChatLogic.getSwarmInfoHash20('familyline:999999');
    final hash3 = ChatLogic.getSwarmInfoHash20('workline:121231');

    expect(hash1.length, 20);
    expect(RegExp(r'^[A-Z2-7]{20}$').hasMatch(hash1), isTrue);
    expect(hash1, isNot(hash2));
    expect(hash1, isNot(hash3));

    final magnet = ChatLogic.buildMagnetUri(
      'familyline:121231',
      trackers: ['wss://tracker.openwebtorrent.com', 'wss://tracker.webtorrent.dev'],
    );
    expect(magnet.startsWith('magnet:?xt=urn:btih:'), isTrue);
    expect(magnet.contains('familyline'), isFalse);
    expect(magnet.contains('texttalk'), isFalse);
    expect(magnet.contains('x.tt'), isFalse);
    final queryParams = Uri.splitQueryString(magnet.substring('magnet:?'.length));
    expect(queryParams['dn'], isNotNull);
    expect(queryParams['dn']!.contains('texttalk'), isFalse);
    expect(queryParams['dn']!.contains('='), isFalse);
    final secretKeyParam = queryParams.entries.firstWhere(
      (e) => e.value.startsWith('~'),
    );
    expect(secretKeyParam.key.contains('x.tt'), isFalse);
    expect(secretKeyParam.key.contains('='), isFalse);
    expect(secretKeyParam.value.contains('familyline'), isFalse);
    expect(secretKeyParam.value.contains('121231'), isFalse);
    expect(secretKeyParam.value.contains('%3A'), isFalse);
    expect(secretKeyParam.value.contains('='), isFalse);

    final parsed = ChatLogic.parseMagnetUri(magnet);
    expect(parsed, isNotNull);
    expect(parsed!.roomKey, 'familyline:121231');
    expect(parsed.roomName, 'familyline');
    expect(parsed.pin, '121231');
    expect(parsed.trackers, containsAll(['wss://tracker.openwebtorrent.com', 'wss://tracker.webtorrent.dev']));

    // Backward-compatible with prior x.tt=~... and legacy unencoded x.tt links.
    final prevGenParsed = ChatLogic.parseMagnetUri(
      'magnet:?xt=urn:btih:$hash1&dn=texttalk-room&x.tt=~2UDNzITM6QDdzVGd&tr=wss%3A%2F%2Ftracker.openwebtorrent.com',
    );
    expect(prevGenParsed, isNotNull);
    expect(prevGenParsed!.roomKey, 'test4:123456');
    final legacyParsed = ChatLogic.parseMagnetUri(
      'magnet:?xt=urn:btih:$hash1&dn=test3&x.tt=test3%3A123456&tr=wss%3A%2F%2Ftracker.openwebtorrent.com',
    );
    expect(legacyParsed, isNotNull);
    expect(legacyParsed!.roomKey, 'test3:123456');
  });

  test('SwarmTrackerEngine exchanges E2EE offers/answers via WebTorrent tracker protocol', () async {
    final hub = _FakeTrackerHub();
    final rtcA = _FakeRtcP2pEngine(localClientId: 'client_a_111111', myHandle: 'Alice');
    final rtcB = _FakeRtcP2pEngine(localClientId: 'client_b_222222', myHandle: 'Bob');
    rtcA.peerMirror = rtcB;
    rtcB.peerMirror = rtcA;

    final swarmA = SwarmTrackerEngine(
      roomPin: 'familyline:121231',
      localClientId: 'client_a_111111',
      myHandle: 'Alice',
      rtcEngine: rtcA,
      trackerUrls: ['wss://mock.tracker.test'],
      socketConnector: hub.connect,
    );
    final swarmB = SwarmTrackerEngine(
      roomPin: 'familyline:121231',
      localClientId: 'client_b_222222',
      myHandle: 'Bob',
      rtcEngine: rtcB,
      trackerUrls: ['wss://mock.tracker.test'],
      socketConnector: hub.connect,
    );

    await swarmA.start();
    await Future.delayed(const Duration(milliseconds: 50));
    await swarmB.start();
    await Future.delayed(const Duration(milliseconds: 80));

    expect(rtcA.isConnected, isTrue);
    expect(rtcB.isConnected, isTrue);
    expect(rtcA.openPeerIds, contains('client_b_222222'));
    expect(rtcB.openPeerIds, contains('client_a_111111'));

    await swarmA.dispose();
    await swarmB.dispose();
    await rtcA.dispose();
    await rtcB.dispose();
  });

  testWidgets('ChatScreen per-peer feed sync seeds missing P2P messages without duplicates', (WidgetTester tester) async {
    final rtcA = _FakeRtcP2pEngine(localClientId: 'peer_alice', myHandle: 'Alice');
    final rtcB = _FakeRtcP2pEngine(localClientId: 'peer_bob', myHandle: 'Bob');
    rtcA.peerMirror = rtcB;
    rtcB.peerMirror = rtcA;
    rtcA.setFakeOpenPeers({'peer_bob'});
    rtcB.setFakeOpenPeers({'peer_alice'});

    final keyA = GlobalKey<ChatScreenState>();
    final keyB = GlobalKey<ChatScreenState>();
    await tester.pumpWidget(
      MaterialApp(
        home: Column(
          children: [
            Expanded(
              child: ChatScreen(
                key: keyA,
                handle: 'Alice',
                roomPin: 'familyline:121231',
                onExit: () {},
                enableNetwork: false,
                rtcEngineOverride: rtcA,
                localClientIdOverride: 'peer_alice',
              ),
            ),
            Expanded(
              child: ChatScreen(
                key: keyB,
                handle: 'Bob',
                roomPin: 'familyline:121231',
                onExit: () {},
                enableNetwork: false,
                rtcEngineOverride: rtcB,
                localClientIdOverride: 'peer_bob',
              ),
            ),
          ],
        ),
      ),
    );
    await tester.pump();

    // Alice receives message #1 & #2 in her feed log while Bob didn't have #1 yet.
    await keyA.currentState!.debugProcessIncomingPacket({
      'type': 'text',
      'msg_id': 'msg_missed_1',
      'sender': 'Carol',
      'text': 'Missed offline message',
      'client_id': 'peer_carol',
      'feed_author': 'peer_carol',
      'feed_seq': 1,
      '_relay_time': 0,
    }, source: 'rtc');
    await tester.pump();

    expect(keyA.currentState!.debugMessages.any((m) => m.text == 'Missed offline message'), isTrue);
    expect(keyB.currentState!.debugMessages.any((m) => m.text == 'Missed offline message'), isFalse);

    // Bob sends _feed_have (does not have peer_carol seq 1) -> Alice seeds _feed_item directly!
    await rtcB.sendPacket({
      'type': '_feed_have',
      'client_id': 'peer_bob',
      'feeds': {'peer_carol': 0},
    });
    await tester.pump(const Duration(milliseconds: 50));

    expect(
      keyB.currentState!.debugMessages.where((m) => m.text == 'Missed offline message').length,
      1,
    );
    // Zero ACK fallback timers started for seeded replay items.
    expect(keyB.currentState!.debugPendingAckAckCount, 0);

    await rtcA.dispose();
    await rtcB.dispose();
  });

  testWidgets('SettingsScreen exposes diagnostics scanner, relay presets, and custom trackers without redundant mode controls', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      const MaterialApp(
        home: SettingsScreen(initiallyExpandedAdvanced: true),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('NETWORK TRANSPORT PIPELINE MODE'), findsNothing);
    expect(find.textContaining('DARK WEB ONION MODE'), findsNothing);
    expect(find.text('TRACKER & RELAY DIAGNOSTICS'), findsOneWidget);
    expect(find.text('Scan Trackers & Relays'), findsOneWidget);
    expect(find.text('Ping'), findsOneWidget);
    expect(find.textContaining('Custom Swarm Trackers'), findsOneWidget);
  });

  test('RoomTorrentManager seeds multi-chunk disk file, transfers via pull window, and verifies SHA-256', () async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('tt_torrent_test_');
    final sourceFile = File('${tempDir.path}/big_archive.7z');
    final destFile = File('${tempDir.path}/downloaded_big_archive.7z');
    final managerA = RoomTorrentManager(usePersistedPaths: false);
    final managerB = RoomTorrentManager(usePersistedPaths: false);

    try {
      // 300 KB deterministic payload -> 5 pieces at 64 KB each (>1 download window of 4).
      final sourceBytes = Uint8List.fromList(
        List<int>.generate(300 * 1024, (i) => (i * 13 + 7) & 0xFF),
      );
      await sourceFile.writeAsBytes(sourceBytes, flush: true);

      Future<bool> deliverToB(Map<String, dynamic> pkt) async {
        return managerB.handleIncomingPacket(Map<String, dynamic>.from(pkt));
      }

      Future<bool> deliverToA(Map<String, dynamic> pkt) async {
        return managerA.handleIncomingPacket(Map<String, dynamic>.from(pkt));
      }

      managerA.bindSession(
        roomPin: 'familyline:121231',
        localClientId: 'seed_a',
        myHandle: 'Alice',
        sendDirectPacket: deliverToB,
        sendControlPacket: deliverToB,
      );
      managerB.bindSession(
        roomPin: 'familyline:121231',
        localClientId: 'leech_b',
        myHandle: 'Bob',
        sendDirectPacket: deliverToA,
        sendControlPacket: deliverToA,
      );

      final seeded = await managerA.createLocalSeed(
        fileName: 'big_archive.7z',
        filePath: sourceFile.path,
      );

      expect(seeded, isNotNull);
      expect(seeded!.state, RoomTorrentState.seeding);
      expect(seeded.totalPieces, 5);
      expect(managerB.torrents.length, 1);
      final remoteTorrent = managerB.torrents.first;
      expect(remoteTorrent.state, RoomTorrentState.available);
      expect(remoteTorrent.fileName, 'big_archive.7z');

      await managerB.startDownload(
        remoteTorrent.torrentId,
        targetPathOverride: destFile.path,
      );
      for (int i = 0; i < 40; i++) {
        if (remoteTorrent.state == RoomTorrentState.completed) break;
        await Future.delayed(const Duration(milliseconds: 25));
      }

      expect(remoteTorrent.state, RoomTorrentState.completed);
      expect(remoteTorrent.completedPieces.length, 5);
      expect(remoteTorrent.seederClientIds, containsAll(['seed_a', 'leech_b']));
      expect(seeded.seederClientIds, contains('leech_b'));
      expect(await destFile.readAsBytes(), sourceBytes);

      // Concurrent LAN burst regression test: fire all 5 pieces simultaneously without awaiting between them.
      final burstDest = File('${tempDir.path}/burst_concurrent.7z');
      final burstManager = RoomTorrentManager(usePersistedPaths: false);
      burstManager.bindSession(
        roomPin: 'familyline:121231',
        localClientId: 'leech_burst',
        myHandle: 'Carol',
        sendDirectPacket: (_) async => true,
        sendControlPacket: (_) async => true,
      );
      await burstManager.handleIncomingPacket({
        'type': '_torrent_announce',
        'torrent_id': seeded.torrentId,
        'file_name': 'big_archive.7z',
        'file_size': sourceBytes.length,
        'piece_size': RoomTorrentManager.defaultPieceSize,
        'total_pieces': 5,
        'file_sha256': seeded.fileSha256,
        'owner_handle': 'Alice',
        'owner_client_id': 'seed_a',
        'is_seeding': true,
        'client_id': 'seed_a',
      });
      final burstTorrent = burstManager.torrents.first;
      await burstManager.startDownload(burstTorrent.torrentId, targetPathOverride: burstDest.path);
      await Future.wait([
        for (int idx = 0; idx < 5; idx++)
          burstManager.handleIncomingPacket({
            'type': '_torrent_piece',
            'torrent_id': seeded.torrentId,
            'target_id': 'leech_burst',
            'piece_idx': idx,
            'total_pieces': 5,
            'file_bytes': Uint8List.sublistView(
              sourceBytes,
              idx * RoomTorrentManager.defaultPieceSize,
              (idx + 1) * RoomTorrentManager.defaultPieceSize > sourceBytes.length
                  ? sourceBytes.length
                  : (idx + 1) * RoomTorrentManager.defaultPieceSize,
            ),
            'client_id': 'seed_a',
          }),
      ]);
      expect(burstTorrent.state, RoomTorrentState.completed);
      expect(await burstDest.readAsBytes(), sourceBytes);
      await burstManager.clearSession();
      burstManager.dispose();
    } finally {
      await managerA.clearSession();
      await managerB.clearSession();
      managerA.dispose();
      managerB.dispose();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    }
  });

  testWidgets('TorrentsScreen displays loaded room torrents and Download controls', (WidgetTester tester) async {
    final manager = RoomTorrentManager(candidateRootsOverride: const []);
    manager.bindSession(
      roomPin: 'familyline:121231',
      localClientId: 'client_me',
      myHandle: 'Alex',
      sendDirectPacket: (_) async => true,
      sendControlPacket: (_) async => true,
    );

    await manager.handleIncomingPacket({
      'type': '_torrent_announce',
      'torrent_id': '0123456789abcdef0123456789abcdef01234567',
      'file_name': 'vacation_4k.mp4',
      'file_size': 52428800,
      'piece_size': 65536,
      'total_pieces': 800,
      'file_sha256': 'deadbeef',
      'owner_handle': 'Alice',
      'owner_client_id': 'client_alice',
      'is_seeding': true,
      'client_id': 'client_alice',
    });

    await tester.pumpWidget(
      MaterialApp(
        home: TorrentsScreen(
          manager: manager,
          activeRoomPin: 'familyline:121231',
          inActiveSession: true,
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Shared Files'), findsOneWidget);
    expect(find.text('Seed File'), findsOneWidget);
    expect(find.text('Seed Folder'), findsOneWidget);
    expect(find.text('vacation_4k.mp4'), findsOneWidget);
    expect(find.text('Download'), findsOneWidget);
    expect(find.text('Magnet'), findsOneWidget);
    expect(find.textContaining('50.00 MB'), findsOneWidget);

    await manager.clearSession();
    manager.dispose();
  });

  test('RoomTorrentManager seeds BEP-3 multi-file folder tree, transfers across piece boundaries, and verifies SHA-256', () async {
    expect(RoomTorrentManager.sanitizeRelativePath('../../Windows/System32/cmd.exe'), 'Windows/System32/cmd.exe');

    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('tt_folder_torrent_');
    final srcRoot = Directory('${tempDir.path}/src_bundle')..createSync();
    final dstRoot = Directory('${tempDir.path}/dst_bundle');
    final managerA = RoomTorrentManager(usePersistedPaths: false);
    final managerB = RoomTorrentManager(usePersistedPaths: false);

    try {
      final readmeFile = File('${srcRoot.path}/docs/readme.txt')..createSync(recursive: true);
      final part1File = File('${srcRoot.path}/media/part1.bin')..createSync(recursive: true);
      final part2File = File('${srcRoot.path}/media/sub/part2.bin')..createSync(recursive: true);
      final emptyFile = File('${srcRoot.path}/empty.flag')..createSync(recursive: true);

      final readmeBytes = Uint8List.fromList(utf8.encode('TextTalk multi-file BEP-3 folder torrent test!'));
      final part1Bytes = Uint8List.fromList(List<int>.generate(140 * 1024, (i) => (i * 7 + 3) & 0xFF));
      final part2Bytes = Uint8List.fromList(List<int>.generate(90 * 1024, (i) => (i * 11 + 5) & 0xFF));
      await readmeFile.writeAsBytes(readmeBytes, flush: true);
      await part1File.writeAsBytes(part1Bytes, flush: true);
      await part2File.writeAsBytes(part2Bytes, flush: true);
      await emptyFile.writeAsBytes(const [], flush: true);

      Future<bool> deliverToB(Map<String, dynamic> pkt) async {
        return managerB.handleIncomingPacket(Map<String, dynamic>.from(pkt));
      }

      Future<bool> deliverToA(Map<String, dynamic> pkt) async {
        return managerA.handleIncomingPacket(Map<String, dynamic>.from(pkt));
      }

      managerA.bindSession(
        roomPin: 'familyline:121231',
        localClientId: 'folder_seed_a',
        myHandle: 'Alice',
        sendDirectPacket: deliverToB,
        sendControlPacket: deliverToB,
      );
      managerB.bindSession(
        roomPin: 'familyline:121231',
        localClientId: 'folder_leech_b',
        myHandle: 'Bob',
        sendDirectPacket: deliverToA,
        sendControlPacket: deliverToA,
      );

      final seeded = await managerA.createLocalFolderSeed(dirPath: srcRoot.path);
      expect(seeded, isNotNull);
      expect(seeded!.isFolder, isTrue);
      expect(seeded.fileCount, 4);
      expect(seeded.state, RoomTorrentState.seeding);

      expect(managerB.torrents.length, 1);
      final remote = managerB.torrents.first;
      expect(remote.isFolder, isTrue);
      expect(remote.fileCount, 4);

      await managerB.startDownload(remote.torrentId, targetPathOverride: dstRoot.path);
      for (int i = 0; i < 60; i++) {
        if (remote.state == RoomTorrentState.completed) break;
        await Future.delayed(const Duration(milliseconds: 25));
      }

      expect(remote.state, RoomTorrentState.completed);
      expect(remote.seederClientIds, containsAll(['folder_seed_a', 'folder_leech_b']));
      expect(seeded.seederClientIds, contains('folder_leech_b'));

      expect(await File('${dstRoot.path}/docs/readme.txt').readAsBytes(), readmeBytes);
      expect(await File('${dstRoot.path}/media/part1.bin').readAsBytes(), part1Bytes);
      expect(await File('${dstRoot.path}/media/sub/part2.bin').readAsBytes(), part2Bytes);
      expect(await File('${dstRoot.path}/empty.flag').exists(), isTrue);
      expect(await File('${dstRoot.path}/empty.flag').length(), 0);
    } finally {
      await managerA.clearSession();
      await managerB.clearSession();
      managerA.dispose();
      managerB.dispose();
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    }
  });

  testWidgets('ChatScreen paperclip offers both Send File and Send Folder options', (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: ChatScreen(
          handle: 'Alex',
          roomPin: 'familyline:121231',
          onExit: () {},
          enableNetwork: false,
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.byIcon(Icons.attach_file));
    await tester.pumpAndSettle();

    expect(find.text('Send File'), findsOneWidget);
    expect(find.text('Send Folder (Torrent Swarm)'), findsOneWidget);
  });

  testWidgets('ChatScreen ignores stale cloud _torrent_announce replays from past sessions', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final manager = RoomTorrentManager(usePersistedPaths: false);
    final chatKey = GlobalKey<ChatScreenState>();
    await tester.pumpWidget(
      MaterialApp(
        home: ChatScreen(
          key: chatKey,
          handle: 'Alex',
          roomPin: 'familyline:121231',
          torrentManager: manager,
          onExit: () {},
          enableNetwork: false,
        ),
      ),
    );
    await tester.pump();

    final staleUnixTime = (DateTime.now().millisecondsSinceEpoch ~/ 1000) - 3600; // 1 hour ago
    await chatKey.currentState!.debugProcessIncomingPacket({
      'type': '_torrent_announce',
      'torrent_id': 'deadbeef0123456789abcdef0123456789abcdef',
      'file_name': 'old_session_ghost.exe',
      'file_size': 95000000,
      'piece_size': 65536,
      'total_pieces': 1450,
      'file_sha256': 'abc123',
      'owner_handle': 'AlexOld',
      'owner_client_id': 'c_old_ghost_session',
      'is_seeding': true,
      'client_id': 'c_old_ghost_session',
      '_relay_time': staleUnixTime,
    }, source: 'cloud');
    await tester.pump();

    expect(manager.torrents, isEmpty);
    expect(chatKey.currentState!.debugMessages.any((m) => m.text.contains('old_session_ghost.exe')), isFalse);

    await manager.clearSession();
    manager.dispose();
  });

  test('RoomTorrentManager rechecks existing file & folder on rejoin without redownloading', () async {
    final tempDir = Directory.systemTemp.createTempSync('tt_recheck_test_');
    final seedDir = Directory('${tempDir.path}/pc_seed')..createSync();
    final phoneDir = Directory('${tempDir.path}/phone_dl')..createSync();

    try {
      final mp3Bytes = Uint8List.fromList(List<int>.generate(200 * 1024, (i) => (i * 19 + 1) & 0xFF));
      final pcMp3 = File('${seedDir.path}/track.mp3');
      final phoneMp3 = File('${phoneDir.path}${Platform.pathSeparator}track.mp3');
      await pcMp3.writeAsBytes(mp3Bytes, flush: true);
      await phoneMp3.writeAsBytes(mp3Bytes, flush: true);

      // Simulate mismatched local file that should NOT falsely verify as complete.
      final badFile = File('${seedDir.path}/corrupt.bin');
      final badPhoneFile = File('${phoneDir.path}/corrupt.bin');
      await badFile.writeAsBytes(Uint8List.fromList([1, 2, 3, 4, 5]), flush: true);
      await badPhoneFile.writeAsBytes(Uint8List.fromList([9, 9, 9, 9, 9]), flush: true);

      final packetsToPc = <Map<String, dynamic>>[];
      final managerPc = RoomTorrentManager();
      final managerPhone = RoomTorrentManager(candidateRootsOverride: [phoneDir.path]);

      managerPc.bindSession(
        roomPin: 'familyline:121231',
        localClientId: 'pc_seeder',
        myHandle: 'Userpc',
        sendDirectPacket: (pkt) async => managerPhone.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
        sendControlPacket: (pkt) async => managerPhone.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
      );
      managerPhone.bindSession(
        roomPin: 'familyline:121231',
        localClientId: 'phone_rejoin',
        myHandle: 'Phone',
        sendDirectPacket: (pkt) async {
          packetsToPc.add(pkt);
          return managerPc.handleIncomingPacket(Map<String, dynamic>.from(pkt));
        },
        sendControlPacket: (pkt) async {
          packetsToPc.add(pkt);
          return managerPc.handleIncomingPacket(Map<String, dynamic>.from(pkt));
        },
      );

      final seededMp3 = await managerPc.createLocalSeed(fileName: 'track.mp3', filePath: pcMp3.path);
      expect(seededMp3, isNotNull);

      // Phone received _torrent_announce on rejoin -> auto-recheck verified SHA-256 on disk -> 100% + seeding!
      final phoneMp3Torrent = managerPhone.getById(seededMp3!.torrentId);
      expect(phoneMp3Torrent, isNotNull);
      expect(phoneMp3Torrent!.state, RoomTorrentState.completed);
      expect(phoneMp3Torrent.progress, 1.0);
      expect(phoneMp3Torrent.localPath, phoneMp3.path);
      expect(seededMp3.seederClientIds, contains('phone_rejoin'));
      expect(packetsToPc.any((p) => p['type'] == '_torrent_have'), isTrue);
      expect(packetsToPc.any((p) => p['type'] == '_torrent_req'), isFalse);

      // Mismatched hash file remains available (0%) rather than falsely marking complete.
      final seededBad = await managerPc.createLocalSeed(fileName: 'corrupt.bin', filePath: badFile.path);
      final phoneBad = managerPhone.getById(seededBad!.torrentId);
      expect(phoneBad!.state, RoomTorrentState.available);

      // Folder recheck: place exact copy of nested folder inside phoneDir and verify rejoin skips redownload.
      final pcFolder = Directory('${seedDir.path}/album')..createSync();
      final phoneFolder = Directory('${phoneDir.path}/album')..createSync();
      final track1 = Uint8List.fromList(List<int>.generate(75 * 1024, (i) => i & 0xFF));
      await File('${pcFolder.path}/sub/a.flac').create(recursive: true);
      await File('${pcFolder.path}/sub/a.flac').writeAsBytes(track1, flush: true);
      await File('${phoneFolder.path}/sub/a.flac').create(recursive: true);
      await File('${phoneFolder.path}/sub/a.flac').writeAsBytes(track1, flush: true);

      final seededFolder = await managerPc.createLocalFolderSeed(dirPath: pcFolder.path);
      final phoneFolderTorrent = managerPhone.getById(seededFolder!.torrentId);
      expect(phoneFolderTorrent, isNotNull);
      expect(phoneFolderTorrent!.state, RoomTorrentState.completed);
      expect(phoneFolderTorrent.progress, 1.0);
      expect(seededFolder.seederClientIds, contains('phone_rejoin'));

      await managerPc.clearSession();
      await managerPhone.clearSession();
      managerPc.dispose();
      managerPhone.dispose();
    } finally {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    }
  });

  test('ChatLogic.formatMessageTimestamp shows time today and date+time for previous days', () {
    final now = DateTime(2026, 12, 23, 14, 30);

    expect(
      ChatLogic.formatMessageTimestamp(DateTime(2026, 12, 23, 8, 5), now: now),
      '8:05 AM',
    );
    expect(
      ChatLogic.formatMessageTimestamp(DateTime(2026, 12, 23, 0, 0), now: now),
      '12:00 AM',
    );
    expect(
      ChatLogic.formatMessageTimestamp(DateTime(2026, 12, 23, 12, 9), now: now),
      '12:09 PM',
    );
    expect(
      ChatLogic.formatMessageTimestamp(DateTime(2026, 12, 22, 21, 5), now: now),
      'Dec 22, 9:05 PM',
    );
    expect(
      ChatLogic.formatMessageTimestamp(DateTime(2025, 12, 22, 9, 15), now: now),
      'Dec 22, 2025, 9:15 AM',
    );
  });

  testWidgets('ChatScreen renders timestamps on System, Joined room, and text bubbles', (WidgetTester tester) async {
    final manager = RoomTorrentManager(candidateRootsOverride: const []);
    final chatKey = GlobalKey<ChatScreenState>();
    await tester.pumpWidget(
      MaterialApp(
        home: ChatScreen(
          key: chatKey,
          handle: 'Alex',
          roomPin: 'familyline:121231',
          torrentManager: manager,
          onExit: () {},
          enableNetwork: false,
        ),
      ),
    );
    await tester.pump();

    // System "Connected to Room..." bubble should already show today's formatted timestamp.
    final systemMsg = chatKey.currentState!.debugMessages.first;
    final systemTsLabel = ChatLogic.formatMessageTimestamp(systemMsg.timestamp);
    expect(find.text('Connected to Room familyline (121231)! E2EE Active.'), findsOneWidget);
    expect(find.text(systemTsLabel), findsOneWidget);

    // Peer "Joined the chat room!" bubble from yesterday shows date and time.
    final yesterday = DateTime.now().subtract(const Duration(days: 1));
    final yesterdayTs = DateTime(yesterday.year, yesterday.month, yesterday.day, 15, 7);
    await chatKey.currentState!.debugProcessIncomingPacket({
      'type': 'text',
      'msg_id': 'join_peer_1',
      'sender': 'PhonePure',
      'text': '👋 Joined the chat room!',
      'timestamp': yesterdayTs.millisecondsSinceEpoch,
      'client_id': 'c_phone_pure',
    }, source: 'lan');
    await tester.pump();

    expect(find.text('👋 Joined the chat room!', findRichText: true), findsOneWidget);
    expect(find.text(ChatLogic.formatMessageTimestamp(yesterdayTs)), findsOneWidget);

    await manager.clearSession();
    manager.dispose();
  });

  testWidgets('Theme palette changes apply to Connection, Torrents, Settings, and Chat screens', (WidgetTester tester) async {
    final berlin = ThemeEngine.getThemeByName('Berlin Pulse');
    final paris = ThemeEngine.getThemeByName('Paris Twilight');
    final manager = RoomTorrentManager(candidateRootsOverride: const []);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeEngine.buildTheme(berlin),
        home: ConnectionScreen(onConnect: (_, __) {}),
      ),
    );
    await tester.pumpAndSettle();
    final connScaffold = tester.widget<Scaffold>(find.byType(Scaffold));
    expect(connScaffold.backgroundColor, berlin.backgroundColor);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeEngine.buildTheme(paris),
        home: TorrentsScreen(manager: manager, activeRoomPin: 'demo:1234', inActiveSession: false),
      ),
    );
    await tester.pumpAndSettle();
    final torrentScaffold = tester.widget<Scaffold>(find.byType(Scaffold));
    expect(torrentScaffold.backgroundColor, paris.backgroundColor);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeEngine.buildTheme(berlin),
        home: SettingsScreen(onThemeCityChanged: (_) {}),
      ),
    );
    await tester.pumpAndSettle();
    final settingsScaffold = tester.widget<Scaffold>(find.byType(Scaffold));
    expect(settingsScaffold.backgroundColor, berlin.backgroundColor);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeEngine.buildTheme(paris),
        home: ChatScreen(
          handle: 'Alex',
          roomPin: 'demo:1234',
          torrentManager: manager,
          onExit: () {},
          enableNetwork: false,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final chatScaffold = tester.widget<Scaffold>(find.byType(Scaffold));
    final chatAppBar = tester.widget<AppBar>(find.byType(AppBar));
    expect(chatScaffold.backgroundColor, paris.backgroundColor);
    expect(chatAppBar.backgroundColor, paris.cardColor);

    await manager.clearSession();
    manager.dispose();
  });

  test('normalizeCustomRelayUrl and saveActiveRelay handle ntfy URLs and bearer tokens cleanly', () async {
    SharedPreferences.setMockInitialValues({});
    expect(
      ChatLogic.normalizeCustomRelayUrl('ntfy.example.com'),
      'https://ntfy.example.com',
    );
    expect(
      ChatLogic.normalizeCustomRelayUrl('192.168.1.40', '8080'),
      'http://192.168.1.40:8080',
    );
    expect(
      ChatLogic.normalizeCustomRelayUrl('https://ntfy.myhost.org/', ''),
      'https://ntfy.myhost.org',
    );

    await ChatLogic.saveActiveRelay('Custom (ntfy.example.com)', 'https://ntfy.example.com', 'tk_secret123');
    final saved = await ChatLogic.loadActiveRelay();
    expect(saved['url'], 'https://ntfy.example.com');
    expect(saved['public_key'], 'tk_secret123');

    // Clearing the optional token removes it from storage instead of keeping stale value.
    await ChatLogic.saveActiveRelay('Custom (ntfy.example.com)', 'https://ntfy.example.com', '');
    final cleared = await ChatLogic.loadActiveRelay();
    expect(cleared['public_key'], '');
  });

  testWidgets('SettingsScreen exposes Custom Self-Hosted ntfy Relay and Custom Swarm Trackers without RustDesk placeholders', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(const MaterialApp(home: SettingsScreen(initiallyExpandedAdvanced: true)));
    await tester.pumpAndSettle();

    expect(find.text('Custom Self-Hosted ntfy Relay:'), findsOneWidget);
    expect(find.text('Custom Swarm Trackers (wss://):'), findsOneWidget);
    expect(find.text('Save Custom ntfy Relay'), findsOneWidget);
    expect(find.text('Save Trackers'), findsOneWidget);
    expect(find.textContaining('21116'), findsNothing);
    expect(find.textContaining('Server Public Key'), findsNothing);
  });

  test('Every file size including tiny files uses RoomTorrentManager uniformly', () async {
    expect(RoomTorrentManager.autoTorrentThresholdBytes, 0);

    final tinyBytes = Uint8List.fromList(utf8.encode('hello world!'));
    final peerManager = RoomTorrentManager(candidateRootsOverride: const []);
    final seederManager = RoomTorrentManager(candidateRootsOverride: const []);

    seederManager.bindSession(
      roomPin: 'tiny:999',
      localClientId: 'seeder_1',
      myHandle: 'Seeder',
      sendDirectPacket: (pkt) async => peerManager.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
      sendControlPacket: (pkt) async => peerManager.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
    );
    peerManager.bindSession(
      roomPin: 'tiny:999',
      localClientId: 'peer_1',
      myHandle: 'Peer',
      sendDirectPacket: (pkt) async => seederManager.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
      sendControlPacket: (pkt) async => seederManager.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
    );

    final torrent = await seederManager.createLocalSeed(
      fileName: 'note.txt',
      fileSize: tinyBytes.length,
      bytes: tinyBytes,
    );
    expect(torrent, isNotNull);
    expect(torrent!.totalPieces, 1);
    expect(peerManager.torrents.length, 1);
    expect(peerManager.torrents.first.fileName, 'note.txt');
    expect(peerManager.torrents.first.fileSize, tinyBytes.length);

    await seederManager.clearSession();
    await peerManager.clearSession();
    seederManager.dispose();
    peerManager.dispose();
  });

  testWidgets('App keeps default font for standard text and scopes NotoColorEmoji strictly to emojis', (WidgetTester tester) async {
    final theme = ThemeEngine.buildTheme(ThemeEngine.themes.first);
    expect(theme.textTheme.bodyMedium?.fontFamilyFallback, isNot(contains('NotoColorEmoji')));

    const baseStyle = TextStyle(color: Colors.white, fontSize: 14);
    final mixedSpan = EmojiSuitePicker.buildMixedTextSpan('Hi 123 🔥', baseStyle);
    final children = mixedSpan.children!.cast<TextSpan>();
    expect(children.length, 2);
    expect(children[0].text, 'Hi 123 ');
    expect(children[0].style?.fontFamily, isNull);
    expect(children[1].text, '🔥');
    expect(children[1].style?.fontFamily, 'NotoColorEmoji');

    final manager = RoomTorrentManager(candidateRootsOverride: const []);
    await tester.pumpWidget(
      MaterialApp(
        theme: theme,
        home: ChatScreen(
          handle: 'Alex',
          roomPin: 'emoji:123',
          torrentManager: manager,
          onExit: () {},
          enableNetwork: false,
        ),
      ),
    );
    await tester.pump();

    await tester.tap(find.byTooltip('Emoji Suite'));
    await tester.pumpAndSettle();

    expect(find.text('Smileys'), findsOneWidget);
    expect(find.text('Tech'), findsOneWidget);

    await tester.tap(find.text('Tech'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('🛸'));
    await tester.pump();

    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.controller?.text, '🛸');

    await tester.tap(find.byTooltip('Backspace'));
    await tester.pump();
    expect(field.controller?.text, '');

    await manager.clearSession();
    manager.dispose();

    // On Windows Desktop, native Segoe UI Emoji must be selected so bundled COLRv1 never blanks spans.
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    try {
      expect(ThemeEngine.emojiFontFamily, 'Segoe UI Emoji');
      expect(ThemeEngine.emojiFontFallback, contains('Segoe UI Emoji'));
      expect(ThemeEngine.emojiFontFallback, isNot(contains('NotoColorEmoji')));
      final winSpan = EmojiSuitePicker.buildMixedTextSpan('Hi 👋', baseStyle);
      final winChildren = winSpan.children!.cast<TextSpan>();
      expect(winChildren[0].style?.fontFamily, isNull);
      expect(winChildren[1].style?.fontFamily, 'Segoe UI Emoji');
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('ConnectionScreen shows saved conversations with previews, share invite, and tap to open', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      ChatLogic.keyHandle: 'Userpc',
      ChatLogic.keyPin: 'pc:123456',
      ChatLogic.keyRecentPeers: ['pc:123456', 'familyline:121231'],
    });
    await ChatLogic.saveRoomLastPreview(
      'familyline:121231',
      text: 'Mom: See you soon!',
      timestamp: DateTime.now(),
    );

    String? joinedRoom;
    await tester.pumpWidget(
      MediaQuery(
        data: const MediaQueryData(size: Size(360, 740)),
        child: MaterialApp(
          home: ConnectionScreen(
            onConnect: (_, room) => joinedRoom = room,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('pc'), findsOneWidget);
    expect(find.text('familyline'), findsOneWidget);
    expect(find.text('Mom: See you soon!'), findsOneWidget);
    expect(find.text('Start chat'), findsOneWidget);

    await tester.tap(find.text('familyline'));
    await tester.pumpAndSettle();
    expect(joinedRoom, 'familyline:121231');
    expect(tester.takeException(), isNull);
  });

  testWidgets('ConnectionScreen joins from unified tt1 invite token and legacy magnet URI, rejecting file torrents', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    String? connectedHandle;
    String? connectedRoomKey;
    RoomTransportMode? connectedMode;

    const onionHost = 'pb5fb6boubpb5fb6boubpb5fb6boubpb5fb6boubpb5fb6boubpb5fbq.onion:8889';
    final token = ChatLogic.encodeInviteToken(
      'familyline:121231',
      mode: RoomTransportMode.onion,
      onionEndpoint: onionHost,
    );
    final decoded = ChatLogic.decodeInviteToken(token);
    expect(decoded, isNotNull);
    expect(decoded!.roomKey, 'familyline:121231');
    expect(decoded.mode, RoomTransportMode.onion);
    expect(decoded.onionEndpoint, onionHost);

    await tester.pumpWidget(
      MaterialApp(
        home: ConnectionScreen(
          onConnect: (handle, roomKey) {
            connectedHandle = handle;
            connectedRoomKey = roomKey;
          },
          onConnectWithMode: (handle, roomKey, mode) {
            connectedHandle = handle;
            connectedRoomKey = roomKey;
            connectedMode = mode;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Start chat'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'e.g. Mom or Alex'), 'Mom');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.widgetWithText(TextField, 'Paste invite code (tt1:...)'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Paste invite code (tt1:...)'), token);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.widgetWithText(ElevatedButton, 'Join Chat'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ElevatedButton, 'Join Chat'));
    await tester.pumpAndSettle();

    expect(connectedHandle, 'Mom');
    expect(connectedRoomKey, 'familyline:121231');
    expect(connectedMode, RoomTransportMode.onion);
    expect(await ChatLogic.loadRoomOnionPeer('familyline:121231'), onionHost);

    // File/folder torrent magnets without a room secret x.tt= must NOT open a fake chat room.
    const fileMagnet =
        'magnet:?xt=urn:btih:9c2961779f649b18a329ed9fbd703c7c0d49599f&dn=test01&xl=281841&tr=wss%3A%2F%2Ftracker.openwebtorrent.com';
    expect(ChatLogic.decodeInviteToken(fileMagnet), isNull);

    connectedRoomKey = null;
    await tester.tap(find.text('Start chat'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Paste invite code (tt1:...)'), fileMagnet);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.widgetWithText(ElevatedButton, 'Join Chat'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ElevatedButton, 'Join Chat'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(connectedRoomKey, isNull);

    // Legacy room magnets still decode and connect cleanly.
    final legacyMagnet = ChatLogic.buildMagnetUri('familyline:121231');
    await tester.tap(find.text('Start chat'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Paste invite code (tt1:...)'), legacyMagnet);
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.widgetWithText(ElevatedButton, 'Join Chat'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(ElevatedButton, 'Join Chat'));
    await tester.pumpAndSettle();
    expect(connectedRoomKey, 'familyline:121231');
  });

  test('RoomTorrentManager uploader remembers original file and folder paths across leave and rejoin', () async {
    SharedPreferences.setMockInitialValues({});
    final tempDir = Directory.systemTemp.createTempSync('tt_uploader_rejoin_');
    final pickerCacheDir = Directory('${tempDir.path}/picker_cache')..createSync();
    final unrelatedDlDir = Directory('${tempDir.path}/empty_dl')..createSync();

    try {
      final photoBytes = Uint8List.fromList(List<int>.generate(140 * 1024, (i) => (i * 11 + 5) & 0xFF));
      final pickedPhoto = File('${pickerCacheDir.path}/IMG_20261123.jpg');
      await pickedPhoto.writeAsBytes(photoBytes, flush: true);

      final pickedFolder = Directory('${pickerCacheDir.path}/trip_shots')..createSync();
      await File('${pickedFolder.path}/sub/shot1.bin').create(recursive: true);
      await File('${pickedFolder.path}/sub/shot1.bin').writeAsBytes(photoBytes.sublist(0, 70000), flush: true);

      final pcPackets = <Map<String, dynamic>>[];
      final uploaderInitial = RoomTorrentManager(
        candidateRootsOverride: [unrelatedDlDir.path],
        usePersistedPaths: true,
      );
      final peerPc = RoomTorrentManager(
        candidateRootsOverride: [unrelatedDlDir.path],
        usePersistedPaths: false,
      );

      uploaderInitial.bindSession(
        roomPin: 'test5:123456',
        localClientId: 'power_client',
        myHandle: 'power',
        sendDirectPacket: (pkt) async => peerPc.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
        sendControlPacket: (pkt) async {
          pcPackets.add(pkt);
          return peerPc.handleIncomingPacket(Map<String, dynamic>.from(pkt));
        },
      );
      peerPc.bindSession(
        roomPin: 'test5:123456',
        localClientId: 'pc_client',
        myHandle: 'Userpc',
        sendDirectPacket: (pkt) async => true,
        sendControlPacket: (pkt) async => true,
      );

      final seededFile = await uploaderInitial.createLocalSeed(
        fileName: 'IMG_20261123.jpg',
        filePath: pickedPhoto.path,
      );
      final seededFolder = await uploaderInitial.createLocalFolderSeed(
        dirPath: pickedFolder.path,
      );
      expect(seededFile, isNotNull);
      expect(seededFolder, isNotNull);
      // Allow fire-and-forget SharedPreferences writes to settle.
      await Future<void>.delayed(const Duration(milliseconds: 50));

      final fileAnnounce = pcPackets.firstWhere(
        (p) => p['type'] == '_torrent_announce' && p['torrent_id'] == seededFile!.torrentId,
      );
      final folderAnnounce = pcPackets.firstWhere(
        (p) => p['type'] == '_torrent_announce' && p['torrent_id'] == seededFolder!.torrentId,
      );

      // Uploader exits chat room (clears manager memory) and rejoins later.
      await uploaderInitial.clearSession();
      uploaderInitial.dispose();

      final rejoinPackets = <Map<String, dynamic>>[];
      final uploaderRejoined = RoomTorrentManager(
        candidateRootsOverride: [unrelatedDlDir.path],
        usePersistedPaths: true,
      );
      uploaderRejoined.bindSession(
        roomPin: 'test5:123456',
        localClientId: 'power_client',
        myHandle: 'power',
        sendDirectPacket: (pkt) async {
          rejoinPackets.add(pkt);
          return true;
        },
        sendControlPacket: (pkt) async {
          rejoinPackets.add(pkt);
          return true;
        },
      );
      await Future<void>.delayed(const Duration(milliseconds: 60));

      // Even before any peer re-announces, both persisted seeded items re-verify at 100%!
      final restoredFile = uploaderRejoined.getById(seededFile!.torrentId);
      final restoredFolder = uploaderRejoined.getById(seededFolder!.torrentId);
      expect(restoredFile, isNotNull);
      expect(restoredFile!.state, RoomTorrentState.completed);
      expect(restoredFile.progress, 1.0);
      expect(restoredFile.localPath, pickedPhoto.path);
      expect(restoredFolder, isNotNull);
      expect(restoredFolder!.state, RoomTorrentState.completed);
      expect(restoredFolder.progress, 1.0);
      expect(restoredFolder.localPath, pickedFolder.path);

      // Also verify fresh rejoin when receiving _torrent_announce from peer with only local path memory.
      await uploaderRejoined.clearSession();
      uploaderRejoined.dispose();

      final uploaderFromAnnounce = RoomTorrentManager(
        candidateRootsOverride: [unrelatedDlDir.path],
        usePersistedPaths: true,
      );
      // Clear room metadata snapshot so restore only tests the local path lookup during peer announce.
      final prefs = await SharedPreferences.getInstance();
      final metaKeys = prefs.getKeys().where((k) => k.startsWith('tt_room_torrents_v1_')).toList();
      for (final k in metaKeys) {
        await prefs.remove(k);
      }

      final announcePackets = <Map<String, dynamic>>[];
      uploaderFromAnnounce.bindSession(
        roomPin: 'test5:123456',
        localClientId: 'power_client',
        myHandle: 'power',
        sendDirectPacket: (pkt) async {
          announcePackets.add(pkt);
          return true;
        },
        sendControlPacket: (pkt) async {
          announcePackets.add(pkt);
          return true;
        },
      );
      await uploaderFromAnnounce.handleIncomingPacket({
        ...fileAnnounce,
        'client_id': 'pc_client',
      });
      await uploaderFromAnnounce.handleIncomingPacket({
        ...folderAnnounce,
        'client_id': 'pc_client',
      });

      final recheckedFile = uploaderFromAnnounce.getById(seededFile.torrentId);
      final recheckedFolder = uploaderFromAnnounce.getById(seededFolder.torrentId);
      expect(recheckedFile!.state, RoomTorrentState.completed);
      expect(recheckedFile.progress, 1.0);
      expect(recheckedFile.localPath, pickedPhoto.path);
      expect(recheckedFolder!.state, RoomTorrentState.completed);
      expect(recheckedFolder.progress, 1.0);
      expect(recheckedFolder.localPath, pickedFolder.path);
      expect(announcePackets.where((p) => p['type'] == '_torrent_have').length, 2);
      expect(announcePackets.any((p) => p['type'] == '_torrent_req'), isFalse);

      await uploaderFromAnnounce.clearSession();
      await peerPc.clearSession();
      uploaderFromAnnounce.dispose();
      peerPc.dispose();
    } finally {
      if (await tempDir.exists()) {
        await tempDir.delete(recursive: true);
      }
    }
  });

  testWidgets('TorrentsScreen uses two-row header on mobile widths without overflow', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(360, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final manager = RoomTorrentManager(candidateRootsOverride: const []);
    manager.bindSession(
      roomPin: 'test5:123456',
      localClientId: 'mobile_ui',
      myHandle: 'power',
      sendDirectPacket: (_) async => true,
      sendControlPacket: (_) async => true,
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeEngine.buildTheme(ThemeEngine.themes[1]),
        home: TorrentsScreen(
          manager: manager,
          activeRoomPin: 'test5:123456',
          inActiveSession: true,
        ),
      ),
    );
    await tester.pump();
    expect(tester.takeException(), isNull);

    // Also verify compact mobile viewport fits subtitle, Seed File, and Seed Folder on row 2 even under Ahem monospace font.
    tester.view.physicalSize = const Size(540, 844);
    await tester.pump();

    final titleRect = tester.getRect(find.text('Shared Files'));
    final subtitleRect = tester.getRect(find.text('On-demand P2P files & folders shared inside the current room'));
    final seedFileRect = tester.getRect(find.text('Seed File'));
    final seedFolderRect = tester.getRect(find.text('Seed Folder'));

    // Title sits on its own top row above subtitle and Seed File / Seed Folder buttons.
    expect(titleRect.bottom, lessThanOrEqualTo(subtitleRect.top));
    expect(titleRect.bottom, lessThanOrEqualTo(seedFileRect.top));
    // Subtitle sits to the left of Seed File, which sits to the left of Seed Folder on mobile row 2.
    expect(subtitleRect.right, lessThanOrEqualTo(seedFileRect.left));
    expect(seedFileRect.right, lessThanOrEqualTo(seedFolderRect.left));
    expect(tester.takeException(), isNull);

    await manager.clearSession();
    manager.dispose();
  });

  testWidgets('Web in-memory torrent completion and Save File button trigger browser download', (WidgetTester tester) async {
    final savedDownloads = <({String name, Uint8List bytes})>[];
    final payload = Uint8List.fromList(List<int>.generate(90 * 1024, (i) => (i * 5 + 3) & 0xFF));

    final seeder = RoomTorrentManager(usePersistedPaths: false);
    final browserPeer = RoomTorrentManager(
      candidateRootsOverride: const [],
      usePersistedPaths: false,
      browserSaveOverride: (name, bytes) async {
        savedDownloads.add((name: name, bytes: bytes));
        return true;
      },
    );

    seeder.bindSession(
      roomPin: 'webroom:112233',
      localClientId: 'pc_seeder',
      myHandle: 'Userpc',
      sendDirectPacket: (pkt) => browserPeer.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
      sendControlPacket: (pkt) => browserPeer.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
    );
    browserPeer.bindSession(
      roomPin: 'webroom:112233',
      localClientId: 'web_client',
      myHandle: 'WebUser',
      sendDirectPacket: (pkt) => seeder.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
      sendControlPacket: (pkt) => seeder.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
    );

    final seeded = await seeder.createLocalSeed(
      fileName: 'web_clip.bin',
      bytes: payload,
    );
    expect(seeded, isNotNull);

    final webTorrent = browserPeer.getById(seeded!.torrentId)!;
    await browserPeer.startDownload(
      webTorrent.torrentId,
      targetPathOverride: 'web-memory://web_clip.bin',
    );
    for (int i = 0; i < 40; i++) {
      if (webTorrent.state == RoomTorrentState.completed) break;
      await tester.pump(const Duration(milliseconds: 25));
    }

    expect(webTorrent.state, RoomTorrentState.completed);
    expect(savedDownloads.length, 1);
    expect(savedDownloads.first.name, 'web_clip.bin');
    expect(savedDownloads.first.bytes, payload);

    await tester.pumpWidget(
      MaterialApp(
        home: TorrentsScreen(
          manager: browserPeer,
          activeRoomPin: 'webroom:112233',
          inActiveSession: true,
        ),
      ),
    );
    await tester.pump();

    expect(find.text('Save File'), findsOneWidget);
    await tester.tap(find.text('Save File'));
    await tester.pump();
    expect(savedDownloads.length, 2);

    await seeder.clearSession();
    await browserPeer.clearSession();
    seeder.dispose();
    browserPeer.dispose();
  });

  test('Uploader Delete removes torrent for everyone and blocks stale re-announce', () async {
    SharedPreferences.setMockInitialValues({});
    final payload = Uint8List.fromList(List<int>.generate(4096, (i) => i & 0xFF));

    final uploader = RoomTorrentManager(usePersistedPaths: false);
    final peer = RoomTorrentManager(usePersistedPaths: false, candidateRootsOverride: const []);

    String? uploaderDeletedCallbackId;
    String? peerDeletedCallbackId;

    uploader.bindSession(
      roomPin: 'delroom:654321',
      localClientId: 'pc_uploader',
      myHandle: 'Userpc',
      sendDirectPacket: (pkt) => peer.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
      sendControlPacket: (pkt) => peer.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
      onTorrentDeleted: (id) => uploaderDeletedCallbackId = id,
    );
    peer.bindSession(
      roomPin: 'delroom:654321',
      localClientId: 'phone_peer',
      myHandle: 'power',
      sendDirectPacket: (pkt) => uploader.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
      sendControlPacket: (pkt) => uploader.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
      onTorrentDeleted: (id) => peerDeletedCallbackId = id,
    );

    final seeded = await uploader.createLocalSeed(fileName: 'shared_note.txt', bytes: payload);
    expect(seeded, isNotNull);
    final tid = seeded!.torrentId;

    expect(uploader.isOriginalUploader(seeded), isTrue);
    expect(peer.getById(tid), isNotNull);
    expect(peer.isOriginalUploader(peer.getById(tid)!), isFalse);

    // Unauthorized non-uploader cannot delete for everyone.
    expect(await peer.deleteTorrentForRoom(tid), isFalse);
    expect(uploader.getById(tid), isNotNull);

    // Uploader deletes for everyone.
    expect(await uploader.deleteTorrentForRoom(tid), isTrue);
    expect(uploader.getById(tid), isNull);
    expect(peer.getById(tid), isNull);
    expect(uploaderDeletedCallbackId, tid);
    expect(peerDeletedCallbackId, tid);
    expect(uploader.isTorrentDeleted(tid), isTrue);
    expect(peer.isTorrentDeleted(tid), isTrue);

    // A stale seeder rejoining later with an older _torrent_announce is ignored and purged.
    final staleSeeder = RoomTorrentManager(usePersistedPaths: false);
    final deletedBackPackets = <Map<String, dynamic>>[];
    staleSeeder.bindSession(
      roomPin: 'delroom:654321',
      localClientId: 'stale_phone',
      myHandle: 'pure',
      sendDirectPacket: (_) async => true,
      sendControlPacket: (_) async => true,
    );
    await uploader.handleIncomingPacket({
      'type': '_torrent_announce',
      'torrent_id': tid,
      'file_name': 'shared_note.txt',
      'file_size': payload.length,
      'piece_size': RoomTorrentManager.defaultPieceSize,
      'total_pieces': 1,
      'file_sha256': seeded.fileSha256,
      'owner_handle': 'Userpc',
      'owner_client_id': 'pc_uploader',
      'created_at_ms': seeded.createdAt.millisecondsSinceEpoch,
      'is_seeding': true,
      'client_id': 'stale_phone',
    });
    // Still absent on uploader; let peer re-announce back and verify tombstone holds.
    expect(uploader.getById(tid), isNull);

    // Re-seeding the exact same file explicitly by the uploader clears the tombstone.
    final reseeded = await uploader.createLocalSeed(fileName: 'shared_note.txt', bytes: payload);
    expect(reseeded, isNotNull);
    expect(uploader.isTorrentDeleted(tid), isFalse);
    expect(peer.getById(tid), isNotNull);
    expect(deletedBackPackets, isEmpty);

    await uploader.clearSession();
    await peer.clearSession();
    await staleSeeder.clearSession();
    uploader.dispose();
    peer.dispose();
    staleSeeder.dispose();
  });

  testWidgets('TorrentsScreen shows Delete for uploader and Remove for non-uploader peer', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final uploader = RoomTorrentManager(usePersistedPaths: false);
    final peer = RoomTorrentManager(usePersistedPaths: false, candidateRootsOverride: const []);

    uploader.bindSession(
      roomPin: 'uiroom:111222',
      localClientId: 'uploader_id',
      myHandle: 'Userpc',
      sendDirectPacket: (pkt) => peer.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
      sendControlPacket: (pkt) => peer.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
    );
    peer.bindSession(
      roomPin: 'uiroom:111222',
      localClientId: 'peer_id',
      myHandle: 'power',
      sendDirectPacket: (pkt) => uploader.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
      sendControlPacket: (pkt) => uploader.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
    );

    final seeded = await uploader.createLocalSeed(
      fileName: 'clip.txt',
      bytes: Uint8List.fromList(utf8.encode('hello world')),
    );
    expect(seeded, isNotNull);

    // Non-uploader sees compact Remove with icon, not Delete.
    await tester.pumpWidget(
      MaterialApp(
        home: TorrentsScreen(
          manager: peer,
          activeRoomPin: 'uiroom:111222',
          inActiveSession: true,
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Remove'), findsOneWidget);
    expect(find.byIcon(Icons.remove_circle_outline), findsOneWidget);
    expect(tester.widget<Text>(find.text('Remove')).style?.fontSize, 10);
    expect(find.text('Delete'), findsNothing);

    // Uploader sees Delete with trash icon, not Remove, and tapping Delete clears both uploader and peer.
    await tester.pumpWidget(
      MaterialApp(
        home: TorrentsScreen(
          manager: uploader,
          activeRoomPin: 'uiroom:111222',
          inActiveSession: true,
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Delete'), findsOneWidget);
    expect(find.byIcon(Icons.delete_outline), findsOneWidget);
    expect(find.text('Remove'), findsNothing);

    await tester.tap(find.text('Delete'));
    await tester.pump();

    expect(uploader.torrents, isEmpty);
    expect(peer.torrents, isEmpty);

    await uploader.clearSession();
    await peer.clearSession();
    uploader.dispose();
    peer.dispose();
  });

  test('Persisted createdByMe keeps Delete authority after uploader restart with new clientId', () async {
    SharedPreferences.setMockInitialValues({});
    final tmpDir = await Directory.systemTemp.createTemp('tt_owner_restart_');
    addTearDown(() async {
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });
    final testFile = File('${tmpDir.path}${Platform.pathSeparator}restart_photo.bin');
    await testFile.writeAsBytes(Uint8List.fromList(List<int>.generate(2048, (i) => i & 0xFF)));

    final firstSession = RoomTorrentManager(
      candidateRootsOverride: [tmpDir.path],
      usePersistedPaths: true,
    );
    final peer = RoomTorrentManager(usePersistedPaths: false, candidateRootsOverride: const []);

    firstSession.bindSession(
      roomPin: 'persistdel:998877',
      localClientId: 'old_pc_id',
      myHandle: 'Userpc',
      sendDirectPacket: (pkt) => peer.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
      sendControlPacket: (pkt) => peer.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
    );
    peer.bindSession(
      roomPin: 'persistdel:998877',
      localClientId: 'peer_id',
      myHandle: 'power',
      sendDirectPacket: (_) async => true,
      sendControlPacket: (_) async => true,
    );

    final seeded = await firstSession.createLocalSeed(
      fileName: 'restart_photo.bin',
      filePath: testFile.path,
    );
    expect(seeded, isNotNull);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    await firstSession.clearSession();
    firstSession.dispose();

    // Simulate app restart with a brand new clientId.
    final restartedSession = RoomTorrentManager(
      candidateRootsOverride: [tmpDir.path],
      usePersistedPaths: true,
    );
    restartedSession.bindSession(
      roomPin: 'persistdel:998877',
      localClientId: 'new_pc_id_after_restart',
      myHandle: 'Userpc',
      sendDirectPacket: (pkt) => peer.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
      sendControlPacket: (pkt) => peer.handleIncomingPacket(Map<String, dynamic>.from(pkt)),
    );

    for (int i = 0; i < 20; i++) {
      if (restartedSession.getById(seeded!.torrentId) != null) break;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    final restored = restartedSession.getById(seeded!.torrentId);
    expect(restored, isNotNull);
    expect(restored!.createdByMe, isTrue);
    expect(restartedSession.isOriginalUploader(restored), isTrue);

    // Deleting after restart still propagates original ownerClientId so peer accepts and purges it.
    expect(await restartedSession.deleteTorrentForRoom(seeded.torrentId), isTrue);
    expect(restartedSession.getById(seeded.torrentId), isNull);
    expect(peer.getById(seeded.torrentId), isNull);

    await restartedSession.clearSession();
    await peer.clearSession();
    restartedSession.dispose();
    peer.dispose();
  });

  testWidgets('Dark-on-dark Onion theme override preserves underlying city theme', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      ChatLogic.keySelectedCityTheme: 'Paris Twilight',
      ChatLogic.keyOnionMode: false,
      'user_name': 'Mom',
    });
    ChatLogic.testRelayBus = InMemoryRelayBus();
    addTearDown(() {
      ChatLogic.testRelayBus = null;
    });

    await tester.pumpWidget(const TextTalkApp());
    await tester.pumpAndSettle();

    final paris = ThemeEngine.getThemeByName('Paris Twilight');
    MaterialApp app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(app.theme!.scaffoldBackgroundColor, paris.backgroundColor);

    await tester.tap(find.text('Start chat'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('🧅 Dark Web'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('🧅 Dark Web'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Chat Name (e.g. Family Chat)'), 'stealth');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Create Chat'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create Chat'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(app.theme!.scaffoldBackgroundColor, ThemeEngine.onionStealthTheme.backgroundColor);
    expect(app.theme!.cardColor, ThemeEngine.onionStealthTheme.cardColor);
    expect(app.theme!.colorScheme.primary, ThemeEngine.onionStealthTheme.primaryAccent);
    expect(await ChatLogic.loadThemeCity(), 'Paris Twilight');

    // Exiting Dark Web chat back to Home restores the preserved city theme cleanly.
    await tester.tap(find.byTooltip('Back to Chats'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(app.theme!.scaffoldBackgroundColor, paris.backgroundColor);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 8));
  });

  test('Room magnet encodes and parses v3 .onion endpoints cleanly', () {
    const onionHost = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.onion';
    expect(ChatLogic.isValidOnionHost(onionHost), isTrue);
    expect(ChatLogic.isValidOnionHost('short.onion'), isFalse);
    expect(ChatLogic.isOnionRelayUrl('http://$onionHost:8080'), isTrue);

    final parsedEp = ChatLogic.parseOnionEndpoint('$onionHost:9001');
    expect(parsedEp, isNotNull);
    expect(parsedEp!.host, onionHost);
    expect(parsedEp.port, 9001);

    final magnet = ChatLogic.buildMagnetUri(
      'darkroom:918273',
      includeTrackers: false,
      onionEndpoint: '$onionHost:8889',
    );
    expect(magnet.contains('tr='), isFalse);
    expect(magnet.contains(onionHost), isFalse);

    final parsed = ChatLogic.parseMagnetUri(magnet);
    expect(parsed, isNotNull);
    expect(parsed!.roomKey, 'darkroom:918273');
    expect(parsed.trackers, isEmpty);
    expect(parsed.onionEndpoint, '$onionHost:8889');
  });

  test('TorOnionEngine SOCKS5 + P2pSocketEngine handles multiple .onion peers and trailing bytes', () async {
    const onionA = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.onion';
    const onionB = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb.onion';
    final requestedTargets = <String>[];
    final clientSockets = <Socket>[];

    final socksProxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    socksProxy.listen((conn) {
      clientSockets.add(conn);
      final buf = <int>[];
      int stage = 0;
      conn.listen((data) {
        buf.addAll(data);
        if (stage == 0 && buf.length >= 3) {
          expect(buf.sublist(0, 3), [0x05, 0x01, 0x00]);
          buf.removeRange(0, 3);
          stage = 1;
          conn.add(const [0x05, 0x00]);
        }
        if (stage == 1 && buf.length >= 5) {
          final hostLen = buf[4];
          if (buf.length >= 5 + hostLen + 2) {
            final host = utf8.decode(buf.sublist(5, 5 + hostLen));
            final port = (buf[5 + hostLen] << 8) | buf[5 + hostLen + 1];
            requestedTargets.add('$host:$port');
            buf.removeRange(0, 5 + hostLen + 2);
            stage = 2;
            // Reply OK + trailing JSON message packed in the exact same write burst.
            final trailing = utf8.encode(
              '${jsonEncode({"type": "text", "client_id": "remote_$host", "text": "hi-from-$host"})}\n',
            );
            conn.add(Uint8List.fromList([
              0x05, 0x00, 0x00, 0x01, 127, 0, 0, 1, 0x22, 0xB9,
              ...trailing,
            ]));
          }
        }
      });
    });

    final receivedTexts = <String>[];
    final engine = P2pSocketEngine();
    final msgSub = engine.onP2pMessage.listen((pkt) {
      if (pkt['text'] != null) {
        receivedTexts.add(pkt['text'].toString());
      }
    });

    await engine.initSession(
      'oniontest:111111',
      'LocalNode',
      clientId: 'local_onion_client',
      tcpPortOverride: 0,
      enableBroadcast: false,
      enableStunProbe: false,
      loopbackOnly: true,
    );

    expect(await engine.connectToOnionPeer(onionA, 8889, socksPort: socksProxy.port), isTrue);
    expect(await engine.connectToOnionPeer(onionB, 8889, socksPort: socksProxy.port), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 120));

    expect(requestedTargets, ['$onionA:8889', '$onionB:8889']);
    expect(engine.activePeerCount, 2);
    expect(receivedTexts, containsAll(['hi-from-$onionA', 'hi-from-$onionB']));

    // Verify cookie ControlPort client against a local ControlPort server.
    final tempCookie = File('${Directory.systemTemp.path}/tt_test_cookie_${DateTime.now().microsecondsSinceEpoch}');
    await tempCookie.writeAsBytes(const [0xDE, 0xAD, 0xBE, 0xEF]);
    final ctrlServer = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    final seenCtrlCmds = <String>[];
    ctrlServer.listen((c) {
      c.listen((d) {
        for (final line in utf8.decode(d).split(RegExp(r'\r?\n'))) {
          final t = line.trim();
          if (t.isEmpty) continue;
          seenCtrlCmds.add(t);
          if (t.startsWith('AUTHENTICATE')) {
            c.write('250 OK\r\n');
          } else if (t.startsWith('ADD_ONION')) {
            c.write('250-ServiceID=cccccccccccccccccccccccccccccccccccccccccccccccccccccccc\r\n');
            c.write('250 OK\r\n');
          }
        }
      });
    });

    final reply = await tor_io.TorOnionEngine.sendControlCommand(
      host: '127.0.0.1',
      port: ctrlServer.port,
      cookieFilePath: tempCookie.path,
      command: 'ADD_ONION NEW:ED25519-V3 Flags=Detach Port=8889,127.0.0.1:${engine.boundTcpPort}',
    );
    expect(seenCtrlCmds.first, 'AUTHENTICATE deadbeef');
    expect(reply.first, contains('ServiceID='));

    await msgSub.cancel();
    engine.dispose();
    for (final s in clientSockets) {
      s.destroy();
    }
    await socksProxy.close();
    await ctrlServer.close();
    if (await tempCookie.exists()) {
      await tempCookie.delete();
    }
  });

  testWidgets('ChatScreen Onion Mode exposes unified invite and shared files controls', (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeEngine.buildTheme(ThemeEngine.onionStealthTheme),
        home: ChatScreen(
          handle: 'Ghost',
          roomPin: 'shadow:777777',
          enableNetwork: false,
          onionMode: true,
          onExit: () {},
        ),
      ),
    );
    await tester.pump();

    expect(find.byIcon(Icons.qr_code_2), findsOneWidget);
    expect(find.byIcon(Icons.folder_outlined), findsOneWidget);
    expect(find.textContaining('Connecting privately'), findsOneWidget);
    final chatState = tester.state<ChatScreenState>(find.byType(ChatScreen));
    expect(chatState.debugConnectionStatusText, contains('🧅'));
  });

  testWidgets('ChatScreen sorts delayed messages chronologically by sent timestamp while keeping System bubbles on top', (WidgetTester tester) async {
    final chatKey = GlobalKey<ChatScreenState>();
    await tester.pumpWidget(
      MaterialApp(
        home: ChatScreen(
          key: chatKey,
          handle: 'Userpc',
          roomPin: 'sortroom:123456',
          enableNetwork: false,
          onExit: () {},
        ),
      ),
    );
    await tester.pump();

    final now = DateTime.now();
    await chatKey.currentState!.debugProcessIncomingPacket({
      'type': 'text',
      'msg_id': 'msg_newer',
      'sender': 'power',
      'text': 'second_sent',
      'timestamp': now.subtract(const Duration(seconds: 10)).millisecondsSinceEpoch,
      'client_id': 'peer_power',
    }, source: 'lan');
    await chatKey.currentState!.debugProcessIncomingPacket({
      'type': 'text',
      'msg_id': 'msg_older_delayed',
      'sender': 'pure',
      'text': 'first_sent',
      'timestamp': now.subtract(const Duration(seconds: 60)).millisecondsSinceEpoch,
      'client_id': 'peer_pure',
    }, source: 'lan');
    await tester.pump();

    final msgs = chatKey.currentState!.debugMessages;
    expect(msgs.first.sender, 'System');
    final chatTexts = msgs.where((m) => m.sender != 'System').map((m) => m.text).toList();
    expect(chatTexts, ['first_sent', 'second_sent']);
  });

  testWidgets('Failed message auto-retries on Onion P2P connect and deduplicates peer count', (WidgetTester tester) async {
    final socketEngine = _FakeDeduplicatedOnionSocketEngine();

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeEngine.buildTheme(ThemeEngine.onionStealthTheme),
        home: ChatScreen(
          handle: 'Userpc',
          roomPin: 'room1:121231',
          enableNetwork: false,
          onionMode: true,
          localClientIdOverride: 'pc_client_1',
          socketEngineOverride: socketEngine,
          onExit: () {},
        ),
      ),
    );
    await tester.pump();

    // Wait-state before connecting: sending sets failed (!) when offline.
    await tester.enterText(find.widgetWithText(TextField, 'Type message...'), 'hi');
    await tester.tap(find.text('SEND'));
    await tester.pump();

    final chatState = tester.state<ChatScreenState>(find.byType(ChatScreen));
    final sentBubble = chatState.debugMessages.last;
    expect(sentBubble.text, 'hi');
    // With enableNetwork=false _sendText marks sent; simulate prior failed state when offline on real network.
    sentBubble.status = MessageStatus.failed;
    expect(sentBubble.status, MessageStatus.failed);

    // Later, 2 mutual sockets arrive for 1 peer_a and 1 socket for peer_b -> unique peer count = 2.
    socketEngine.simulateConnected(
      socketCount: 3,
      uniquePeerIds: {'peer_power', 'peer_pure'},
    );
    await tester.pump();

    expect(chatState.debugConnectionStatusText, '🧅 ONION P2P (2 PEERS)');
    expect(socketEngine.sentPackets.any((p) => p['type'] == 'text' && p['text'] == 'hi'), isTrue);
    expect(sentBubble.status, MessageStatus.sent);

    // Fresh _feed_item on peer side replies with ack when sent recently.
    await chatState.debugProcessIncomingPacket({
      'type': '_feed_item',
      'client_id': 'peer_power',
      'item': {
        'type': 'text',
        'msg_id': 'msg_fresh_feed',
        'client_id': 'peer_power',
        'sender': 'power',
        'text': 'hello',
        'timestamp': DateTime.now().millisecondsSinceEpoch,
      },
    }, source: 'lan');
    await tester.pump();

    expect(
      socketEngine.sentPackets.any((p) => p['type'] == 'ack' && p['msg_id'] == 'msg_fresh_feed'),
      isTrue,
    );
  });

  testWidgets('ChatScreen Onion Mode shows warming up then ready message and skips ntfy while warming up', (WidgetTester tester) async {
    final fakeTor = _FakeWarmupTorOnionEngine();

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeEngine.buildTheme(ThemeEngine.onionStealthTheme),
        home: ChatScreen(
          handle: 'Ghost',
          roomPin: 'shadow:777777',
          enableNetwork: false,
          onionMode: true,
          torOnionEngineOverride: fakeTor,
          onExit: () {},
        ),
      ),
    );
    await tester.pump();

    expect(find.text('🧅 Warming up Tor Onion...'), findsOneWidget);
    expect(find.text('🧅 Tor Onion ready!'), findsNothing);

    fakeTor.emitState(TorBootstrapState.bootstrapping, percent: 55);
    await tester.pump();
    await tester.pump();
    expect(find.text('🧅 Warming up Tor Onion (55%)...'), findsOneWidget);

    fakeTor.emitState(
      TorBootstrapState.ready,
      percent: 100,
      onionHost: 'v3readyhostaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaad.onion',
    );
    await tester.pump();
    await tester.pump();
    expect(find.text('🧅 Tor Onion ready!'), findsOneWidget);
    expect(find.textContaining('Warming up'), findsNothing);
  });

  testWidgets('ChatScreen re-entry generates distinct session client_id, sends empty _feed_have, and restores prior own messages', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    final fakeSocket = _FakeDeduplicatedOnionSocketEngine();

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeEngine.buildTheme(ThemeEngine.onionStealthTheme),
        home: ChatScreen(
          handle: 'Pure',
          roomPin: 'onionlab:869307',
          enableNetwork: false,
          onionMode: true,
          socketEngineOverride: fakeSocket,
          torOnionEngineOverride: _FakeWarmupTorOnionEngine(),
          onExit: () {},
        ),
      ),
    );
    await tester.pump();

    fakeSocket.simulateConnected(socketCount: 1, uniquePeerIds: {'peer_win'});
    await tester.pump();

    final havePackets = fakeSocket.sentPackets
        .where((p) => p['type'] == '_feed_have')
        .toList();
    expect(havePackets, isNotEmpty);
    final firstSessionClientId = havePackets.first['client_id'] as String;
    expect(firstSessionClientId, isNot(ChatLogic.myClientId));

    // Simulate peer replaying a message this same device sent during a previous room visit.
    fakeSocket.emitIncoming({
      'type': '_feed_item',
      'client_id': 'peer_win',
      'item': {
        'type': 'text',
        'msg_id': 'msg_prior_1',
        'sender': 'Pure',
        'text': 'from earlier session',
        'timestamp': DateTime.now().millisecondsSinceEpoch,
        'client_id': 'c_previous_mount_1',
        'origin_device_id': ChatLogic.myClientId,
        'feed_author': 'c_previous_mount_1',
        'feed_seq': 1,
      },
    });
    await tester.pump();
    await tester.pump();

    expect(find.text('from earlier session'), findsOneWidget);
    expect(find.text('You'), findsOneWidget);
  });

  testWidgets('MainTabShell respects Torrent Swarm room mode even when global onionMode is saved true', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      'tor_onion_mode': true,
      'user_name': 'Mom',
    });
    ChatLogic.testRelayBus = InMemoryRelayBus();
    addTearDown(() {
      ChatLogic.testRelayBus = null;
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeEngine.buildTheme(ThemeEngine.themes[0]),
        home: MainTabShell(
          activePalette: ThemeEngine.themes[0],
          onionMode: true,
          onThemeCityChanged: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Start chat'));
    await tester.pumpAndSettle();

    final swarmChip = find.text('Torrent Swarm');
    await tester.ensureVisible(swarmChip);
    await tester.tap(swarmChip);
    await tester.pumpAndSettle();

    final nameFields = find.byType(TextField);
    await tester.enterText(nameFields.last, 'familyauto');
    await tester.pumpAndSettle();

    final createBtn = find.text('Create Chat');
    await tester.ensureVisible(createBtn);
    await tester.tap(createBtn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.textContaining('Warming up Tor Onion'), findsNothing);
    expect(find.textContaining('Connecting privately'), findsNothing);
    expect(find.text('familyauto'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 8));
  });

  testWidgets('ConnectionScreen shows network badges, supports Edit Chat menu, and joins by room name + secret passkey', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      'user_name': 'Mom',
    });
    await ChatLogic.saveRecentPeer('kitchen:556677');
    await ChatLogic.saveRoomTransportMode('kitchen:556677', RoomTransportMode.ntfy);

    String? connectedRoomKey;
    RoomTransportMode? connectedMode;

    await tester.pumpWidget(
      MaterialApp(
        home: ConnectionScreen(
          onConnect: (h, k) => connectedRoomKey = k,
          onConnectWithMode: (h, k, m) {
            connectedRoomKey = k;
            connectedMode = m;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Room row shows its network badge cleanly.
    expect(find.text('kitchen'), findsOneWidget);
    expect(find.text('☁️ ntfy'), findsOneWidget);

    // Open hamburger/more menu -> Edit Chat -> switch network to Dark Web and rename.
    await tester.tap(find.byTooltip('Chat options'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit Chat'));
    await tester.pumpAndSettle();

    await tester.enterText(find.widgetWithText(TextField, 'Chat Name'), 'vault');
    await tester.enterText(find.widgetWithText(TextField, 'Secret Passkey'), '990011');
    await tester.tap(find.text('🧅 Dark Web'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Save Changes'));
    await tester.tap(find.text('Save Changes'));
    await tester.pumpAndSettle();

    expect(find.text('vault'), findsOneWidget);
    expect(find.text('🧅 Dark Web'), findsOneWidget);
    expect(await ChatLogic.loadRoomTransportMode('vault:990011'), RoomTransportMode.onion);

    // Start chat -> Join Existing Chat with Room Name + Secret Passkey (defaults to Torrent).
    await tester.tap(find.text('Start chat'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Room name'), 'porch');
    await tester.enterText(find.widgetWithText(TextField, 'Secret passkey'), '135790');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Join Chat'));
    await tester.tap(find.text('Join Chat'));
    await tester.pumpAndSettle();

    expect(connectedRoomKey, 'porch:135790');
    expect(connectedMode, RoomTransportMode.swarm);
  });

  testWidgets('ChatScreen compose TextField does not apply NotoColorEmoji fallback on Android', (WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeEngine.buildTheme(ThemeEngine.themes[0]),
        home: ChatScreen(
          handle: 'Mom',
          roomPin: 'family:123456',
          enableNetwork: false,
          onExit: () {},
        ),
      ),
    );
    await tester.pump();

    final textField = tester.widget<TextField>(find.byType(TextField));
    expect(textField.style?.fontFamilyFallback, isNull);
  });

  testWidgets('Back keeps room active with green dot, delivers background unread updates, and Leave Room shuts it down', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({
      'user_name': 'Mom',
    });
    ChatLogic.testRelayBus = InMemoryRelayBus();
    addTearDown(() {
      ChatLogic.testRelayBus = null;
    });

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeEngine.buildTheme(ThemeEngine.themes[0]),
        home: MainTabShell(
          activePalette: ThemeEngine.themes[0],
          onThemeCityChanged: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Create a Torrent room via Start chat.
    await tester.tap(find.text('Start chat'));
    await tester.pumpAndSettle();
    await tester.enterText(find.widgetWithText(TextField, 'Chat Name (e.g. Family Chat)'), 'den');
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Create Chat'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Create Chat'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('den'), findsOneWidget);

    // Hit Back -> returns to Home, keeping room active with green dot!
    await tester.tap(find.byTooltip('Back to Chats'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.text('TextTalk'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('Active room')), findsOneWidget);

    // Hamburger menu on Home shows Leave Room for active room -> tapping removes active dot!
    await tester.tap(find.byTooltip('Chat options'));
    await tester.pumpAndSettle();
    expect(find.text('Leave Room'), findsOneWidget);
    await tester.tap(find.text('Leave Room'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.bySemanticsLabel(RegExp('Active room')), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(seconds: 8));
  });

  test('buildOnionDiscoveryRelays pairs public relays with ntfy.envs.net and isolates custom relays', () {
    expect(
      ChatLogic.buildOnionDiscoveryRelays('https://ntfy.sh'),
      ['https://ntfy.sh', 'https://ntfy.envs.net'],
    );
    expect(
      ChatLogic.buildOnionDiscoveryRelays('https://ntfy.envs.net/'),
      ['https://ntfy.envs.net', 'https://ntfy.sh'],
    );
    expect(
      ChatLogic.buildOnionDiscoveryRelays('https://my-private-ntfy.example.com/'),
      ['https://my-private-ntfy.example.com'],
    );
  });

  test('listenCloudMessages preserves sinceOverride until an HTTP 200 succeeds', () async {
    SharedPreferences.setMockInitialValues({});
    ChatLogic.testRelayBus = null;
    final seenSinceParams = <String?>[];
    var calls = 0;

    final sub = ChatLogic.listenCloudMessages(
      'https://ntfy.sh',
      'room:pass',
      'Alice',
      sinceOverride: '5m',
      httpClientFactory: () => _StubFailOnceHttpClient((req) {
        calls++;
        seenSinceParams.add(req.url.queryParameters['since']);
        if (calls <= 2) {
          throw const SocketException('simulated tor exit timeout');
        }
        return http.StreamedResponse(
          Stream.fromIterable([utf8.encode('')]),
          200,
        );
      }),
    ).listen((_) {});

    await Future.delayed(const Duration(milliseconds: 2500));
    await sub.cancel();

    expect(seenSinceParams.length, greaterThanOrEqualTo(3));
    expect(seenSinceParams[0], '5m');
    expect(seenSinceParams[1], '5m');
    expect(seenSinceParams[2], '5m');
  });

  test('P2pSocketEngine reports isOnionTargetConnected false when disconnected', () {
    final engine = P2pSocketEngine();
    expect(engine.isOnionTargetConnected('hyo374nyasclawt3miwwbbxt7u2ept32i2efsuokbffmtpnyiplaz7yd.onion:8889'), isFalse);
    engine.dispose();
  });

  test('P2pSocketEngine rejects mismatched room_tag on _lan_hello handshake', () async {
    final roomA = P2pSocketEngine();
    final roomB = P2pSocketEngine();
    final receivedInRoomA = <Map<String, dynamic>>[];
    final sub = roomA.onP2pMessage.listen(receivedInRoomA.add);
    try {
      await roomA.initSession(
        'room-alpha:111111',
        'Alice',
        clientId: 'c_alpha',
        tcpPortOverride: 0,
        enableBroadcast: false,
        enableStunProbe: false,
        loopbackOnly: true,
      );
      await roomB.initSession(
        'room-beta:222222',
        'Bob',
        clientId: 'c_beta',
        tcpPortOverride: 0,
        enableBroadcast: false,
        enableStunProbe: false,
        loopbackOnly: true,
      );

      await roomB.connectToPeerIp('127.0.0.1', roomA.boundTcpPort, true);
      for (int i = 0; i < 30; i++) {
        if (!roomA.isDirectConnected && !roomB.isDirectConnected) break;
        await Future.delayed(const Duration(milliseconds: 25));
      }

      expect(roomA.isDirectConnected, isFalse);
      expect(roomB.isDirectConnected, isFalse);
      expect(roomA.connectedLanClientIds, isEmpty);
      expect(roomB.connectedLanClientIds, isEmpty);
      expect(receivedInRoomA, isEmpty);
    } finally {
      await sub.cancel();
      roomA.dispose();
      roomB.dispose();
    }
  });

  test('SwarmTrackerEngine re-announces offers for 3rd peer when incomplete exceeds open channels', () async {
    final hub = _FakeTrackerHub();
    final rtcA = _FakeRtcP2pEngine(localClientId: 'c_a', myHandle: 'Win');
    final rtcB = _FakeRtcP2pEngine(localClientId: 'c_b', myHandle: 'Apk');
    final rtcC = _FakeRtcP2pEngine(localClientId: 'c_c', myHandle: 'Web');
    rtcA.peerMirror = rtcB;
    rtcB.peerMirror = rtcA;

    final swarmA = SwarmTrackerEngine(
      roomPin: 'swarm3way:991122',
      localClientId: 'c_a',
      myHandle: 'Win',
      rtcEngine: rtcA,
      trackerUrls: const ['wss://fake.tracker'],
      socketConnector: hub.connect,
    );
    final swarmB = SwarmTrackerEngine(
      roomPin: 'swarm3way:991122',
      localClientId: 'c_b',
      myHandle: 'Apk',
      rtcEngine: rtcB,
      trackerUrls: const ['wss://fake.tracker'],
      socketConnector: hub.connect,
    );
    final swarmC = SwarmTrackerEngine(
      roomPin: 'swarm3way:991122',
      localClientId: 'c_c',
      myHandle: 'Web',
      rtcEngine: rtcC,
      trackerUrls: const ['wss://fake.tracker'],
      socketConnector: hub.connect,
    );

    try {
      // Simulate A and B already connected to each other before C joins.
      rtcA.setFakeOpenPeers({'c_b'});
      rtcB.setFakeOpenPeers({'c_a'});
      await swarmA.start();
      await swarmB.start();
      await Future.delayed(const Duration(milliseconds: 50));

      // Now C joins as the 3rd peer; tracker reports incomplete=3, so A/B re-announce offers.
      await swarmC.start();
      for (int i = 0; i < 40; i++) {
        if (rtcC.openPeerIds.isNotEmpty) break;
        await Future.delayed(const Duration(milliseconds: 25));
      }

      expect(rtcC.openPeerIds, isNotEmpty);
      expect(rtcA.openPeerIds.contains('c_c') || rtcB.openPeerIds.contains('c_c'), isTrue);
    } finally {
      await swarmA.dispose();
      await swarmB.dispose();
      await swarmC.dispose();
      await rtcA.dispose();
      await rtcB.dispose();
      await rtcC.dispose();
    }
  });
}

class _StubFailOnceHttpClient extends http.BaseClient {
  final http.StreamedResponse Function(http.BaseRequest req) _handler;
  _StubFailOnceHttpClient(this._handler);

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async => _handler(request);
}

class _FakeWarmupTorOnionEngine extends TorOnionEngine {
  final StreamController<String> _ctrl = StreamController<String>.broadcast();
  TorBootstrapState _state = TorBootstrapState.starting;
  int _pct = 0;
  String? _host;

  void emitState(TorBootstrapState next, {int percent = 0, String? onionHost}) {
    _state = next;
    _pct = percent;
    _host = onionHost;
    _ctrl.add(statusSummary);
  }

  @override
  TorBootstrapState get state => _state;

  @override
  int get bootstrapPercent => _pct;

  @override
  int get socksPort => _state == TorBootstrapState.ready ? 9050 : 0;

  @override
  int get httpTunnelPort => 9080;

  @override
  String? get localOnionHost => _host;

  @override
  int? get localVirtualPort => _host != null ? 8889 : null;

  @override
  bool get isReady => _state == TorBootstrapState.ready;

  @override
  Stream<String> get onStatusChanged => _ctrl.stream;

  @override
  Future<bool> start({
    required int targetLocalTcpPort,
    int virtualPort = 8889,
    String? savedPrivateKey,
    String? dataDirTag,
  }) async =>
      _state == TorBootstrapState.ready;

  @override
  Future<void> dispose() async {
    await _ctrl.close();
  }
}

class _FakeDeduplicatedOnionSocketEngine implements P2pSocketEngine {
  final StreamController<String> _statusCtrl = StreamController<String>.broadcast();
  final StreamController<Map<String, dynamic>> _msgCtrl = StreamController<Map<String, dynamic>>.broadcast();
  final List<Map<String, dynamic>> sentPackets = [];
  bool _connected = false;
  int _socketCount = 0;
  Set<String> _peerIds = const {};

  void simulateConnected({required int socketCount, required Set<String> uniquePeerIds}) {
    _connected = true;
    _socketCount = socketCount;
    _peerIds = uniquePeerIds;
    _statusCtrl.add(connectionStatusText);
  }

  void emitIncoming(Map<String, dynamic> packet) {
    _msgCtrl.add(packet);
  }

  @override
  SocketConnectionType get connectionType =>
      _connected ? SocketConnectionType.localWifiSocket : SocketConnectionType.cloudRelay;

  @override
  bool get isDirectConnected => _connected;

  @override
  int get boundTcpPort => 8889;

  @override
  int get activePeerCount => _socketCount;

  @override
  bool isOnionTargetConnected(String targetKey) => false;

  @override
  Set<String> get connectedLanClientIds => _peerIds;

  @override
  String get connectionStatusText => '';

  @override
  Stream<String> get onStatusChanged => _statusCtrl.stream;

  @override
  Stream<Map<String, dynamic>> get onP2pMessage => _msgCtrl.stream;

  @override
  Future<String?> discoverPublicNatCandidate() async => null;

  @override
  List<String> getLocalCandidates() => const [];

  @override
  Future<bool> connectToPeerIp(String peerIp, [int port = 8889, bool allowSelf = false]) async => false;

  @override
  Future<bool> connectToOnionPeer(
    String onionHost,
    int peerPort, {
    required int socksPort,
    String socksHost = '127.0.0.1',
    Duration timeout = const Duration(seconds: 40),
  }) async =>
      false;

  @override
  Future<void> initSession(
    String roomPin,
    String myHandle, {
    String? clientId,
    int? tcpPortOverride,
    int? udpPortOverride,
    bool enableBroadcast = true,
    bool enableStunProbe = true,
    bool loopbackOnly = false,
  }) async {}

  @override
  Future<bool> sendSocketData(Map<String, dynamic> packetDict) async {
    if (!_connected) return false;
    sentPackets.add(Map<String, dynamic>.from(packetDict));
    return true;
  }

  @override
  void dispose() {
    _statusCtrl.close();
    _msgCtrl.close();
  }
}

class _FakeRtcP2pEngine extends RtcP2pEngine {
  _FakeRtcP2pEngine? peerMirror;
  Set<String> _fakeOpenPeers = {};
  final StreamController<String> _fakeStatusCtrl = StreamController<String>.broadcast();
  final StreamController<Map<String, dynamic>> _fakeMsgCtrl = StreamController<Map<String, dynamic>>.broadcast();
  final Set<String> _pendingOffers = {};

  _FakeRtcP2pEngine({required super.localClientId, required super.myHandle})
      : super(sendSignal: (_) async => true);

  @override
  Stream<String> get onStatusChanged => _fakeStatusCtrl.stream;

  @override
  Stream<Map<String, dynamic>> get onMessage => _fakeMsgCtrl.stream;

  @override
  int get openChannelCount => _fakeOpenPeers.length;

  @override
  bool get isConnected => _fakeOpenPeers.isNotEmpty;

  @override
  Set<String> get openPeerIds => Set<String>.from(_fakeOpenPeers);

  void setFakeOpenPeers(Set<String> peers) {
    _fakeOpenPeers = Set<String>.from(peers);
    _fakeStatusCtrl.add(connectionStatusText);
  }

  @override
  Future<Map<String, String>?> createSwarmOffer(String offerId) async {
    _pendingOffers.add(offerId);
    return {'offer_id': offerId, 'sdp': 'v=0\r\na=fake-offer:$localClientId:$offerId\r\n'};
  }

  @override
  Future<String?> acceptSwarmOffer({required String peerClientId, required String sdp}) async {
    if (_fakeOpenPeers.contains(peerClientId)) return null;
    setFakeOpenPeers({..._fakeOpenPeers, peerClientId});
    return 'v=0\r\na=fake-answer:$localClientId:$peerClientId\r\n';
  }

  @override
  Future<bool> completeSwarmOffer({
    required String offerId,
    required String peerClientId,
    required String sdp,
  }) async {
    if (!_pendingOffers.remove(offerId)) return false;
    setFakeOpenPeers({..._fakeOpenPeers, peerClientId});
    return true;
  }

  @override
  Future<bool> sendPacket(Map<String, dynamic> packetDict) async {
    if (!isConnected) return false;
    peerMirror?._fakeMsgCtrl.add(Map<String, dynamic>.from(packetDict));
    return true;
  }

  @override
  Future<void> dispose() async {
    await _fakeStatusCtrl.close();
    await _fakeMsgCtrl.close();
    await super.dispose();
  }
}

class _FakeSwarmWs implements SwarmWebSocket {
  final _FakeTrackerHub hub;
  final StreamController<String> _incoming = StreamController<String>.broadcast();
  String? peerId;
  String? infoHash;

  _FakeSwarmWs(this.hub);

  @override
  Stream<String> get messages => _incoming.stream;

  @override
  void sendText(String text) {
    hub.handleClientFrame(this, text);
  }

  void pushServerText(String text) {
    if (!_incoming.isClosed) {
      _incoming.add(text);
    }
  }

  @override
  Future<void> close() async {
    hub.clients.remove(this);
    if (!_incoming.isClosed) await _incoming.close();
  }
}

class _FakeTrackerHub {
  final List<_FakeSwarmWs> clients = [];

  Future<SwarmWebSocket> connect(String url) async {
    final ws = _FakeSwarmWs(this);
    clients.add(ws);
    return ws;
  }

  void handleClientFrame(_FakeSwarmWs sender, String raw) {
    final msg = jsonDecode(raw) as Map<String, dynamic>;
    final hash = (msg['info_hash'] ?? '').toString();
    final peerId = (msg['peer_id'] ?? '').toString();
    sender.infoHash = hash;
    sender.peerId = peerId;

    final peersInRoom = clients.where((c) => c.infoHash == hash).toList();
    sender.pushServerText(jsonEncode({
      'action': 'announce',
      'info_hash': hash,
      'complete': 0,
      'incomplete': peersInRoom.length,
      'interval': 120,
    }));

    final offers = msg['offers'];
    if (offers is List && offers.isNotEmpty) {
      final others = peersInRoom.where((c) => c != sender && c.peerId != null).toList();
      for (int i = 0; i < others.length && i < offers.length; i++) {
        final offerEntry = offers[i] as Map<String, dynamic>;
        others[i].pushServerText(jsonEncode({
          'action': 'announce',
          'info_hash': hash,
          'peer_id': peerId,
          'offer_id': offerEntry['offer_id'],
          'offer': offerEntry['offer'],
        }));
      }
    }

    final toPeerId = msg['to_peer_id'];
    final answer = msg['answer'];
    if (toPeerId is String && answer != null) {
      for (final c in peersInRoom) {
        if (c.peerId == toPeerId) {
          c.pushServerText(jsonEncode({
            'action': 'announce',
            'info_hash': hash,
            'peer_id': peerId,
            'offer_id': msg['offer_id'],
            'answer': answer,
          }));
        }
      }
    }
  }
}
