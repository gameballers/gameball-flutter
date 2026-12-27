import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:gameball_sdk/gameball_sdk.dart';
import 'package:gameball_sdk/models/requests/gameball_config.dart';
import 'package:gameball_sdk/models/requests/initialize_customer_request.dart';
import 'package:gameball_sdk/models/requests/show_profile_request.dart';
import 'package:gameball_sdk/models/requests/widget_context.dart';

/// Tries the 4.2.0 widget context: showProfile, startInAppMessaging and setInAppMessagingWidgetContext.
class WidgetContextPage extends StatefulWidget {
  const WidgetContextPage({super.key, required this.navigatorKey});

  final GlobalKey<NavigatorState> navigatorKey;

  @override
  State<WidgetContextPage> createState() => _WidgetContextPageState();
}

class _Pair {
  _Pair(String key, String value)
      : key = TextEditingController(text: key),
        value = TextEditingController(text: value);

  final TextEditingController key;
  final TextEditingController value;
}

class _WidgetContextPageState extends State<WidgetContextPage> {
  final _gameball = GameballApp.getInstance();
  final _apiKey = TextEditingController();
  final _apiPrefix = TextEditingController();
  final _widgetUrlPrefix = TextEditingController();
  final _customerId = TextEditingController(text: 'widget-context-test');
  final _pairs = <_Pair>[_Pair('branch', 'cairo')];
  final _log = <String>[];

  @override
  void initState() {
    super.initState();
    gameballInAppMessagingLogging = true;
  }

  Map<String, String> get _entries => {
        for (final p in _pairs)
          if (p.key.text.trim().isNotEmpty) p.key.text.trim(): p.value.text.trim()
      };

  /// The pairs on screen as a WidgetContext; null when every row is blank.
  WidgetContext? _widgetContext() {
    final entries = _entries;
    if (entries.isEmpty) return null;
    final builder = WidgetContextBuilder();
    entries.forEach(builder.add);
    return builder.build();
  }

  String _describe(WidgetContext? c) => c == null ? 'no context' : jsonEncode(_entries);

  void _write(String line) {
    final t = TimeOfDay.now();
    final s = DateTime.now().second.toString().padLeft(2, '0');
    setState(() => _log.insert(0, '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}:$s  $line'));
  }

  String? _blankToNull(TextEditingController c) => c.text.trim().isEmpty ? null : c.text.trim();

  void _initialize() {
    final key = _apiKey.text.trim();
    final id = _customerId.text.trim();
    if (key.isEmpty || id.isEmpty) {
      _write('Enter an API key and a customer ID first');
      return;
    }
    try {
      _gameball.init(GameballConfigBuilder()
          .apiKey(key)
          .lang('en')
          .apiPrefix(_blankToNull(_apiPrefix))
          .widgetUrlPrefix(_blankToNull(_widgetUrlPrefix))
          .build());
      _write('init done');
      _gameball.initializeCustomer(
        InitializeCustomerRequestBuilder().customerId(id).build(),
        (response, error) => _write(error == null
            ? 'initializeCustomer($id) succeeded'
            : 'initializeCustomer($id) failed: $error'),
      );
    } catch (e) {
      _write('init failed: $e');
    }
  }

  void _showProfile() {
    final c = _widgetContext();
    _gameball.showProfile(
      context,
      ShowProfileRequestBuilder()
          .customerId(_customerId.text.trim())
          .showCloseButton(true)
          .widgetContext(c)
          .build(),
    );
    _write('showProfile with ${_describe(c)}');
  }

  void _startMessaging() {
    final c = _widgetContext();
    _gameball.startInAppMessaging(
      customerId: _customerId.text.trim(),
      navigatorKey: widget.navigatorKey,
      widgetContext: c,
    );
    _write('startInAppMessaging with ${_describe(c)}; '
        'started=${_gameball.isInAppMessagingStarted}');
  }

  void _setContext(WidgetContext? c) {
    _gameball.setInAppMessagingWidgetContext(c);
    _write('setInAppMessagingWidgetContext(${_describe(c)})');
  }

  Widget _field(TextEditingController c, String label) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: TextField(
          controller: c,
          autocorrect: false,
          decoration: InputDecoration(labelText: label, border: const OutlineInputBorder()),
        ),
      );

  Widget _button(String text, VoidCallback onPressed) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: FilledButton.tonal(onPressed: onPressed, child: Text(text)),
      );

  Widget _heading(String text) => Padding(
        padding: const EdgeInsets.only(top: 16, bottom: 8),
        child: Text(text, style: Theme.of(context).textTheme.titleMedium),
      );

  @override
  Widget build(BuildContext context) {
    final entries = _entries;
    return Scaffold(
      appBar: AppBar(title: const Text('Widget context (4.2.0)')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          _heading('Setup'),
          _field(_apiKey, 'API key'),
          _field(_apiPrefix, 'API prefix (blank = production)'),
          _field(_widgetUrlPrefix, 'Widget URL prefix (blank = production)'),
          _field(_customerId, 'Customer ID'),
          _button('Init and initialize customer', _initialize),
          _heading('Widget context'),
          for (final p in _pairs)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Row(children: [
                Expanded(
                  child: TextField(
                    controller: p.key,
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(labelText: 'key', border: OutlineInputBorder()),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: p.value,
                    onChanged: (_) => setState(() {}),
                    decoration: const InputDecoration(labelText: 'value', border: OutlineInputBorder()),
                  ),
                ),
                IconButton(
                  tooltip: 'Remove',
                  icon: const Icon(Icons.close),
                  onPressed: () => setState(() => _pairs.remove(p)),
                ),
              ]),
            ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: () => setState(() => _pairs.add(_Pair('', ''))),
              icon: const Icon(Icons.add),
              label: const Text('Add a pair'),
            ),
          ),
          SelectableText(entries.isEmpty ? 'Sends no context' : 'Sends ${jsonEncode(entries)}'),
          _heading('Calls'),
          _button('showProfile with this context', _showProfile),
          _button('startInAppMessaging with this context', _startMessaging),
          _button('setInAppMessagingWidgetContext(this context)', () => _setContext(_widgetContext())),
          _button('setInAppMessagingWidgetContext(null)', () => _setContext(null)),
          _button('stopInAppMessaging', () {
            _gameball.stopInAppMessaging();
            _write('stopInAppMessaging');
          }),
          _heading('Log'),
          SelectableText(_log.join('\n')),
        ],
      ),
    );
  }
}
