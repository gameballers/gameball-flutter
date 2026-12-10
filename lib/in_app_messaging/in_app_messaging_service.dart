import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:url_launcher/url_launcher.dart';

import 'analytics/message_analytics.dart';
import 'analytics/message_event.dart';
import 'evaluation/frequency_cap.dart';
import 'evaluation/trigger_evaluator.dart';
import 'iam_log.dart';
import 'models/gameball_audience.dart';
import 'models/campaign_key.dart';
import 'models/in_app_message.dart';
import 'models/in_app_message_campaign.dart';
import 'models/message_trigger.dart';
import 'models/quiet_hours.dart';
import 'personalisation/token_substitution.dart';
import 'personalisation/variable_source.dart';
import 'presentation/artwork_prefetcher.dart';
import 'presentation/message_navigator.dart';
import 'presentation/message_presenter.dart';
import 'source/campaign_cache.dart';
import 'source/message_source.dart';

/// What the host wants done with a message about to be displayed.
enum GameballDisplayDecision {
  /// Display it now.
  show,

  /// Hold it; it will be retried at the next display opportunity.
  later,

  /// Drop it. It will not be shown for this trigger occurrence.
  discard,
}

/// Consulted immediately before a message is displayed.
///
/// Synchronous, so it cannot delay the frame the message is drawn in. If it
/// throws, the SDK falls back to [GameballDisplayDecision.show].
typedef GameballBeforeDisplay = GameballDisplayDecision Function(
  GameballInAppMessage message,
);

/// Signature for opening a URL, injectable so tests never touch the platform.
typedef UrlLauncher = Future<bool> Function(Uri uri, {bool external});

/// Asks the OS for notification permission; true when it was granted.
typedef PushPermissionRequester = Future<bool> Function();

/// Consulted when a message or one of its buttons is tapped, before the SDK acts.
///
/// Return true to say the host handled it; the SDK then performs no action of its
/// own. Return false to let the built-in handling run.
///
/// [button] is null when the message surface itself was tapped rather than a
/// button. The impression, the click log and the dismissal all happen regardless —
/// this hook replaces only the *action*, not the bookkeeping.
///
/// Return false to take over the action entirely — useful when the host needs
/// to route a click through its own analytics or navigation stack.
/// A game campaign reported something — most usefully that it was played.
///
/// [gameCampaignId] is the challenge the event came from. [event] is whatever
/// the widget posted, decoded; the SDK does not interpret its shape, because
/// the payload is the widget's contract with the merchant, not with this SDK.
typedef GameballOnGameEvent = void Function(
  int gameCampaignId,
  Map<String, dynamic> event,
);

typedef GameballOnAction = bool Function(
  GameballInAppMessage message,
  GameballMessageButton? button,
  GameballClickAction action,
);

/// How long the app must be backgrounded before returning counts as a new
/// session.
///
/// Matched to [defaultDisplayCooldown] on purpose. Because a message can only be
/// shown while the app is in the foreground, time-since-last-display is always at
/// least time-spent-in-background — so aligning the two guarantees the cooldown
/// can never block a warm session-start message. A shorter timeout opens a gap
/// where a session-start campaign is selected and then silently suppressed.
///
/// The cooldown is now server-driven, so a backend that raises it above this
/// value reopens that gap. Deliberately not chased: the alternative is a session
/// timeout that changes under the host's feet.
const Duration defaultSessionTimeout = defaultDisplayCooldown;

/// How long artwork may take to load before its campaign is passed over.
///
/// An outer bound rather than an expected cost: it exists so a wedged image host
/// cannot stall the session-start evaluation, not to describe how long a normal
/// image takes. Generous, because passing over a campaign suppresses a message
/// the marketer scheduled, and that is the more expensive mistake of the two.
const Duration defaultArtworkPrefetchTimeout = Duration(seconds: 5);

/// How long to wait for current personalisation values before displaying.
///
/// The document's figure. Bounded because a message must never be blocked or
/// dropped by this call.
///
/// Lapsing is not free: sync substitutes, so the text already holds on
/// the device was the personalised text and waiting bought only freshness. That
/// is no longer true — the copy now arrives as a template — so a lapse costs the
/// real values, and `clearUnresolvedTokens` is what keeps the result presentable
/// rather than a screen full of braces.
const Duration defaultVariableTimeout = Duration(seconds: 2);

/// How long to wait on local storage before giving up on it.
const Duration defaultStoreTimeout = Duration(seconds: 2);

/// Shortest gap between two attempts at artwork that failed to load.
///
/// Artwork is warmed once per sync, and the verdict used to stand for the whole
/// session — so a campaign whose image was briefly unreachable stayed
/// undisplayable until the next session start, which on a long session is hours.
/// Skipping a message whose artwork did not load is right; caching the *reason*
/// for a whole session is not.
///
/// A floor rather than a retry count, because the failure mode this guards
/// against is an unreachable host and the cost of asking it again is a request
/// per campaign. Thirty seconds is frequent enough that a blip costs one or two
/// triggers instead of the session.
const Duration defaultArtworkRetryInterval = Duration(seconds: 30);

/// How long to wait for the display history specifically.
///
/// More generous than [defaultStoreTimeout], because the two failures are not
/// comparable. Losing the cached campaigns costs one offline session; losing the
/// history means a campaign the backend marked once-ever displays a second time,
/// which is the guarantee this module is judged on. Two seconds was measured as
/// too tight on a real cold start — the platform channel is at its slowest
/// exactly when the first session-start message is being decided.
const Duration defaultHistoryTimeout = Duration(seconds: 5);

/// The `type` a game's widget posts once the customer has played it.
///
/// Matched on the type alone. The payload's `campaignType` is the widget's own
/// name for the game (`spinTheWheel`), not the sync's (`wheel`), so it cannot
/// identify the entry — the game that posted it is the one on screen.
const String _gameCompletedEvent = 'gameCompleted';

/// Wires fetching, evaluation, deferral, display and analytics together.
///
/// Owns no display policy of its own — [selectCampaign] decides what shows —
/// and no drawing. Its job is sequencing and the pending-message slot.
class InAppMessagingService {
  InAppMessagingService({
    required GameballMessageSource source,
    required GameballMessagePresenter presenter,
    required FrequencyCap frequencyCap,
    required CampaignCache campaignCache,
    required MessageAnalytics analytics,
    required bool Function() isHostWidgetOpen,
    required MessageNavigator navigator,
    required ArtworkPrefetcher prefetcher,
    required VariableSource variables,
    void Function(GameballInAppMessage message)? emit,
    DateTime Function()? clock,
    Timer Function(Duration, void Function())? timer,
    UrlLauncher? launcher,
    PushPermissionRequester? pushPermission,
    this.sessionTimeout = defaultSessionTimeout,
    this.prefetchTimeout = defaultArtworkPrefetchTimeout,
    this.variableTimeout = defaultVariableTimeout,
    this.storeTimeout = defaultStoreTimeout,
    this.historyTimeout = defaultHistoryTimeout,
    this.artworkRetryInterval = defaultArtworkRetryInterval,
  })  : _source = source,
        _navigator = navigator,
        _presenter = presenter,
        _cap = frequencyCap,
        _cache = campaignCache,
        _analytics = analytics,
        _isHostWidgetOpen = isHostWidgetOpen,
        _prefetcher = prefetcher,
        _variables = variables,
        _emit = emit,
        _clock = clock ?? DateTime.now,
        _timer = timer ?? Timer.new,
        _launcher = launcher ?? _defaultLauncher,
        _requestPushPermission = pushPermission ?? _defaultPushPermission;

  final GameballMessageSource _source;
  final GameballMessagePresenter _presenter;
  final FrequencyCap _cap;
  final CampaignCache _cache;
  final MessageAnalytics _analytics;
  final bool Function() _isHostWidgetOpen;
  final MessageNavigator _navigator;
  final ArtworkPrefetcher _prefetcher;
  final VariableSource _variables;
  final void Function(GameballInAppMessage message)? _emit;
  final DateTime Function() _clock;

  /// Injected so tests can fire the floor retry without waiting real seconds.
  final Timer Function(Duration, void Function()) _timer;
  final UrlLauncher _launcher;
  final PushPermissionRequester _requestPushPermission;

  /// How long backgrounded before a resume counts as a new session.
  final Duration sessionTimeout;

  /// How long artwork may take to load before its campaign is passed over.
  final Duration prefetchTimeout;

  /// How long to wait for personalisation values before displaying anyway.
  final Duration variableTimeout;

  /// How long to wait on local storage before giving up on it.
  final Duration storeTimeout;

  /// How long to wait for the display history specifically.
  final Duration historyTimeout;

  /// Shortest gap between two attempts at artwork that failed to load.
  final Duration artworkRetryInterval;

  /// How long to wait for telemetry to go out before leaving the app.
  static const Duration _preActionFlushTimeout = Duration(milliseconds: 800);

  /// Above this, warming artwork is worth mentioning in the log.
  static const Duration _slowPrefetch = Duration(seconds: 1);

  GameballAudience? _audience;
  GameballBeforeDisplay? _beforeDisplay;
  GameballOnAction? _onAction;
  GameballOnGameEvent? _onGameEvent;
  List<InAppMessageCampaign> _campaigns = const <InAppMessageCampaign>[];

  /// When artwork was last attempted, so a failure is not cached for the whole
  /// session and a dead host is not asked once per trigger.
  DateTime? _artworkCheckedAt;

  /// Guards against a second refresh starting while one is still running.
  bool _artworkRefreshInFlight = false;

  /// Campaigns whose artwork is decoded and safe to display.
  ///
  /// Held beside [_campaigns] rather than filtering them, so the list stays a
  /// faithful record of what the backend sent and the diagnostics can say which
  /// campaign was passed over and why.
  Set<CampaignKey> _artworkReady = const <CampaignKey>{};

  /// Whether the held campaigns were not confirmed by this session's sync:
  /// read from the cache, or kept from an earlier session because the re-sync
  /// failed.
  ///
  /// Only games care. A message carries its own content, so an old one is still
  /// correct; a game carries a pointer and fetches its content live, so an
  /// unconfirmed entry is a promise this SDK cannot keep — the campaign may have
  /// ended, and the widget would answer "this campaign is not available" to a
  /// customer who never asked for it.
  bool _campaignsUnconfirmed = false;

  /// Games the customer finished playing since the last successful sync.
  ///
  /// Not offered again until the next one. Whether the customer may play again
  /// is the server's call — it rechecks eligibility at every sync, and a game in
  /// the list is one it has said is playable now — so before that answer the
  /// SDK would be guessing, and a wrong guess opens a game that says it cannot
  /// be played.
  final Set<CampaignKey> _playedSinceSync = <CampaignKey>{};

  /// Counts syncs, so one that lands after a newer one started is dropped.
  int _syncGeneration = 0;

  /// A session began and no sync has evaluated its start yet; a re-sync that overtakes the session's sync evaluates it instead.
  bool _sessionStartPending = false;

  /// Minimum gap between any two displays, as the last sync reported it.
  Duration _cooldown = defaultDisplayCooldown;

  /// The daily local-time window during which nothing displays, as the last
  /// sync reported it. Null when the account has none.
  GameballQuietHours? _quietHours;

  /// The one message waiting for a display opportunity, if any.
  ///
  /// A single slot: a newer deferral displaces an older one. For one message
  /// at a time a slot is honest and enough.
  InAppMessageCampaign? _pending;

  /// Fires [_retryPending] when the display floor that parked [_pending] lapses.
  Timer? _floorRetry;

  /// When the app last left the foreground, used to decide whether a resume
  /// begins a new session.
  DateTime? _lastPausedAt;

  /// Guards the post-frame retry so it cannot re-arm on every frame.
  ///
  /// Without this, a message deferred for want of a navigator schedules a retry,
  /// which fails, which schedules another — spinning once per frame for as long
  /// as no surface exists.
  bool _postFrameRetryScheduled = false;

  /// Guards the window between deciding to display and actually displaying.
  ///
  /// Only a token-bearing message opens that window, by awaiting its variables.
  /// Without this, a trigger firing during the await would present a second
  /// message on top of the first.
  bool _presentationInFlight = false;

  /// Whether in-app messaging is running for a customer.
  bool get isStarted => _audience != null;

  /// Exposed for the debug surface in the sample app and for tests.
  InAppMessageCampaign? get pendingCampaign => _pending;

  static Future<bool> _defaultLauncher(Uri uri, {bool external = false}) {
    return launchUrl(
      uri,
      mode: external
          ? LaunchMode.externalApplication
          : LaunchMode.platformDefault,
    );
  }

  /// Asks through Firebase Messaging, which this SDK already ships for push.
  /// The host may inject its own requester (a permission plugin, a pre-prompt)
  /// through the constructor; this is the behaviour when it does not.
  static Future<bool> _defaultPushPermission() async {
    final settings = await FirebaseMessaging.instance.requestPermission();
    return settings.authorizationStatus == AuthorizationStatus.authorized ||
        settings.authorizationStatus == AuthorizationStatus.provisional;
  }

  /// Opts in to in-app messaging for [customerId] and evaluates session start.
  Future<void> start({
    required String customerId,
    GameballBeforeDisplay? beforeDisplay,
    GameballOnAction? onAction,
    GameballOnGameEvent? onGameEvent,
  }) async {
    final current = _audience;
    if (current is CustomerAudience && current.customerId == customerId) {
      iamLog('start ignored: already running for customer "$customerId"');
      return;
    }

    _beforeDisplay = beforeDisplay;
    _onAction = onAction;
    _onGameEvent = onGameEvent;
    _resetFor(CustomerAudience(customerId));
    await _syncAndEvaluateSessionStart(loadPersisted: true);
  }

  /// Clears all state and dismisses anything on screen.
  void stop() {
    if (!isStarted) return;
    _presenter.dismiss();
    _pending = null;
    _floorRetry?.cancel();
    _floorRetry = null;
    _campaigns = const <InAppMessageCampaign>[];
    _artworkReady = const <CampaignKey>{};
    _playedSinceSync.clear();
    _presentationInFlight = false;
    _variables.clear();
    _audience = null;
    _beforeDisplay = null;
    _onAction = null;
    // Logout is one of the two moments the process may not get another chance to
    // send. Buffered events are already on disk, so a failure here only delays
    // them; flushing now means they usually go out under the identity that
    // produced them.
    //
    // Disposed immediately after, not on completion: that leaves the in-flight
    // request to finish while guaranteeing a stopped module schedules nothing.
    unawaited(_analytics.flush());
    _analytics.dispose();
    iamLog('in-app messaging stopped');
  }

  /// Called when the host identifies a (possibly different) customer.
  void onCustomerChanged(String customerId) {
    if (!isStarted) return;
    final current = _audience;
    if (current is CustomerAudience && current.customerId == customerId) return;

    iamLog('customer changed to "$customerId"; refetching campaigns');
    _resetFor(CustomerAudience(customerId));
    // Fire and forget: the caller's contract must not wait on ours.
    unawaited(_syncAndEvaluateSessionStart(loadPersisted: true));
  }

  /// Called when the host logs an event that may trigger a message.
  void onCustomEvent(String eventName, {Map<String, Object>? properties}) {
    if (!isStarted) return;
    _forgetVariablesAfterEvent();
    _evaluate(GameballCustomEventOccurrence(
      eventName,
      properties: properties ?? const <String, Object>{},
    ));
  }

  /// Called when the host logs a purchase.
  void onPurchase({
    required String productId,
    required double price,
    required String currency,
    int quantity = 1,
    Map<String, Object>? properties,
  }) {
    if (!isStarted) return;
    _forgetVariablesAfterEvent();
    // A purchase is an event named `purchase`, not a trigger type of its own:
    // the backend models it that way, so a campaign targeting purchases is
    // authored as an event trigger and filters on productId or price.
    _evaluate(GameballCustomEventOccurrence.purchase(
      productId: productId,
      price: price,
      currency: currency,
      quantity: quantity,
      properties: properties ?? const <String, Object>{},
    ));
  }

  /// Drops cached personalisation values because the customer just acted.
  ///
  /// The campaign this exists for is "you just earned 200 points, you now have
  /// X". Its trigger is the purchase, and the balance it quotes is fetched
  /// moments later — so a value cached before the purchase would make the
  /// message announcing the change quote the number from before it.
  ///
  /// Only on events. A session-start message cannot have gone stale between the
  /// sync and the display, so clearing there would buy a second fetch and
  /// nothing else.
  ///
  /// Free unless a message actually displays: this only empties the cache, and
  /// the fetch happens later in [_resolveThenPresent] — and only for a message
  /// that carries a token at all.
  void _forgetVariablesAfterEvent() => _variables.clear();

  /// Called when the app returns to the foreground.
  ///
  /// A resume after more than [sessionTimeout] in the background begins a new
  /// session and fires the session-start trigger again — so a warm return is a
  /// genuine trigger occurrence, not just a repaint.
  ///
  /// Frequency caps deliberately survive a new session: that is what makes the
  /// first session-start campaign show on the cold start and the next one show on
  /// the warm return, rather than the same message every time.
  void onAppResumed() {
    if (!isStarted) return;
    final since = _lastPausedAt;
    if (since == null) return;
    _lastPausedAt = null;

    final away = _clock().difference(since);
    if (away < sessionTimeout) {
      iamLog('resumed after ${away.inSeconds}s — same session, no trigger');
      return;
    }

    iamLog('resumed after ${away.inSeconds}s — new session');
    // Re-synced, not just re-evaluated: a session start is when campaign edits,
    // expiries and eligibility changes land. Fire and forget, because the caller
    // is a lifecycle callback and the evaluation happens inside.
    unawaited(_syncAndEvaluateSessionStart());
  }

  /// Called when the app leaves the foreground, to time the absence.
  ///
  /// The first notification wins, and later ones are ignored until a resume
  /// clears it. One departure produces several: iOS follows `inactive` with
  /// `hidden`, and — the case that matters — sends `inactive` again immediately
  /// *before* `resumed` on the way back in. Overwriting on each would measure
  /// every absence from the instant before the return, making it zero, and no
  /// warm session would ever begin.
  void onAppPaused() {
    if (!isStarted) return;
    _lastPausedAt ??= _clock();
    // The last point at which the OS reliably gives us time. An app killed from
    // the background never resumes, so anything still buffered would otherwise
    // wait for the next launch.
    unawaited(_analytics.flush());
  }

  /// Called when the Gameball profile widget closes, freeing the screen.
  void onHostWidgetClosed() => _retryPending();

  // ------------------------------------------------------------------ internals

  void _resetFor(GameballAudience audience) {
    _presenter.dismiss();
    _pending = null;
    _floorRetry?.cancel();
    _floorRetry = null;
    _campaigns = const <InAppMessageCampaign>[];
    _artworkReady = const <CampaignKey>{};
    _artworkCheckedAt = null;
    _playedSinceSync.clear();
    _quietHours = null;
    _presentationInFlight = false;
    _variables.clear();
    _audience = audience;
  }

  /// Reads persisted state, bounded so a wedged store cannot kill the feature.
  ///
  /// Every call here goes through a platform channel, and a channel that never
  /// answers is not something a `try` can catch — an unregistered
  /// `shared_preferences` simply never completes. Left unbounded, that means
  /// `start` never returns and **no message ever displays**, silently. Degrading
  /// to "no history" risks showing a once-ever campaign twice, which is a far
  /// smaller failure than the feature being dead.
  Future<GameballSyncResult?> _readPersisted(String customerId) async {
    // Started together rather than in series. They are independent reads, and
    // sequencing them made the history wait out the cache before it even began
    // — which is what pushed it past its budget on a cold start.
    final history = _loadHistory(customerId);
    final cache = _readCachedCampaigns(customerId);
    await history;
    return cache;
  }

  /// Restores the display history, bounded by [historyTimeout].
  ///
  /// Bounded rather than awaited outright because an unregistered
  /// `shared_preferences` never completes, and that is not something a `try` can
  /// catch — left unbounded it means no message ever displays, silently.
  Future<void> _loadHistory(String customerId) async {
    try {
      await _cap.load(customerId).timeout(historyTimeout);
    } on TimeoutException {
      // Named separately from the cache, and stated plainly: this is the branch
      // where the once-ever guarantee is knowingly given up.
      iamLog('display history did not arrive within '
          '${historyTimeout.inSeconds}s; continuing without it, so a campaign '
          'marked once-ever may display again');
    } catch (error) {
      iamLog('could not read display history ($error)');
    }
  }

  Future<GameballSyncResult?> _readCachedCampaigns(String customerId) async {
    try {
      final cached = await _cache.read(customerId).timeout(storeTimeout);
      return cached.campaigns.isEmpty ? null : cached;
    } on TimeoutException {
      iamLog('cached campaigns did not arrive within '
          '${storeTimeout.inSeconds}s; a failed sync will have no fallback');
      return null;
    } catch (error) {
      iamLog('could not read cached campaigns ($error)');
      return null;
    }
  }

  /// Syncs, then evaluates session start.
  ///
  /// Disk and network run **concurrently**: the display history gates the
  /// decision, not the request, so paying for them in series would delay the
  /// first message for no reason.
  ///
  /// The cache is applied only when the sync failed. That ordering is the
  /// backend's rule — *"on sync failure keep the previous unexpired cache"* — and
  /// it also removes the race a parallel read would otherwise create, where a slow
  /// cache read lands after a fast sync and clobbers fresher campaigns.
  Future<void> _syncAndEvaluateSessionStart(
      {bool loadPersisted = false}) async {
    final audience = _audience;
    if (audience == null) return;

    Future<GameballSyncResult?>? persisted;
    if (loadPersisted && audience is CustomerAudience) {
      persisted = _readPersisted(audience.customerId);
      // Not awaited: recovering a previous run's unsent events has nothing to do
      // with showing this session's message.
      unawaited(_analytics.load());
    }

    _sessionStartPending = true;
    await _sync(audience, persisted);
  }

  /// Syncs again for a new widget context: drops what the old one held and cached, keeps history and the waiting message, starts no session.
  Future<void> resync() async {
    final audience = _audience;
    if (audience == null) return;
    iamLog('widget context changed; syncing again');
    _campaigns = const <InAppMessageCampaign>[];
    _artworkReady = const <CampaignKey>{};
    _declarePersonalisationNeeds();
    unawaited(_cache.clear());
    await _sync(audience);
  }

  /// Fetches and holds the campaigns for [audience], falling back to [persisted] when the request fails, then warms them and evaluates a pending session start.
  Future<void> _sync(GameballAudience audience,
      [Future<GameballSyncResult?>? persisted]) async {
    final generation = ++_syncGeneration;
    GameballSyncResult? result;
    try {
      result = await _source.fetch(audience);
    } catch (error) {
      iamLog('sync failed ($error)');
    }

    final cached = await persisted;
    // A newer sync started meanwhile, for a newer context or session; its answer wins
    if (generation != _syncGeneration) return;

    if (result != null) {
      _campaigns = result.campaigns;
      _cooldown = result.cooldown;
      _quietHours = result.quietHours;
      _campaignsUnconfirmed = false;
      // The server has rechecked every game it sent, played or not, so the
      // ones held back since the last sync are its call again.
      _playedSinceSync.clear();
      iamLog('synced ${_campaigns.length} campaign(s), '
          'cooldown ${_cooldown.inSeconds}s');

      final raw = result.rawJson;
      if (raw != null && audience is CustomerAudience) {
        unawaited(_cache.write(audience.customerId, raw));
      }
    } else {
      // Whatever is held from here on — the cache, or the last session's set
      // when this one's sync failed — was not confirmed by this session's
      // sync. Messages may still show from it; games may not.
      _campaignsUnconfirmed = true;
      if (cached != null) {
        _campaigns = cached.campaigns;
        _cooldown = cached.cooldown;
        // Taken from the cache too. The window is on the payload, so a failed
        // sync must not become a way to message somebody at 3am.
        _quietHours = cached.quietHours;
        iamLog('falling back to ${_campaigns.length} cached campaign(s)');
      } else if (_campaigns.isNotEmpty) {
        iamLog('keeping the ${_campaigns.length} campaign(s) from the last '
            'sync; games among them stay closed until a sync confirms them');
      }
    }

    await _prefetchArtwork();
    if (generation != _syncGeneration) return;
    _declarePersonalisationNeeds();

    // Overtaken syncs returned above, so the newest answer judges a session start still pending
    if (_sessionStartPending) {
      _sessionStartPending = false;
      _evaluate(const GameballSessionStartOccurrence());
    }
  }

  /// Tells the variable source which tokens the held campaigns actually use.
  ///
  /// The endpoint returns the customer's name and email alongside their points
  /// balance, and only the retained subset is kept on the device. A campaign set
  /// that mentions no tokens at all keeps nothing, which is the common case
  /// while the backend still substitutes at sync.
  void _declarePersonalisationNeeds() {
    final needed = <String>{};
    for (final campaign in _campaigns) {
      needed.addAll(tokensIn(campaign.message));
    }
    _variables.retainOnly(needed);
  }

  /// Loads the artwork of every campaign now held, before any of them displays.
  ///
  /// Awaited rather than left running: the impression is logged the moment the
  /// widget mounts, so artwork arriving a beat later means a view was counted of
  /// something the user could not see. Waiting is the point.
  ///
  /// Every campaign is warmed, not only the one about to show. An event trigger
  /// fires with no warning and no time to fetch, so a campaign waiting on
  /// `add_to_cart` depends on this having run at sync.
  ///
  /// The whole set is awaited, which delays the first message of a session by
  /// the slowest single image — **not** by their sum. They run concurrently, so
  /// the ceiling here is [prefetchTimeout] however many campaigns arrive. If that
  /// ceiling is ever too long, the lever is the timeout rather than the
  /// structure; awaiting only the winner would mean selecting before knowing
  /// what is displayable, and re-selecting when it turns out not to be.
  Future<void> _prefetchArtwork() async {
    final campaigns = _campaigns;
    _artworkCheckedAt = _clock();
    if (campaigns.isEmpty) {
      _artworkReady = const <CampaignKey>{};
      return;
    }

    final startedAt = _clock();
    final generation = _syncGeneration;
    // Concurrent: these are independent downloads, and the slowest one is the
    // honest cost of the set.
    final ready = await Future.wait(campaigns.map(_isArtworkReady));
    // A newer sync started while the images loaded; these results belong to campaigns that are gone
    if (generation != _syncGeneration) return;

    _artworkReady = <CampaignKey>{
      for (var i = 0; i < campaigns.length; i++)
        if (ready[i]) campaigns[i].key,
    };

    // Logged only when it actually cost something. This sits on the path to the
    // first message of a session, and a slow image host is otherwise invisible —
    // the message simply appears late, which looks like the SDK being slow.
    final took = _clock().difference(startedAt);
    if (took > _slowPrefetch) {
      iamLog('artwork for ${campaigns.length} campaign(s) took '
          '${took.inMilliseconds}ms, delaying the first message by that much');
    }
  }

  /// Whether one campaign's artwork loaded, bounded by [prefetchTimeout].
  Future<bool> _isArtworkReady(InAppMessageCampaign campaign) async {
    try {
      return await _prefetcher
          .prefetch(campaign.message)
          .timeout(prefetchTimeout);
    } on TimeoutException {
      iamLog('campaign ${campaign.key} artwork did not load within '
          '${prefetchTimeout.inMilliseconds}ms');
      return false;
    } catch (error) {
      iamLog('campaign ${campaign.key} artwork failed ($error)');
      return false;
    }
  }

  /// Re-attempts [notReady], at most once per [artworkRetryInterval].
  void _maybeRefreshArtwork(List<InAppMessageCampaign> notReady) {
    if (_artworkRefreshInFlight) return;
    final last = _artworkCheckedAt;
    if (last != null && _clock().difference(last) < artworkRetryInterval)
      return;

    _artworkRefreshInFlight = true;
    // Stamped at the start, not on completion, so a slow attempt cannot let a
    // burst of triggers queue up behind it.
    _artworkCheckedAt = _clock();
    unawaited(_refreshArtwork(notReady));
  }

  /// Warms only the artwork that previously failed, and unions in what loaded.
  ///
  /// Only the failed set: re-fetching what is already decoded would cost a
  /// request per campaign per retry for nothing.
  Future<void> _refreshArtwork(List<InAppMessageCampaign> notReady) async {
    try {
      final ready = await Future.wait(notReady.map(_isArtworkReady));
      final recovered = <CampaignKey>{
        for (var i = 0; i < notReady.length; i++)
          if (ready[i]) notReady[i].key,
      };
      if (recovered.isEmpty) return;

      _artworkReady = <CampaignKey>{..._artworkReady, ...recovered};
      iamLog('artwork for ${recovered.length} campaign(s) loaded on retry; '
          'they can display again for the rest of this session');
    } finally {
      _artworkRefreshInFlight = false;
    }
  }

  void _evaluate(GameballTriggerOccurrence occurrence) {
    if (_campaigns.isEmpty) {
      iamLog('trigger ignored: no campaigns loaded');
      return;
    }

    // Artwork that has not loaded means the message would paint a hole where its
    // image belongs, and log an impression for it. Passing the campaign over
    // lets a lower-priority one that *is* ready take the slot instead.
    final displayable = <InAppMessageCampaign>[];
    final notReady = <InAppMessageCampaign>[];
    for (final candidate in _campaigns) {
      final held = _gameHeldBack(candidate);
      // A game has no artwork to wait for. The ready set is only filled once the
      // whole sync's warm-up has finished, so without this a trigger in the
      // seconds after a sync passed every game over as "not ready" and lost it.
      if (!candidate.message.isWidget &&
          !_artworkReady.contains(candidate.key)) {
        notReady.add(candidate);
        iamLog('campaign ${candidate.key} passed over: artwork not '
            'ready');
      } else if (held != null) {
        // Not "not ready" — it will never be ready from here. Dropped rather
        // than deferred: the next live sync is what makes it openable again.
        iamLog('campaign ${candidate.key} skipped: $held');
      } else {
        displayable.add(candidate);
      }
    }

    // Asked again here, not only at sync. Deliberately before the early return
    // below: a session where *everything* failed is exactly the one that must
    // still be able to recover. Fired and forgotten, so this occurrence is
    // unaffected — the next one benefits.
    if (notReady.isNotEmpty) _maybeRefreshArtwork(notReady);

    if (displayable.isEmpty) return;

    final campaign = selectCampaign(
      occurrence: occurrence,
      campaigns: displayable,
      capState: _cap.snapshot(),
      now: _clock(),
      cooldown: _cooldown,
      quietHours: _quietHours,
    );
    if (campaign == null) return;

    // Observers see every selected message, whatever the host then decides.
    _emit?.call(campaign.message);

    switch (_decide(campaign.message)) {
      case GameballDisplayDecision.discard:
        iamLog('campaign ${campaign.key} discarded by beforeDisplay');
      case GameballDisplayDecision.later:
        _defer(campaign, 'the host asked to display it later');
      case GameballDisplayDecision.show:
        // Snapshotted before the winner displays: both campaigns fired on the
        // same occurrence and are judged against the same state. Otherwise the
        // winner's own impression starts the floor that rules its runner-up out.
        final capBefore = _cap.snapshot();
        _tryPresent(campaign);
        _deferRunnerUp(occurrence, displayable, campaign, capBefore);
    }
  }

  /// Keeps the next-best campaign for this occurrence waiting behind the one on
  /// screen, so dismissing a High message reveals the Normal one that fired on
  /// the same trigger instead of losing it. Only when the winner actually took
  /// the screen: a deferred winner already holds the pending slot and must not
  /// be displaced by its own runner-up. Whether the runner-up may still display
  /// when its turn comes is decided then, by the repeat, cap and cooldown checks
  /// every retry goes through.
  void _deferRunnerUp(
    GameballTriggerOccurrence occurrence,
    List<InAppMessageCampaign> displayable,
    InAppMessageCampaign winner,
    CapState capBefore,
  ) {
    if (!_presenter.isShowing || _pending != null) return;

    final runnerUp = selectCampaign(
      occurrence: occurrence,
      // By key, not campaignId: every game arrives with campaignId 0, so the
      // bare number would rule out every other game along with the winner.
      campaigns: displayable
          .where((candidate) => candidate.key != winner.key)
          .toList(growable: false),
      capState: capBefore,
      now: _clock(),
      cooldown: _cooldown,
      quietHours: _quietHours,
    );
    if (runnerUp == null) return;

    _defer(runnerUp, 'campaign ${winner.key} took this trigger first');
  }

  GameballDisplayDecision _decide(GameballInAppMessage message) {
    final hook = _beforeDisplay;
    if (hook == null) return GameballDisplayDecision.show;
    try {
      return hook(message);
    } catch (error) {
      iamLog('beforeDisplay threw; defaulting to show ($error)');
      return GameballDisplayDecision.show;
    }
  }

  void _tryPresent(InAppMessageCampaign campaign) {
    if (_isHostWidgetOpen()) {
      _defer(campaign, 'the Gameball widget is open');
      return;
    }
    if (_presenter.isShowing) {
      _defer(campaign, 'another message is showing');
      return;
    }
    if (_presentationInFlight) {
      _defer(campaign, 'another message is resolving its personalisation');
      return;
    }

    // The common path, and today the only one: no tokens means nothing to
    // fetch, so display stays synchronous and byte-identical to what it was
    // before personalisation existed.
    if (!messageHasTokens(campaign.message)) {
      _present(campaign, campaign.message);
      return;
    }

    _presentationInFlight = true;
    unawaited(_resolveThenPresent(campaign));
  }

  /// Fetches current values, then displays — bounded, and never at the cost of
  /// the display itself.
  Future<void> _resolveThenPresent(InAppMessageCampaign campaign) async {
    final audience = _audience;
    var message = campaign.message;

    try {
      if (audience is CustomerAudience) {
        final values = await _variables
            .fetch(audience.customerId)
            .timeout(variableTimeout);
        message = substituteInto(message, values);
      }
    } on TimeoutException {
      iamLog('personalisation for campaign ${campaign.key} did not '
          'arrive within ${variableTimeout.inMilliseconds}ms; displaying the '
          'text from the last sync');
    } catch (error) {
      iamLog('personalisation for campaign ${campaign.key} failed '
          '($error); displaying the text from the last sync');
    } finally {
      _presentationInFlight = false;
    }

    // Applied on every path out of this method, including the two above where
    // substitution never ran. Sync no longer sends pre-substituted copy, so an
    // unresolved token is not a missed enhancement any more — it is a raw
    // template, and this is the only thing standing between one and the screen.
    message = clearUnresolvedTokens(message);

    // Re-checked rather than trusted: the screen can change during the await,
    // and the host can log out.
    if (!isStarted) {
      iamLog('campaign ${campaign.key} abandoned: messaging stopped '
          'while its personalisation was resolving');
      return;
    }
    if (_isHostWidgetOpen() || _presenter.isShowing) {
      _defer(campaign, 'the screen was taken while personalisation resolved');
      return;
    }

    _present(campaign, message);
  }

  /// Draws [message] for [campaign], and wires its callbacks.
  ///
  /// Takes the message separately from the campaign because personalisation
  /// displays a substituted copy, while every piece of bookkeeping — caps,
  /// impressions, the pending slot — still keys on the campaign.
  void _present(InAppMessageCampaign campaign, GameballInAppMessage message) {
    // Both local to this presentation, so a campaign shown again starts clean.
    //
    // `shown` exists because a message can be dismissed before its first frame
    // paints, and a dismissal without an impression would be nonsense. `engaged`
    // exists so the dismissal that follows a tap is not also counted as "shown
    // and ignored" — which is what makes `impressions = clicks + dismissals` hold
    // as an identity the backend can rely on.
    var shown = false;
    var engaged = false;

    final presented = _presenter.present(
      message: message,
      onShown: () {
        shown = true;
        // Recorded at impression, never at selection, so a deferred or
        // suppressed message does not burn its slot.
        _cap.recordDisplay(campaign.key, _clock());
        _logEvent(campaign, GameballMessageEventType.impression);
      },
      onButtonPressed: (button) {
        engaged = true;
        // A button tap is a click carrying the button's id — the backend has no
        // separate button-click type, and `buttonId` presence is what
        // distinguishes it from a tap on the message surface.
        _logEvent(
          campaign,
          GameballMessageEventType.click,
          buttonId: button.id,
          url: _urlOf(button.action),
        );
        _act(campaign.message, button, button.action);
      },
      onMessagePressed: () {
        final action = campaign.message.clickAction;
        if (action == null) return;
        engaged = true;
        _logEvent(campaign, GameballMessageEventType.click,
            url: _urlOf(action));
        _act(campaign.message, null, action);
      },
      onWidgetEvent: (event) {
        final widget = campaign.message.widget;
        if (widget == null) return;
        // Logged either way. This is the only visibility into whether the widget
        // talks to us at all, which the dismissal counter turns on.
        iamLog('campaign ${campaign.key} reported $event');
        if (event['type'] == _gameCompletedEvent) {
          _playedSinceSync.add(campaign.key);
          iamLog('campaign ${campaign.key} was played; it is not offered '
              'again until the next sync rechecks it');
        }
        try {
          _onGameEvent?.call(widget.gameCampaignId, event);
        } catch (error) {
          // A throwing host callback must not escape into presentation.
          iamLog('onGameEvent threw ($error)');
        }
      },
      onDismissed: () {
        // Without this event "shown and ignored" would be invisible in
        // reporting: closing the glyph, tapping outside and backgrounding the
        // app would all log nothing. It costs one event.
        if (shown && !engaged) {
          _logEvent(campaign, GameballMessageEventType.dismiss);
        }
        _retryPending();
      },
    );

    if (!presented) {
      _defer(campaign, 'no presentation surface available');
      // start() can precede the first frame, so try once more after it.
      if (!_postFrameRetryScheduled) {
        _postFrameRetryScheduled = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _postFrameRetryScheduled = false;
          _retryPending();
        });
      }
    }
  }

  void _defer(InAppMessageCampaign campaign, String reason) {
    final displaced = _pending;
    if (displaced != null && displaced.key != campaign.key) {
      iamLog('pending campaign ${displaced.key} displaced by ${campaign.key}');
    }
    _pending = campaign;
    iamLog('campaign ${campaign.key} deferred: $reason');
  }

  /// Builds and records one analytics event for [campaign].
  ///
  /// The timestamp comes from the injected clock rather than the analytics
  /// implementation's own, so it is the moment the thing happened and so tests
  /// can assert it.
  void _logEvent(
    InAppMessageCampaign campaign,
    GameballMessageEventType type, {
    String? buttonId,
    String? url,
  }) {
    // A dashboard test send displays normally and reports nothing, so a
    // marketer's testing never reaches campaign statistics.
    if (campaign.isTest) return;

    // A game campaign is not a message campaign. Engagement is recorded through
    // the challenge flow when the customer plays it, and an event sent here
    // would attribute against a campaign id that is not a message — campaignId
    // is 0 on every game entry. The display history is still recorded; only the
    // reporting stops.
    if (campaign.message.isWidget) return;

    _analytics.log(GameballMessageEvent(
      type: type,
      campaignId: campaign.campaignId,
      variationId: campaign.variationId,
      dispatchId: campaign.dispatchId,
      occurredAt: _clock(),
      buttonId: buttonId,
      url: url,
    ));
  }

  /// The destination of an action, when it has one. Reported alongside a click so
  /// the backend can attribute outbound traffic without re-deriving it.
  static String? _urlOf(GameballClickAction action) =>
      action is GameballOpenUrlAction ? action.url : null;

  void _retryPending() {
    final waiting = _pending;
    if (waiting == null) return;
    _pending = null;

    // Judged as the latest sync describes it, not as it was when parked. Each
    // sync replaces what may be shown, so one that no longer carries the
    // campaign has ended it or ruled this customer out of it.
    final campaign = _latestVersionOf(waiting);
    if (campaign == null) {
      iamLog('pending campaign ${waiting.key} dropped: the latest '
          'sync no longer carries it');
      return;
    }
    // Checked at selection, which for a campaign that waited was a while ago.
    if (campaign.hasExpiredAt(_clock())) {
      iamLog('pending campaign ${campaign.key} dropped: it expired '
          'while it waited');
      return;
    }
    // The latest version is what will be drawn, so it has to pass what made
    // the parked one drawable: a type this SDK renders, and artwork that has
    // loaded. Neither is a given after a sync that edited the campaign.
    if (campaign.message.type == GameballMessageType.unsupported) {
      iamLog('pending campaign ${campaign.key} dropped: the latest sync gives '
          'it a type this SDK version does not render');
      return;
    }
    if (!campaign.message.isWidget && !_artworkReady.contains(campaign.key)) {
      iamLog('pending campaign ${campaign.key} dropped: its artwork from the '
          'latest sync is not ready');
      return;
    }
    // The same holds that keep a game from being selected. A game can also
    // wait behind itself — its trigger fired again while it was open — and be
    // played before its turn comes.
    final held = _gameHeldBack(campaign);
    if (held != null) {
      iamLog('pending campaign ${campaign.key} dropped: $held');
      return;
    }

    final capState = _cap.snapshot();
    // Asked as "may it display now", not "has it ever displayed". A repeatable
    // campaign has by definition already displayed by the time it is deferred a
    // second time, so the cruder question threw away every repeat that happened
    // to be waiting behind the widget.
    if (!isRepeatEligible(
      campaign: campaign,
      capState: capState,
      now: _clock(),
    )) {
      iamLog('pending campaign ${campaign.key} dropped: it may not '
          'display again yet');
      return;
    }
    // Re-validated so a message deferred before another was displayed cannot
    // slip through inside the floor.
    if (isWithinFloor(capState: capState, now: _clock(), cooldown: _cooldown)) {
      _pending = campaign;
      _scheduleFloorRetry(capState.lastDisplayAt);
      return;
    }

    // The window may have opened while the message waited. Dropped rather than
    // parked, for the same reason the evaluator suppresses instead of deferring:
    // a quiet window is hours long, and a message held that long would arrive
    // as a non sequitur to whatever it was answering.
    final quiet = _quietHours;
    if (quiet != null && quiet.contains(_clock())) {
      iamLog('pending campaign ${campaign.key} dropped: it is now '
          'inside the quiet-hours window');
      return;
    }

    _tryPresent(campaign);
  }

  /// [campaign] as the latest sync describes it, or null when that sync no
  /// longer carries it.
  InAppMessageCampaign? _latestVersionOf(InAppMessageCampaign campaign) {
    for (final candidate in _campaigns) {
      if (candidate.key == campaign.key) return candidate;
    }
    return null;
  }

  /// Why [campaign] must not open now although its display rules allow it, or
  /// null when it may. Always null for a message.
  ///
  /// A message carries its own content; a game is a pointer to something live,
  /// and whether the customer may still play it is the server's call, made at
  /// each sync. So a game opens only from a set this session's sync confirmed,
  /// and not again once played until the next sync has rechecked it.
  ///
  /// One answer for both ways a game reaches the screen — selected for a
  /// trigger, or retried after waiting — so a parked game cannot slip past a
  /// hold that would have stopped it being selected.
  String? _gameHeldBack(InAppMessageCampaign campaign) {
    if (!campaign.message.isWidget) return null;
    if (_campaignsUnconfirmed) {
      return 'this session\'s sync did not confirm it, and a game must be '
          'confirmed live before it is opened';
    }
    if (_playedSinceSync.contains(campaign.key)) {
      return 'it was played this session, and the next sync decides whether '
          'it may be played again';
    }
    return null;
  }

  /// Retries [_pending] the moment the display floor lapses.
  ///
  /// Without this, a campaign parked inside the floor waited for the *next*
  /// dismissal or widget close. A runner-up behind a winner dismissed within
  /// the cooldown could sit in the slot for the rest of the session.
  void _scheduleFloorRetry(DateTime? lastDisplayAt) {
    if (lastDisplayAt == null) return;
    final remaining = _cooldown - _clock().difference(lastDisplayAt);
    _floorRetry?.cancel();
    _floorRetry = _timer(remaining.isNegative ? Duration.zero : remaining, () {
      _floorRetry = null;
      _retryPending();
    });
  }

  /// Offers the tap to the host, then dismisses, then acts.
  ///
  /// Dismissal comes *before* the action deliberately: a navigate action pushes a
  /// route, and leaving the overlay up during the transition would briefly cover
  /// the screen the user just asked for.
  void _act(
    GameballInAppMessage message,
    GameballMessageButton? button,
    GameballClickAction action,
  ) {
    final handledByHost = _askHost(message, button, action);
    _presenter.dismiss();
    if (handledByHost) {
      iamLog('action on message "${message.id}" handled by the host');
      return;
    }
    unawaited(_flushThenRun(action));
  }

  /// Sends buffered telemetry before an action that may take the user away.
  ///
  /// `open_url` and `navigate` can be the last thing that happens in this process
  /// — an external browser may never hand control back, and the OS can reclaim a
  /// backgrounded app at any point. Flushing first means the click that caused it
  /// is not the event most likely to be lost.
  ///
  /// Bounded, because a dead network must not delay a tap the user is waiting on.
  /// The events are already on disk either way, so the worst case is that they go
  /// out on the next launch instead.
  Future<void> _flushThenRun(GameballClickAction action) async {
    if (action is GameballOpenUrlAction || action is GameballNavigateAction) {
      try {
        await _analytics.flush().timeout(_preActionFlushTimeout);
      } on TimeoutException {
        iamLog('telemetry flush did not finish before the action; the events '
            'stay queued');
      } catch (error) {
        iamLog('telemetry flush failed before the action ($error)');
      }
    }
    await _runAction(action);
  }

  bool _askHost(
    GameballInAppMessage message,
    GameballMessageButton? button,
    GameballClickAction action,
  ) {
    final hook = _onAction;
    if (hook == null) return false;
    try {
      return hook(message, button, action);
    } catch (error) {
      // Falling back to the built-in action matches the no-hook behaviour, so a
      // buggy host loses its override rather than losing the action entirely.
      iamLog('onAction threw; falling back to built-in handling ($error)');
      return false;
    }
  }

  Future<void> _runAction(GameballClickAction action) async {
    switch (action) {
      case GameballDismissAction():
        return;
      case GameballNavigateAction(
          route: final route,
          arguments: final arguments
        ):
        _navigator.pushNamed(route, arguments: arguments);
        return;
      case GameballOpenUrlAction(url: final url, external: final external):
        final uri = Uri.tryParse(url);
        if (uri == null) {
          iamLog('cannot open malformed url "$url"');
          return;
        }
        try {
          final opened = await _launcher(uri, external: external);
          if (!opened) iamLog('could not open "$url"');
        } catch (error) {
          // Never trap the user: the message is dismissed regardless.
          iamLog('could not open "$url" ($error)');
        }
      case GameballRequestPushPermissionAction():
        try {
          final granted = await _requestPushPermission();
          iamLog('push permission ${granted ? 'granted' : 'not granted'}');
        } catch (error) {
          // A host without Firebase initialised, or a platform that has no
          // prompt, must not turn the tap into a crash; the message is already
          // dismissed.
          iamLog('could not request push permission ($error)');
        }
    }
  }
}
