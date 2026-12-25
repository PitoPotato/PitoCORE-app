import 'package:material_ui/material_ui.dart';

import '../core/app_state.dart';
import '../core/i18n.dart';
import '../ui/common.dart';
import '../ui/details.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/layouts.dart';
import '../ui/readings.dart';
import 'machines.dart' show Swatches;

/// Changes the language of the app after asking for one.
Future<void> chooseLanguage(BuildContext context) async {
  final state = Scope.read(context), now = state.prefs.language;
  final code = await choose(context, tr('Language'), [
    for (final entry in languages.entries) (entry.key, entry.value, entry.key == now ? Ico.check : Ico.screen),
  ]);
  if (code != null && context.mounted && code != now) await attempt(context, () => state.setLanguage(code));
}

void _pickStyle(AppState state, Style style) => state.setPrefs((p) => p.style = style.name);

/// A layout that is the one of the style anyway is not kept, so that it follows a later change of style.
void _pickLayout(AppState state, Part part, Layout layout) => state.setPrefs((p) {
      p.layouts.remove(part.name);
      if (part.of(p) != layout) p.layouts[part.name] = layout.name;
    });

/// The same for a small choice.
void _pickDetail(AppState state, Detail detail, Kind kind) => state.setPrefs((p) {
      p.details.remove(detail.name);
      if (detail.of(p) != kind) p.details[detail.name] = kind.name;
    });

/// One thing to choose, with its drawing.
class _Option extends StatelessWidget {
  const _Option({required this.sketch, required this.title, this.detail, required this.on, required this.onTap, this.flat = false});

  final Widget sketch;
  final String title;
  final String? detail;
  final bool on;
  final VoidCallback onTap;

  /// The drawing at the side of the words instead of above them.
  final bool flat;

  @override
  Widget build(BuildContext context) {
    final hue = Look.hueOf(context), radius = Look.corner(context, 22);
    final words = Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      Text(title, maxLines: 2, overflow: TextOverflow.ellipsis, style: strong),
      if (detail != null) Text(detail!, maxLines: 3, overflow: TextOverflow.ellipsis, style: small),
    ]);
    final mark = AnimatedOpacity(
        duration: Look.time(context, 160), opacity: on ? 1 : 0, child: Icn(Ico.check, size: 18, color: hue.light));
    return Tap(
        onTap: onTap,
        selected: on,
        radius: 22,
        child: AnimatedContainer(
            duration: Look.time(context, 200),
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
                color: on ? const Color(0x24ffffff) : const Color(0x0fffffff),
                border: Border.all(color: on ? hue.light : const Color(0x24ffffff), width: 2),
                borderRadius: BorderRadius.circular(radius)),
            child: flat
                ? Row(children: [
                    SizedBox(width: 136, child: sketch),
                    const SizedBox(width: 14),
                    Expanded(child: words),
                    const SizedBox(width: 8),
                    mark,
                  ])
                : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    sketch,
                    Padding(
                        padding: const EdgeInsets.fromLTRB(4, 10, 4, 2),
                        child: Row(children: [Expanded(child: words), const SizedBox(width: 6), mark])),
                  ])));
  }
}

List<Widget> _styles(AppState state, {bool flat = false}) => [
      for (final s in Style.values)
        _Option(
            flat: flat,
            sketch: Sketch(Part.main, Part.main.defaults[s.index], style: s, side: Layout.icons, radius: 14),
            title: s.title,
            detail: s.detail,
            on: Style.named(state.prefs.style) == s,
            onTap: () => _pickStyle(state, s)),
    ];

List<Widget> _layouts(AppState state, Part part, {bool flat = false}) => [
      for (final l in part.layouts)
        _Option(
            flat: flat,
            sketch: Sketch(part, l, radius: 14),
            title: l.title,
            on: part.of(state.prefs) == l,
            onTap: () => _pickLayout(state, part, l)),
    ];

/// The look of the app, in the settings.
class Looks extends StatefulWidget {
  const Looks({super.key});

  @override
  State<Looks> createState() => _LooksState();
}

class _LooksState extends State<Looks> {
  var _fine = false;

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 14, children: [
        Segments([tr('Style and layouts'), tr('Fine-tuning')], index: _fine ? 1 : 0, onChange: (i) => setState(() => _fine = i == 1)),
        _fine ? const _Details() : const _Layouts(),
      ]);
}

class _Layouts extends StatelessWidget {
  const _Layouts();

  @override
  Widget build(BuildContext context) {
    final state = Scope.of(context), prefs = state.prefs, only = Hue.named(prefs.hue), style = Style.named(prefs.style);
    Widget grid(List<Widget> options, int columns) => Column(spacing: 10, children: [
          for (var i = 0; i < options.length; i += columns)
            IntrinsicHeight(
                child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 10, children: [
              for (var j = i; j < i + columns; j++) Expanded(child: j < options.length ? options[j] : const SizedBox.shrink()),
            ])),
        ]);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 14, children: [
      Block(title: tr('Overall style'), children: [grid(_styles(state), 2)]),
      Block(title: tr('Color'), children: [
        Segments([tr('A color for each section'), tr('One color')],
            index: only == null ? 0 : 1,
            onChange: (i) => state.setPrefs((p) => p.hue = i == 0 ? null : (p.hue ?? Hue.orange.name))),
        if (only != null) ...[
          const SizedBox(height: 14),
          Swatches(only, onPick: (hue) => state.setPrefs((p) => p.hue = hue.name)),
        ] else
          Padding(
              padding: const EdgeInsetsDirectional.fromSTEB(10, 10, 10, 2),
              child: Text(tr('Change each machine’s color under Paired machines.'), style: small)),
      ]),
      for (final part in Part.on(wide: wide(context)))
        Block(title: part.title, children: [grid(_layouts(state, part), wide(context) ? 3 : 2)]),
      Act(tr('Back to the layouts of “{style}”', {'style': style.title}),
          icon: Ico.restart, onTap: prefs.layouts.isEmpty ? null : () => state.setPrefs((p) => p.layouts.clear())),
      Act(tr('Choose step by step again'), icon: Ico.next, onTap: () => state.setPrefs((p) => p.looked = false)),
    ]);
  }
}

/// The small choices, each with a sample. What the person leaves alone follows the style and the layouts.
class _Details extends StatelessWidget {
  const _Details();

  static List<(String, List<Detail>)> get _groups => [
        (
          tr('Home'),
          [Detail.homeReadings, Detail.homeUsage, Detail.homeSessions, Detail.homeDocker, Detail.homeChart, Detail.homeRecent]
        ),
        (tr('Overview'), [Detail.overviewReadings, Detail.overviewDocker]),
        (tr('Whole app'), [Detail.past, Detail.icons, Detail.corners, Detail.density, Detail.ground, Detail.glow]),
      ];

  @override
  Widget build(BuildContext context) {
    final state = Scope.of(context), prefs = state.prefs;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 14, children: [
      for (final (title, details) in _groups)
        Block(title: title, children: [
          for (final (i, detail) in details.indexed)
            if (detail.choices.contains(Kind.on))
              SwitchItem(title: detail.title, on: detail.shown(prefs), onChange: (on) => _pickDetail(state, detail, on ? Kind.on : Kind.off))
            else
              Padding(
                  padding: EdgeInsets.fromLTRB(3, i == 0 ? 0 : 12, 3, 8),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    Text(detail.title, style: strong),
                    const SizedBox(height: 8),
                    LayoutBuilder(builder: (context, box) {
                      final count = (box.maxWidth / (box.maxWidth < 450 ? 105 : 150)).floor().clamp(2, 8), width = (box.maxWidth - 8 * (count - 1)) / count;
                      return Wrap(spacing: 8, runSpacing: 8, children: [
                        for (final kind in detail.choices)
                          SizedBox(width: width.floorToDouble(), child: _Pick(detail, kind, on: detail.of(prefs) == kind)),
                      ]);
                    }),
                  ])),
        ]),
      Act(tr('Back to the details of “{style}”', {'style': Style.named(prefs.style).title}),
          icon: Ico.restart, onTap: prefs.details.isEmpty ? null : () => state.setPrefs((p) => p.details.clear())),
    ]);
  }
}

/// One small choice with a sample of it.
class _Pick extends StatelessWidget {
  const _Pick(this.detail, this.kind, {required this.on});

  final Detail detail;
  final Kind kind;
  final bool on;

  static const _past = <double?>[24, 22, 30, 27, 35, 31, 29, 44, 68, 52, 38, 33, 41, 36, 30, 34, 47, 39, 35, 42];

  @override
  Widget build(BuildContext context) {
    final hue = Look.hueOf(context), radius = Look.corner(context, 18);
    return Tap(
        onTap: () => _pickDetail(Scope.read(context), detail, kind),
        label: '${detail.title}: ${kind.title}',
        tip: false,
        selected: on,
        radius: 18,
        child: AnimatedContainer(
            duration: Look.time(context, 200),
            padding: const EdgeInsets.fromLTRB(12, 14, 12, 10),
            decoration: BoxDecoration(
                color: on ? const Color(0x24ffffff) : const Color(0x0fffffff),
                border: Border.all(color: on ? hue.light : const Color(0x24ffffff), width: 2),
                borderRadius: BorderRadius.circular(radius)),
            child: Column(children: [
              SizedBox(height: 74, child: Center(child: _sample(context))),
              const SizedBox(height: 10),
              Text(kind.title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: small.copyWith(color: on ? Colors.white : null, fontWeight: on ? FontWeight.w600 : null)),
            ])));
  }

  Widget _sample(BuildContext context) {
    final Reading reading = (name: '', icon: Ico.chip, hue: Hue.orange, value: 42, unit: '%', detail: null);
    Widget lines(double gap) => Column(mainAxisSize: MainAxisSize.min, spacing: gap, children: [
          for (final part in gap > 8 ? [.9, .7, .8] : [.9, .7, .8, .6, .75])
            Row(spacing: 8, children: [
              const Dot(Color(0x73ffffff)),
              Expanded(
                  child: FractionallySizedBox(
                      alignment: AlignmentDirectional.centerStart,
                      widthFactor: part,
                      child: Container(height: 5, decoration: BoxDecoration(color: const Color(0x4dffffff), borderRadius: BorderRadius.circular(3))))),
            ]),
        ]);
    Widget square(double radius) => Container(
        width: 84,
        height: 58,
        decoration: BoxDecoration(
            color: const Color(0x1fffffff),
            border: Border.all(color: const Color(0x73ffffff), width: 1.5),
            borderRadius: BorderRadius.circular(radius)));
    return switch ((detail, kind)) {
      (_, Kind.off) => const Icn(Ico.close, color: Tint.muted),
      (Detail.homeUsage, Kind.rings) => Gauge((name: '', icon: Ico.spark, hue: Hue.orange, value: 64, unit: '%', detail: null), kind, size: 72, named: false),
      (Detail.homeUsage, _) => Column(mainAxisSize: MainAxisSize.min, spacing: 12, children: [
          for (final (value, hue) in [(64.0, Hue.orange), (38.0, Hue.indigo)])
            kind == Kind.segments ? Cells(value, hue: hue) : Bar(value, hue: hue),
        ]),
      (Detail.overviewDocker, _) => Column(mainAxisSize: MainAxisSize.min, spacing: kind == Kind.marks ? 6 : 10, children: [
          for (final (i, hue) in [Hue.cyan, Hue.violet, Hue.teal].take(kind == Kind.marks ? 2 : 3).indexed)
            Row(spacing: 8, children: [
              if (kind == Kind.marks)
                Lit(hue: hue, sign: true, radius: Look.disc, child: const SizedBox.square(dimension: 28, child: Center(child: Icn(Ico.layers, size: 14))))
              else
                const Dot(Tint.added),
              Expanded(child: kind == Kind.bars ? Bar(80 - 25.0 * i, hue: Hue.cyan, height: 6) : const Bar(0, height: 5)),
            ]),
        ]),
      (Detail.past, _) => SizedBox(height: 54, child: Trace(_past, hue: Hue.blue, form: kind)),
      (Detail.icons, _) => Face(Ico.server, hue: Hue.violet, lit: true, kind: kind),
      (Detail.corners, _) => square(switch (kind) { Kind.round => 22, Kind.soft => 12, _ => 3 }),
      (Detail.density, _) => lines(kind == Kind.tight ? 6 : 16),
      (Detail.ground, _) => Container(
          width: 84,
          height: 58,
          decoration: BoxDecoration(
              gradient: kind == Kind.light
                  ? const RadialGradient(center: Alignment(.4, -1.2), radius: 1.6, colors: [Color(0xff4a4a56), Tint.ground])
                  : null,
              color: kind == Kind.black ? Colors.black : Tint.ground,
              border: Border.all(color: const Color(0x59ffffff)),
              borderRadius: BorderRadius.circular(Look.corner(context, 14)))),
      _ => Gauge(reading, kind, size: 74, figure: kind == Kind.trace ? 24 : 32, named: false, points: _past),
    };
  }
}

/// The first thing a new installation shows: a style, then the layout of one part after the other.
class LookChooser extends StatefulWidget {
  const LookChooser({super.key});

  @override
  State<LookChooser> createState() => _LookChooserState();
}

class _LookChooserState extends State<LookChooser> {
  /// 0 is the style, the parts follow.
  var _step = 0;

  void _done(AppState state) => state.setPrefs((p) => p.looked = true);

  @override
  Widget build(BuildContext context) {
    final state = Scope.of(context), big = wide(context), parts = Part.on(wide: big);
    final step = _step.clamp(0, parts.length), part = step == 0 ? null : parts[step - 1], last = step == parts.length;
    final side = part == Part.side ? null : Part.side.of(state.prefs);
    final options = part == null ? _styles(state, flat: true) : _layouts(state, part, flat: true);
    final list = ListView.separated(
        key: ValueKey(step),
        padding: const EdgeInsets.symmetric(vertical: 2),
        itemCount: options.length,
        separatorBuilder: (_, _) => const SizedBox(height: 12),
        itemBuilder: (_, i) => options[i]);
    final title = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(part == null ? tr('Choose a style') : tr('Choose a layout for {part}', {'part': part.title}),
          maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: big ? 28 : 22, fontWeight: FontWeight.w700, height: 1.25)),
      const SizedBox(height: 2),
      Text(tr('Step {n} of {total}. You can change this later in Settings, under Appearance.', {'n': step + 1, 'total': parts.length + 1}),
          style: small),
    ]);
    final next = Act(last ? tr('Done') : tr('Next'),
        primary: true, onTap: () => last ? _done(state) : setState(() => _step = step + 1));
    final skip = Act(tr('Use the defaults'), onTap: () {
      state.setPrefs((p) => p
        ..layouts.clear()
        ..details.clear()
        ..looked = true);
    });
    final back = step == 0 ? null : Act(tr('Back'), icon: Ico.back, onTap: () => setState(() => _step = step - 1));
    return PopScope(
        canPop: step == 0,
        onPopInvokedWithResult: (popped, _) {
          if (!popped) setState(() => _step = step - 1);
        },
        child: Scaffold(
            body: Backdrop(
                child: SafeArea(
                    child: Tinted(Hue.orange,
                        child: Center(
                            child: ConstrainedBox(
                                constraints: const BoxConstraints(maxWidth: 1240),
                                child: Padding(
                                    padding: big ? const EdgeInsets.fromLTRB(44, 34, 44, 28) : const EdgeInsets.fromLTRB(20, 18, 20, 16),
                                    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                                      Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                        Expanded(child: title),
                                        const SizedBox(width: 12),
                                        if (big)
                                          Act(languages[state.prefs.language] ?? tr('Language'),
                                              icon: Ico.screen, height: 44, onTap: () => chooseLanguage(context))
                                        else
                                          Round(Ico.screen, size: 44, label: tr('Language'), onTap: () => chooseLanguage(context)),
                                      ]),
                                      const SizedBox(height: 14),
                                      Bar(100 * (step + 1) / (parts.length + 1), height: 4),
                                      SizedBox(height: big ? 24 : 16),
                                      Expanded(
                                          child: !big
                                              ? list
                                              : Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                                  SizedBox(width: 380, child: list),
                                                  const SizedBox(width: 28),
                                                  Expanded(
                                                      child: Center(
                                                          child: Container(
                                                              foregroundDecoration: BoxDecoration(
                                                                  borderRadius: BorderRadius.circular(24),
                                                                  border: Border.all(color: const Color(0x38ffffff))),
                                                              child: Sketch(part ?? Part.main, (part ?? Part.main).of(state.prefs),
                                                                  side: side ?? Part.side.of(state.prefs), radius: 24)))),
                                                ])),
                                      const SizedBox(height: 16),
                                      if (big)
                                        Row(children: [?back, const Spacer(), skip, const SizedBox(width: 12), SizedBox(width: 150, child: next)])
                                      else ...[
                                        Row(children: [
                                          if (back != null) ...[Expanded(child: back), const SizedBox(width: 10)],
                                          Expanded(child: next),
                                        ]),
                                        const SizedBox(height: 10),
                                        skip,
                                      ],
                                    ])))))))));
  }
}
