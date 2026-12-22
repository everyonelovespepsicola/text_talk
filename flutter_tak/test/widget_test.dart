import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:text_talk_flutter/main.dart';
import 'package:text_talk_flutter/chat_logic.dart';
import 'package:text_talk_flutter/chat_screen.dart';
import 'package:text_talk_flutter/settings_screen.dart';
import 'package:text_talk_flutter/test_harness.dart';

void main() {
  testWidgets('TextTalk app smoke test', (WidgetTester tester) async {
    await tester.pumpWidget(const TextTalkApp());
    expect(find.text('[CONNECT]'), findsOneWidget);
    expect(find.text('[CHAT]'), findsOneWidget);
    expect(find.text('[SETTINGS]'), findsOneWidget);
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
      find.text('Connected to Room 324842! E2EE Active. Press CHIRP for alert.'),
      findsOneWidget,
    );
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
    expect(results.length, 6);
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
      if (find.textContaining('Results: 6 / 6 Passed').evaluate().isNotEmpty) break;
    }

    expect(find.textContaining('Results: 6 / 6 Passed'), findsOneWidget);
  });

  testWidgets('DNS Stealth is dormant and hidden in SettingsScreen', (WidgetTester tester) async {
    expect(ChatLogic.enableDnsStealthMode, isFalse);
    expect(await ChatLogic.sendDnsMessage('123456', {'type': 'text', 'text': 'hi'}), isFalse);

    await tester.pumpWidget(const MaterialApp(home: SettingsScreen()));
    await tester.pump();
    expect(find.textContaining('DNS Stealth'), findsNothing);
  });
}
