import 'package:flutter/widgets.dart';

import '../core/app_state.dart';
import '../core/i18n.dart';
import 'layouts.dart';
import 'look.dart';

/// What a [Detail] can be.
enum Kind {
  // How a reading is drawn.
  orbs, rings, ticks, columns, segments, bars, trace, numbers,
  // How a line of the past is drawn.
  area, line, steps,
  // How a container is marked.
  marks, dots,
  // Surfaces.
  disc, tint, bare, round, soft, square, roomy, tight, light, gray, black,
  on, off;

  String get title => switch (this) {
      orbs => tr('Water orb'),
      rings => tr('Ring'),
      ticks => tr('Dial'),
      columns => tr('Column'),
      segments => tr('Segments'),
      bars => tr('Bar'),
      trace => tr('Line of the past'),
      numbers => tr('Number only'),
      area => tr('Filled line'),
      line => tr('Line'),
      steps => tr('Columns'),
      marks => tr('Icons'),
      dots => tr('Dots'),
      disc => tr('Color disc'),
      tint => tr('Quiet tile'),
      bare => tr('Icon only'),
      round => tr('Round'),
      soft => tr('Soft'),
      square => tr('Square'),
      roomy => tr('Roomy'),
      tight => tr('Dense'),
      light => tr('Soft light'),
      gray => tr('Dark gray'),
      black => tr('Black'),
      on => '',
      off => tr('Off'),
    };
}

const _forms = [Kind.orbs, Kind.rings, Kind.ticks, Kind.columns, Kind.segments, Kind.bars, Kind.trace, Kind.numbers];
const _switch = [Kind.on, Kind.off];

/// A small thing about the look. Until the person chooses, it follows the style or the layout.
enum Detail {
  homeReadings(_forms),
  homeSessions(_switch),
  homeUsage([Kind.bars, Kind.segments, Kind.rings, Kind.off]),
  homeDocker(_switch),
  homeChart(_switch),
  homeRecent(_switch),
  overviewReadings(_forms),
  overviewDocker([Kind.marks, Kind.bars, Kind.dots, Kind.off]),
  past([Kind.area, Kind.line, Kind.steps]),
  icons([Kind.disc, Kind.tint, Kind.bare]),
  corners([Kind.round, Kind.soft, Kind.square]),
  density([Kind.roomy, Kind.tight]),
  ground([Kind.light, Kind.gray, Kind.black]),
  glow(_switch);

  const Detail(this.choices);

  final List<Kind> choices;

  String get title => switch (this) {
      homeReadings || overviewReadings => tr('Readings'),
      homeSessions => tr('Open AI sessions'),
      homeUsage => tr('AI usage left'),
      homeDocker => tr('Docker'),
      homeChart => tr('CPU over the past 24 hours'),
      homeRecent => tr('Alerts of the past 24 hours'),
      overviewDocker => tr('Containers'),
      past => tr('Small charts'),
      icons => tr('Icons'),
      corners => tr('Corners'),
      density => tr('Spacing'),
      ground => tr('Background'),
      glow => tr('Shadows and glow'),
    };

  /// What the style and the layouts make of it.
  Kind usual(Prefs prefs) {
    final style = Style.named(prefs.style), plain = style == Style.plain, main = Part.main.of(prefs), overview = Part.overview.of(prefs);
    Kind only(bool on) => on ? Kind.on : Kind.off;
    return switch (this) {
      homeReadings => switch (main) {
          Layout.orbs => Kind.orbs,
          Layout.table => Kind.bars,
          Layout.list => Kind.segments,
          _ => Kind.numbers,
        },
      homeSessions => Kind.on,
      homeUsage => plain ? Kind.segments : main == Layout.tiles ? Kind.rings : Kind.bars,
      homeDocker => only(main == Layout.tiles || main == Layout.list),
      homeChart => only(main == Layout.table),
      homeRecent => only(main == Layout.tiles || main == Layout.table),
      overviewReadings => switch (overview) {
          Layout.orbs => Kind.orbs,
          Layout.tiles => Kind.trace,
          Layout.numbers => Kind.segments,
          _ => Kind.numbers,
        },
      overviewDocker => switch (overview) { Layout.orbs => Kind.marks, Layout.charts => Kind.dots, _ => Kind.bars },
      past => Kind.area,
      icons => plain ? Kind.tint : Kind.disc,
      corners => plain ? Kind.soft : Kind.round,
      density => Kind.roomy,
      ground => style == Style.water || style == Style.sheet ? Kind.light : Kind.gray,
      glow => only(!plain),
    };
  }

  Kind of(Prefs prefs) => choices.where((c) => c.name == prefs.details[name]).firstOrNull ?? usual(prefs);

  bool shown(Prefs prefs) => of(prefs) != Kind.off;
}

Kind detailOf(BuildContext context, Detail detail) => detail.of(Scope.of(context).prefs);

/// The choices that every surface of the app follows.
Finish finishOf(Prefs prefs) => (
      icons: Detail.icons.of(prefs),
      corners: Detail.corners.of(prefs),
      ground: Detail.ground.of(prefs),
      tight: Detail.density.of(prefs) == Kind.tight,
      glow: Detail.glow.of(prefs) == Kind.on,
    );
