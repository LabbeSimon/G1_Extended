import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:g1_extended/screens/settings/feedback_screen.dart';
import 'package:g1_extended/services/feedback_outbox.dart';

void main() {
  late Completer<void> serverAnswers;
  late List<http.Request> posts;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FeedbackOutbox.storage = _MemoryStorage();
    PackageInfo.setMockInitialValues(
      appName: 'G1 Extended',
      packageName: 'fr.test',
      version: '1.2.4',
      buildNumber: '45',
      buildSignature: '',
    );
    posts = [];
    FeedbackOutbox.solver = (challenge, difficulty) async => 0;
    FeedbackOutbox.clientFactory = () => MockClient((request) async {
          // The server is slow: the user has all the time to walk away.
          await serverAnswers.future;
          if (request.url.path.endsWith('/challenge')) {
            return http.Response(
              jsonEncode({
                'challenge': '1.${'0' * 32}.1796852828.4.${'a' * 64}',
                'difficulty': 4,
                'expires': 1796852828,
              }),
              200,
            );
          }
          posts.add(request);
          return http.Response('{"ok":true}', 200);
        });
  });

  Future<void> openFeedback(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1600, 3200);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => const FeedbackScreen()),
          ),
          child: const Text('open'),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('leaving while it is sent does not offer it again',
      (tester) async {
    // Made here, in the test's own zone, so that completing it is seen.
    serverAnswers = Completer<void>();
    await openFeedback(tester);
    await tester.enterText(find.byType(TextField).first, 'Bigger font');
    await tester.tap(find.text('Send'));
    await tester.pump();
    await tester.pump();

    // Still sending: the user leaves.
    expect(find.text('Sending…'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(await FeedbackOutbox.singleton.entries(), hasLength(1));
    expect((await FeedbackDraft.load()).isEmpty, isTrue);

    // Back before the server answered: nothing to send twice.
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    final field =
        tester.widget<TextField>(find.byType(TextField).first);
    expect(field.controller!.text, isEmpty);

    serverAnswers.complete();
    await tester.pumpAndSettle();
    expect(posts, hasLength(1));
    expect(await FeedbackOutbox.singleton.entries(), isEmpty);
  });

  testWidgets('a draft reopened keeps the id it will be sent under',
      (tester) async {
    await const FeedbackDraft(
      id: '1b4e28ba-2fa1-41d2-883f-0016d3cca427',
      message: 'half written',
    ).save();
    serverAnswers = Completer<void>()..complete();

    await openFeedback(tester);
    await tester.tap(find.text('Send'));
    await tester.pumpAndSettle();

    expect(posts, hasLength(1));
    expect((jsonDecode(posts.single.body) as Map)['id'],
        '1b4e28ba-2fa1-41d2-883f-0016d3cca427');
  });

  testWidgets('the counter counts what the check before sending counts',
      (tester) async {
    await openFeedback(tester);
    // 1000 flags: 1000 on screen, 2000 code points, exactly the limit.
    await tester.enterText(
        find.byType(TextField).first, '\u{1F1EB}\u{1F1F7}' * 1000);
    await tester.pump();
    expect(find.text('2000/2000'), findsOneWidget);
    expect(find.textContaining('Keep it under'), findsNothing);

    await tester.enterText(
        find.byType(TextField).first, '${'\u{1F1EB}\u{1F1F7}' * 1000}!');
    await tester.pump();
    expect(find.text('2001/2000'), findsOneWidget);
    expect(find.textContaining('Keep it under'), findsOneWidget);
  });
}

class _MemoryStorage implements OutboxStorage {
  String? _content;

  @override
  Future<String?> read() async => _content;

  @override
  Future<void> write(String content) async => _content = content;
}
