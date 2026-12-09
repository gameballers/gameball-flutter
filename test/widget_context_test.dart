import 'package:flutter_test/flutter_test.dart';
import 'package:gameball_sdk/models/requests/widget_context.dart';

void main() {
  test('values are sent as strings, in order', () {
    final json = WidgetContextBuilder()
        .add('brand', 'app_x')
        .add('version', '3')
        .add('is_checkout', 'true')
        .build()
        .toJson();

    expect(json, '{"brand":"app_x","version":"3","is_checkout":"true"}');
  });

  test('adding a key again replaces its value', () {
    final json =
        WidgetContextBuilder().add('branch', 'B1').add('branch', 'B2').build().toJson();

    expect(json, '{"branch":"B2"}');
  });

  test('an empty context has no JSON', () {
    expect(WidgetContextBuilder().build().toJson(), isNull);
  });

  test('special characters are written like the widget writes them', () {
    final json = WidgetContextBuilder()
        .add('branch', 'Café Zamalek & Co')
        .add('path', 'a/b')
        .add('note', "it's x=1 <y>")
        .add('city', 'القاهرة')
        .build()
        .toJson();

    // The widget's JSON.stringify output for the same values
    expect(json,
        '{"branch":"Café Zamalek & Co","path":"a/b","note":"it\'s x=1 <y>","city":"القاهرة"}');
  });

  test('a built context does not change when the builder does', () {
    final builder = WidgetContextBuilder().add('branch', 'B1');
    final built = builder.build();

    builder.add('branch', 'B2');

    expect(built.toJson(), '{"branch":"B1"}');
  });
}
