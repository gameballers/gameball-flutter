import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gameball_sdk/in_app_messaging/models/campaign_key.dart';
import 'package:gameball_sdk/in_app_messaging/analytics/message_analytics.dart';
import 'package:gameball_sdk/in_app_messaging/analytics/message_event.dart';
import 'package:gameball_sdk/in_app_messaging/evaluation/frequency_cap.dart';
import 'package:gameball_sdk/in_app_messaging/in_app_messaging_service.dart';
import 'package:gameball_sdk/in_app_messaging/models/gameball_audience.dart';
import 'package:gameball_sdk/in_app_messaging/models/in_app_message.dart';
import 'package:gameball_sdk/in_app_messaging/models/in_app_message_campaign.dart';
import 'package:gameball_sdk/in_app_messaging/models/message_trigger.dart';
import 'package:gameball_sdk/in_app_messaging/models/property_filter.dart';
import 'package:gameball_sdk/in_app_messaging/models/quiet_hours.dart';
import 'package:gameball_sdk/in_app_messaging/personalisation/variable_source.dart';
import 'package:gameball_sdk/in_app_messaging/presentation/artwork_prefetcher.dart';
import 'package:gameball_sdk/in_app_messaging/presentation/message_navigator.dart';
import 'package:gameball_sdk/in_app_messaging/presentation/message_presenter.dart';
import 'package:gameball_sdk/in_app_messaging/source/campaign_cache.dart';
import 'package:gameball_sdk/in_app_messaging/source/message_source.dart';

// ---------------------------------------------------------------- test doubles

class FakeSource implements GameballMessageSource {
  FakeSource(this.campaigns);

  List<InAppMessageCampaign> campaigns;
  Object? throwOnFetch;
  int fetchCount = 0;
  GameballAudience? lastAudience;

  /// What the next sync reports as the global cooldown.
  Duration cooldown = defaultDisplayCooldown;

  /// What the next sync reports as the quiet-hours window.
  GameballQuietHours? quietHours;

  /// The payload the sync "arrived as". Null by default, because a source with no
  /// raw response — as this fake is — has nothing for the cache to store, and the
  /// service must not invent one.
  String? rawJson;

  /// When set, the next fetch waits on it, so a test can land that sync late.
  Completer<GameballSyncResult>? gate;

  @override
  Future<GameballSyncResult> fetch(GameballAudience audience) async {
    fetchCount++;
    lastAudience = audience;
    final waiting = gate;
    if (waiting != null) {
      gate = null;
      return waiting.future;
    }
    final error = throwOnFetch;
    if (error != null) throw error;
    return GameballSyncResult(
      campaigns: campaigns,
      cooldown: cooldown,
      quietHours: quietHours,
      rawJson: rawJson,
    );
  }
}

/// A history store that answers slowly, and — like the real one — knows nothing
/// until its load completes.
///
/// [stored] is what is on disk; [snapshot] only reports it once [load] has
/// finished, which is the property that makes giving up on the read observable.
class SlowFrequencyCap implements FrequencyCap {
  SlowFrequencyCap({required this.delay, required this.stored});

  final Duration delay;
  final Map<CampaignKey, DateTime> stored;

  Map<CampaignKey, DateTime> _loaded = <CampaignKey, DateTime>{};

  @override
  Future<void> load(String customerId) async {
    await Future<void>.delayed(delay);
    _loaded = Map<CampaignKey, DateTime>.of(stored);
  }

  @override
  CapState snapshot() => CapState(
        lastDisplayByCampaign: Map<CampaignKey, DateTime>.unmodifiable(_loaded),
        lastDisplayAt: _loaded.values.isEmpty
            ? null
            : _loaded.values.reduce((a, b) => a.isAfter(b) ? a : b),
      );

  @override
  void recordDisplay(CampaignKey campaign, DateTime at) => _loaded[campaign] = at;
}

class FakePresenter implements GameballMessagePresenter {
  bool available = true;
  bool _showing = false;

  final List<String> shownMessageIds = <String>[];

  /// What the presenter was actually handed, which personalisation changes.
  final List<String?> shownHeaders = <String?>[];
  final List<String?> shownBodies = <String?>[];
  VoidCallback? _onDismissed;
  void Function(GameballMessageButton)? _onButtonPressed;
  VoidCallback? _onMessagePressed;
  void Function(Map<String, dynamic>)? _onWidgetEvent;

  /// Fires what a reward campaign's widget would have posted.
  void emitWidgetEvent(Map<String, dynamic> event) => _onWidgetEvent?.call(event);

  @override
  bool get isShowing => _showing;

  @override
  bool present({
    required GameballInAppMessage message,
    required VoidCallback onShown,
    required void Function(GameballMessageButton button) onButtonPressed,
    required VoidCallback onMessagePressed,
    required VoidCallback onDismissed,
    void Function(Map<String, dynamic> event)? onWidgetEvent,
  }) {
    if (!available || _showing) return false;
    _showing = true;
    _onDismissed = onDismissed;
    _onWidgetEvent = onWidgetEvent;
    _onButtonPressed = onButtonPressed;
    _onMessagePressed = onMessagePressed;
    shownMessageIds.add(message.id);
    shownHeaders.add(message.header);
    shownBodies.add(message.body);
    onShown();
    return true;
  }

  @override
  void dismiss() {
    if (!_showing) return;
    _showing = false;
    final onDismissed = _onDismissed;
    _onDismissed = null;
    _onButtonPressed = null;
    _onMessagePressed = null;
    onDismissed?.call();
  }

  /// Simulates the user tapping a button.
  void tapButton(GameballMessageButton button) =>
      _onButtonPressed?.call(button);

  /// Simulates the user tapping the message surface.
  void tapMessage() => _onMessagePressed?.call();
}

class FakeArtworkPrefetcher implements ArtworkPrefetcher {
  /// Message ids whose artwork fails to load. Everything else is ready.
  final Set<String> failing = <String>{};

  /// Message ids whose prefetch never answers, for the timeout bound.
  final Set<String> hanging = <String>{};

  /// Every message offered for warming, in order.
  final List<String> requested = <String>[];

  /// Message ids whose prefetch waits until completed, as a slow image host would.
  final Map<String, Completer<void>> held = <String, Completer<void>>{};

  @override
  Future<bool> prefetch(GameballInAppMessage message) {
    requested.add(message.id);
    if (hanging.contains(message.id)) return Completer<bool>().future;
    final gate = held[message.id];
    if (gate != null) {
      return gate.future.then((_) => !failing.contains(message.id));
    }
    return Future<bool>.value(!failing.contains(message.id));
  }
}

class FakeVariableSource implements VariableSource {
  Map<String, String> values = const <String, String>{};
  bool hang = false;
  int fetches = 0;
  int clears = 0;
  Set<String> retained = const <String>{};

  @override
  void clear() => clears++;

  @override
  void retainOnly(Set<String> tokenNames) => retained = tokenNames;

  @override
  Future<Map<String, String>> fetch(String customerId) {
    fetches++;
    if (hang) return Completer<Map<String, String>>().future;
    return Future<Map<String, String>>.value(values);
  }
}

class RecordingNavigator implements MessageNavigator {
  bool available = true;
  final List<String> pushed = <String>[];
  Object? lastArguments;

  @override
  bool pushNamed(String route, {Object? arguments}) {
    if (!available) return false;
    pushed.add(route);
    lastArguments = arguments;
    return true;
  }
}

class RecordingAnalytics implements MessageAnalytics {
  final List<GameballMessageEvent> events = <GameballMessageEvent>[];
  int flushes = 0;
  int loads = 0;

  /// Reported back as the test's own campaign labels, so assertions stay legible
  /// now that the wire identity is a number.
  List<String> _labels(GameballMessageEventType type) => events
      .where((e) => e.type == type)
      .map((e) => labelOf(e.campaignId))
      .toList();

  List<String> get impressions => _labels(GameballMessageEventType.impression);
  List<String> get dismissals => _labels(GameballMessageEventType.dismiss);

  /// A click with no button: the message surface itself was tapped.
  ///
  /// Button clicks and surface clicks share one wire type now, and `buttonId`
  /// presence is the only thing that distinguishes them — so splitting them here
  /// is what proves the merge kept them distinguishable.
  List<String> get bodyClicks => events
      .where(
          (e) => e.type == GameballMessageEventType.click && e.buttonId == null)
      .map((e) => labelOf(e.campaignId))
      .toList();

  List<String> get clicks => events
      .where(
          (e) => e.type == GameballMessageEventType.click && e.buttonId != null)
      .map((e) => '${labelOf(e.campaignId)}/${e.buttonId}')
      .toList();

  @override
  Future<void> load() async => loads++;

  @override
  void log(GameballMessageEvent event) => events.add(event);

  /// Makes a flush take time, for the pre-action bound.
  Duration? flushDelay;

  @override
  Future<void> flush() async {
    flushes++;
    final delay = flushDelay;
    if (delay != null) await Future<void>.delayed(delay);
  }

  @override
  void dispose() => disposals++;

  int disposals = 0;
}

// ------------------------------------------------------------------- fixtures

final DateTime t0 = DateTime.utc(2026, 8, 5, 12);

/// Campaigns are keyed by the backend's numeric id, but these tests read better
/// with names. [idFor] hands out a stable id per label, and [labelOf] maps back so
/// analytics assertions can name the campaign they mean.
final Map<String, int> _idsByLabel = <String, int>{};
int idFor(String label) =>
    _idsByLabel.putIfAbsent(label, () => 2000 + _idsByLabel.length);
String labelOf(int campaignId) => _idsByLabel.entries
    .firstWhere((e) => e.value == campaignId,
        orElse: () => MapEntry('#$campaignId', campaignId))
    .key;

/// A game campaign, session-start and repeatable unless told otherwise.
///
/// campaignId is 0 exactly as a real game entry arrives; its identity comes
/// from gameCampaignId.
InAppMessageCampaign gameCampaign({
  int gameCampaignId = 9645,
  GameballMessageTrigger trigger = const GameballSessionStartTrigger(),
  bool repeatable = true,
  Duration? minInterval,
  DateTime? expiresAt,
  GameballMessageType type = GameballMessageType.modal,
}) =>
    InAppMessageCampaign(
      campaignId: 0,
      trigger: trigger,
      priority: 0,
      repeatable: repeatable,
      minInterval: minInterval,
      expiresAt: expiresAt,
      message: GameballInAppMessage(
        id: 'game_$gameCampaignId',
        type: type,
        widget: GameballWidgetContent(
          gameCampaignId: gameCampaignId,
          gameCampaignType: 'wheel',
        ),
      ),
    );

InAppMessageCampaign campaign(
  String label, {
  GameballMessageTrigger trigger = const GameballSessionStartTrigger(),
  int priority = 0,
  List<GameballMessageButton> buttons = const <GameballMessageButton>[],
  GameballClickAction? clickAction,
  String? dispatchId,
  bool isTest = false,
  DateTime? expiresAt,
  bool repeatable = false,
  Duration? minInterval,
}) {
  return InAppMessageCampaign(
    campaignId: idFor(label),
    trigger: trigger,
    priority: priority,
    dispatchId: dispatchId,
    isTest: isTest,
    expiresAt: expiresAt,
    repeatable: repeatable,
    minInterval: minInterval,
    message: GameballInAppMessage(
      id: 'msg_$label',
      type: GameballMessageType.modal,
      body: 'body',
      buttons: buttons,
      clickAction: clickAction,
    ),
  );
}

/// A real sync response, for seeding the cache — which stores payloads, not the
/// constructed campaigns the fake source hands out.
String rawSync({
  int campaignId = 2041,
  String body = 'cached body',
  String quietHours = 'null',
}) =>
    '''
{
  "cooldownSeconds": 30,
  "quietHours": $quietHours,
  "messages": [
    { "campaignId": $campaignId, "messageType": 2,
      "trigger": {"type": "session_start"},
      "content": {}, "locale": {"message": "$body"} }
  ]
}
''';

/// A service and its controllable collaborators, as [build] assembles them.
typedef Harness = ({
  InAppMessagingService service,
  FakeSource source,
  FakePresenter presenter,
  RecordingAnalytics analytics,
  FrequencyCap cap,
  InMemoryCampaignCache cache,
  RecordingNavigator navigator,
  FakeArtworkPrefetcher prefetcher,
  FakeVariableSource variables,
  List<GameballInAppMessage> emitted,
  void Function(bool) setWidgetOpen,
  void Function(DateTime) setNow,
  List<(Duration, void Function())> scheduled,
});

/// Assembles a service with controllable collaborators.
Harness build({
  List<InAppMessageCampaign>? campaigns,
  InMemoryCampaignCache? cache,
  Duration? prefetchTimeout,
  Duration? variableTimeout,
  Duration? storeTimeout,
  Duration? historyTimeout,
  VariableSource? variableSource,
  FrequencyCap? frequencyCap,
}) {
  final source = FakeSource(campaigns ?? [campaign('a')]);
  final presenter = FakePresenter();
  final analytics = RecordingAnalytics();
  final cap = frequencyCap ?? InMemoryFrequencyCap();
  final theCache = cache ?? InMemoryCampaignCache();
  final navigator = RecordingNavigator();
  final prefetcher = FakeArtworkPrefetcher();
  final variables = FakeVariableSource();
  final emitted = <GameballInAppMessage>[];
  var widgetOpen = false;
  var now = t0;
  final scheduled = <(Duration, void Function())>[];

  final service = InAppMessagingService(
    source: source,
    presenter: presenter,
    frequencyCap: cap,
    campaignCache: theCache,
    analytics: analytics,
    isHostWidgetOpen: () => widgetOpen,
    navigator: navigator,
    prefetcher: prefetcher,
    variables: variableSource ?? variables,
    emit: emitted.add,
    clock: () => now,
    timer: (duration, callback) {
      scheduled.add((duration, callback));
      return _ManualTimer();
    },
    launcher: (uri, {bool external = false}) async => true,
    prefetchTimeout: prefetchTimeout ?? defaultArtworkPrefetchTimeout,
    variableTimeout: variableTimeout ?? defaultVariableTimeout,
    storeTimeout: storeTimeout ?? defaultStoreTimeout,
    historyTimeout: historyTimeout ?? defaultHistoryTimeout,
  );

  return (
    service: service,
    source: source,
    presenter: presenter,
    analytics: analytics,
    cap: cap,
    cache: theCache,
    navigator: navigator,
    prefetcher: prefetcher,
    variables: variables,
    emitted: emitted,
    setWidgetOpen: (v) => widgetOpen = v,
    setNow: (v) => now = v,
    scheduled: scheduled,
  );
}

/// A timer the test fires by hand, through the `scheduled` list.
class _ManualTimer implements Timer {
  bool _active = true;

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => 0;
}

void main() {
  group('start', () {
    test('fetches once and displays the session-start message', () async {
      final h = build();

      await h.service.start(customerId: 'c1');

      expect(h.source.fetchCount, 1);
      expect(h.source.lastAudience, isA<CustomerAudience>());
      expect(h.presenter.shownMessageIds, ['msg_a']);
      expect(h.service.isStarted, isTrue);
    });

    test('a game event reaches the host with the game id', () async {
      final received = <(int, Map<String, dynamic>)>[];
      final h = build(campaigns: [gameCampaign()]);

      await h.service.start(
        customerId: 'c1',
        onGameEvent: (id, event) => received.add((id, event)),
      );
      h.presenter.emitWidgetEvent(<String, dynamic>{'type': 'game_completed'});

      // Asserted part by part: Dart compares maps by identity, so a record
      // carrying one never equals an identical-looking literal.
      expect(received, hasLength(1));
      expect(received.single.$1, 9645);
      expect(received.single.$2, <String, dynamic>{'type': 'game_completed'});
    });

    test('a throwing host callback does not escape', () async {
      final h = build(campaigns: [gameCampaign()]);

      await h.service.start(
        customerId: 'c1',
        onGameEvent: (_, __) => throw StateError('host blew up'),
      );

      expect(
        () => h.presenter
            .emitWidgetEvent(<String, dynamic>{'type': 'game_completed'}),
        returnsNormally,
      );
    });

    test('a displayed game campaign reports nothing', () async {
      // Contract: engagement is recorded through the challenge flow when the
      // customer plays. An event here would attribute against campaignId 0.
      final h = build(campaigns: [gameCampaign()]);

      await h.service.start(customerId: 'c1');

      expect(h.analytics.events, isEmpty, reason: 'no telemetry for a game');
    });

    test('a displayed game campaign still records the cap', () async {
      // Suppressing telemetry must not suppress the display history, or a
      // once-ever game would reappear on every session.
      final h = build(campaigns: [gameCampaign()]);

      await h.service.start(customerId: 'c1');

      expect(h.cap.snapshot().shownCampaigns, {const CampaignKey.game(9645)});
    });

    test('logs an impression and records the cap at display', () async {
      final h = build();

      await h.service.start(customerId: 'c1');

      expect(h.analytics.impressions, ['a']);
      expect(h.cap.snapshot().shownCampaigns, {CampaignKey.message(idFor('a'))});
      expect(h.cap.snapshot().lastDisplayAt, t0);
    });

    test('emits the message for observers', () async {
      final h = build();

      await h.service.start(customerId: 'c1');

      expect(h.emitted.map((m) => m.id), ['msg_a']);
    });

    test('a second start for the same customer does not refetch', () async {
      final h = build();

      await h.service.start(customerId: 'c1');
      await h.service.start(customerId: 'c1');

      expect(h.source.fetchCount, 1);
    });

    test('a fetch failure leaves no campaigns and does not throw', () async {
      final h = build();
      h.source.throwOnFetch = Exception('network down');

      await expectLater(h.service.start(customerId: 'c1'), completes);

      expect(h.presenter.shownMessageIds, isEmpty);
      expect(h.service.isStarted, isTrue);
    });
  });

  group('custom event trigger', () {
    test('displays a matching campaign', () async {
      final h = build(campaigns: [
        campaign('cart',
            trigger: const GameballCustomEventTrigger('add_to_cart')),
      ]);
      await h.service.start(customerId: 'c1');

      h.service.onCustomEvent('add_to_cart');

      expect(h.presenter.shownMessageIds, ['msg_cart']);
    });

    test('ignores a non-matching event', () async {
      final h = build(campaigns: [
        campaign('cart',
            trigger: const GameballCustomEventTrigger('add_to_cart')),
      ]);
      await h.service.start(customerId: 'c1');

      h.service.onCustomEvent('checkout');

      expect(h.presenter.shownMessageIds, isEmpty);
    });

    test('does nothing before start', () {
      final h = build();

      h.service.onCustomEvent('add_to_cart');

      expect(h.source.fetchCount, 0);
      expect(h.presenter.shownMessageIds, isEmpty);
    });
  });

  group('deferral and retry', () {
    test('defers while the host widget is open', () async {
      final h = build(campaigns: [
        campaign('cart',
            trigger: const GameballCustomEventTrigger('add_to_cart')),
      ]);
      await h.service.start(customerId: 'c1');
      h.setWidgetOpen(true);

      h.service.onCustomEvent('add_to_cart');

      expect(h.presenter.shownMessageIds, isEmpty);
      expect(h.service.pendingCampaign?.campaignId, idFor('cart'));
    });

    test('displays the pending message once the widget closes', () async {
      final h = build(campaigns: [
        campaign('cart',
            trigger: const GameballCustomEventTrigger('add_to_cart')),
      ]);
      await h.service.start(customerId: 'c1');
      h.setWidgetOpen(true);
      h.service.onCustomEvent('add_to_cart');

      h.setWidgetOpen(false);
      h.service.onHostWidgetClosed();

      expect(h.presenter.shownMessageIds, ['msg_cart']);
      expect(h.service.pendingCampaign, isNull);
    });

    test('the runner-up on the same trigger waits behind the winner (D-31)',
        () async {
      final h = build(campaigns: [
        campaign('high',
            trigger: const GameballCustomEventTrigger('add_to_cart'),
            priority: 100),
        campaign('low',
            trigger: const GameballCustomEventTrigger('add_to_cart'),
            priority: 50),
      ]);
      h.source.cooldown = Duration.zero;
      await h.service.start(customerId: 'c1');

      h.service.onCustomEvent('add_to_cart');

      expect(h.presenter.shownMessageIds, ['msg_high']);
      expect(h.service.pendingCampaign?.campaignId, idFor('low'),
          reason: 'the Normal campaign that fired on the same event is kept, '
              'not lost');

      h.presenter.dismiss();

      expect(h.presenter.shownMessageIds, ['msg_high', 'msg_low']);
      expect(h.service.pendingCampaign, isNull);
    });

    test('a runner-up parked by the cooldown shows once it lapses (D-31)',
        () async {
      final h = build(campaigns: [
        campaign('high',
            trigger: const GameballCustomEventTrigger('add_to_cart'),
            priority: 100),
        campaign('low',
            trigger: const GameballCustomEventTrigger('add_to_cart'),
            priority: 50),
      ]);
      h.source.cooldown = const Duration(seconds: 10);
      await h.service.start(customerId: 'c1');
      h.service.onCustomEvent('add_to_cart'); // high shows at t0

      // Dismissed 3s in: the floor still has 7s to run, so low is parked.
      h.setNow(t0.add(const Duration(seconds: 3)));
      h.presenter.dismiss();

      expect(h.presenter.shownMessageIds, ['msg_high']);
      expect(h.service.pendingCampaign?.campaignId, idFor('low'));
      expect(h.scheduled, hasLength(1));
      expect(h.scheduled.single.$1, const Duration(seconds: 7),
          reason: 'the retry is timed to the end of the floor, not polled');

      h.setNow(t0.add(const Duration(seconds: 10)));
      h.scheduled.single.$2();

      expect(h.presenter.shownMessageIds, ['msg_high', 'msg_low']);
      expect(h.service.pendingCampaign, isNull);
    });

    test('the second of two games on one trigger waits behind the first',
        () async {
      final h = build(campaigns: [
        gameCampaign(),
        gameCampaign(gameCampaignId: 9702),
      ]);
      h.source.cooldown = Duration.zero;
      await h.service.start(customerId: 'c1');

      expect(h.presenter.shownMessageIds, ['game_9645']);
      expect(h.service.pendingCampaign?.key, const CampaignKey.game(9702),
          reason: 'every game arrives with campaignId 0, so telling the '
              'runner-up from the winner by it ruled out every other game');

      h.presenter.dismiss();

      expect(h.presenter.shownMessageIds, ['game_9645', 'game_9702']);
    });

    test('the log names each game by its game id, never as campaign 0',
        () async {
      final lines = <String>[];
      final original = debugPrint;
      debugPrint =
          (String? message, {int? wrapWidth}) => lines.add(message ?? '');
      addTearDown(() => debugPrint = original);

      final h = build(campaigns: [
        gameCampaign(),
        gameCampaign(gameCampaignId: 9702),
      ]);
      h.source.cooldown = Duration.zero;
      await h.service.start(customerId: 'c1');

      expect(lines.where((l) => l.contains('"0"')), isEmpty,
          reason: 'campaignId is 0 on every game, so it says nothing');
      expect(
          lines.where((l) =>
              l.contains('deferred') &&
              l.contains('game:9702') &&
              l.contains('game:9645')),
          isNotEmpty,
          reason: 'the line that parks the runner-up names both games');
    });

    test('a deferred winner is not displaced by its own runner-up', () async {
      final h = build(campaigns: [
        campaign('high',
            trigger: const GameballCustomEventTrigger('add_to_cart'),
            priority: 100),
        campaign('low',
            trigger: const GameballCustomEventTrigger('add_to_cart'),
            priority: 50),
      ]);
      await h.service.start(customerId: 'c1');
      h.setWidgetOpen(true);

      h.service.onCustomEvent('add_to_cart');

      expect(h.presenter.shownMessageIds, isEmpty);
      expect(h.service.pendingCampaign?.campaignId, idFor('high'));
    });

    test('a trigger inside the floor is dropped, not deferred', () async {
      final h = build(campaigns: [
        campaign('first'),
        campaign('cart',
            trigger: const GameballCustomEventTrigger('add_to_cart')),
      ]);
      await h.service.start(customerId: 'c1'); // shows 'first' at t0
      h.presenter.dismiss();

      // Only 5s since the last display, so the floor blocks selection outright.
      h.setNow(t0.add(const Duration(seconds: 5)));
      h.service.onCustomEvent('add_to_cart');

      expect(h.presenter.shownMessageIds, ['msg_first']);
      expect(h.service.pendingCampaign, isNull,
          reason: 'rate-limited messages are dropped, not queued — deferral is '
              'for blocked display, not for cap violations');
    });

    test('a retry re-validates the floor rather than bypassing it', () async {
      final h = build(campaigns: [
        campaign('first'),
        campaign('cart',
            trigger: const GameballCustomEventTrigger('add_to_cart')),
      ]);
      await h.service.start(customerId: 'c1'); // shows 'first' at t0
      h.presenter.dismiss();

      // Floor is clear, so the event selects 'cart', but the widget blocks it.
      h.setNow(t0.add(const Duration(seconds: 31)));
      h.setWidgetOpen(true);
      h.service.onCustomEvent('add_to_cart');
      expect(h.service.pendingCampaign?.campaignId, idFor('cart'));

      // Another message lands while 'cart' waits, moving the floor forward.
      h.cap.recordDisplay(CampaignKey.message(idFor('other')), t0.add(const Duration(seconds: 40)));
      h.setNow(t0.add(const Duration(seconds: 45)));

      h.setWidgetOpen(false);
      h.service.onHostWidgetClosed();

      expect(h.presenter.shownMessageIds, ['msg_first'],
          reason: 'only 5s since the intervening display, so the floor holds');
      expect(h.service.pendingCampaign?.campaignId, idFor('cart'),
          reason: 'it stays pending');

      // Once the new floor has elapsed, the same retry path displays it.
      h.setNow(t0.add(const Duration(seconds: 75)));
      h.service.onHostWidgetClosed();

      expect(h.presenter.shownMessageIds, ['msg_first', 'msg_cart']);
    });

    test('a pending message displays once the widget closes', () async {
      final h = build(campaigns: [
        campaign('first'),
        campaign('cart',
            trigger: const GameballCustomEventTrigger('add_to_cart')),
      ]);
      await h.service.start(customerId: 'c1');
      h.presenter.dismiss();

      h.setNow(t0.add(const Duration(seconds: 31)));
      h.setWidgetOpen(true);
      h.service.onCustomEvent('add_to_cart');
      h.setWidgetOpen(false);
      h.service.onHostWidgetClosed();

      expect(h.presenter.shownMessageIds, ['msg_first', 'msg_cart']);
    });

    test('a pending message already shown is dropped rather than repeated',
        () async {
      final h = build(campaigns: [
        campaign('cart',
            trigger: const GameballCustomEventTrigger('add_to_cart')),
      ]);
      await h.service.start(customerId: 'c1');

      // Show it normally, then force it pending and mark it shown.
      h.service.onCustomEvent('add_to_cart');
      expect(h.presenter.shownMessageIds, ['msg_cart']);
      h.setWidgetOpen(true);
      h.setNow(t0.add(const Duration(seconds: 60)));
      h.service.onCustomEvent('add_to_cart');

      expect(h.service.pendingCampaign, isNull,
          reason: 'an already-shown campaign is never selected again');
    });

    test('defers when a message is already showing', () async {
      final h = build(campaigns: [
        campaign('first'),
        campaign('cart',
            trigger: const GameballCustomEventTrigger('add_to_cart')),
      ]);
      await h.service.start(customerId: 'c1');
      h.setNow(t0.add(const Duration(seconds: 31)));

      h.service.onCustomEvent('add_to_cart');

      expect(h.presenter.shownMessageIds, ['msg_first']);
      expect(h.service.pendingCampaign?.campaignId, idFor('cart'));
    });

    test('the pending message displays when the current one is dismissed',
        () async {
      final h = build(campaigns: [
        campaign('first'),
        campaign('cart',
            trigger: const GameballCustomEventTrigger('add_to_cart')),
      ]);
      await h.service.start(customerId: 'c1');
      h.setNow(t0.add(const Duration(seconds: 31)));
      h.service.onCustomEvent('add_to_cart');

      h.presenter.dismiss();

      expect(h.presenter.shownMessageIds, ['msg_first', 'msg_cart']);
    });

    test('a newer deferral displaces an older one', () async {
      final h = build(campaigns: [
        campaign('one', trigger: const GameballCustomEventTrigger('e1')),
        campaign('two', trigger: const GameballCustomEventTrigger('e2')),
      ]);
      await h.service.start(customerId: 'c1');
      h.setWidgetOpen(true);

      h.service.onCustomEvent('e1');
      h.service.onCustomEvent('e2');

      expect(h.service.pendingCampaign?.campaignId, idFor('two'));
    });
  });

  group('beforeDisplay hook', () {
    test('discard prevents display and leaves nothing pending', () async {
      final h = build();

      await h.service.start(
        customerId: 'c1',
        beforeDisplay: (_) => GameballDisplayDecision.discard,
      );

      expect(h.presenter.shownMessageIds, isEmpty);
      expect(h.service.pendingCampaign, isNull);
    });

    test('later defers using the same pending slot', () async {
      final h = build();

      await h.service.start(
        customerId: 'c1',
        beforeDisplay: (_) => GameballDisplayDecision.later,
      );

      expect(h.presenter.shownMessageIds, isEmpty);
      expect(h.service.pendingCampaign?.campaignId, idFor('a'));
    });

    test('show displays as normal', () async {
      final h = build();

      await h.service.start(
        customerId: 'c1',
        beforeDisplay: (_) => GameballDisplayDecision.show,
      );

      expect(h.presenter.shownMessageIds, ['msg_a']);
    });

    test('a throwing hook falls back to show', () async {
      final h = build();

      await h.service.start(
        customerId: 'c1',
        beforeDisplay: (_) => throw StateError('host bug'),
      );

      expect(h.presenter.shownMessageIds, ['msg_a'],
          reason:
              'the no-hook default is show, so falling back to it is least surprising');
    });

    test('the hook still receives messages it will not see displayed',
        () async {
      final seen = <String>[];
      final h = build();

      await h.service.start(
        customerId: 'c1',
        beforeDisplay: (m) {
          seen.add(m.id);
          return GameballDisplayDecision.discard;
        },
      );

      expect(seen, ['msg_a']);
    });
  });

  group('button taps', () {
    test('a tap logs a click and dismisses', () async {
      final h = build(campaigns: [
        campaign('a', buttons: const [
          GameballMessageButton(
              id: 'b5', text: 'Go', action: GameballDismissAction()),
        ]),
      ]);
      await h.service.start(customerId: 'c1');

      h.presenter.tapButton(const GameballMessageButton(
        id: 'b5',
        text: 'Go',
        action: GameballDismissAction(),
      ));

      expect(h.analytics.clicks, ['a/b5']);
      expect(h.presenter.isShowing, isFalse);
    });
  });

  group('dismissal', () {
    test('closing without interacting logs a dismiss', () async {
      final h = build(campaigns: [campaign('a')]);
      await h.service.start(customerId: 'c1');

      h.presenter.dismiss();

      expect(h.analytics.impressions, ['a']);
      expect(h.analytics.dismissals, ['a']);
    });

    test('a button tap suppresses the dismiss that follows it', () async {
      const button = GameballMessageButton(
          id: 'b1', text: 'Go', action: GameballDismissAction());
      final h = build(campaigns: [
        campaign('a', buttons: const [button])
      ]);
      await h.service.start(customerId: 'c1');

      h.presenter.tapButton(button);

      expect(h.analytics.clicks, ['a/b1']);
      expect(h.analytics.dismissals, isEmpty,
          reason: 'a tapped message was not ignored. Keeping these disjoint is '
              'what makes impressions = clicks + dismissals an identity the '
              'backend can rely on');
    });

    test('tapping the surface suppresses the dismiss too', () async {
      final h = build(campaigns: [
        campaign('a', clickAction: const GameballDismissAction()),
      ]);
      await h.service.start(customerId: 'c1');

      h.presenter.tapMessage();

      expect(h.analytics.bodyClicks, ['a']);
      expect(h.analytics.dismissals, isEmpty);
    });

    test('every event carries the campaign token and the injected clock',
        () async {
      final h = build(campaigns: [campaign('a', dispatchId: 'tok_a')]);
      await h.service.start(customerId: 'c1');
      h.presenter.dismiss();

      expect(h.analytics.events.map((e) => e.dispatchId), ['tok_a', 'tok_a'],
          reason:
              'the token has to ride every event, not just the impression — '
              'a click the backend cannot attribute to a variant is no better '
              'than no click');
      expect(h.analytics.events.map((e) => e.occurredAt), [t0, t0],
          reason:
              'timestamps come from the service clock, not the transport, so '
              'they are the moment it happened and are testable');
    });
  });

  group('analytics lifecycle', () {
    test('pausing flushes, because the app may never resume', () async {
      final h = build(campaigns: [campaign('a')]);
      await h.service.start(customerId: 'c1');

      h.service.onAppPaused();

      expect(h.analytics.flushes, 1);
    });

    test('stopping flushes and then stops scheduling', () async {
      final h = build(campaigns: [campaign('a')]);
      await h.service.start(customerId: 'c1');

      h.service.stop();

      expect(h.analytics.flushes, 1);
      expect(h.analytics.disposals, 1);
    });

    test('start recovers a previous run\'s unsent events', () async {
      final h = build(campaigns: [campaign('a')]);

      await h.service.start(customerId: 'c1');

      expect(h.analytics.loads, 1);
    });
  });

  group('navigate action', () {
    test('a button pushes the route and dismisses', () async {
      final h = build(campaigns: [
        campaign('a', buttons: const [
          GameballMessageButton(
            id: 'b1',
            text: 'View cart',
            action: GameballNavigateAction('/cart', arguments: {'from': 'iam'}),
          ),
        ]),
      ]);
      await h.service.start(customerId: 'c1');

      h.presenter.tapButton(const GameballMessageButton(
        id: 'b1',
        text: 'View cart',
        action: GameballNavigateAction('/cart', arguments: {'from': 'iam'}),
      ));
      await pumpEventQueue();

      expect(h.navigator.pushed, ['/cart']);
      expect(h.navigator.lastArguments, {'from': 'iam'});
      expect(h.presenter.isShowing, isFalse);
    });

    test('the message surface can navigate too', () async {
      final h = build(campaigns: [
        campaign('a', clickAction: const GameballNavigateAction('/rewards')),
      ]);
      await h.service.start(customerId: 'c1');

      h.presenter.tapMessage();
      await pumpEventQueue();

      expect(h.navigator.pushed, ['/rewards']);
    });

    test('the message is dismissed before the route is pushed', () async {
      final h = build(campaigns: [
        campaign('a', clickAction: const GameballNavigateAction('/rewards')),
      ]);
      await h.service.start(customerId: 'c1');

      h.presenter.tapMessage();

      expect(h.presenter.isShowing, isFalse,
          reason:
              'leaving the overlay up would briefly cover the pushed route');
    });

    test('a missing navigator is logged, not thrown', () async {
      final h = build(campaigns: [
        campaign('a', clickAction: const GameballNavigateAction('/rewards')),
      ]);
      await h.service.start(customerId: 'c1');
      h.navigator.available = false;

      expect(h.presenter.tapMessage, returnsNormally);
      expect(h.navigator.pushed, isEmpty);
    });
  });

  group('onAction hook', () {
    test('returning true suppresses the built-in action', () async {
      final h = build(campaigns: [
        campaign('a', clickAction: const GameballNavigateAction('/rewards')),
      ]);
      final seen = <String>[];

      await h.service.start(
        customerId: 'c1',
        onAction: (message, button, action) {
          seen.add('${message.id}/${button?.id}/${action.runtimeType}');
          return true;
        },
      );
      h.presenter.tapMessage();

      expect(seen, ['msg_a/null/GameballNavigateAction'],
          reason: 'button is null for a surface tap');
      expect(h.navigator.pushed, isEmpty,
          reason: 'the host said it handled the action');
    });

    test('returning false lets the built-in action run', () async {
      final h = build(campaigns: [
        campaign('a', clickAction: const GameballNavigateAction('/rewards')),
      ]);

      await h.service.start(
        customerId: 'c1',
        onAction: (_, __, ___) => false,
      );
      h.presenter.tapMessage();
      await pumpEventQueue();

      expect(h.navigator.pushed, ['/rewards']);
    });

    test('the click is still logged and the message still dismissed', () async {
      final h = build(campaigns: [
        campaign('a', clickAction: const GameballNavigateAction('/rewards')),
      ]);

      await h.service.start(
        customerId: 'c1',
        onAction: (_, __, ___) => true,
      );
      h.presenter.tapMessage();

      expect(h.analytics.bodyClicks, ['a'],
          reason: 'the hook replaces the action, not the bookkeeping');
      expect(h.presenter.isShowing, isFalse);
    });

    test('a throwing hook falls back to the built-in action', () async {
      final h = build(campaigns: [
        campaign('a', clickAction: const GameballNavigateAction('/rewards')),
      ]);

      await h.service.start(
        customerId: 'c1',
        onAction: (_, __, ___) => throw StateError('host bug'),
      );
      h.presenter.tapMessage();
      await pumpEventQueue();

      expect(h.navigator.pushed, ['/rewards'],
          reason: 'a buggy host loses its override, not the action');
    });

    test('the hook receives the button for a button tap', () async {
      const button = GameballMessageButton(
        id: 'b4',
        text: 'Go',
        action: GameballDismissAction(),
      );
      final h = build(campaigns: [
        campaign('a', buttons: const [button])
      ]);
      final seen = <String?>[];

      await h.service.start(
        customerId: 'c1',
        onAction: (message, b, action) {
          seen.add(b?.id);
          return true;
        },
      );
      h.presenter.tapButton(button);

      expect(seen, ['b4']);
    });
  });

  group('message-surface taps', () {
    test('a tap logs a body click and dismisses', () async {
      final h = build(campaigns: [
        campaign('a', clickAction: const GameballOpenUrlAction('app://x')),
      ]);
      await h.service.start(customerId: 'c1');

      h.presenter.tapMessage();

      expect(h.analytics.bodyClicks, ['a']);
      expect(h.analytics.clicks, isEmpty,
          reason: 'a body click is not a button click');
      expect(h.presenter.isShowing, isFalse);
    });

    test('a tap on a message with no action does nothing', () async {
      final h = build(campaigns: [campaign('a')]);
      await h.service.start(customerId: 'c1');

      h.presenter.tapMessage();

      expect(h.analytics.bodyClicks, isEmpty);
      expect(h.presenter.isShowing, isTrue,
          reason: 'an inert message must not dismiss on a stray tap');
    });
  });

  group('purchase triggers', () {
    test('any purchase displays regardless of the product', () async {
      final h = build(campaigns: [
        campaign('promo',
            trigger:
                const GameballCustomEventTrigger(gameballPurchaseEventName)),
      ]);
      await h.service.start(customerId: 'c1');

      h.service.onPurchase(
        productId: 'anything',
        price: 5,
        currency: 'USD',
      );

      expect(h.presenter.shownMessageIds, ['msg_promo']);
    });

    test('specific purchase matches only its product', () async {
      final h = build(campaigns: [
        campaign(
          'acc',
          trigger: const GameballCustomEventTrigger(
            gameballPurchaseEventName,
            filters: [
              GameballPropertyFilter(
                property: 'productId',
                operator: GameballFilterOperator.equals,
                value: 'sku-001',
              ),
            ],
          ),
        ),
      ]);
      await h.service.start(customerId: 'c1');

      h.service.onPurchase(productId: 'sku-999', price: 5, currency: 'USD');
      expect(h.presenter.shownMessageIds, isEmpty);

      h.service.onPurchase(productId: 'sku-001', price: 5, currency: 'USD');
      expect(h.presenter.shownMessageIds, ['msg_acc']);
    });

    test('a price filter narrows a purchase trigger', () async {
      final h = build(campaigns: [
        campaign('big',
            trigger: const GameballCustomEventTrigger(gameballPurchaseEventName,
                filters: [
                  GameballPropertyFilter(
                    property: 'price',
                    operator: GameballFilterOperator.greaterThan,
                    value: 100,
                  ),
                ])),
      ]);
      await h.service.start(customerId: 'c1');

      h.service.onPurchase(productId: 'sku-x', price: 12.99, currency: 'USD');
      expect(h.presenter.shownMessageIds, isEmpty,
          reason: 'below the threshold');

      h.service.onPurchase(productId: 'sku-x', price: 189, currency: 'USD');
      expect(h.presenter.shownMessageIds, ['msg_big']);
    });

    test('does nothing before start', () {
      final h = build();

      h.service.onPurchase(productId: 'sku', price: 1, currency: 'USD');

      expect(h.presenter.shownMessageIds, isEmpty);
    });
  });

  group('sessions', () {
    test('a resume after the timeout starts a new session and fires again',
        () async {
      final h = build(campaigns: [
        campaign('cold', priority: 100),
        campaign('warm', priority: 50),
      ]);
      await h.service.start(customerId: 'c1');
      expect(h.presenter.shownMessageIds, ['msg_cold']);
      h.presenter.dismiss();

      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(minutes: 5)));
      h.service.onAppResumed();
      // A new session now re-syncs before evaluating, so the warm message
      // arrives after a round trip rather than synchronously.
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, ['msg_cold', 'msg_warm'],
          reason: 'caps survive the new session, so the next campaign shows');
    });

    test('a second pause on the way back in does not reset the clock',
        () async {
      final h = build(campaigns: [
        campaign('cold', priority: 100),
        campaign('warm', priority: 50),
      ]);
      await h.service.start(customerId: 'c1');
      h.presenter.dismiss();

      // iOS sends inactive → hidden going out, and inactive → resumed coming
      // back. Every one of those reaches onAppPaused, so the last one lands an
      // instant before the resume. Measuring from it makes every absence zero.
      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(minutes: 5)));
      h.service.onAppPaused();
      h.service.onAppResumed();
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, ['msg_cold', 'msg_warm'],
          reason: 'the absence is measured from when the app first left the '
              'foreground, not from the last pause notification');
    });

    test(
        'a server cooldown longer than the session timeout suppresses, '
        'then recovers on the next qualifying return', () async {
      // The backend sets 60s while the session timeout is 30s, so a return
      // between the two begins a session the floor then refuses. Pinned because
      // the obvious repair — raising the session timeout to the cooldown —
      // makes it worse: it would also swallow the *later* return that currently
      // works, since that gap is itself only 35s.
      final h = build(campaigns: [
        campaign('cold', priority: 100),
        campaign('warm', priority: 50),
      ]);
      h.source.cooldown = const Duration(seconds: 60);
      await h.service.start(customerId: 'c1');
      expect(h.presenter.shownMessageIds, ['msg_cold']);
      h.presenter.dismiss();

      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(seconds: 35)));
      h.service.onAppResumed();
      await pumpEventQueue();
      expect(h.presenter.shownMessageIds, ['msg_cold'],
          reason: 'a new session began, but the floor has not cleared');

      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(seconds: 70)));
      h.service.onAppResumed();
      await pumpEventQueue();
      expect(h.presenter.shownMessageIds, ['msg_cold', 'msg_warm'],
          reason: 'the occurrence was suppressed, not consumed, so the next '
              'session start still gets it');
    });

    test('says so in the log when the cooldown is what stopped a message',
        () async {
      // "Why didn't my campaign fire" has to be answerable from the log, which
      // this path was the one exception to: a matched campaign inside the floor
      // returned null and said nothing, so it read as a broken trigger.
      final lines = <String>[];
      final original = debugPrint;
      debugPrint =
          (String? message, {int? wrapWidth}) => lines.add(message ?? '');
      addTearDown(() => debugPrint = original);

      final h = build(campaigns: [
        campaign('cold', priority: 100),
        campaign('warm', priority: 50),
      ]);
      h.source.cooldown = const Duration(seconds: 60);
      await h.service.start(customerId: 'c1');
      h.presenter.dismiss();

      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(seconds: 35)));
      h.service.onAppResumed();
      await pumpEventQueue();

      expect(lines.where((l) => l.contains('cooldown has not elapsed')),
          isNotEmpty,
          reason: 'a suppressed message must name the cooldown as the reason');
    });

    test('a brief resume stays in the same session', () async {
      final h = build(campaigns: [
        campaign('cold', priority: 100),
        campaign('warm', priority: 50),
      ]);
      await h.service.start(customerId: 'c1');
      h.presenter.dismiss();

      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(seconds: 5)));
      h.service.onAppResumed();

      expect(h.presenter.shownMessageIds, ['msg_cold'],
          reason: 'below the session timeout, so no new session began');
    });

    test('a resume with no preceding pause does nothing', () async {
      final h = build();
      await h.service.start(customerId: 'c1');
      h.presenter.dismiss();
      final before = h.presenter.shownMessageIds.length;

      h.service.onAppResumed();

      expect(h.presenter.shownMessageIds, hasLength(before));
    });

    test('lifecycle callbacks do nothing before start', () {
      final h = build();

      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(hours: 1)));
      h.service.onAppResumed();

      expect(h.presenter.shownMessageIds, isEmpty);
    });
  });

  group('a failed artwork load is retried later in the session', () {
    test('the campaign becomes displayable again once the host recovers',
        () async {
      final h = build(campaigns: [
        campaign('promo', trigger: const GameballCustomEventTrigger('promo')),
      ]);
      // The image host is down when the session starts, which is the only
      // moment artwork was ever checked.
      h.prefetcher.failing.add('msg_promo');

      await h.service.start(customerId: 'c1');
      h.service.onCustomEvent('promo');
      expect(h.presenter.shownMessageIds, isEmpty,
          reason: 'nothing to show: its artwork is not ready');

      // The host comes back. Nothing tells the SDK, so the only way it can find
      // out is by asking again.
      h.prefetcher.failing.clear();

      // A trigger past the retry floor re-attempts the failed set. It is fired
      // and forgotten, so this occurrence still misses.
      h.setNow(t0.add(const Duration(seconds: 40)));
      h.service.onCustomEvent('promo');
      await pumpEventQueue();
      expect(h.presenter.shownMessageIds, isEmpty);

      // The next one benefits.
      h.setNow(t0.add(const Duration(seconds: 80)));
      h.service.onCustomEvent('promo');
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, ['msg_promo'],
          reason: 'the verdict was computed once at sync and cached for the '
              'whole session, so a transient failure cost every later trigger');
    });

    test('the retry asks only about the campaigns that failed', () async {
      final h = build(campaigns: [
        campaign('ok', trigger: const GameballCustomEventTrigger('ping')),
        campaign('broken', trigger: const GameballCustomEventTrigger('ping')),
      ]);
      h.prefetcher.failing.add('msg_broken');

      await h.service.start(customerId: 'c1');
      h.prefetcher.requested.clear();

      h.setNow(t0.add(const Duration(seconds: 40)));
      h.service.onCustomEvent('ping');
      await pumpEventQueue();

      expect(h.prefetcher.requested, ['msg_broken'],
          reason: 'artwork already decoded must not be fetched again');
    });

    test('it does not re-attempt on every trigger', () async {
      final h = build(campaigns: [
        campaign('promo', trigger: const GameballCustomEventTrigger('promo')),
      ]);
      h.prefetcher.failing.add('msg_promo');

      await h.service.start(customerId: 'c1');
      h.prefetcher.requested.clear();

      // Three triggers inside the floor. A dead host must not be hammered once
      // per event.
      for (final at in [1, 2, 3]) {
        h.setNow(t0.add(Duration(seconds: at)));
        h.service.onCustomEvent('promo');
        await pumpEventQueue();
      }

      expect(h.prefetcher.requested, isEmpty,
          reason: 'the last attempt was at sync, well inside the floor');
    });
  });

  group('quiet hours', () {
    // Local literals: the window is the marketer's HH:mm judged on the device's
    // own clock (decided 2026-09-05), so a UTC literal here would pass or fail
    // depending on the machine's timezone.
    const night = GameballQuietHours(startMinute: 22 * 60, endMinute: 8 * 60);

    test('a message that would display is suppressed inside the window',
        () async {
      final h = build(campaigns: [campaign('a')]);
      h.source.quietHours = night;
      h.setNow(DateTime(2026, 8, 24, 23, 30));

      await h.service.start(customerId: 'c1');
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, isEmpty);
    });

    test('the same message displays outside the window', () async {
      final h = build(campaigns: [campaign('a')]);
      h.source.quietHours = night;
      h.setNow(DateTime(2026, 8, 24, 12, 0));

      await h.service.start(customerId: 'c1');
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, ['msg_a']);
    });

    test('an event inside the window is suppressed too', () async {
      final h = build(campaigns: [
        campaign('promo', trigger: const GameballCustomEventTrigger('promo')),
      ]);
      h.source.quietHours = night;
      h.setNow(DateTime(2026, 8, 25, 3, 0));

      await h.service.start(customerId: 'c1');
      h.service.onCustomEvent('promo');
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, isEmpty,
          reason:
              'the window applies to every trigger, not just session start');
    });

    test('suppression costs the occurrence, not the campaign', () async {
      final h = build(campaigns: [
        campaign('promo', trigger: const GameballCustomEventTrigger('promo')),
      ]);
      h.source.quietHours = night;
      h.setNow(DateTime(2026, 8, 24, 23, 30));

      await h.service.start(customerId: 'c1');
      h.service.onCustomEvent('promo');
      await pumpEventQueue();
      expect(h.presenter.shownMessageIds, isEmpty);

      h.setNow(DateTime(2026, 8, 25, 9, 0));
      h.service.onCustomEvent('promo');
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, ['msg_promo'],
          reason: 'nothing was recorded, so the campaign is still owed');
    });

    test('a game campaign is not opened from a cached set', () async {
      // A message carries its own content, so a cached one is still correct. A
      // game carries only a pointer and fetches its content live, so a cached
      // entry is a promise the SDK cannot keep — the campaign may have ended,
      // and the customer would be shown a card announcing that something they
      // never heard of is unavailable.
      const cachedGame = '''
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
}''';
      final cache = InMemoryCampaignCache();
      await cache.write('c1', cachedGame);
      final h = build(campaigns: [campaign('a')], cache: cache);
      h.source.throwOnFetch = StateError('offline');

      await h.service.start(customerId: 'c1');
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, isEmpty);
    });

    test('a message still shows from a cached set', () async {
      // The guard must be narrow. "Do not open games from cache" must not
      // become "show nothing from cache", which would undo the offline
      // behaviour the fallback exists for.
      final cache = InMemoryCampaignCache();
      await cache.write('c1', rawSync(campaignId: 4242));
      final h = build(campaigns: [campaign('a')], cache: cache);
      h.source.throwOnFetch = StateError('offline');

      await h.service.start(customerId: 'c1');
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, isNotEmpty);
    });

    test('a window from the cache applies when the sync failed', () async {
      final cache = InMemoryCampaignCache();
      await cache.write(
          'c1',
          rawSync(
            campaignId: 4242,
            quietHours: '{"enabled": true, "start": "22:00", "end": "08:00"}',
          ));
      final h = build(campaigns: [campaign('a')], cache: cache);
      h.source.throwOnFetch = StateError('offline');
      h.setNow(DateTime(2026, 8, 24, 23, 30));

      await h.service.start(customerId: 'c1');
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, isEmpty,
          reason: 'the cached payload carries the window, so going offline '
              'must not become a way to message people at 3am');
    });

    test('a message deferred before the window opened is dropped at retry',
        () async {
      final h = build(campaigns: [
        campaign('promo', trigger: const GameballCustomEventTrigger('promo')),
      ]);
      h.source.quietHours = night;
      h.setNow(DateTime(2026, 8, 24, 20, 0)); // daytime: window not yet open
      await h.service.start(customerId: 'c1');
      h.setWidgetOpen(true);

      h.service.onCustomEvent('promo');
      expect(h.service.pendingCampaign?.campaignId, idFor('promo'),
          reason: 'deferred because the Gameball widget is open');

      // The widget closes at 23:00, inside the window.
      h.setNow(DateTime(2026, 8, 24, 23, 0));
      h.setWidgetOpen(false);
      h.service.onHostWidgetClosed();

      expect(h.presenter.shownMessageIds, isEmpty);
      expect(h.service.pendingCampaign, isNull,
          reason: 'dropped, not parked: a quiet window is hours long');
    });
  });

  group('restoring display history', () {
    test('a slow history read still gates a campaign that has already shown',
        () async {
      // The real store is a platform channel, and on a cold start it is at its
      // slowest — exactly when the first session-start message is decided.
      // Giving up and proceeding with no history is what shows a once-ever
      // campaign a second time.
      final h = build(
        campaigns: [campaign('a')],
        frequencyCap: SlowFrequencyCap(
          delay: const Duration(milliseconds: 150),
          stored: <CampaignKey, DateTime>{
            CampaignKey.message(idFor('a')):
                t0.subtract(const Duration(hours: 1)),
          },
        ),
        storeTimeout: const Duration(milliseconds: 30),
        historyTimeout: const Duration(milliseconds: 400),
      );

      await h.service.start(customerId: 'c1');
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, isEmpty,
          reason: 'the campaign is not repeatable and the stored history says '
              'it has already displayed');
    });
  });

  group('the pending slot', () {
    test('keeps a repeatable campaign that is eligible to show again',
        () async {
      final h = build(campaigns: [
        campaign('promo',
            trigger: const GameballCustomEventTrigger('promo'),
            repeatable: true),
      ]);
      await h.service.start(customerId: 'c1');

      h.service.onCustomEvent('promo');
      expect(h.presenter.shownMessageIds, ['msg_promo']);
      h.presenter.dismiss();

      // Past the global floor, so nothing but the repeat rule is in play.
      h.setNow(t0.add(const Duration(minutes: 5)));
      h.setWidgetOpen(true);
      h.service.onCustomEvent('promo');
      expect(h.service.pendingCampaign?.campaignId, idFor('promo'),
          reason: 'the widget was open, so it was deferred rather than shown');

      h.setWidgetOpen(false);
      h.service.onHostWidgetClosed();

      expect(h.presenter.shownMessageIds, ['msg_promo', 'msg_promo'],
          reason: 'the retry asks only whether the campaign has ever shown, '
              'so a repeatable one is thrown away the moment it has — and a '
              'message deferred behind the widget is silently lost');
    });
  });

  group('customer changes', () {
    test('a new customer refetches and resets caps', () async {
      final h = build();
      await h.service.start(customerId: 'c1');
      expect(h.cap.snapshot().shownCampaigns, {CampaignKey.message(idFor('a'))});

      h.service.onCustomerChanged('c2');
      await Future<void>.delayed(Duration.zero);

      expect(h.source.fetchCount, 2);
      expect((h.source.lastAudience! as CustomerAudience).customerId, 'c2');
    });

    test('the same customer does not refetch', () async {
      final h = build();
      await h.service.start(customerId: 'c1');

      h.service.onCustomerChanged('c1');
      await Future<void>.delayed(Duration.zero);

      expect(h.source.fetchCount, 1);
    });

    test('does nothing before start', () async {
      final h = build();

      h.service.onCustomerChanged('c1');
      await Future<void>.delayed(Duration.zero);

      expect(h.source.fetchCount, 0);
    });
  });

  group('stop', () {
    test('dismisses, clears pending, and forgets the customer', () async {
      final h = build();
      await h.service.start(customerId: 'c1');

      h.service.stop();

      expect(h.presenter.isShowing, isFalse);
      expect(h.service.isStarted, isFalse);
      expect(h.service.pendingCampaign, isNull);
    });

    test('does not erase display history', () async {
      final h = build();
      await h.service.start(customerId: 'c1');

      h.service.stop();

      expect(h.cap.snapshot().shownCampaigns, isNotEmpty,
          reason: 'history belongs to the customer, not the session. Wiping it '
              'on logout would let a once-ever campaign show again the moment '
              'they log back in — and load() already discards it when a '
              'different customer starts');
    });

    test('is a no-op when not started', () {
      final h = build();

      expect(h.service.stop, returnsNormally);
    });

    test('events after stop are ignored', () async {
      final h = build(campaigns: [
        campaign('cart',
            trigger: const GameballCustomEventTrigger('add_to_cart')),
      ]);
      await h.service.start(customerId: 'c1');
      h.service.stop();

      h.service.onCustomEvent('add_to_cart');

      expect(h.presenter.shownMessageIds, isEmpty);
    });
  });

  group('no presentation surface', () {
    testWidgets('defers when the presenter cannot draw', (tester) async {
      final h = build();
      h.presenter.available = false;

      await h.service.start(customerId: 'c1');

      expect(h.presenter.shownMessageIds, isEmpty);
      expect(h.service.pendingCampaign?.campaignId, idFor('a'));
    });

    testWidgets('displays on retry once a surface appears', (tester) async {
      final h = build();
      h.presenter.available = false;
      await h.service.start(customerId: 'c1');

      h.presenter.available = true;
      h.service.onHostWidgetClosed(); // any retry trigger

      expect(h.presenter.shownMessageIds, ['msg_a']);
    });
  });

  group('the campaign cache', () {
    test('a failed sync falls back to the cache instead of going silent',
        () async {
      final h = build();
      await h.cache.write('c1', rawSync(campaignId: 4242));
      h.source.throwOnFetch = StateError('no network');

      await h.service.start(customerId: 'c1');

      expect(h.presenter.shownMessageIds, ['4242'],
          reason: 'the backend rule is "on sync failure keep the previous '
              'cache" — clearing would make every offline launch silent');
    });

    test('a successful sync wins over the cache', () async {
      final h = build(campaigns: [campaign('fresh')]);
      await h.cache.write('c1', rawSync(campaignId: 999));

      await h.service.start(customerId: 'c1');

      expect(h.presenter.shownMessageIds, ['msg_fresh'],
          reason: 'the cache is a fallback, never a preference');
    });

    test('a successful sync is written to the cache', () async {
      final h = build();
      h.source.rawJson = rawSync(campaignId: 55);

      await h.service.start(customerId: 'c1');
      await pumpEventQueue();

      expect((await h.cache.read('c1')).campaigns.single.campaignId, 55);
    });

    test('a sync with no raw payload writes nothing', () async {
      final h = build();

      await h.service.start(customerId: 'c1');
      await pumpEventQueue();

      expect((await h.cache.read('c1')).campaigns, isEmpty,
          reason: 'the service must not invent a payload to cache');
    });

    test('a failed sync writes nothing', () async {
      final h = build();
      h.source.throwOnFetch = StateError('no network');

      await h.service.start(customerId: 'c1');
      await pumpEventQueue();

      expect((await h.cache.read('c1')).campaigns, isEmpty,
          reason: 'a failure must not overwrite a good cache with nothing');
    });
  });

  group('sync per session', () {
    test('a warm session re-syncs rather than reusing the cold-start list',
        () async {
      final h = build(campaigns: [
        campaign('cold', priority: 100),
        campaign('warm', priority: 50),
      ]);
      await h.service.start(customerId: 'c1');
      h.presenter.dismiss();
      expect(h.source.fetchCount, 1);

      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(minutes: 5)));
      h.service.onAppResumed();
      await pumpEventQueue();

      expect(h.source.fetchCount, 2,
          reason: 'a session start is when campaign edits, expiries and '
              'eligibility changes land');
    });

    test('a resume inside the timeout does not sync', () async {
      final h = build();
      await h.service.start(customerId: 'c1');

      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(seconds: 5)));
      h.service.onAppResumed();
      await pumpEventQueue();

      expect(h.source.fetchCount, 1);
    });

    test('a warm session evaluates against the cache when the sync fails',
        () async {
      final h = build(campaigns: [
        campaign('cold', priority: 100),
        campaign('warm', priority: 50),
      ]);
      await h.service.start(customerId: 'c1');
      h.presenter.dismiss();

      h.source.throwOnFetch = StateError('offline');
      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(minutes: 5)));
      h.service.onAppResumed();
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, ['msg_cold', 'msg_warm'],
          reason: 'the campaigns already in memory stay usable');
    });
  });

  group('flushing before an action that leaves the app', () {
    Future<int> flushesAfterTapping(GameballClickAction action) async {
      final button =
          GameballMessageButton(id: 'b1', text: 'Go', action: action);
      final h = build(campaigns: [
        campaign('a', buttons: [button])
      ]);
      await h.service.start(customerId: 'c1');
      final before = h.analytics.flushes;

      h.presenter.tapButton(button);
      await pumpEventQueue();

      return h.analytics.flushes - before;
    }

    test('open_url flushes first', () async {
      expect(
        await flushesAfterTapping(const GameballOpenUrlAction('https://x')),
        1,
        reason: 'an external browser may never hand control back, so the click '
            'that caused it is the event most at risk of being lost',
      );
    });

    test('navigate flushes first', () async {
      expect(
          await flushesAfterTapping(const GameballNavigateAction('/cart')), 1,
          reason: 'the OS can reclaim a backgrounded app at any point');
    });

    test('dismiss does not', () async {
      expect(await flushesAfterTapping(const GameballDismissAction()), 0,
          reason: 'nothing is leaving, so the timer is soon enough');
    });

    test('a slow flush does not stop the action', () async {
      const button = GameballMessageButton(
        id: 'b1',
        text: 'Go',
        action: GameballNavigateAction('/cart'),
      );
      final h = build(campaigns: [
        campaign('a', buttons: [button])
      ]);
      await h.service.start(customerId: 'c1');
      h.analytics.flushDelay = const Duration(seconds: 30);

      h.presenter.tapButton(button);
      await pumpEventQueue();
      // Far less than the flush would take, and well past the 800ms bound.
      await Future<void>.delayed(const Duration(seconds: 1));
      await pumpEventQueue();

      expect(h.navigator.pushed, ['/cart'],
          reason:
              'a dead network must not swallow a tap the user is waiting on');
    });
  });

  group('artwork prefetch', () {
    test('does not display a campaign whose artwork failed to load', () async {
      final h = build();
      h.prefetcher.failing.add('msg_a');

      await h.service.start(customerId: 'c1');

      expect(h.presenter.shownMessageIds, isEmpty);
      expect(h.analytics.impressions, isEmpty,
          reason: 'an impression for artwork nobody saw is the thing this '
              'prevents');
    });

    test('displays a lower-priority campaign when the winner has no artwork',
        () async {
      final h = build(campaigns: [
        campaign('winner', priority: 10),
        campaign('runner_up', priority: 1),
      ]);
      h.prefetcher.failing.add('msg_winner');

      await h.service.start(customerId: 'c1');

      expect(h.presenter.shownMessageIds, ['msg_runner_up']);
    });

    test('warms every campaign at sync, not only the one that shows', () async {
      final h = build(campaigns: [
        campaign('shown', priority: 10),
        campaign('on_event',
            trigger: const GameballCustomEventTrigger('add_to_cart')),
      ]);

      await h.service.start(customerId: 'c1');

      expect(h.prefetcher.requested, containsAll(['msg_shown', 'msg_on_event']),
          reason: 'an event trigger can fire at any moment with no time to '
              'fetch, so its artwork has to be warm before it does');
    });

    test('an event-triggered campaign is skipped when its artwork failed',
        () async {
      final h = build(campaigns: [
        campaign('evt',
            trigger: const GameballCustomEventTrigger('add_to_cart')),
      ]);
      h.prefetcher.failing.add('msg_evt');

      await h.service.start(customerId: 'c1');
      h.service.onCustomEvent('add_to_cart');

      expect(h.presenter.shownMessageIds, isEmpty);
    });

    test('a prefetch that never answers is bounded, and the campaign skipped',
        () async {
      final h = build(prefetchTimeout: const Duration(milliseconds: 50));
      h.prefetcher.hanging.add('msg_a');

      await h.service.start(customerId: 'c1');

      expect(h.presenter.shownMessageIds, isEmpty,
          reason: 'a wedged image host must not hang start() forever');
    });

    test('artwork readiness is recomputed on the next sync', () async {
      final h = build();
      h.prefetcher.failing.add('msg_a');
      await h.service.start(customerId: 'c1');
      expect(h.presenter.shownMessageIds, isEmpty);

      // The image host recovers. A new session must re-evaluate rather than
      // inherit the earlier failure for the life of the process.
      h.prefetcher.failing.clear();
      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(minutes: 10)));
      h.service.onAppResumed();
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, ['msg_a']);
    });
  });

  group('personalisation', () {
    InAppMessageCampaign tokenCampaign(String label) => InAppMessageCampaign(
          campaignId: idFor(label),
          trigger: const GameballSessionStartTrigger(),
          priority: 0,
          message: GameballInAppMessage(
            id: 'msg_$label',
            type: GameballMessageType.modal,
            header: 'Hi {first_name}',
            body: 'You have {points_balance}',
          ),
        );

    test('a message with no token never asks for variables', () async {
      final h = build();

      await h.service.start(customerId: 'c1');

      expect(h.presenter.shownMessageIds, ['msg_a']);
      expect(h.variables.fetches, 0,
          reason: 'the scan is what keeps this inert until tokens exist');
    });

    test('a token-bearing message displays with values substituted', () async {
      final h = build(campaigns: [tokenCampaign('promo')]);
      h.variables.values = const <String, String>{
        'first_name': 'Ahmed',
        'points_balance': '1,250',
      };

      await h.service.start(customerId: 'c1');
      await pumpEventQueue();

      expect(h.variables.fetches, 1);
      expect(h.presenter.shownHeaders, ['Hi Ahmed']);
      expect(h.presenter.shownBodies, ['You have 1,250']);
    });

    test('an empty map still displays, with the tokens blanked', () async {
      final h = build(campaigns: [tokenCampaign('promo')]);
      h.variables.values = const <String, String>{};

      await h.service.start(customerId: 'c1');
      await pumpEventQueue();

      expect(h.presenter.shownHeaders, ['Hi '],
          reason: 'never block or drop a display on this call — but the copy '
              'is a template now, so what displays must not be the template');
    });

    test('a hung fetch is bounded and the message still displays', () async {
      final h = build(
        campaigns: [tokenCampaign('promo')],
        variableTimeout: const Duration(milliseconds: 50),
      );
      h.variables.hang = true;

      await h.service.start(customerId: 'c1');
      await Future<void>.delayed(const Duration(milliseconds: 150));

      expect(h.presenter.shownHeaders, ['Hi '],
          reason: 'the message still displays — a value the SDK could not get '
              'is a backend problem to fix there, not a reason to withhold the '
              'campaign — but it displays blank, never as a raw brace');
    });

    test('a token the values do not cover is blanked, not left as a brace',
        () async {
      final h = build(campaigns: [tokenCampaign('promo')]);
      // The endpoint answered, but knows nothing about points_balance.
      h.variables.values = const <String, String>{'first_name': 'Ahmed'};

      await h.service.start(customerId: 'c1');
      await pumpEventQueue();

      expect(h.presenter.shownHeaders, ['Hi Ahmed']);
      expect(h.presenter.shownBodies, ['You have ']);
    });

    test('the impression is still logged once, at display', () async {
      final h = build(campaigns: [tokenCampaign('promo')]);
      h.variables.values = const <String, String>{'first_name': 'Ahmed'};

      await h.service.start(customerId: 'c1');
      await pumpEventQueue();

      expect(h.analytics.impressions, ['promo']);
    });

    test('the cap is recorded against the campaign, not the copy', () async {
      final h = build(campaigns: [tokenCampaign('promo')]);
      h.variables.values = const <String, String>{'first_name': 'Ahmed'};

      await h.service.start(customerId: 'c1');
      await pumpEventQueue();

      expect(h.cap.snapshot().shownCampaigns, {CampaignKey.message(idFor('promo'))});
    });

    test('a new customer never inherits the previous one\'s values', () async {
      final h = build();
      await h.service.start(customerId: 'c1');
      final before = h.variables.clears;

      h.service.onCustomerChanged('c2');
      await pumpEventQueue();

      expect(h.variables.clears, greaterThan(before),
          reason: 'personalising one customer with another one\'s name is the '
              'worst thing this feature can do');
    });

    test('a trigger during the fetch does not stack a second message',
        () async {
      final h = build(campaigns: [tokenCampaign('promo'), campaign('other')]);
      h.variables.hang = true;

      await h.service.start(customerId: 'c1');
      h.service.onCustomEvent('anything');
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, isEmpty,
          reason: 'one is still resolving; the other must not jump the queue');
    });

    test('stopping while a fetch is in flight shows nothing afterwards',
        () async {
      final h = build(
        campaigns: [tokenCampaign('promo')],
        variableTimeout: const Duration(milliseconds: 50),
      );
      h.variables.hang = true;

      await h.service.start(customerId: 'c1');
      h.service.stop();
      await Future<void>.delayed(const Duration(milliseconds: 150));

      expect(h.presenter.shownMessageIds, isEmpty,
          reason: 'a message resolving when the host logged out must not '
              'appear over whatever replaced it');
    });
  });

  group('values are refetched when the customer has just done something', () {
    InAppMessageCampaign balanceCampaign(String label,
            {GameballMessageTrigger? trigger}) =>
        InAppMessageCampaign(
          campaignId: idFor(label),
          trigger: trigger ?? const GameballCustomEventTrigger('place_order'),
          priority: 0,
          message: GameballInAppMessage(
            id: 'msg_$label',
            type: GameballMessageType.modal,
            body: 'You have {points_balance}',
          ),
        );

    test('only tokens the campaigns use are marked worth storing', () async {
      final h = build(campaigns: [
        balanceCampaign('promo', trigger: const GameballSessionStartTrigger()),
      ]);

      await h.service.start(customerId: 'c1');

      expect(h.variables.retained, {'points_balance'},
          reason: 'the endpoint also returns a name and an email; a campaign '
              'that mentions neither is no reason to keep them on the device');
    });

    test('an event trigger drops cached values before evaluating', () async {
      final h = build(campaigns: [balanceCampaign('promo')]);
      await h.service.start(customerId: 'c1');
      final before = h.variables.clears;

      h.service.onCustomEvent('place_order');
      await pumpEventQueue();

      expect(h.variables.clears, greaterThan(before));
    });

    test('a purchase drops them too', () async {
      final h = build(campaigns: [balanceCampaign('promo')]);
      await h.service.start(customerId: 'c1');
      final before = h.variables.clears;

      h.service.onPurchase(
        productId: 'sku-1',
        price: 10,
        currency: 'EGP',
      );
      await pumpEventQueue();

      expect(h.variables.clears, greaterThan(before));
    });

    test('a session start does not, because nothing has happened yet',
        () async {
      final h = build(
        campaigns: [
          balanceCampaign('promo', trigger: const GameballSessionStartTrigger())
        ],
      );

      await h.service.start(customerId: 'c1');
      final afterStart = h.variables.clears;
      await pumpEventQueue();

      expect(h.variables.clears, afterStart,
          reason: 'the values cannot have moved between the sync and the '
              'session-start message, so paying for a second fetch would buy '
              'nothing');
    });

    test('an event-triggered message shows values from after the event',
        () async {
      // The campaign this whole mechanism exists for: "you just earned points,
      // you now have X". With a real cache and a frozen clock the 60-second TTL
      // can never expire on its own, so this passes only if the event
      // invalidated it.
      var balance = '1,000';
      final frozen = DateTime.utc(2026, 8, 18, 12);
      final source = CachingVariableSource(
        fetcher: (_) async => <String, String>{'points_balance': balance},
        clock: () => frozen,
      );

      final h = build(
        campaigns: [balanceCampaign('earned')],
        variableSource: source,
      );
      await h.service.start(customerId: 'c1');

      // A previous message in this session already warmed the cache.
      await source.fetch('c1');
      // Then the customer buys something and Gameball awards the points.
      balance = '1,450';

      h.service.onCustomEvent('place_order');
      await pumpEventQueue();

      expect(h.presenter.shownBodies, ['You have 1,450'],
          reason: 'a message announcing a points change that quotes the old '
              'balance is the worst version of this feature');
    });
  });

  group('game campaigns follow the message frequency rules', () {
    // A game has no frequency rules of its own: no delay, no dismissal limit and
    // no default interval. It is held by exactly what holds a message.
    const spin = GameballCustomEventTrigger('spin');

    test('a non-repeatable game opens once ever', () async {
      final h = build(campaigns: [gameCampaign(repeatable: false)]);
      await h.service.start(customerId: 'c1');
      expect(h.presenter.shownMessageIds, ['game_9645']);
      h.presenter.dismiss();

      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(minutes: 5)));
      h.service.onAppResumed();
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, ['game_9645'],
          reason: 'a new session with a live sync is still not a second time');
    });

    test('a repeatable game waits out its own minimum interval', () async {
      final h = build(campaigns: [
        gameCampaign(trigger: spin, minInterval: const Duration(minutes: 10)),
      ]);
      await h.service.start(customerId: 'c1');
      h.service.onCustomEvent('spin');
      h.presenter.dismiss();

      h.setNow(t0.add(const Duration(minutes: 5)));
      h.service.onCustomEvent('spin');
      expect(h.presenter.shownMessageIds, ['game_9645'],
          reason: 'well past the cooldown, but inside its own interval');

      h.setNow(t0.add(const Duration(minutes: 10)));
      h.service.onCustomEvent('spin');
      expect(h.presenter.shownMessageIds, ['game_9645', 'game_9645']);
    });

    test('a repeatable game with no interval is held only by the cooldown',
        () async {
      final h = build(campaigns: [gameCampaign(trigger: spin)]);
      await h.service.start(customerId: 'c1');
      h.service.onCustomEvent('spin');
      h.presenter.dismiss();

      h.setNow(t0.add(const Duration(seconds: 10)));
      h.service.onCustomEvent('spin');
      expect(h.presenter.shownMessageIds, ['game_9645'],
          reason: 'the account cooldown applies to games too');

      h.setNow(t0.add(const Duration(seconds: 30)));
      h.service.onCustomEvent('spin');
      expect(h.presenter.shownMessageIds, ['game_9645', 'game_9645'],
          reason: 'minIntervalSeconds is null on a game entry, and there is no '
              'game default standing in for it');
    });

    test('the cooldown runs between a message and a game', () async {
      final h = build(campaigns: [
        campaign('welcome'),
        gameCampaign(trigger: spin),
      ]);
      await h.service.start(customerId: 'c1'); // the message shows at t0
      h.presenter.dismiss();

      h.setNow(t0.add(const Duration(seconds: 5)));
      h.service.onCustomEvent('spin');

      expect(h.presenter.shownMessageIds, ['msg_welcome']);
    });

    test('quiet hours hold a game back', () async {
      final h = build(campaigns: [gameCampaign()]);
      h.source.quietHours =
          const GameballQuietHours(startMinute: 22 * 60, endMinute: 8 * 60);
      h.setNow(DateTime(2026, 8, 24, 23, 30));

      await h.service.start(customerId: 'c1');

      expect(h.presenter.shownMessageIds, isEmpty);
    });
  });

  group('a game does not wait for message artwork', () {
    // Found on a device: an event a few seconds after a sync passed every game
    // over as "artwork not ready" while the sync's message images loaded, and
    // the trigger was lost. A game has no artwork.
    const spin = GameballCustomEventTrigger('spin');

    test('an event during the artwork warm-up opens its game', () async {
      final h = build(
        campaigns: [campaign('a'), gameCampaign(trigger: spin)],
        prefetchTimeout: const Duration(minutes: 5),
      );
      h.prefetcher.hanging.add('msg_a');
      unawaited(h.service.start(customerId: 'c1'));
      await pumpEventQueue();

      h.service.onCustomEvent('spin');
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, ['game_9645']);
    });

    test('a message is still held until its artwork is ready', () async {
      final h = build(
        campaigns: [campaign('a', trigger: spin)],
        prefetchTimeout: const Duration(minutes: 5),
      );
      h.prefetcher.hanging.add('msg_a');
      unawaited(h.service.start(customerId: 'c1'));
      await pumpEventQueue();

      h.service.onCustomEvent('spin');
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, isEmpty);
    });
  });

  group('a played game waits for the next sync', () {
    // What the widget posts once a game is finished. Its campaignType is the
    // widget's own name for the game, which is not the sync's ("wheel"), so
    // nothing may match on it.
    final played = <String, dynamic>{
      'type': 'gameCompleted',
      'metadata': <String, dynamic>{
        'campaignId': '9645',
        'campaignType': 'spinTheWheel',
      },
    };
    const spin = GameballCustomEventTrigger('spin');

    test('is not offered again in the same session', () async {
      final h = build(campaigns: [gameCampaign(trigger: spin)]);
      await h.service.start(customerId: 'c1');
      h.service.onCustomEvent('spin');
      h.presenter.emitWidgetEvent(played);
      h.presenter.dismiss();

      h.setNow(t0.add(const Duration(minutes: 5)));
      h.service.onCustomEvent('spin');

      expect(h.presenter.shownMessageIds, ['game_9645'],
          reason: 'repeatable, with no interval and past the cooldown — held '
              'only because the customer played it, and whether they may play '
              'again is for the server to say at the next sync');
    });

    test('is offered again once a sync has rechecked it', () async {
      final h = build(campaigns: [gameCampaign(trigger: spin)]);
      await h.service.start(customerId: 'c1');
      h.service.onCustomEvent('spin');
      h.presenter.emitWidgetEvent(played);
      h.presenter.dismiss();

      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(minutes: 5)));
      h.service.onAppResumed();
      await pumpEventQueue();
      h.service.onCustomEvent('spin');

      expect(h.presenter.shownMessageIds, ['game_9645', 'game_9645']);
    });

    test('a failed sync does not release it', () async {
      final h = build(campaigns: [gameCampaign(trigger: spin)]);
      await h.service.start(customerId: 'c1');
      h.service.onCustomEvent('spin');
      h.presenter.emitWidgetEvent(played);
      h.presenter.dismiss();

      h.source.throwOnFetch = StateError('offline');
      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(minutes: 5)));
      h.service.onAppResumed();
      await pumpEventQueue();
      h.service.onCustomEvent('spin');

      expect(h.presenter.shownMessageIds, ['game_9645'],
          reason: 'only a sync that answered has rechecked it');
    });

    test('a copy waiting behind it does not open when it closes', () async {
      final h = build(campaigns: [gameCampaign(trigger: spin)]);
      await h.service.start(customerId: 'c1');
      h.service.onCustomEvent('spin');
      // Still playing past the cooldown, when the trigger fires again.
      h.setNow(t0.add(const Duration(seconds: 40)));
      h.service.onCustomEvent('spin');
      expect(h.service.pendingCampaign?.key, const CampaignKey.game(9645));

      h.presenter.emitWidgetEvent(played);
      h.presenter.dismiss();

      expect(h.presenter.shownMessageIds, ['game_9645']);
      expect(h.service.pendingCampaign, isNull);
    });

    test('only a completion holds it back', () async {
      final h = build(campaigns: [gameCampaign(trigger: spin)]);
      await h.service.start(customerId: 'c1');
      h.service.onCustomEvent('spin');
      h.presenter.emitWidgetEvent(<String, dynamic>{'type': 'rewardViewed'});
      h.presenter.dismiss();

      h.setNow(t0.add(const Duration(minutes: 5)));
      h.service.onCustomEvent('spin');

      expect(h.presenter.shownMessageIds, ['game_9645', 'game_9645']);
    });

    test('another game is unaffected', () async {
      final h = build(campaigns: [
        gameCampaign(trigger: spin),
        gameCampaign(
          gameCampaignId: 9702,
          trigger: const GameballCustomEventTrigger('scratch'),
        ),
      ]);
      await h.service.start(customerId: 'c1');
      h.service.onCustomEvent('spin');
      h.presenter.emitWidgetEvent(played);
      h.presenter.dismiss();

      h.setNow(t0.add(const Duration(minutes: 5)));
      h.service.onCustomEvent('scratch');

      expect(h.presenter.shownMessageIds, ['game_9645', 'game_9702']);
    });
  });

  group('a game opens only from this session\'s sync', () {
    test('not from the last session\'s set when this one\'s sync failed',
        () async {
      final h = build(campaigns: [gameCampaign()]);
      await h.service.start(customerId: 'c1');
      expect(h.presenter.shownMessageIds, ['game_9645']);
      h.presenter.dismiss();

      h.source.throwOnFetch = StateError('offline');
      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(minutes: 5)));
      h.service.onAppResumed();
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, ['game_9645'],
          reason: 'the set was confirmed a session ago; nothing has said the '
              'game is still playable since, so it is no fresher than a cache');
    });

    test('nor on an event in that session', () async {
      final h = build(campaigns: [
        gameCampaign(trigger: const GameballCustomEventTrigger('spin')),
      ]);
      await h.service.start(customerId: 'c1');

      h.source.throwOnFetch = StateError('offline');
      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(minutes: 5)));
      h.service.onAppResumed();
      await pumpEventQueue();
      h.service.onCustomEvent('spin');

      expect(h.presenter.shownMessageIds, isEmpty);
    });

    test('the next sync that answers opens it again', () async {
      final h = build(campaigns: [gameCampaign()]);
      await h.service.start(customerId: 'c1');
      h.presenter.dismiss();

      h.source.throwOnFetch = StateError('offline');
      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(minutes: 5)));
      h.service.onAppResumed();
      await pumpEventQueue();

      h.source.throwOnFetch = null;
      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(minutes: 10)));
      h.service.onAppResumed();
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, ['game_9645', 'game_9645']);
    });
  });

  group('a waiting campaign is rechecked before it opens', () {
    const spin = GameballCustomEventTrigger('spin');

    /// Parks [waiting] behind the open Gameball widget.
    Future<Harness> parked(InAppMessageCampaign waiting, String event) async {
      final h = build(campaigns: [waiting]);
      await h.service.start(customerId: 'c1');
      h.setWidgetOpen(true);
      h.service.onCustomEvent(event);
      expect(h.service.pendingCampaign?.key, waiting.key);
      return h;
    }

    /// A new session, whose sync answers with whatever the source now holds.
    Future<void> newSession(Harness h, Duration at) async {
      h.service.onAppPaused();
      h.setNow(t0.add(at));
      h.service.onAppResumed();
      await pumpEventQueue();
    }

    void closeWidget(Harness h) {
      h.setWidgetOpen(false);
      h.service.onHostWidgetClosed();
    }

    test('a game the latest sync no longer carries does not open', () async {
      final h = await parked(gameCampaign(trigger: spin), 'spin');

      // The campaign ended, or the server ruled this customer out of it.
      h.source.campaigns = <InAppMessageCampaign>[];
      await newSession(h, const Duration(minutes: 5));
      closeWidget(h);

      expect(h.presenter.shownMessageIds, isEmpty);
      expect(h.service.pendingCampaign, isNull);
    });

    test('a game past its end date does not open', () async {
      final h = await parked(
        gameCampaign(
            trigger: spin, expiresAt: t0.add(const Duration(minutes: 1))),
        'spin',
      );

      h.setNow(t0.add(const Duration(minutes: 2)));
      closeWidget(h);

      expect(h.presenter.shownMessageIds, isEmpty,
          reason: 'expiry was checked when it was selected, a while ago');
      expect(h.service.pendingCampaign, isNull);
    });

    test('the latest sync\'s version of it is the one judged', () async {
      final h = await parked(gameCampaign(trigger: spin), 'spin');

      // Still in the set, but the campaign's end date has since moved up.
      h.source.campaigns = [
        gameCampaign(
            trigger: spin, expiresAt: t0.add(const Duration(minutes: 3))),
      ];
      await newSession(h, const Duration(minutes: 5));
      closeWidget(h);

      expect(h.presenter.shownMessageIds, isEmpty);
    });

    test('a game does not open once this session\'s sync has failed',
        () async {
      final h = await parked(gameCampaign(trigger: spin), 'spin');

      h.source.throwOnFetch = StateError('offline');
      await newSession(h, const Duration(minutes: 5));
      closeWidget(h);

      expect(h.presenter.shownMessageIds, isEmpty,
          reason: 'it waited through a session boundary, and the sync that '
              'should have confirmed it did not answer');
    });

    test('a latest version it cannot draw is dropped, not handed over',
        () async {
      final h = await parked(gameCampaign(trigger: spin), 'spin');

      h.source.campaigns = [
        gameCampaign(trigger: spin, type: GameballMessageType.unsupported),
      ];
      await newSession(h, const Duration(minutes: 5));
      closeWidget(h);

      expect(h.presenter.shownMessageIds, isEmpty,
          reason: 'selection never offers an unsupported type, and the '
              'presenter refuses a game it has no surface for — so handing '
              'one over would only be refused again on every frame');
      expect(h.service.pendingCampaign, isNull);
    });

    test('a latest version whose artwork did not load is dropped', () async {
      final h = await parked(
        campaign('promo', trigger: const GameballCustomEventTrigger('promo')),
        'promo',
      );

      // The new session's sync warms artwork again, and this time it fails.
      h.prefetcher.failing.add('msg_promo');
      await newSession(h, const Duration(minutes: 5));
      closeWidget(h);

      expect(h.presenter.shownMessageIds, isEmpty,
          reason: 'it would paint a hole where its image belongs and count an '
              'impression for it, which is what passing it over at selection '
              'prevents');
    });

    test('a game the latest sync still carries opens', () async {
      final h = await parked(gameCampaign(trigger: spin), 'spin');

      await newSession(h, const Duration(minutes: 5));
      closeWidget(h);

      expect(h.presenter.shownMessageIds, ['game_9645']);
    });

    test('a message past its expiry does not show either', () async {
      final h = await parked(
        campaign('promo',
            trigger: const GameballCustomEventTrigger('promo'),
            expiresAt: t0.add(const Duration(minutes: 1))),
        'promo',
      );

      h.setNow(t0.add(const Duration(minutes: 2)));
      closeWidget(h);

      expect(h.presenter.shownMessageIds, isEmpty,
          reason: 'never display at or after expiresAt holds for a message '
              'that waited, too');
    });

    test('a message the latest sync no longer carries does not show',
        () async {
      final h = await parked(
        campaign('promo', trigger: const GameballCustomEventTrigger('promo')),
        'promo',
      );

      h.source.campaigns = <InAppMessageCampaign>[];
      await newSession(h, const Duration(minutes: 5));
      closeWidget(h);

      expect(h.presenter.shownMessageIds, isEmpty,
          reason: 'each sync replaces what may be shown; a campaign it left '
              'out was paused or archived');
    });
  });

  group('re-sync after a widget context change', () {
    const onX = GameballCustomEventTrigger('x');

    test('a re-sync replaces the held messages without starting a session',
        () async {
      final h = build(campaigns: [campaign('a')]);
      await h.service.start(customerId: 'c1');
      h.presenter.dismiss();

      h.source.campaigns = [campaign('b', trigger: onX), campaign('c')];
      await h.service.resync();

      expect(h.source.fetchCount, 2);
      expect(h.presenter.shownMessageIds, ['msg_a'],
          reason: 'no session starts, so the session-start message c does '
              'not fire');

      h.setNow(t0.add(const Duration(minutes: 1)));
      h.service.onCustomEvent('x');
      await pumpEventQueue();
      expect(h.presenter.shownMessageIds, ['msg_a', 'msg_b']);
    });

    testWidgets('a message waiting for the screen still shows if the re-sync '
        'offers it', (tester) async {
      final h = build(campaigns: [campaign('a')]);
      h.presenter.available = false;
      await h.service.start(customerId: 'c1');

      await h.service.resync();
      h.presenter.available = true;
      h.service.onHostWidgetClosed();

      expect(h.presenter.shownMessageIds, ['msg_a']);
    });

    testWidgets('a message waiting for the screen is dropped if the re-sync '
        'no longer offers it', (tester) async {
      final h = build(campaigns: [campaign('a')]);
      h.presenter.available = false;
      await h.service.start(customerId: 'c1');

      h.source.campaigns = <InAppMessageCampaign>[];
      await h.service.resync();
      h.presenter.available = true;
      h.service.onHostWidgetClosed();

      expect(h.presenter.shownMessageIds, isEmpty,
          reason: 'the new context does not offer it');
    });

    test('a failed re-sync does not fall back to the old context\'s cache',
        () async {
      final h = build(campaigns: [campaign('a', trigger: onX)]);
      h.source.rawJson = rawSync();
      await h.service.start(customerId: 'c1');
      await pumpEventQueue();

      h.source.throwOnFetch = StateError('503');
      await h.service.resync();
      await pumpEventQueue();

      expect((await h.cache.read('c1')).campaigns, isEmpty);
      h.service.onCustomEvent('x');
      await pumpEventQueue();
      expect(h.presenter.shownMessageIds, isEmpty);
    });

    test('a re-sync keeps the display history', () async {
      final h = build(campaigns: [campaign('a')]);
      await h.service.start(customerId: 'c1');
      h.presenter.dismiss();

      await h.service.resync();
      h.service.onAppPaused();
      h.setNow(t0.add(const Duration(minutes: 5)));
      h.service.onAppResumed();
      await pumpEventQueue();

      expect(h.presenter.shownMessageIds, ['msg_a'],
          reason: 'a once-ever message stays shown once');
    });

    test('a sync that lands after a newer one is dropped', () async {
      final h = build(campaigns: [campaign('fresh', trigger: onX)]);
      final late = Completer<GameballSyncResult>();
      h.source.gate = late;
      final started = h.service.start(customerId: 'c1');

      await h.service.resync();
      late.complete(GameballSyncResult(
          campaigns: [campaign('stale', trigger: onX, priority: 9)]));
      await started;

      h.service.onCustomEvent('x');
      await pumpEventQueue();
      expect(h.presenter.shownMessageIds, ['msg_fresh']);
    });

    test('an older sync\'s artwork landing after a re-sync does not hide the '
        'new campaigns', () async {
      final h = build(campaigns: [campaign('old', trigger: onX)]);
      final release = Completer<void>();
      h.prefetcher.held['msg_old'] = release;
      final started = h.service.start(customerId: 'c1');
      await pumpEventQueue();

      h.source.campaigns = [campaign('fresh', trigger: onX)];
      await h.service.resync();
      release.complete();
      await started;

      h.service.onCustomEvent('x');
      await pumpEventQueue();
      expect(h.presenter.shownMessageIds, ['msg_fresh']);
    });

    test('a re-sync that overtakes the session\'s sync evaluates session start '
        'on its answer', () async {
      final h = build();
      final sessionSync = Completer<GameballSyncResult>();
      h.source.gate = sessionSync;
      final started = h.service.start(customerId: 'c1');

      final reSync = Completer<GameballSyncResult>();
      h.source.gate = reSync;
      final resynced = h.service.resync();
      sessionSync.complete(GameballSyncResult(campaigns: [campaign('old')]));
      await started;
      expect(h.presenter.shownMessageIds, isEmpty,
          reason: 'the overtaken answer is dropped');

      reSync.complete(GameballSyncResult(campaigns: [campaign('new')]));
      await resynced;
      expect(h.presenter.shownMessageIds, ['msg_new']);
    });

    test('a re-sync before start does nothing', () async {
      final h = build();

      await h.service.resync();

      expect(h.source.fetchCount, 0);
    });
  });
}
