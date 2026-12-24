import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
// The only file that knows which terminal library is in use.
import 'package:xterm_plus/xterm_plus.dart';

import '../core/i18n.dart';
import '../core/terminal_link.dart';
import 'common.dart';
import 'glass.dart';
import 'icons.dart';

enum TermKey { escape, tab, backtab, enter, up, down, left, right }

/// What buttons outside the terminal can do to it.
class TermControl extends ChangeNotifier {
  Terminal? _terminal;
  final _selection = TerminalController();
  final focus = FocusNode();

  /// Held for the next key only, for keyboards without these keys.
  var ctrl = false, alt = false;

  void toggleCtrl() {
    ctrl = !ctrl;
    notifyListeners();
  }

  void toggleAlt() {
    alt = !alt;
    notifyListeners();
  }

  void press(TermKey key) {
    final code = switch (key) {
      TermKey.escape => TerminalKey.escape,
      TermKey.tab || TermKey.backtab => TerminalKey.tab,
      TermKey.enter => TerminalKey.enter,
      TermKey.up => TerminalKey.arrowUp,
      TermKey.down => TerminalKey.arrowDown,
      TermKey.left => TerminalKey.arrowLeft,
      TermKey.right => TerminalKey.arrowRight,
    };
    final (withCtrl, withAlt) = (ctrl, alt);
    _release();
    _terminal?.keyInput(code, shift: key == TermKey.backtab, ctrl: withCtrl, alt: withAlt);
  }

  void type(String text) => _terminal?.textInput(text);

  void paste(String text) => _terminal?.paste(text);

  /// Pastes a message and presses Enter once the program has taken it in.
  Future<void> submit(String text) async {
    _terminal?.paste(text);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    _terminal?.keyInput(TerminalKey.enter);
  }

  /// Returns false when nothing is selected.
  bool copy() {
    final selection = _selection.selection;
    if (selection == null || _terminal == null) return false;
    Clipboard.setData(ClipboardData(text: _terminal!.buffer.getText(selection)));
    _selection.clearSelection();
    return true;
  }

  void _release() {
    if (!ctrl && !alt) return;
    ctrl = alt = false;
    notifyListeners();
  }

  /// Applies the held keys to text from a soft keyboard.
  String _held(String text) {
    if (text.length == 1 && (ctrl || alt)) {
      if (ctrl) {
        final code = text.toUpperCase().codeUnitAt(0);
        if (code >= 0x40 && code < 0x60) text = String.fromCharCode(code - 0x40);
        if (code == 0x20) text = '\x00';
      }
      if (alt) text = '\x1b$text';
      // Not during the keyboard callback that led here.
      scheduleMicrotask(_release);
    }
    return text;
  }

  @override
  void dispose() {
    _selection.dispose();
    focus.dispose();
    super.dispose();
  }
}

class TermView extends StatefulWidget {
  const TermView(this.link, this.control, {super.key, this.fontSize = 13, this.autofocus = false});

  final TerminalLink link;
  final TermControl control;
  final double fontSize;
  final bool autofocus;

  @override
  State<TermView> createState() => _TermViewState();
}

class _TermViewState extends State<TermView> {
  static final _phone = Platform.isAndroid;
  late final Terminal _terminal;
  AppLifecycleListener? _life;

  static const _theme = TerminalTheme(
      cursor: Color(0xfff6f3f0),
      selection: Color(0x669b78ff),
      selectionCursor: Color(0xffccb3ff),
      foreground: Color(0xfff6f3f0),
      // Not painted (see backgroundOpacity), but reversed text is drawn in this colour.
      background: Color(0xff1b1b1c),
      black: Color(0xff2a2a2d),
      red: Color(0xffff8f7a),
      green: Color(0xff8fd9b2),
      yellow: Color(0xffffc46b),
      blue: Color(0xff74b4f5),
      magenta: Color(0xffe08fc2),
      cyan: Color(0xff7ad3d8),
      white: Color(0xffd9d6d2),
      brightBlack: Color(0xff8c8a88),
      brightRed: Color(0xffffb9ab),
      brightGreen: Color(0xffb5ecd0),
      brightYellow: Color(0xffffdc9e),
      brightBlue: Color(0xffa6cffa),
      brightMagenta: Color(0xfff0b8dc),
      brightCyan: Color(0xffa9e6e9),
      brightWhite: Color(0xffffffff),
      searchHitBackground: Color(0xff7a4a12),
      searchHitBackgroundCurrent: Color(0xffff8a2a),
      searchHitForeground: Color(0xffffffff));

  @override
  void initState() {
    super.initState();
    _terminal = Terminal(
        maxLines: 5000,
        onOutput: (text) => widget.link.send(widget.control._held(text)),
        onResize: (cols, rows, _, _) => widget.link.resize(cols, rows),
        onPrivateOSC: _copied);
    // A window that starts behind another one takes no keys until the terminal is focused again.
    if (!_phone && widget.autofocus) _life = AppLifecycleListener(onResume: widget.control.focus.requestFocus);
    widget.control._terminal = _terminal;
    widget.link.onText = _terminal.write;
  }

  /// OSC 52: tmux and Claude Code copy this way. A query ('?') is never answered,
  /// since any printed file could ask for the clipboard.
  void _copied(String code, List<String> args) {
    if (code != '52' || args.length < 2 || args[1] == '?') return;
    try {
      Clipboard.setData(ClipboardData(text: utf8.decode(base64.decode(args[1]))));
    } on FormatException {
      return;
    }
  }

  @override
  void dispose() {
    _life?.dispose();
    if (widget.control._terminal == _terminal) widget.control._terminal = null;
    widget.link.onText = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Stack(fit: StackFit.expand, children: [
        Directionality(textDirection: TextDirection.ltr, child: TerminalView(_terminal,
            controller: widget.control._selection,
            focusNode: widget.control.focus,
            autofocus: widget.autofocus,
            theme: _theme,
            backgroundOpacity: 0,
            padding: const EdgeInsets.all(4),
            deleteDetection: _phone,
            keyboardType: _phone ? TextInputType.text : TextInputType.emailAddress,
            textStyle: TerminalStyle(
                fontSize: widget.fontSize,
                fontFamily: 'JetBrainsMono',
                fontFamilyFallback: const ['Symbols', 'Cascadia Mono', 'monospace', 'Segoe UI Symbol', 'Segoe UI Emoji']))),
        ValueListenableBuilder(
            valueListenable: widget.link.state,
            builder: (context, state, _) => switch (state) {
                  LinkState.open => const SizedBox.shrink(),
                  LinkState.connecting => const Busy(),
                  LinkState.locked => _cover(Note(tr('Terminal is locked.'),
                      icon: Ico.lock,
                      action: tr('Unlock'),
                      onTap: () => attempt(context, widget.link.unlock))),
                  LinkState.lost => _strip(tr('Disconnected. Reconnecting…')),
                  LinkState.ended => _cover(Note(tr('This session has ended.'), icon: Ico.terminal)),
                  LinkState.replaced => _cover(Note(tr('Another device opened this terminal session.'),
                      icon: Ico.terminal, action: tr('Reconnect'), onTap: widget.link.retryNow)),
                }),
      ]);

  Widget _cover(Widget child) => ColoredBox(color: const Color(0xcc141415), child: child);

  Widget _strip(String text) => Align(
      alignment: AlignmentDirectional.topEnd,
      child: Tap(
          onTap: widget.link.retryNow,
          child: Container(
              margin: const EdgeInsets.all(8),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 7),
              decoration: BoxDecoration(color: const Color(0xf0303034), borderRadius: BorderRadius.circular(18)),
              child: Text(text, style: small))));
}
