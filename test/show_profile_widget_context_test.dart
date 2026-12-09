import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gameball_sdk/gameball_sdk.dart';
import 'package:gameball_sdk/models/requests/gameball_config.dart';
import 'package:gameball_sdk/models/requests/show_profile_request.dart';
import 'package:gameball_sdk/models/requests/widget_context.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

/// Stands in for the platform WebView: nothing loads, but every url a page is asked to load is kept.
class _RecordingWebViewPlatform extends WebViewPlatform {
  final List<Uri> loaded = <Uri>[];

  @override
  PlatformWebViewController createPlatformWebViewController(
          PlatformWebViewControllerCreationParams params) =>
      _RecordingController(params, loaded);

  @override
  PlatformNavigationDelegate createPlatformNavigationDelegate(
          PlatformNavigationDelegateCreationParams params) =>
      _SilentNavigationDelegate(params);

  @override
  PlatformWebViewWidget createPlatformWebViewWidget(
          PlatformWebViewWidgetCreationParams params) =>
      _EmptyWebViewWidget(params);
}

class _RecordingController extends PlatformWebViewController {
  _RecordingController(super.params, this.loaded) : super.implementation();

  final List<Uri> loaded;

  @override
  Future<void> loadRequest(LoadRequestParams params) async =>
      loaded.add(params.uri);

  @override
  Future<void> addJavaScriptChannel(JavaScriptChannelParams params) async {}

  @override
  Future<void> setJavaScriptMode(JavaScriptMode javaScriptMode) async {}

  @override
  Future<void> setBackgroundColor(Color color) async {}

  @override
  Future<void> setPlatformNavigationDelegate(
      PlatformNavigationDelegate handler) async {}

  @override
  Future<void> runJavaScript(String javaScript) async {}
}

class _SilentNavigationDelegate extends PlatformNavigationDelegate {
  _SilentNavigationDelegate(super.params) : super.implementation();

  @override
  Future<void> setOnProgress(ProgressCallback onProgress) async {}

  @override
  Future<void> setOnPageStarted(PageEventCallback onPageStarted) async {}

  @override
  Future<void> setOnPageFinished(PageEventCallback onPageFinished) async {}

  @override
  Future<void> setOnHttpError(HttpResponseErrorCallback onHttpError) async {}

  @override
  Future<void> setOnWebResourceError(
      WebResourceErrorCallback onWebResourceError) async {}

  @override
  Future<void> setOnNavigationRequest(
      NavigationRequestCallback onNavigationRequest) async {}
}

class _EmptyWebViewWidget extends PlatformWebViewWidget {
  _EmptyWebViewWidget(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}

void main() {
  late _RecordingWebViewPlatform platform;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    platform = _RecordingWebViewPlatform();
    WebViewPlatform.instance = platform;
    GameballApp.getInstance()
        .init(GameballConfigBuilder().apiKey('test-key').lang('en').build());
  });

  // Through showProfile, so the request, the url and the page load are all covered
  Future<Uri> openProfile(WidgetTester tester, WidgetContext? widgetContext) async {
    final key = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(
      navigatorKey: key,
      home: const Scaffold(body: Text('host screen')),
    ));

    GameballApp.getInstance().showProfile(
      key.currentContext!,
      ShowProfileRequestBuilder()
          .customerId('alice')
          .widgetContext(widgetContext)
          .build(),
    );
    await tester.pump();
    return platform.loaded.last;
  }

  testWidgets('the widget context on the request reaches the profile url',
      (tester) async {
    final url = await openProfile(
        tester, WidgetContextBuilder().add('branch', 'B2').build());

    expect(url.queryParameters['context'], '{"branch":"B2"}');
  });

  testWidgets('no widget context leaves the parameter out', (tester) async {
    final url = await openProfile(tester, null);

    expect(url.queryParameters.containsKey('context'), isFalse);
  });

  testWidgets('special characters are percent-encoded and survive',
      (tester) async {
    final url = await openProfile(
      tester,
      WidgetContextBuilder()
          .add('branch', 'Café Zamalek & Co')
          .add('city', 'القاهرة')
          .build(),
    );
    const json = '{"branch":"Café Zamalek & Co","city":"القاهرة"}';

    expect(url.queryParameters['context'], json);
    // Pinned to encodeComponent, so a space is %20 and never +
    expect(url.query, contains('context=${Uri.encodeComponent(json)}'));
  });

  testWidgets('the context is used once, so a later profile does not inherit it',
      (tester) async {
    await openProfile(tester, WidgetContextBuilder().add('branch', 'B2').build());

    final later = await openProfile(tester, null);

    expect(later.queryParameters.containsKey('context'), isFalse);
  });
}
