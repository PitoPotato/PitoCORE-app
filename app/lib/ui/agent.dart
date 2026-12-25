import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/page_work.dart';
import 'common.dart';
import 'glass.dart';
import 'icons.dart';
import 'readings.dart';
import 'words.dart';

/// The flat, quiet look of the Claude and Codex pages.
enum Agent {
  claude('Claude', Ico.spark, Hue.orange, Color(0xff262624), Color(0xff30302e), Color(0xffb85a3a), Colors.white,
      [Color(0xffc9623f), Color(0xff7c3a26)]),
  codex('Codex', Ico.code, Hue.slate, Color(0xff181818), Color(0xff232323), Colors.white, Color(0xff111111),
      [Color(0xff33343a), Color(0xff131316)]);

  const Agent(this.title, this.icon, this.hue, this.room, this.card, this.fill, this.ink, this.face);

  final String title;
  final Ico icon;

  /// For the shared parts, such as sheets and fields.
  final Hue hue;
  final Color room, card, fill, ink;
  final List<Color> face;

  static Agent of(Object? name) => name == 'claude' ? claude : codex;
}

const _rim = Color(0x1fffffff);

/// The surface of an agent's page. A phone already shows its colour up to the edges.
class Room extends StatelessWidget {
  const Room(this.agent, {super.key, required this.child});

  final Agent agent;
  final Widget child;

  @override
  Widget build(BuildContext context) => Tinted(
      agent.hue,
      child: !wide(context)
          ? child
          : Container(
              foregroundDecoration: BoxDecoration(borderRadius: BorderRadius.circular(22), border: Border.all(color: _rim)),
              decoration: BoxDecoration(color: agent.room, borderRadius: BorderRadius.circular(22)),
              clipBehavior: Clip.antiAlias,
              child: child));
}

/// The line on top of a page or a column.
class RoomBar extends StatelessWidget {
  const RoomBar(this.title, {super.key, this.detail, this.onBack, this.actions = const []});

  final String title;
  final String? detail;
  final VoidCallback? onBack;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => Padding(
      padding: EdgeInsetsDirectional.fromSTEB(onBack == null ? 20 : 6, 8, 6, 6),
      child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 46),
          child: Row(children: [
            if (onBack != null) ...[Quiet(Ico.back, label: tr('Back'), onTap: onBack), const SizedBox(width: 2)],
            Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: heading),
              if (detail != null) Text(detail!, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
            ])),
            ...actions,
          ])));
}

/// An icon to press, without a surface.
class Quiet extends StatelessWidget {
  const Quiet(this.icon, {super.key, required this.label, required this.onTap, this.size = 20});

  final Ico icon;
  final String label;
  final VoidCallback? onTap;
  final double size;

  @override
  Widget build(BuildContext context) => Tap(
      onTap: onTap, label: label, radius: 22, child: SizedBox.square(dimension: 44, child: Center(child: Icn(icon, size: size))));
}

/// A flat button with words. Without [agent] it stays in the background.
class Flat extends StatelessWidget {
  const Flat(this.text, {super.key, this.icon, this.after, required this.onTap, this.agent, this.height = 46, this.style, this.tint});

  final String text;
  final Ico? icon, after;
  final VoidCallback? onTap;
  final Agent? agent;
  final double height;
  final TextStyle? style;
  final Color? tint;

  @override
  Widget build(BuildContext context) => Tap(
      onTap: onTap,
      radius: height / 2,
      child: Container(
          height: height,
          padding: EdgeInsets.symmetric(horizontal: height < 40 ? 10 : 16),
          decoration: BoxDecoration(color: tint ?? agent?.fill ?? const Color(0x1affffff), borderRadius: BorderRadius.circular(height / 2)),
          child: DefaultTextStyle.merge(
              style: (style ?? strong).copyWith(color: agent?.ink),
              child: Row(mainAxisSize: MainAxisSize.min, mainAxisAlignment: MainAxisAlignment.center, spacing: 7, children: [
                if (icon != null) Icn(icon!, size: 18),
                Flexible(child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis)),
                if (after != null) Icn(after!, size: 16),
              ]))));
}

/// The square with the sign of an agent.
class AgentMark extends StatelessWidget {
  const AgentMark(this.agent, {super.key, this.size = 56});

  final Agent agent;
  final double size;

  @override
  Widget build(BuildContext context) => Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
          color: agent == Agent.codex ? Colors.white : const Color(0x2effffff), borderRadius: BorderRadius.circular(size * .32)),
      child: Icn(agent.icon, size: size * .54, color: agent.ink));
}

/// Asks for a few answers now and then. What fails keeps its last answer, or stays null.
class Quietly extends StatefulWidget {
  const Quietly(this.api, this.paths, {super.key, required this.builder});

  final Api api;
  final List<String> paths;
  final Widget Function(BuildContext context, List<Json?> answers) builder;

  @override
  State<Quietly> createState() => _QuietlyState();
}

class _QuietlyState extends State<Quietly> {
  final _answers = <String, Json>{};
  late final PageWork _work;
  var _first = true;

  @override
  void initState() {
    super.initState();
    _work = PageWork(Scope.pageVisibilityOf(context), every: const Duration(minutes: 1), tick: _ask, resume: () {
      _ask();
      if (!_first) return;
      _first = false;
      // The first quota answer may arrive a few seconds after the core is asked.
      _work.after(const Duration(seconds: 5), () {
        _ask();
        _work.after(const Duration(seconds: 10), _ask);
      });
    });
    _work.start();
  }

  void _ask() {
    for (final path in widget.paths) {
      _one(path);
    }
  }

  Future<void> _one(String path) async {
    try {
      final answer = await widget.api.get(path, ask: false);
      if (mounted) setState(() => _answers[path] = answer);
    } on ApiError {
      // The page works without it.
    }
  }

  @override
  void dispose() {
    _work.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context, [for (final path in widget.paths) _answers[path]]);
}

String quotaWindow(String name) => switch (name) {
      'five_hour' => tr('5 hours'),
      'seven_day' => tr('Week'),
      'monthly' => tr('Month'),
      _ when name.endsWith('_minutes') => span((int.tryParse(name.split('_').first) ?? 0) * 60),
      _ => name.replaceAll('_', ' '),
    };

/// The mark at the end of a row that opens and closes.
class Fold extends StatelessWidget {
  const Fold(this.open, {super.key});
  final bool open;

  @override
  Widget build(BuildContext context) => RotatedBox(
        quarterTurns: !open ? 0 : (Directionality.of(context) == TextDirection.rtl ? 3 : 1),
        child: const Icn(Ico.next, size: 14, color: Tint.muted),
      );
}

/// How much of a plan is left, one bar for each of its windows.
class Quota extends StatelessWidget {
  const Quota(this.usage, {super.key, this.hue, this.cells = false});

  final Json? usage;

  /// Small cells instead of a bar.
  final bool cells;

  /// White on the coloured card of the agent itself.
  final Hue? hue;

  static String reset(num at) {
    final time = fromSeconds(at), now = DateTime.now();
    return tr('Resets {date}', {
      'date': time.year == now.year && time.month == now.month && time.day == now.day ? clock(time) : dayMonth(time),
    });
  }

  @override
  Widget build(BuildContext context) {
    final windows = (usage?['windows'] as Json? ?? const {}).cast<String, dynamic>();
    const faint = Color(0xc7ffffff);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 12, children: [
      if (windows.isEmpty) Text(tr('No usage data yet'), style: small.copyWith(color: faint)),
      for (final MapEntry(:key, :value) in windows.entries)
        if (value case {'used_percent': final num used})
          Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 6, children: [
            Row(spacing: 8, children: [
              Expanded(
                  child: Text.rich(
                      TextSpan(children: [
                        TextSpan(text: quotaWindow(key)),
                        if (value['resets_at'] case final num reset)
                          TextSpan(text: '  ${Quota.reset(reset)}', style: const TextStyle(fontSize: 12.5, color: faint)),
                      ]),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 14, height: 1.35))),
              Text(tr('{n}% left', {'n': (100 - used).clamp(0, 100).round()}),
                  style: const TextStyle(fontSize: 14, height: 1.35, fontWeight: FontWeight.w600)),
            ]),
            if (cells)
              Cells((100 - used).clamp(0, 100).toDouble(), hue: hue)
            else
            ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: Container(
                    height: 8,
                    color: const Color(0x30ffffff),
                    alignment: AlignmentDirectional.centerStart,
                    child: TweenAnimationBuilder(
                        tween: Tween(begin: 0.0, end: ((100 - used) / 100).clamp(0.0, 1.0).toDouble()),
                        duration: Look.time(context, 700),
                        curve: Curves.easeOutCubic,
                        builder: (context, level, _) => FractionallySizedBox(
                            widthFactor: level,
                            child: Container(
                                decoration: BoxDecoration(
                                    color: hue == null ? Colors.white : Look.signOf(context, hue).light, borderRadius: BorderRadius.circular(4))))))),
          ]),
    ]);
  }
}

/// One conversation in a list.
class ThreadRow extends StatelessWidget {
  const ThreadRow(this.title, {super.key, required this.time, this.state, this.chosen = false, required this.onTap, this.onHold});

  final String title, time;
  final Object? state;
  final bool chosen;
  final VoidCallback onTap;
  final VoidCallback? onHold;

  @override
  Widget build(BuildContext context) => Tap(
      onTap: onTap,
      onLongPress: onHold,
      selected: chosen,
      radius: 12,
      child: Container(
          constraints: const BoxConstraints(minHeight: 44),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          decoration: BoxDecoration(color: chosen ? const Color(0x1affffff) : null, borderRadius: BorderRadius.circular(12)),
          child: Row(spacing: 8, children: [
            Expanded(child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15, height: 1.35))),
            if (switch (state) {
              'waiting' => (Tint.edge, tr('Waiting for you')),
              'working' => (Hue.blue.light, tr('Running')),
              'failed' => (Tint.removed, tr('Operation failed')),
              _ => null,
            } case (final color, final word))
              Semantics(label: word, child: Dot(color)),
            Text(time, style: small),
          ])));
}
