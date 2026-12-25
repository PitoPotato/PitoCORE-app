import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/page_work.dart';
import 'glass.dart';
import 'icons.dart';

bool get onPhone => defaultTargetPlatform == TargetPlatform.android;

bool wide(BuildContext context) => MediaQuery.sizeOf(context).width >= 900;

void say(BuildContext context, String text) {
  ScaffoldMessenger.of(context)
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(
        content: Text(text, style: const TextStyle(color: Colors.white, fontFamily: 'BeVietnamPro')),
        behavior: SnackBarBehavior.floating,
        margin: EdgeInsets.fromLTRB(20, 0, 20, wide(context) ? 20 : 96),
        backgroundColor: const Color(0xf0303034),
        shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(18), side: const BorderSide(color: Color(0x33ffffff)))));
}

/// Runs an action and tells the person when it fails. Backing out of the fingerprint prompt is not a failure.
Future<bool> attempt(BuildContext context, Future<void> Function() work) async {
  try {
    await work();
    return true;
  } on Exception catch (error) {
    if (context.mounted && !(error is ApiError && error.code == 'cancelled')) {
      say(context, error is ApiError ? '$error' : tr('Error: {message}', {'message': error}));
    }
    return false;
  }
}

/// A page of the phone layout: a title, an optional button and a scrolling body.
class Screen extends StatelessWidget {
  const Screen(
      {super.key,
      required this.title,
      this.detail,
      this.actions = const [],
      this.onBack,
      this.children = const [],
      this.body,
      this.onRefresh,
      this.narrow = false});

  final String title;
  final String? detail;
  final List<Widget> actions;
  final VoidCallback? onBack;
  final List<Widget> children;

  /// Fills the rest of the screen instead of [children].
  final Widget? body;
  final Future<void> Function()? onRefresh;

  /// Keeps lists of a single column readable on a wide window.
  final bool narrow;

  @override
  Widget build(BuildContext context) {
    final side = wide(context) ? 0.0 : 20.0;
    final header = Padding(
        padding: EdgeInsets.fromLTRB(side, wide(context) ? 0 : 12, side, 14),
        child: Row(children: [
          if (onBack != null) ...[
            Round(Ico.back, label: tr('Back'), onTap: onBack),
            const SizedBox(width: 12),
          ],
          Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: onBack == null ? 26 : 19, fontWeight: FontWeight.w600, height: 1.25)),
            if (detail != null) Text(detail!, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
          ])),
          for (final action in actions) ...[const SizedBox(width: 10), action],
        ]));
    if (body != null) return Column(children: [header, Expanded(child: body!)]);
    Widget list = ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: EdgeInsets.fromLTRB(side, 0, side, wide(context) ? 20 : 112),
        children: [
          for (final (i, child) in children.indexed) ...[Appear(i, child: child), SizedBox(height: Look.space(context, 14, 9))],
        ]);
    if (onRefresh != null) {
      list = RefreshIndicator(onRefresh: onRefresh!, color: Look.hueOf(context).ink, backgroundColor: Look.hueOf(context).light, child: list);
    }
    final page = Column(children: [header, Expanded(child: list)]);
    return narrow && wide(context)
        ? Align(alignment: AlignmentDirectional.topStart, child: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 760), child: page))
        : page;
  }
}

/// A pane that is only a rule keeps its words in line with the title of the page.
EdgeInsets _inner(BuildContext context, double space, bool framed) =>
    Look.styleOf(context).flat && !framed
        ? EdgeInsets.fromLTRB(0, Look.space(context, space, space - 4), 0, Look.space(context, 8, 4))
        : EdgeInsets.all(Look.space(context, space, space - 4));

/// A titled pane of the desktop layout.
class Panel extends StatelessWidget {
  const Panel({super.key, required this.title, this.detail, this.end, required this.child, this.dark = false, this.edge, this.hue});

  final Hue? hue;

  final String title;
  final String? detail;
  final Widget? end;
  final Widget child;
  final bool dark;
  final Color? edge;

  @override
  Widget build(BuildContext context) => Tinted(hue, child: _pane(context));

  Widget _pane(BuildContext context) => Glass(
      pane: true,
      dark: dark,
      edge: edge,
      padding: _inner(context, 18, dark || edge != null),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 44),
            child: Row(children: [
              Expanded(
                  child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                    Text(title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w600, height: 1.3)),
                    if (detail != null) Text(detail!, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
                  ])),
              if (end != null) ...[const SizedBox(width: 12), end!],
            ])),
        const SizedBox(height: 10),
        Expanded(child: child),
      ]));
}

class Block extends StatelessWidget {
  const Block({super.key, this.title, this.end, required this.children, this.edge, this.hue});

  final Hue? hue;

  final String? title;
  final Widget? end;
  final List<Widget> children;
  final Color? edge;

  @override
  Widget build(BuildContext context) => Tinted(hue, child: _pane(context));

  Widget _pane(BuildContext context) => Glass(
      radius: 26,
      pane: true,
      edge: edge,
      padding: _inner(context, 14, edge != null),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (title != null)
          Padding(
              padding: const EdgeInsets.fromLTRB(3, 0, 3, 8),
              child: Row(children: [Expanded(child: Text(title!, style: heading)), ?end])),
        ...children,
      ]));
}

/// A list of rows with a thin rule between them.
List<Widget> ruled(Iterable<Widget> rows) {
  final result = <Widget>[];
  for (final row in rows) {
    if (result.isNotEmpty) result.add(const Rule());
    result.add(row);
  }
  return result;
}

class Note extends StatelessWidget {
  const Note(this.text, {super.key, this.icon, this.action, this.onTap});

  final String text;
  final Ico? icon;
  final String? action;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Center(
      // A short pane scrolls it.
      child: SingleChildScrollView(
          primary: false,
          padding: const EdgeInsets.all(18),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            if (icon != null) ...[Icn(icon!, size: 28, color: Look.hueOf(context).light), const SizedBox(height: 10)],
            Text(text, textAlign: TextAlign.center, style: const TextStyle(color: Tint.muted)),
            if (action != null) ...[const SizedBox(height: 14), Act(action!, onTap: onTap, primary: true)],
          ])));
}

class Busy extends StatelessWidget {
  const Busy({super.key});

  @override
  Widget build(BuildContext context) {
    Localizations.maybeLocaleOf(context);
    return Center(
      child: Padding(
          padding: const EdgeInsets.all(24),
          child: SizedBox.square(
              dimension: 26,
              child: CircularProgressIndicator(strokeWidth: 2.5, color: Look.hueOf(context).light, semanticsLabel: tr('Loading')))));
  }
}

/// Loads something from the server and keeps the last good answer on screen while it refreshes.
/// Give it a key made of whatever the request depends on.
class Load<T> extends StatefulWidget {
  const Load({super.key, required this.api, required this.from, required this.builder, this.every, this.ask = true,
    this.whileHidden = false});

  final Api api;
  final Future<T> Function(bool ask) from;
  final Widget Function(BuildContext context, T data, Future<void> Function() reload) builder;
  final Duration? every;
  final bool ask;
  final bool whileHidden;

  @override
  State<Load<T>> createState() => _LoadState<T>();
}

class _LoadState<T> extends State<Load<T>> {
  T? _data;
  ApiError? _error;
  late final PageWork _work;
  var _busy = false, _first = true, _refreshOnShow = false;

  @override
  void initState() {
    super.initState();
    widget.api.unlocked.addListener(_access);
    _work = PageWork(widget.whileHidden ? null : Scope.pageVisibilityOf(context), every: widget.every,
        resume: () {
          if (_busy) {
            _refreshOnShow = true;
          } else {
            _fetch(_first && widget.ask);
            _first = false;
          }
        }, tick: () => _fetch(false));
    _work.start();
  }

  void _access() {
    if (widget.api.unlocked.value && _error != null) _fetch(false);
  }

  Future<void> _fetch(bool ask) async {
    if (_busy || !_work.visible) return;
    _busy = true;
    try {
      final data = await widget.from(ask);
      if (mounted) {
        setState(() {
          _data = data;
          _error = null;
        });
      }
    } on ApiError catch (error) {
      if (mounted) setState(() => _error = error);
    } finally {
      _busy = false;
      if (_refreshOnShow) {
        _refreshOnShow = false;
        unawaited(_fetch(false));
      }
    }
  }

  @override
  void dispose() {
    _work.dispose();
    widget.api.unlocked.removeListener(_access);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final data = _data, error = _error;
    if (data != null) return widget.builder(context, data, () => _fetch(true));
    if (error == null) return const Busy();
    return switch (error.code) {
      'locked' || 'cancelled' =>
        Note(tr('Unlock to view this section.'), icon: Ico.lock, action: tr('Unlock'), onTap: () => _fetch(true)),
      'not_permitted' => Note('$error', icon: Ico.lock),
      _ => Note('$error', icon: Ico.warning, action: tr('Try again'), onTap: () => _fetch(true)),
    };
  }
}

/// Asks to unlock once, then stays open so that nothing half-typed is lost when the server locks again.
class Gate extends StatefulWidget {
  const Gate({super.key, required this.api, required this.permission, required this.builder, this.ask = true});

  final Api api;
  final String permission;
  final WidgetBuilder builder;
  final bool ask;

  @override
  State<Gate> createState() => _GateState();
}

class _GateState extends State<Gate> {
  late var _open = widget.api.unlocked.value;
  var _waiting = false;
  ApiError? _error;

  @override
  void initState() {
    super.initState();
    widget.api.unlocked.addListener(_changed);
    widget.api.permissions.addListener(_changed);
    if (!_open && widget.ask) _unlock();
  }

  void _changed() {
    if (mounted) setState(() => _open |= widget.api.unlocked.value);
  }

  Future<void> _unlock() async {
    _waiting = true;
    _error = null;
    try {
      await widget.api.signedIn();
      if (widget.api.can(widget.permission)) await widget.api.unlock();
    } on ApiError catch (error) {
      _error = error;
    }
    _waiting = false;
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    widget.api.unlocked.removeListener(_changed);
    widget.api.permissions.removeListener(_changed);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.api.permissions.value != null && !widget.api.can(widget.permission)) {
      return Note(tr('This device doesn\'t have this permission.\nOn a Windows PC, open PitoCORE and select "Pair a new machine" › "Let a phone control this PC". On a Linux server, pair again.'),
          icon: Ico.lock, action: tr('Try again'), onTap: () => attempt(context, widget.api.signIn));
    }
    if (_open) return widget.builder(context);
    if (_waiting) return const Busy();
    final error = _error;
    return Note(error == null || error.code == 'cancelled' ? tr('Unlock to view this section.') : '$error',
        icon: Ico.lock,
        action: tr('Unlock'),
        onTap: () {
          _unlock();
          setState(() {});
        });
  }
}

/// A bottom sheet on a phone and a centred dialog on a wide window.
Widget _sheet(BuildContext context, String title, WidgetBuilder builder) => Glass(
      blur: true,
      radius: 28,
      padding: const EdgeInsets.fromLTRB(18, 18, 18, 18),
      child: Material(
          type: MaterialType.transparency,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              Expanded(child: Text(title, maxLines: 2, overflow: TextOverflow.ellipsis, style: heading)),
              const SizedBox(width: 8),
              Round(Ico.close, label: tr('Close'), size: 40, onTap: () => Navigator.pop(context)),
            ]),
            const SizedBox(height: 12),
            Flexible(child: SingleChildScrollView(child: builder(context))),
          ])));

Future<T?> sheet<T>(BuildContext context, {required String title, required WidgetBuilder builder, double width = 460}) {
  // A sheet lives outside the page that opened it but keeps its colour.
  final hue = Look.hueOf(context);
  Widget content(BuildContext context) => Tinted(hue, child: Builder(builder: (context) => _sheet(context, title, builder)));
  if (wide(context)) {
    return showDialog<T>(
        context: context,
        barrierColor: const Color(0x80000000),
        builder: (context) => Center(
            child: Padding(
                padding: const EdgeInsets.all(32),
                child: ConstrainedBox(constraints: BoxConstraints(maxWidth: width), child: content(context)))));
  }
  return showModalBottomSheet<T>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.transparent,
      barrierColor: const Color(0x80000000),
      builder: (context) => Padding(
          padding: EdgeInsets.fromLTRB(
              12, 12, 12, 12 + MediaQuery.viewInsetsOf(context).bottom + MediaQuery.viewPaddingOf(context).bottom),
          child: content(context)));
}

typedef Choice<T> = (T value, String text, Ico icon);

Future<T?> choose<T>(BuildContext context, String title, List<Choice<T>> choices, {String? note}) => sheet<T>(context,
    title: title,
    builder: (context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (final (value, text, icon) in choices)
            Item(icon: icon, title: text, onTap: () => Navigator.pop(context, value)),
          if (note != null) Padding(padding: const EdgeInsets.fromLTRB(10, 10, 10, 4), child: Text(note, style: small)),
        ]));

Future<bool> confirm(BuildContext context, String title, String text, String action) async =>
    await sheet<bool>(context,
        title: title,
        builder: (context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(text, style: const TextStyle(color: Tint.muted)),
              const SizedBox(height: 16),
              Row(children: [
                Expanded(child: Act(tr('Never mind'), onTap: () => Navigator.pop(context, false))),
                const SizedBox(width: 10),
                Expanded(child: Act(action, primary: true, onTap: () => Navigator.pop(context, true))),
              ]),
            ])) ??
    false;

/// Asks for one line of text. With [exact], only that very text is accepted.
Future<String?> askText(BuildContext context, String title,
        {String? note, String? hint, String initial = '', String action = 'Xong', String? exact, RegExp? allow}) =>
    sheet<String>(context,
        title: title,
        builder: (context) =>
            _Ask(note: note, hint: hint, initial: initial, action: action, exact: exact, allow: allow));

class _Ask extends StatefulWidget {
  const _Ask({this.note, this.hint, required this.initial, required this.action, this.exact, this.allow});

  final String? note;
  final String? hint;
  final String initial;
  final String action;
  final String? exact;
  final RegExp? allow;

  @override
  State<_Ask> createState() => _AskState();
}

class _AskState extends State<_Ask> {
  late final _text = TextEditingController(text: widget.initial);

  bool get _ready =>
      widget.exact != null ? _text.text == widget.exact : _text.text.trim().isNotEmpty && (widget.allow?.hasMatch(_text.text) ?? true);

  void _done() {
    if (_ready) Navigator.pop(context, widget.exact ?? _text.text.trim());
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (widget.note != null) ...[
          Text(widget.note!, style: const TextStyle(color: Tint.muted)),
          const SizedBox(height: 14),
        ],
        Field(_text, hint: widget.exact ?? widget.hint, autofocus: true, onSubmit: (_) => _done(), onChange: (_) => setState(() {})),
        const SizedBox(height: 14),
        Act(widget.action, primary: true, onTap: _ready ? _done : null),
      ]);
}
