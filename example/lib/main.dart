// Firebase (optional) - see "Firebase Setup" in the README:
// import 'package:firebase_core/firebase_core.dart';
// import 'firebase_options.dart';
import 'package:flutter/material.dart';
import 'package:gameball_sdk/gameball_sdk.dart';
import 'package:gameball_sdk/models/requests/event.dart';
import 'package:gameball_sdk/models/requests/customer_attributes.dart';
import 'package:gameball_sdk/models/requests/initialize_customer_request.dart';
import 'package:gameball_sdk/models/requests/show_profile_request.dart';
import 'package:gameball_sdk/models/requests/gameball_config.dart';
import 'package:gameball_sdk/models/enums/push_provider.dart';

import 'widget_context_page.dart';

// In-app messaging (v4.0.0+) draws messages through your app's navigator, so the
// same key is passed to MaterialApp and to startInAppMessaging.
final navigatorKey = GlobalKey<NavigatorState>();

void main() {
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  // This widget is the root of your application.
  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: navigatorKey,
      title: 'Flutter Demo',
      theme: ThemeData(
        // This is the theme of your application.
        //
        // TRY THIS: Try running your application with "flutter run". You'll see
        // the application has a purple toolbar. Then, without quitting the app,
        // try changing the seedColor in the colorScheme below to Colors.green
        // and then invoke "hot reload" (save your changes or press the "hot
        // reload" button in a Flutter-supported IDE, or press "r" if you used
        // the command line to start the app).
        //
        // Notice that the counter didn't reset back to zero; the application
        // state is not lost during the reload. To reset the state, use hot
        // restart instead.
        //
        // This works for code too, not just values: Most code changes can be
        // tested with just a hot reload.
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.deepPurple),
        useMaterial3: true,
      ),
      home: const MyHomePage(title: 'Flutter Demo Home Page'),
    );
  }
}

class MyHomePage extends StatefulWidget {
  const MyHomePage({super.key, required this.title});

  final String title;

  @override
  State<MyHomePage> createState() => _MyHomePageState();
}

class _MyHomePageState extends State<MyHomePage> {
  GameballApp gameballApp = GameballApp.getInstance();

  @override
  void initState() {
    super.initState();
    // In-app messaging (v4.0.0+): observe every message the SDK selects.
    // Safe to subscribe before startInAppMessaging is called.
    gameballApp.onInAppMessage.listen((message) {
      print('In-app message selected: ${message.id} (${message.type.name})');
    });
  }

  void _testGameball() {
    // Initialize Firebase (optional, only if using Firebase features)
    // Note: Generate firebase_options.dart with `flutterfire configure` and uncomment the imports above
    // Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform).then((response) {
    //   print('Firebase initialized successfully');
    // }).catchError((error) {
    //   print('Firebase initialization error: $error');
    // });

    // TODO Replace the values between the braces with your actual values

    // 1. Initialize SDK with GameballConfig builder
    final config = GameballConfigBuilder()
        .apiKey("{your_api_key}")
        .lang("en")
        .platform("{your_platform}")
        .shop("{your_shop}")
        // .sessionToken("your-session-token") // Optional: Enable secure authentication (v3.1.0+)
        // .widgetUrlPrefix("{your_widget_host}") // Optional: widget host for a non-production environment (v4.1.0+)
        .build();

    gameballApp.init(config);

    setState(() {
      // 2. Initialize Customer with builder pattern
      customerRegistrationCallback(response, error) {
        if (error == null && response != null) {
          print('Customer initialized successfully: $response');

          // 4. Show Profile Widget with builder pattern
          final profileRequest = ShowProfileRequestBuilder()
              .customerId("demo_customer_123")
              .openDetail("rewards") // Optional: specific section to open
              .hideNavigation(false)
              .showCloseButton(true)
              .closeButtonColor("#FF6B6B") // Custom close button color
              // Widget event channel (v3.2.0+): react to events the widget posts (e.g. game completion)
              .widgetEventCallback((event, error) {
                if (error != null) return; // parse failure
                final type = event?['type'] as String?;
                final metadata = event?['metadata'] as Map<String, dynamic>?;
                if (type == 'gameCompleted') {
                  final hasWon = metadata?['hasWon'] as bool? ?? false;
                  print('Widget event: gameCompleted (hasWon: $hasWon)');
                }
              })
              .build();

          gameballApp.showProfile(context, profileRequest);

          // 5. In-app messaging (v4.0.0+) - display campaigns authored in the Gameball dashboard.
          // Messages wait while the profile widget is open and appear once it closes.
          gameballInAppMessagingLogging = true; // Console logs explaining why each campaign was shown or skipped
          gameballApp.startInAppMessaging(
            customerId: "demo_customer_123",
            navigatorKey: navigatorKey,
            // Optional: show, postpone (later) or drop (discard) each message
            beforeDisplay: (message) => GameballDisplayDecision.show,
            // Optional: return true to handle a tap yourself, false to let the SDK act
            onAction: (message, button, action) => false,
            // Optional: route through go_router or another Navigator 2.0 router
            // onNavigate: (route, arguments) => router.push(route),
            // Game campaigns (v4.1.0+) open over the app through this same call. Optional: see
            // what a game campaign posts, most usefully that the customer played it
            onGameEvent: (gameCampaignId, event) {
              print('Game campaign $gameCampaignId posted: $event');
            },
          );
          // On logout - dismisses any message, sends pending analytics and clears state:
          // gameballApp.stopInAppMessaging();

          // 6. Purchase logging (v4.0.0+) - purchase-triggered campaigns can filter on these fields
          gameballApp.logPurchase(
            customerId: "demo_customer_123",
            productId: "sku-001",
            price: 49.99,
            currency: "USD",
            quantity: 1,
            callback: (success, error) {
              print(error == null ? 'Purchase logged' : 'Purchase logging error: $error');
            },
          );

          // Host-initiated dismiss (v3.2.0+) - close the widget programmatically, e.g. on logout:
          // gameballApp.hideProfile();

          // Language control (v3.3.0+):
          // - Per-call: present this one widget in Arabic via ShowProfileRequestBuilder()...lang("ar")
          // - Global: switch the SDK language on demand (no re-init needed):
          // gameballApp.setLanguage("ar");

          // Push click tracking (v3.3.0+) - call from your notification-tap handler
          // (e.g. FirebaseMessaging.onMessageOpenedApp) with the notification's data payload:
          // final isGameball = gameballApp.handlePushClick(message.data, callback: (reported, error) {
          //   print(error == null ? 'Click reported: $reported' : 'Click report failed: $error');
          // });
          // As of v4.1.0 a tap counts once, so calling it from both getInitialMessage and
          // onMessageOpenedApp is safe.

          // Influenced opens (v4.1.0+, Android) - let the SDK see Gameball pushes as they arrive.
          // It works without init, so it is safe in firebase_messaging's background isolate.
          // The background handler must be a top-level function:
          // @pragma('vm:entry-point')
          // Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
          //   await GameballApp.getInstance().handlePushReceived(
          //     message.data,
          //     sentTime: message.sentTime?.millisecondsSinceEpoch,
          //   );
          // }
          // FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);
          // FirebaseMessaging.onMessage.listen((message) {
          //   gameballApp.handlePushReceived(message.data,
          //       sentTime: message.sentTime?.millisecondsSinceEpoch);
          // });

          // Guest Mode Example (v3.1.1+) - Show widget without customer ID
          // final guestRequest = ShowProfileRequestBuilder()
          //     .showCloseButton(true)
          //     .closeButtonColor("#4CAF50")
          //     .build();
          // gameballApp.showProfile(context, guestRequest);
        } else {
          print('Customer initialization error: $error');
        }
      }

      // Build CustomerAttributes with builder pattern
      final customerAttributes = CustomerAttributesBuilder()
          .displayName("John Doe")
          .firstName("John")
          .lastName("Doe")
          .email("john.doe@example.com")
          .mobile("1234567890")
          .preferredLanguage("en")
          .addCustomAttribute("tier", "premium")
          .addCustomAttribute("city", "New York")
          .addAdditionalAttribute("segment", "vip")
          .build();

      // Build InitializeCustomerRequest with builder pattern
      final customerRequest = InitializeCustomerRequestBuilder()
          .customerId("demo_customer_123")
          .email("john.doe@example.com")
          .mobile("1234567890")
          .referralCode("DEMO123") // Optional referral code
          .customerAttributes(customerAttributes)
          // Uncomment below for push notifications
          // .deviceToken("{your_device_token}")
          // .pushProvider(PushProvider.firebase) // or PushProvider.huawei
          .build();

      gameballApp.initializeCustomer(customerRequest, customerRegistrationCallback);

      // 3. Send Event with builder pattern
      sendEventCallback(success, error) {
        if (success == true) {
          print('Event sent successfully');
        } else {
          print('Event sending error: $error');
        }
      }

      final event = EventBuilder()
          .customerId("demo_customer_123")
          .email("john.doe@example.com")
          .mobile("1234567890")
          .eventName("app_demo_action")
          .eventMetaData("action_type", "button_click")
          .eventMetaData("screen", "home")
          .eventMetaData("timestamp", DateTime.now().millisecondsSinceEpoch.toString())
          .build();

      gameballApp.sendEvent(event, sendEventCallback);
    });
  }

  @override
  Widget build(BuildContext context) {
    // This method is rerun every time setState is called, for instance as done
    // by the _incrementCounter method above.
    //
    // The Flutter framework has been optimized to make rerunning build methods
    // fast, so that you can just rebuild anything that needs updating rather
    // than having to individually change instances of widgets.
    return Scaffold(
      appBar: AppBar(
        // TRY THIS: Try changing the color here to a specific color (to
        // Colors.amber, perhaps?) and trigger a hot reload to see the AppBar
        // change color while the other colors stay the same.
        backgroundColor: Theme.of(context).colorScheme.inversePrimary,
        // Here we take the value from the MyHomePage object that was created by
        // the App.build method, and use it to set our appbar title.
        title: Text(widget.title),
        actions: [
          // Widget context (v4.2.0+): try showProfile and in-app messaging with a context
          TextButton(
            onPressed: () => Navigator.of(context).push(MaterialPageRoute(
                builder: (_) => WidgetContextPage(navigatorKey: navigatorKey))),
            child: const Text('Widget context'),
          ),
        ],
      ),
      body: Center(
        // Center is a layout widget. It takes a single child and positions it
        // in the middle of the parent.
        child: Column(
          // Column is also a layout widget. It takes a list of children and
          // arranges them vertically. By default, it sizes itself to fit its
          // children horizontally, and tries to be as tall as its parent.
          //
          // Column has various properties to control how it sizes itself and
          // how it positions its children. Here we use mainAxisAlignment to
          // center the children vertically; the main axis here is the vertical
          // axis because Columns are vertical (the cross axis would be
          // horizontal).
          //
          // TRY THIS: Invoke "debug painting" (choose the "Toggle Debug Paint"
          // action in the IDE, or press "p" in the console), to see the
          // wireframe for each widget.
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Text(
              'Gameball Flutter SDK v4.0.0',
              style: Theme.of(context).textTheme.headlineLarge,
            ),
            const SizedBox(height: 16),
            Text(
              'Builder Pattern Demo',
              style: Theme.of(context).textTheme.headlineMedium,
            ),
            const SizedBox(height: 8),
            Text(
              'Click the play button to test:',
              style: Theme.of(context).textTheme.bodyLarge,
            ),
            const SizedBox(height: 4),
            Text(
              '• SDK Initialization\n• Customer Registration\n• Event Tracking\n• Profile Widget\n• Widget Events\n• In-App Messaging\n• Purchase Logging',
              style: Theme.of(context).textTheme.bodyMedium,
              textAlign: TextAlign.center,
            ),
          ],
        ),
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: _testGameball,
        tooltip: 'Try Gameball',
        child: const Icon(Icons.play_arrow),
      ), // This trailing comma makes auto-formatting nicer for build methods.
    );
  }
}
