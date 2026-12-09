import 'dart:convert';

/// Where the widget runs (e.g. brand, branch); the widget shows only the games and redemption options targeted at it.
class WidgetContext {
  const WidgetContext._(this._values);

  final Map<String, String> _values;

  /// The context as the JSON the SDK sends; null when empty, so nothing is sent.
  String? toJson() => _values.isEmpty ? null : jsonEncode(_values);
}

/// Builder class for [WidgetContext].
class WidgetContextBuilder {
  final Map<String, String> _values = <String, String>{};

  /// Adds [key] with [value]; adding a key again replaces its value.
  WidgetContextBuilder add(String key, String value) {
    _values[key] = value;
    return this;
  }

  /// Build the final immutable [WidgetContext] instance.
  WidgetContext build() =>
      WidgetContext._(Map<String, String>.unmodifiable(_values));
}
