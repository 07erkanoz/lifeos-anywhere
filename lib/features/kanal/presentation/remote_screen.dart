import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:anyware/features/kanal/data/kanal_hub.dart';
import 'package:anyware/features/kanal/data/touchpad_mapper.dart';
import 'package:anyware/features/kanal/domain/kanal_models.dart';
import 'package:anyware/features/kanal/presentation/providers.dart';
import 'package:anyware/features/settings/presentation/providers.dart';
import 'package:anyware/i18n/app_localizations.dart';
import 'package:anyware/ui/ui_kit.dart';

/// "Bilgisayarı kullan": this phone as a LifeOS computer's touchpad,
/// keyboard and media remote, over its channel.
class RemoteScreen extends ConsumerStatefulWidget {
  const RemoteScreen({super.key, required this.computerId});

  final String computerId;

  @override
  ConsumerState<RemoteScreen> createState() => _RemoteScreenState();
}

class _RemoteScreenState extends ConsumerState<RemoteScreen> {
  final TextEditingController _typing = TextEditingController();
  String _typed = '';
  StreamSubscription<KanalError>? _errors;
  late final KanalHub _hub = ref.read(kanalHubProvider);

  String get _locale => ref.read(settingsProvider).locale;

  @override
  void initState() {
    super.initState();
    _errors = _hub.errors.listen((e) {
      if (!mounted || e.computerId != widget.computerId) return;
      final text = e.message.isNotEmpty ? e.message : AppLocalizations.get('kanalRequestFailed', _locale);
      ScaffoldMessenger.of(context)
        ..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(text)));
    });
    // what plays now (the first girdi/medya may make the computer ask its
    // user once)
    _send(KanalMessage.medya(MedyaAction.durum));
  }

  @override
  void dispose() {
    unawaited(_errors?.cancel());
    _typing.dispose();
    super.dispose();
  }

  bool _send(Map<String, dynamic> message) => _hub.send(widget.computerId, message);

  void _onTyped(String value) {
    for (final m in textChange(_typed, value)) {
      _send(m);
    }
    _typed = value;
  }

  void _key(String key) {
    _send(KanalMessage.tus(key));
    if (key == 'Enter') {
      _typing.clear();
      _typed = '';
    }
  }

  Future<void> _sendClipboard() async {
    final messenger = ScaffoldMessenger.of(context);
    final sent = await _hub.sendClipboard(widget.computerId);
    final key = sent == null ? 'kanalClipboardEmpty' : (sent ? 'kanalClipboardSent' : 'kanalNotConnectedShort');
    messenger
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(AppLocalizations.get(key, _locale))));
  }

  @override
  Widget build(BuildContext context) {
    final locale = ref.watch(settingsProvider).locale;
    final hub = ref.watch(kanalHubProvider);
    final computer = hub.computer(widget.computerId);
    final ui = Ui.of(context);
    String t(String key, [Map<String, String>? args]) =>
        args == null ? AppLocalizations.get(key, locale) : AppLocalizations.format(key, locale, args);
    final name = computer?.name ?? '';
    final connected = computer?.connected ?? false;
    final media = computer?.media ?? const MediaStatus();

    Widget keyButton(String key, {String? label, IconData? icon}) => Padding(
          padding: const EdgeInsets.all(3),
          child: OutlinedButton(
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(48, 40),
              padding: const EdgeInsets.symmetric(horizontal: 10),
            ),
            onPressed: connected ? () => _key(key) : null,
            child: icon != null ? Icon(icon, size: 18) : Text(label ?? key),
          ),
        );

    Widget mediaButton(String action, IconData icon, String tooltip) => IconButton(
          icon: Icon(icon),
          tooltip: tooltip,
          onPressed: connected ? () => _send(KanalMessage.medya(action)) : null,
        );

    return Scaffold(
      backgroundColor: ui.bg,
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 760),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                PageHeader(
                  title: name.isEmpty ? t('kanalUseComputer') : name,
                  leading: IconButton(
                    icon: const Icon(Icons.arrow_back_rounded),
                    tooltip: MaterialLocalizations.of(context).backButtonTooltip,
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                  actions: [
                    IconButton(
                      icon: const Icon(Icons.content_paste_go_rounded),
                      tooltip: t('kanalSendClipboard'),
                      onPressed: connected ? _sendClipboard : null,
                    ),
                  ],
                ),
                if (!connected)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                    child: Text(t('kanalNotConnected', {'name': name}), style: TextStyle(color: ui.warning)),
                  ),
                // touchpad
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Touchpad(
                      enabled: connected,
                      onMessage: _send,
                      hint: t('kanalTouchpadHint'),
                    ),
                  ),
                ),
                // keyboard
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
                  child: TextField(
                    controller: _typing,
                    enabled: connected,
                    autocorrect: false,
                    enableSuggestions: false,
                    textInputAction: TextInputAction.send,
                    decoration: InputDecoration(
                      prefixIcon: const Icon(Icons.keyboard_outlined),
                      hintText: t('kanalKeyboardHint'),
                      isDense: true,
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                    onChanged: _onTyped,
                    onSubmitted: (_) => _key('Enter'),
                  ),
                ),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(horizontal: 13),
                  child: Row(children: [
                    keyButton('Escape', label: 'Esc'),
                    keyButton('Tab', label: 'Tab'),
                    keyButton('BackSpace', icon: Icons.backspace_outlined),
                    keyButton('Enter', icon: Icons.keyboard_return_rounded),
                    keyButton('Left', icon: Icons.arrow_back_rounded),
                    keyButton('Up', icon: Icons.arrow_upward_rounded),
                    keyButton('Down', icon: Icons.arrow_downward_rounded),
                    keyButton('Right', icon: Icons.arrow_forward_rounded),
                  ]),
                ),
                // media
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
                  child: Panel(
                    margin: EdgeInsets.zero,
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    children: [
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 16),
                        child: Row(children: [
                          Icon(
                            media.playing ? Icons.graphic_eq_rounded : Icons.music_note_outlined,
                            color: ui.accentText,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  media.title.isNotEmpty ? media.title : t('kanalNothingPlaying'),
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w500),
                                ),
                                if (media.artist.isNotEmpty)
                                  Text(media.artist,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 12, color: ui.muted)),
                              ],
                            ),
                          ),
                        ]),
                      ),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                        children: [
                          mediaButton(MedyaAction.sesAzalt, Icons.volume_down_rounded, t('kanalVolumeDown')),
                          mediaButton(MedyaAction.onceki, Icons.skip_previous_rounded, t('kanalMediaPrevious')),
                          mediaButton(
                            MedyaAction.oynatDuraklat,
                            media.playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                            t('kanalMediaPlayPause'),
                          ),
                          mediaButton(MedyaAction.sonraki, Icons.skip_next_rounded, t('kanalMediaNext')),
                          mediaButton(MedyaAction.sesArtir, Icons.volume_up_rounded, t('kanalVolumeUp')),
                          mediaButton(MedyaAction.sessiz, Icons.volume_off_rounded, t('kanalMute')),
                        ],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The touchpad surface: raw pointer events through [TouchpadMapper].
class Touchpad extends StatefulWidget {
  const Touchpad({super.key, required this.onMessage, this.enabled = true, this.hint = ''});

  final bool Function(Map<String, dynamic> message) onMessage;
  final bool enabled;
  final String hint;

  @override
  State<Touchpad> createState() => _TouchpadState();
}

class _TouchpadState extends State<Touchpad> {
  final TouchpadMapper _mapper = TouchpadMapper();
  final Stopwatch _clock = Stopwatch()..start();
  final Map<int, Duration> _lastMove = {};
  Timer? _longPress;
  Timer? _trailing;

  Duration get _now => _clock.elapsed;

  void _emit(List<Map<String, dynamic>> messages) {
    for (final m in messages) {
      widget.onMessage(m);
    }
  }

  @override
  void dispose() {
    _longPress?.cancel();
    _trailing?.cancel();
    super.dispose();
  }

  void _down(PointerDownEvent e) {
    if (!widget.enabled) return;
    _lastMove[e.pointer] = _now;
    _emit(_mapper.down(e.pointer, e.localPosition, _now));
    _longPress?.cancel();
    if (_mapper.longPressPending) {
      _longPress = Timer(_mapper.longPress, () {
        final out = _mapper.onLongPress();
        if (out.isNotEmpty) unawaited(HapticFeedback.selectionClick());
        _emit(out);
      });
    }
  }

  void _move(PointerMoveEvent e) {
    if (!widget.enabled) return;
    final now = _now;
    final since = now - (_lastMove[e.pointer] ?? now);
    _lastMove[e.pointer] = now;
    _emit(_mapper.move(e.pointer, e.localPosition, now, delta: since));
    if (!_mapper.longPressPending) _longPress?.cancel();
    // what is gathered but not sent yet goes when the interval has passed
    _trailing?.cancel();
    _trailing = Timer(_mapper.interval, () {
      final m = _mapper.flush(_now);
      if (m != null) widget.onMessage(m);
    });
  }

  void _up(PointerUpEvent e) {
    _lastMove.remove(e.pointer);
    _longPress?.cancel();
    _emit(_mapper.up(e.pointer, e.localPosition, _now));
  }

  void _cancel(PointerCancelEvent e) {
    _lastMove.remove(e.pointer);
    _longPress?.cancel();
    _emit(_mapper.cancel(e.pointer));
  }

  @override
  Widget build(BuildContext context) {
    final ui = Ui.of(context);
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: _down,
      onPointerMove: _move,
      onPointerUp: _up,
      onPointerCancel: _cancel,
      child: RawGestureDetector(
        // claims the touches so no scroll view above takes them
        gestures: <Type, GestureRecognizerFactory>{
          EagerGestureRecognizer: GestureRecognizerFactoryWithHandlers<EagerGestureRecognizer>(
            EagerGestureRecognizer.new,
            (_) {},
          ),
        },
        child: Container(
          decoration: BoxDecoration(
            color: ui.surfaceSunk,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: ui.border),
          ),
          alignment: Alignment.center,
          padding: const EdgeInsets.all(24),
          child: Text(
            widget.hint,
            textAlign: TextAlign.center,
            style: TextStyle(fontSize: 12, color: ui.muted.withValues(alpha: widget.enabled ? 0.8 : 0.4)),
          ),
        ),
      ),
    );
  }
}
