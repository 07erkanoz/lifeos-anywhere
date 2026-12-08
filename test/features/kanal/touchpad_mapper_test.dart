import 'package:flutter_test/flutter_test.dart';

import 'package:anyware/features/kanal/data/touchpad_mapper.dart';

Duration ms(int v) => Duration(milliseconds: v);

void main() {
  late TouchpadMapper pad;
  setUp(() => pad = TouchpadMapper());

  List<String> kinds(List<Map<String, dynamic>> out) => [
        for (final m in out) '${m['kind']}${m['button'] != null ? ' ${m['button']}' : ''}',
      ];

  test('a short tap is a left click', () {
    expect(pad.down(1, const Offset(100, 100), ms(0)), isEmpty);
    expect(pad.move(1, const Offset(102, 101), ms(40)), isEmpty); // within the slop
    expect(kinds(pad.up(1, const Offset(102, 101), ms(120))), ['tik sol']);
  });

  test('a two-finger tap is a right click', () {
    pad.down(1, const Offset(100, 100), ms(0));
    pad.down(2, const Offset(160, 100), ms(10));
    expect(pad.up(1, const Offset(100, 100), ms(90)), isEmpty);
    expect(kinds(pad.up(2, const Offset(160, 100), ms(100))), ['tik sag']);
  });

  test('a slow hold without a long press is no click', () {
    pad.down(1, const Offset(100, 100), ms(0));
    expect(pad.up(1, const Offset(100, 100), ms(400)), isEmpty);
  });

  test('one finger moves the pointer, accelerated, at most ~60 times a second', () {
    pad.down(1, const Offset(0, 0), ms(0));
    final out = <Map<String, dynamic>>[];
    // 20 px every 4 ms: 5 px/ms, fast
    for (var i = 1; i <= 10; i++) {
      out.addAll(pad.move(1, Offset(20.0 * i, 0), ms(4 * i), delta: ms(4)));
    }
    out.addAll(pad.up(1, const Offset(200, 0), ms(44)));
    expect(out.every((m) => m['t'] == 'girdi' && m['kind'] == 'hareket'), isTrue);
    // 40 ms of moving: 3 sends at most (every 16 ms), the rest at lifting
    expect(out.length, lessThanOrEqualTo(4));
    final dx = out.fold<double>(0, (s, m) => s + (m['dx'] as num));
    final dy = out.fold<double>(0, (s, m) => s + (m['dy'] as num));
    // fast: 3× the slow sensitivity
    expect(dx, closeTo(200 * pad.sensitivity * 3, 0.1));
    expect(dy, 0);
    expect(kinds(out).contains('tik sol'), isFalse);
  });

  test('slow moves are precise', () {
    pad.down(1, const Offset(0, 0), ms(0));
    final out = <Map<String, dynamic>>[];
    // 2 px every 20 ms: 0.1 px/ms
    for (var i = 1; i <= 10; i++) {
      out.addAll(pad.move(1, Offset(0, 2.0 * i), ms(20 * i), delta: ms(20)));
    }
    out.addAll(pad.up(1, const Offset(0, 20), ms(220)));
    final dy = out.fold<double>(0, (s, m) => s + (m['dy'] as num));
    expect(dy, closeTo(20 * pad.sensitivity * 1.1, 0.2));
  });

  test('two fingers scroll in whole steps; fingers up scroll down', () {
    pad.down(1, const Offset(100, 300), ms(0));
    pad.down(2, const Offset(160, 300), ms(5));
    final out = <Map<String, dynamic>>[];
    for (var i = 1; i <= 10; i++) {
      out.addAll(pad.move(1, Offset(100, 300 - 10.0 * i), ms(10 * i)));
      out.addAll(pad.move(2, Offset(160, 300 - 10.0 * i), ms(10 * i + 1)));
    }
    out.addAll(pad.up(1, const Offset(100, 200), ms(120)));
    out.addAll(pad.up(2, const Offset(160, 200), ms(121)));
    // 100 px up at 24 px a step: 4 steps down, no click
    expect(out.every((m) => m['kind'] == 'kaydir'), isTrue);
    expect(out.fold<int>(0, (s, m) => s + (m['dy'] as int)), 4);
    expect(out.every((m) => m['dx'] == 0), isTrue);
  });

  test('two fingers sideways scroll horizontally', () {
    pad.down(1, const Offset(100, 300), ms(0));
    pad.down(2, const Offset(100, 360), ms(5));
    final out = <Map<String, dynamic>>[];
    for (var i = 1; i <= 6; i++) {
      out.addAll(pad.move(1, Offset(100 + 10.0 * i, 300), ms(10 * i)));
      out.addAll(pad.move(2, Offset(100 + 10.0 * i, 360), ms(10 * i + 1)));
    }
    // 60 px to the right: content follows the fingers, so 2 steps left
    expect(out.fold<int>(0, (s, m) => s + (m['dx'] as int)), -2);
    expect(out.every((m) => m['dy'] == 0), isTrue);
  });

  test('long press, then drag: basili, hareket…, birak', () {
    pad.down(1, const Offset(50, 50), ms(0));
    expect(pad.longPressPending, isTrue);
    expect(kinds(pad.onLongPress()), ['basili sol']);
    expect(pad.dragging, isTrue);
    final out = <Map<String, dynamic>>[];
    for (var i = 1; i <= 5; i++) {
      out.addAll(pad.move(1, Offset(50 + 4.0 * i, 50), ms(500 + 20 * i), delta: ms(20)));
    }
    out.addAll(pad.up(1, const Offset(70, 50), ms(700)));
    final k = kinds(out);
    expect(k.last, 'birak sol');
    expect(k.sublist(0, k.length - 1).every((s) => s == 'hareket'), isTrue);
    expect(k.length, greaterThan(1));
    expect(pad.dragging, isFalse);
  });

  test('no long press once the finger moved, or with two fingers', () {
    pad.down(1, const Offset(0, 0), ms(0));
    pad.move(1, const Offset(30, 0), ms(50));
    expect(pad.onLongPress(), isEmpty);
    pad.up(1, const Offset(30, 0), ms(60));

    pad.down(1, const Offset(0, 0), ms(100));
    pad.down(2, const Offset(50, 0), ms(110));
    expect(pad.onLongPress(), isEmpty);
  });

  test('a cancelled drag lets go of the button', () {
    pad.down(1, const Offset(0, 0), ms(0));
    pad.onLongPress();
    expect(kinds(pad.cancel(1)), ['birak sol']);
  });

  test('keyboard field changes: new text as yazi, removed as BackSpace', () {
    expect(textChange('', 'Merhaba'), [
      {'t': 'girdi', 'kind': 'yazi', 'text': 'Merhaba'},
    ]);
    expect(textChange('Merhaba', 'Merhab'), [
      {'t': 'girdi', 'kind': 'tus', 'key': 'BackSpace'},
    ]);
    // autocorrect replaced the last word
    expect(textChange('selam dunya', 'selam dünya'), [
      for (var i = 0; i < 4; i++) {'t': 'girdi', 'kind': 'tus', 'key': 'BackSpace'},
      {'t': 'girdi', 'kind': 'yazi', 'text': 'ünya'},
    ]);
    expect(textChange('aynı', 'aynı'), isEmpty);
  });
}
