import 'dart:math' as math;
import 'dart:ui' show Offset;

import 'package:anyware/features/kanal/domain/kanal_models.dart';

/// Turns touches on the "Bilgisayarı kullan" touchpad into `girdi` messages:
///
/// * one finger dragging → `hareket`, accelerated (see [accelerate]),
///   gathered and sent at most every [interval] (~60 a second);
/// * a short tap → `tik sol`; a short two-finger tap → `tik sag`;
/// * two fingers dragging → `kaydir`, one step per [scrollStep] logical
///   pixels, along the axis that moved more; natural scrolling as on the
///   phone itself: fingers up = content up = dy positive (down);
/// * a long press ([onLongPress], called by the widget's timer after
///   [longPress]) → `basili sol`, then dragging moves, and lifting → `birak`.
///
/// Pure: the widget gives it pointer events with their time, and sends what
/// it returns.
class TouchpadMapper {
  TouchpadMapper({
    this.sensitivity = 1.6,
    this.interval = const Duration(milliseconds: 16),
    this.scrollStep = 24,
    this.slop = 8,
    this.tapTime = const Duration(milliseconds: 300),
    this.longPress = const Duration(milliseconds: 450),
  });

  /// Pointer pixels per finger pixel at slow speed.
  final double sensitivity;
  final Duration interval;
  final double scrollStep;

  /// Movement (logical px) under which a touch still counts as a tap.
  final double slop;
  final Duration tapTime;
  final Duration longPress;

  final Map<int, Offset> _pointers = {};
  int _maxPointers = 0;
  Duration _downAt = Duration.zero;
  double _travel = 0;
  bool _dragging = false; // after a long press: the button is held
  double _dx = 0, _dy = 0; // pointer motion not sent yet
  double _sx = 0, _sy = 0; // scroll not sent yet
  Duration _lastSent = const Duration(days: -1);

  /// Whether a long press is still possible (the widget's timer asks).
  bool get longPressPending =>
      _pointers.length == 1 && _maxPointers == 1 && !_dragging && _travel <= slop;

  bool get dragging => _dragging;

  List<Map<String, dynamic>> down(int pointer, Offset position, Duration time) {
    if (_pointers.isEmpty) {
      _maxPointers = 0;
      _downAt = time;
      _travel = 0;
      _dx = _dy = _sx = _sy = 0;
    }
    _pointers[pointer] = position;
    _maxPointers = math.max(_maxPointers, _pointers.length);
    return const [];
  }

  List<Map<String, dynamic>> move(int pointer, Offset position, Duration time, {Duration? delta}) {
    final before = _pointers[pointer];
    if (before == null) return const [];
    _pointers[pointer] = position;
    final d = position - before;
    final out = <Map<String, dynamic>>[];
    if (_pointers.length >= 2) {
      // two fingers: each finger's move counts half, so the pair's average
      _travel += d.distance / _pointers.length;
      _sx += d.dx / _pointers.length;
      _sy += d.dy / _pointers.length;
      final m = _scroll();
      if (m != null) out.add(m);
      return out;
    }
    if (_maxPointers >= 2) return out; // one finger left of a two-finger gesture
    _travel += d.distance;
    final since = delta ?? const Duration(milliseconds: 16);
    final scaled = accelerate(d, since);
    _dx += scaled.dx;
    _dy += scaled.dy;
    if (_travel > slop || _dragging) {
      final m = _flush(time);
      if (m != null) out.add(m);
    }
    return out;
  }

  List<Map<String, dynamic>> up(int pointer, Offset position, Duration time) {
    if (_pointers.remove(pointer) == null) return const [];
    if (_pointers.isNotEmpty) return const [];
    final out = <Map<String, dynamic>>[];
    final held = time - _downAt;
    if (_dragging) {
      final m = _flush(time, force: true);
      if (m != null) out.add(m);
      out.add(KanalMessage.button(GirdiKind.birak, GirdiButton.sol));
      _dragging = false;
    } else if (_travel <= slop && held <= tapTime) {
      out.add(KanalMessage.button(
        GirdiKind.tik,
        _maxPointers >= 2 ? GirdiButton.sag : GirdiButton.sol,
      ));
    } else if (_maxPointers == 1) {
      final m = _flush(time, force: true);
      if (m != null) out.add(m);
    }
    _dx = _dy = _sx = _sy = 0;
    return out;
  }

  /// The touch was taken away (another gesture, the screen left).
  List<Map<String, dynamic>> cancel(int pointer) {
    _pointers.remove(pointer);
    if (_pointers.isNotEmpty || !_dragging) return const [];
    _dragging = false;
    return [KanalMessage.button(GirdiKind.birak, GirdiButton.sol)];
  }

  /// The long press timer fired: if the finger still rests, the left button
  /// goes down.
  List<Map<String, dynamic>> onLongPress() {
    if (!longPressPending) return const [];
    _dragging = true;
    _dx = _dy = 0;
    return [KanalMessage.button(GirdiKind.basili, GirdiButton.sol)];
  }

  /// Motion gathered since the last send, if [interval] has passed.
  Map<String, dynamic>? flush(Duration time) => _flush(time);

  Map<String, dynamic>? _flush(Duration time, {bool force = false}) {
    if (_dx.abs() < 0.01 && _dy.abs() < 0.01) return null;
    if (!force && time - _lastSent < interval) return null;
    _lastSent = time;
    final m = KanalMessage.hareket(_dx, _dy);
    _dx = _dy = 0;
    return m;
  }

  Map<String, dynamic>? _scroll() {
    final vertical = _sy.abs() >= _sx.abs();
    final along = vertical ? _sy : _sx;
    final steps = (along / scrollStep).truncate();
    if (steps == 0) return null;
    // natural scrolling: fingers moving up (negative) scroll down (positive)
    final out = vertical ? KanalMessage.kaydir(dy: -steps) : KanalMessage.kaydir(dx: -steps);
    if (vertical) {
      _sy -= steps * scrollStep;
      _sx = 0;
    } else {
      _sx -= steps * scrollStep;
      _sy = 0;
    }
    return out;
  }

  /// Pointer acceleration: slow moves are precise ([sensitivity] px per px),
  /// fast flicks go further, up to 3× that, like a laptop's touchpad.
  Offset accelerate(Offset d, Duration since) {
    final ms = math.max(since.inMicroseconds / 1000, 1.0);
    final speed = d.distance / ms; // logical px per ms
    final gain = sensitivity * (1 + math.min(speed, 2.0)).clamp(1.0, 3.0);
    return d * gain;
  }
}

/// What to send when the keyboard field's text changes from [before] to
/// [after]: BackSpace for each character taken away after the common
/// beginning, then the new characters as `yazi`.
List<Map<String, dynamic>> textChange(String before, String after) {
  final a = before.runes.toList();
  final b = after.runes.toList();
  var common = 0;
  while (common < a.length && common < b.length && a[common] == b[common]) {
    common++;
  }
  return [
    for (var i = common; i < a.length; i++) KanalMessage.tus('BackSpace'),
    if (common < b.length) KanalMessage.yazi(String.fromCharCodes(b.sublist(common))),
  ];
}
