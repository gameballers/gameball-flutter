import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gameball_sdk/gameball_sdk.dart';
import 'package:gameball_sdk/in_app_messaging/analytics/message_analytics.dart';
import 'package:gameball_sdk/in_app_messaging/models/gameball_audience.dart';
import 'package:gameball_sdk/in_app_messaging/personalisation/variable_source.dart';
import 'package:gameball_sdk/in_app_messaging/presentation/artwork_prefetcher.dart';
import 'package:gameball_sdk/in_app_messaging/source/message_parser.dart';
import 'package:gameball_sdk/in_app_messaging/source/message_source.dart';
import 'package:gameball_sdk/in_app_messaging/source/stub_message_source.dart';
import 'package:gameball_sdk/models/requests/event.dart';
import 'package:gameball_sdk/models/requests/gameball_config.dart';
import 'package:gameball_sdk/models/requests/initialize_customer_request.dart';
import 'package:gameball_sdk/models/requests/widget_context.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Reports every message's artwork as loaded.
///
/// `flutter_test` answers all HTTP with a 400, so the real prefetcher would
/// correctly find the fixtures' remote images unloadable and the module would
/// correctly suppress every campaign — leaving this suite nothing to assert.
/// Prefetch failure has its own coverage in the service and prefetcher tests.
class _ReadyArtwork implements ArtworkPrefetcher {
  @override
  Future<bool> prefetch(GameballInAppMessage message) async => true;
}

/// Reports no personalisation values.
///
/// The stub fixture carries no `{tokens}`, so the real source is never reached
/// and this changes nothing today. It is set anyway so the suite's independence
/// from the network is explicit rather than incidental — the day a fixture grows
/// a token, this is what stops that becoming a live request.
class _NoVariables implements VariableSource {
  @override
  Future<Map<String, String>> fetch(String customerId) async =>
      const <String, String>{};

  @override
  void clear() {}

  @override
  void retainOnly(Set<String> tokenNames) {}
}

/// Serves one hand-written campaign, for shapes the shared fixture has no
/// reason to carry.
class _OneCampaign implements GameballMessageSource {
  _OneCampaign(this.raw);

  final String raw;

  @override
  Future<GameballSyncResult> fetch(GameballAudience audience) async =>
      parseSyncResponse(raw);
}

/// Serves one hand-written payload and counts the syncs.
class _CountingSource implements GameballMessageSource {
  _CountingSource(this.raw);

  final String raw;
  int fetches = 0;

  @override
  Future<GameballSyncResult> fetch(GameballAudience audience) async {
    fetches++;
    return parseSyncResponse(raw);
  }
}

/// Drives the whole module through its real collaborators — the stub source,
/// the real parser, the real evaluator, the real overlay presenter and the real
/// modal — via the public `GameballApp` API only.
///
/// The unit tests each mock their neighbours, so this is what proves the wiring
/// between them. It is also the automated equivalent of the sample app's manual
/// walkthrough.
void main() {
  GameballApp app() => GameballApp.getInstance();

  /// Pumps a host app and opts in, returning once the session-start message has
  /// had a chance to appear.
  Future<GlobalKey<NavigatorState>> startWithHost(WidgetTester tester) async {
    final key = GlobalKey<NavigatorState>();
    app().init(GameballConfigBuilder().apiKey('test-key').lang('en').build());

    await tester.pumpWidget(MaterialApp(
      navigatorKey: key,
      home: const Scaffold(body: Text('host screen')),
    ));

    app().startInAppMessaging(customerId: 'customer-1', navigatorKey: key);
    // The fetch is async even for the stub, so let it settle.
    await tester.pumpAndSettle();
    return key;
  }

  setUp(() {
    // The real module now persists display history and the campaign cache, so
    // the store has to exist for this suite to get past start().
    SharedPreferences.setMockInitialValues({});
    // The shipped default is the HTTP source. This suite is about the wiring, not
    // the network, so it runs against the offline fixture.
    GameballApp.debugMessageSource = StubMessageSource();
    // This suite drives the real module through the real public API, so without
    // a substitute it would post batches to the live API and leave the flush
    // timer pending. Analytics content is asserted in the service unit tests.
    GameballApp.debugAnalytics = LoggingMessageAnalytics();
    GameballApp.debugArtworkPrefetcher = _ReadyArtwork();
    GameballApp.debugVariableSource = _NoVariables();
    app().stopInAppMessaging();
  });
  tearDown(() {
    app().stopInAppMessaging();
    GameballApp.debugVariableSource = null;
    GameballApp.debugArtworkPrefetcher = null;
    GameballApp.debugAnalytics = null;
    GameballApp.debugMessageSource = null;
  });

  testWidgets('the session-start campaign renders from the stub fixture',
      (tester) async {
    await startWithHost(tester);

    expect(find.text('Welcome back!'), findsOneWidget);
    expect(find.text('You have 1,250 points ready to redeem.'), findsOneWidget);
    expect(find.text('Later'), findsOneWidget);
    expect(find.text('Redeem'), findsOneWidget);
    expect(find.text('host screen'), findsOneWidget,
        reason: 'the message draws above the host, it does not replace it');
  });

  testWidgets('styling from the payload reaches the rendered surface',
      (tester) async {
    await startWithHost(tester);

    final surface =
        tester.widget<Material>(find.byKey(const Key('gb_iam_surface')));
    expect(surface.color, const Color(0xFFFFFFFF),
        reason: 'the fixture sets backgroundColor #FFFFFF, and the campaign\'s '
            'own styling must survive the whole parse-to-paint path');
  });

  testWidgets('tapping a button dismisses the message', (tester) async {
    await startWithHost(tester);
    expect(find.text('Welcome back!'), findsOneWidget);

    await tester.tap(find.text('Later'));
    await tester.pumpAndSettle();

    expect(find.text('Welcome back!'), findsNothing);
    expect(find.text('host screen'), findsOneWidget);

    // The fixture's second session-start campaign is deferred behind the
    // first and armed to retry when the floor lapses; stop cancels that timer
    // so it does not outlive the test.
    app().stopInAppMessaging();
  });

  testWidgets('tapping the scrim dismisses the message', (tester) async {
    await startWithHost(tester);

    await tester.tapAt(const Offset(5, 5));
    await tester.pumpAndSettle();

    expect(find.text('Welcome back!'), findsNothing);

    // The fixture's second session-start campaign is deferred behind the
    // first and armed to retry when the floor lapses; stop cancels that timer
    // so it does not outlive the test.
    app().stopInAppMessaging();
  });

  testWidgets('the message is observable on the public stream', (tester) async {
    final seen = <String>[];
    final sub = app().onInAppMessage.listen((m) => seen.add(m.id));
    addTearDown(sub.cancel);

    await startWithHost(tester);
    // Broadcast controllers deliver asynchronously.
    await tester.pumpAndSettle();

    expect(seen, contains('2041/1'),
        reason: 'the id is derived from campaignId/variationId — this contract '
            'has no message id of its own');
  });

  testWidgets('the 30-second floor blocks a second message immediately after',
      (tester) async {
    await startWithHost(tester);
    await tester.tap(find.text('Later'));
    await tester.pumpAndSettle();

    // add_to_cart is the stub's other trigger, but the welcome message was
    // displayed moments ago, so the floor must suppress this one.
    //
    // Guarded because `sendEvent` has no catchError, so the test client's 400
    // escapes as an unhandled async error — a pre-existing defect, unrelated to
    // what this test asserts.
    await runZonedGuarded(
      () async {
        app().sendEvent(_cartEvent(), (_, __) {});
        await tester.pumpAndSettle();
      },
      (_, __) {},
    );

    expect(find.text('Add one more item for 2x points.'), findsNothing,
        reason: 'the global 30-second floor holds across campaigns');

    // The fixture's second session-start campaign is deferred behind the
    // first and armed to retry when the floor lapses; stop cancels that timer
    // so it does not outlive the test.
    app().stopInAppMessaging();
  });

  // NOTE: the image-only campaign cannot be exercised end to end through the
  // public API. It triggers on `view_offers`, which can only fire after the
  // welcome message has displayed — and the 30-second floor reads the real
  // clock, which `tester.pump` does not advance. Injecting a clock or a source
  // is internal-only, by design. Image-only is therefore covered at three
  // narrower levels instead: parsing (message_parser_test), the fixture
  // (stub_message_source_test) and rendering (in_app_message_modal_test).

  testWidgets('stopInAppMessaging dismisses whatever is on screen',
      (tester) async {
    await startWithHost(tester);
    expect(find.text('Welcome back!'), findsOneWidget);

    app().stopInAppMessaging();
    await tester.pumpAndSettle();

    expect(find.text('Welcome back!'), findsNothing);
    expect(app().isInAppMessagingStarted, isFalse);
  });

  testWidgets('a message deferred for want of a navigator appears later',
      (tester) async {
    // Opt in before any widget tree exists, so there is no overlay to draw on.
    final key = GlobalKey<NavigatorState>();
    app().init(GameballConfigBuilder().apiKey('test-key').lang('en').build());
    app().startInAppMessaging(customerId: 'customer-1', navigatorKey: key);
    await tester.pump();

    expect(app().pendingInAppMessageCampaign?.campaignId, 2041,
        reason: 'nothing to draw on yet, so it waits rather than being lost');

    await tester.pumpWidget(MaterialApp(
      navigatorKey: key,
      home: const Scaffold(body: Text('host screen')),
    ));
    await tester.pumpAndSettle();

    expect(find.text('Welcome back!'), findsOneWidget,
        reason: 'the post-frame retry presents it once a surface exists');
  });

  /// These two use the same trick as the test above — opt in before a widget
  /// tree exists, so nothing can display and the selected campaign becomes
  /// `pendingInAppMessageCampaign` instead. That sidesteps the 30-second floor,
  /// which reads the real clock and so cannot be exercised here, and still
  /// asserts through the public API which campaign the evaluator chose.
  group('event metadata reaches campaign filters', () {
    Future<void> optInWithNoSurface(WidgetTester tester) async {
      app().init(GameballConfigBuilder().apiKey('test-key').lang('en').build());
      app().startInAppMessaging(
        customerId: 'customer-1',
        navigatorKey: GlobalKey<NavigatorState>(),
      );
      await tester.pump();
      expect(app().pendingInAppMessageCampaign?.campaignId, 2041);
    }

    testWidgets('a matching property selects the filtered campaign',
        (tester) async {
      await optInWithNoSurface(tester);

      // Guarded because `sendEvent` has no catchError — a pre-existing defect.
      await runZonedGuarded(() async {
        app().sendEvent(_cartEvent(), (_, __) {});
        await tester.pump();
      }, (_, __) {});

      expect(app().pendingInAppMessageCampaign?.campaignId, 2043,
          reason: 'the cart campaign filters on productId. If the event\'s '
              'metadata does not reach the evaluator, the filter cannot match, '
              'no campaign is selected, and the welcome message stays pending — '
              'which is exactly the bug this test exists for');
    });

    testWidgets('a non-matching event leaves the filtered campaign alone',
        (tester) async {
      await optInWithNoSurface(tester);

      await runZonedGuarded(() async {
        app().sendEvent(_cartEvent(withMetadata: false), (_, __) {});
        await tester.pump();
      }, (_, __) {});

      expect(app().pendingInAppMessageCampaign?.campaignId, 2041,
          reason: 'a filter on an absent property must not match, or filters '
              'would be decorative');
    });
  });

  group('logPurchase', () {
    /// A campaign on the reserved `purchase` event, which the stub fixture has
    /// no equivalent of.
    const purchaseCampaign = '''
{
  "cooldownSeconds": 30,
  "messages": [
    {
      "campaignId": 9001,
      "variationId": 1,
      "name": "purchase probe",
      "priority": 5,
      "messageType": 2,
      "contentMode": "prerendered",
      "trigger": {
        "type": "event", "name": "purchase",
        "repeatable": true, "minIntervalSeconds": 0
      },
      "content": {"closeBehaviour": "both"},
      "locale": {"header": "Thanks", "message": "for your purchase"}
    }
  ]
}
''';

    testWidgets('one purchase produces one trigger occurrence', (tester) async {
      GameballApp.debugMessageSource = _OneCampaign(purchaseCampaign);
      app().init(GameballConfigBuilder().apiKey('test-key').lang('en').build());

      final key = GlobalKey<NavigatorState>();
      await tester.pumpWidget(MaterialApp(
        navigatorKey: key,
        home: const Scaffold(body: Text('host screen')),
      ));

      final seen = <String>[];
      final sub = app().onInAppMessage.listen((m) => seen.add(m.id));
      addTearDown(sub.cancel);

      app().startInAppMessaging(customerId: 'customer-1', navigatorKey: key);
      await tester.pumpAndSettle();
      expect(seen, isEmpty, reason: 'no session_start campaign exists here');

      app().logPurchase(
        customerId: 'customer-1',
        productId: 'sku-1',
        price: 120,
        currency: 'USD',
        callback: (_, __) {},
      );
      await tester.pumpAndSettle();

      expect(seen, ['9001/1'],
          reason:
              'logPurchase sends the reserved event, which already notifies '
              'the trigger engine. Notifying it a second time emits the message '
              'twice and parks the duplicate in the pending slot, displacing '
              'whatever was legitimately waiting there');
      expect(app().pendingInAppMessageCampaign, isNull,
          reason: 'nothing should be left deferred by a single purchase');
    });
  });

  /// The spec's out-of-scope section claimed a rotation does not trigger a
  /// retry. It does, and this pins down why, because the reason is indirect: a
  /// refused presentation re-arms a post-frame retry, and a rotation is a frame.
  /// Nothing listens for the rotation itself, so anyone who makes that retry
  /// one-shot will break this without touching anything orientation-shaped.
  group('rotation', () {
    /// A fullscreen poster that refuses to be shown sideways.
    const portraitPoster = '''
{
  "cooldownSeconds": 30,
  "messages": [
    { "campaignId": 3101, "messageType": 3,
      "trigger": {"type": "session_start"},
      "content": {"orientation": "portrait"},
      "locale": {"message": "Portrait poster"} }
  ]
}
''';

    testWidgets('turning the device shows the message it had refused',
        (tester) async {
      // Sideways at launch, so the poster cannot be drawn yet.
      tester.view.physicalSize = const Size(844, 390);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      GameballApp.debugMessageSource = _OneCampaign(portraitPoster);

      await startWithHost(tester);

      expect(find.text('Portrait poster'), findsNothing);
      expect(app().pendingInAppMessageCampaign?.campaignId, 3101,
          reason: 'refused for orientation, so it waits rather than showing '
              'copy nobody can read');

      // Frames alone keep refusing it, so what changes below is the geometry
      // rather than merely the passage of frames.
      await tester.pump();
      await tester.pump();
      await tester.pumpAndSettle();
      expect(find.text('Portrait poster'), findsNothing,
          reason: 'still sideways');

      tester.view.physicalSize = const Size(390, 844);
      await tester.pumpAndSettle();

      expect(find.text('Portrait poster'), findsOneWidget);
      expect(app().pendingInAppMessageCampaign, isNull);
    });
  });

  group('the widget url a game opens', () {
    const wheel = '''
{
  "cooldownSeconds": 30,
  "messages": [
    {
      "campaignType": 2, "campaignId": 0, "variationId": 0, "dispatchId": null,
      "name": "Spin the Wheel", "priority": 0, "messageType": 2,
      "trigger": { "type": "session_start", "repeatable": true },
      "content": null, "locale": null, "localeCode": null,
      "expiresAt": null, "isTest": false,
      "gameCampaignId": 9645, "gameCampaignType": "wheel"
    }
  ]
}
''';

    testWidgets('is logged without the api key or the session token',
        (tester) async {
      GameballApp.debugMessageSource = _OneCampaign(wheel);
      app().init(GameballConfigBuilder()
          .apiKey('secret-api-key')
          .lang('en')
          .sessionToken('secret-session-token')
          .build());
      final key = GlobalKey<NavigatorState>();
      await tester.pumpWidget(MaterialApp(
        navigatorKey: key,
        home: const Scaffold(body: Text('host screen')),
      ));

      final lines = <String>[];
      final original = debugPrint;
      debugPrint =
          (String? message, {int? wrapWidth}) => lines.add(message ?? '');
      try {
        app().startInAppMessaging(customerId: 'customer-1', navigatorKey: key);
        // Runs the sync and the session-start evaluation without drawing a
        // frame. The url is composed and logged when the game is presented,
        // and a frame would then mount its WebView, which a widget test has
        // no platform for.
        await tester.idle();
        app().stopInAppMessaging();
      } finally {
        // In the body, not a tear-down: a widget test checks it is restored
        // before tear-downs run.
        debugPrint = original;
      }

      final opening = lines.where((l) => l.contains('opening widget'));
      expect(opening, hasLength(1),
          reason: 'the line stays: it is how a wrong environment or id shows');
      expect(opening.single, contains('details_wheel_9645'));
      expect(lines.where((l) => l.contains('secret-api-key')), isEmpty,
          reason: 'a debug log ends up in tickets and screenshots');
      expect(lines.where((l) => l.contains('secret-session-token')), isEmpty);
    });

    /// The url the wheel opens with, as the module logs it.
    Future<String> openedGameUrl(WidgetTester tester,
        {WidgetContext? widgetContext}) async {
      GameballApp.debugMessageSource = _OneCampaign(wheel);
      app().init(GameballConfigBuilder().apiKey('test-key').lang('en').build());
      final key = GlobalKey<NavigatorState>();
      await tester.pumpWidget(MaterialApp(
        navigatorKey: key,
        home: const Scaffold(body: Text('host screen')),
      ));

      final lines = <String>[];
      final original = debugPrint;
      debugPrint =
          (String? message, {int? wrapWidth}) => lines.add(message ?? '');
      try {
        app().startInAppMessaging(
          customerId: 'customer-1',
          navigatorKey: key,
          widgetContext: widgetContext,
        );
        // Composed and logged without drawing a frame, as in the test above
        await tester.idle();
        app().stopInAppMessaging();
      } finally {
        debugPrint = original;
      }
      final opening = lines.singleWhere((l) => l.contains('opening widget'));
      return opening.substring(opening.indexOf('https://'));
    }

    testWidgets('a game opens with the widget context from the messaging options',
        (tester) async {
      final url = await openedGameUrl(tester,
          widgetContext: WidgetContextBuilder().add('branch', 'B2').build());

      expect(_contextOf(url), '{"branch":"B2"}');
    });

    testWidgets('the widget context is encoded once, so the widget reads back the same JSON',
        (tester) async {
      const json = '{"brand":"Café & Co","branch":"B1"}';
      final url = await openedGameUrl(
        tester,
        widgetContext: WidgetContextBuilder()
            .add('brand', 'Café & Co')
            .add('branch', 'B1')
            .build(),
      );

      expect(_contextOf(url), json);
      // Pinned to encodeComponent, so a space is %20 and never +
      expect(url, contains('context=${Uri.encodeComponent(json)}'));
    });

    testWidgets('a game without a widget context has no context parameter',
        (tester) async {
      expect(_contextOf(await openedGameUrl(tester)), isNull);
    });
  });

  group('the widget context', () {
    WidgetContext branch(String name) =>
        WidgetContextBuilder().add('branch', name).build();

    testWidgets('the widget context is read at every sync', (tester) async {
      // The real sync request, answered here, so the header it sends is visible
      GameballApp.debugMessageSource = null;
      // The sync reads the app version first, and a widget test has no platform to answer
      PackageInfo.setMockInitialValues(
        appName: 'host',
        packageName: 'com.example.host',
        version: '1.0.0',
        buildNumber: '1',
        buildSignature: '',
      );
      final sent = <String?>[];
      await http.runWithClient(() async {
        app().init(GameballConfigBuilder().apiKey('test-key').lang('en').build());
        final key = GlobalKey<NavigatorState>();
        await tester.pumpWidget(MaterialApp(
          navigatorKey: key,
          home: const Scaffold(body: Text('host screen')),
        ));

        app().startInAppMessaging(
            customerId: 'alice', navigatorKey: key, widgetContext: branch('B1'));
        await tester.pumpAndSettle();
        app().startInAppMessaging(
            customerId: 'bob', navigatorKey: key, widgetContext: branch('B2'));
        await tester.pumpAndSettle();
      }, () => MockClient((request) async {
        if (request.url.path.endsWith('/inapp-messages/sync')) {
          sent.add(request.headers['x-gb-context']);
        }
        return http.Response('{"cooldownSeconds":30,"messages":[]}', 200);
      }));

      expect(sent, [
        Uri.encodeComponent('{"branch":"B1"}'),
        Uri.encodeComponent('{"branch":"B2"}'),
      ]);
    });

    /// A wheel on the `spin` event, with no floor between displays.
    const gameOnSpin = '''
{
  "cooldownSeconds": 0,
  "messages": [
    {
      "campaignType": 2, "campaignId": 0, "variationId": 0, "dispatchId": null,
      "name": "Spin the Wheel", "priority": 0, "messageType": 2,
      "trigger": { "type": "event", "name": "spin", "repeatable": true },
      "content": null, "locale": null, "localeCode": null,
      "expiresAt": null, "isTest": false,
      "gameCampaignId": 9645, "gameCampaignType": "wheel"
    }
  ]
}
''';

    /// Pumps a host and opts in with [widgetContext], against [source].
    Future<GlobalKey<NavigatorState>> startWith(WidgetTester tester,
        _CountingSource source, WidgetContext? widgetContext) async {
      GameballApp.debugMessageSource = source;
      app().init(GameballConfigBuilder().apiKey('test-key').lang('en').build());
      final key = GlobalKey<NavigatorState>();
      await tester.pumpWidget(MaterialApp(
        navigatorKey: key,
        home: const Scaffold(body: Text('host screen')),
      ));
      app().startInAppMessaging(
          customerId: 'alice', navigatorKey: key, widgetContext: widgetContext);
      await tester.idle();
      return key;
    }

    /// Sends `spin`; guarded because the test client answers the event with a 400.
    Future<void> spin(WidgetTester tester) async {
      await runZonedGuarded(() async {
        app().sendEvent(
            EventBuilder().customerId('alice').eventName('spin').build(),
            (_, __) {});
        await tester.idle();
      }, (_, __) {});
    }

    testWidgets('a new widget context syncs again, reaches the next game and '
        'survives a customer change', (tester) async {
      final source = _CountingSource(gameOnSpin);
      final lines = <String>[];
      final original = debugPrint;
      debugPrint =
          (String? message, {int? wrapWidth}) => lines.add(message ?? '');
      try {
        await startWith(tester, source, branch('B1'));

        app().setInAppMessagingWidgetContext(branch('B2'));
        await tester.idle();
        expect(source.fetches, 2);
        // Composed and logged without drawing a frame, so no WebView mounts
        await spin(tester);

        await runZonedGuarded(() async {
          app().initializeCustomer(
              InitializeCustomerRequestBuilder().customerId('carol').build(),
              (_, __) {});
          await tester.idle();
        }, (_, __) {});
        await spin(tester);
        app().stopInAppMessaging();
      } finally {
        debugPrint = original;
      }

      final opened = lines
          .where((l) => l.contains('opening widget'))
          .map(_contextOf)
          .toList();
      expect(opened, ['{"branch":"B2"}', '{"branch":"B2"}']);
    });

    testWidgets('the same widget context again does not sync', (tester) async {
      final source = _CountingSource(gameOnSpin);
      await startWith(tester, source, branch('B1'));

      app().setInAppMessagingWidgetContext(branch('B1'));
      await tester.idle();

      expect(source.fetches, 1);
    });

    testWidgets('starting again for the same customer syncs again only when '
        'the widget context changed', (tester) async {
      final source = _CountingSource(gameOnSpin);
      final key = await startWith(tester, source, branch('B1'));

      app().startInAppMessaging(
          customerId: 'alice', navigatorKey: key, widgetContext: branch('B2'));
      await tester.idle();
      expect(source.fetches, 2);

      app().startInAppMessaging(
          customerId: 'alice', navigatorKey: key, widgetContext: branch('B2'));
      await tester.idle();
      expect(source.fetches, 2);
    });
  });
}

/// The `context` query parameter of [url] as the widget reads it, or null.
String? _contextOf(String url) {
  final match = RegExp(r'[?&]context=([^&#]*)').firstMatch(url);
  return match == null ? null : Uri.decodeComponent(match[1]!);
}

/// The stub's cart campaign listens for `add_to_cart` and filters on `productId`.
///
/// [withMetadata] false builds the same event with no metadata, which the
/// fixture's filter must reject.
dynamic _cartEvent({bool withMetadata = true}) {
  // Built via the SDK's own builder so the event name matches the fixture.
  final builder =
      EventBuilder().customerId('customer-1').eventName('add_to_cart');
  if (withMetadata) builder.eventMetaData('productId', 'sku-001');
  return builder.build();
}
