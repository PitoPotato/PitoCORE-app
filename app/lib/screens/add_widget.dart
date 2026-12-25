import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/widget_feed.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';

/// Chooses a size, a kind and a style for a new widget, or a kind and a style for [settings], one that exists.
Future<void> addWidget(BuildContext context, {WidgetSettings? settings}) => sheet<void>(context,
    title: settings == null ? tr('Add widget') : tr('Widget settings'), builder: (_) => Tinted(Hue.orange, child: AddWidget(settings: settings)));

/// The usual room in dp that a launcher gives each size.
const _room = {'small': Size(172, 104), 'wide': Size(360, 104), 'square': Size(172, 224), 'large': Size(360, 224)};

class AddWidget extends StatefulWidget {
  const AddWidget({super.key, this.settings});

  final WidgetSettings? settings;

  @override
  State<AddWidget> createState() => _AddWidgetState();
}

class _AddWidgetState extends State<AddWidget> {
  late var _size = widget.settings?.size ?? 'square';
  late var _kind = widget.settings?.kind ?? 'overview';
  late var _metric = widget.settings?.metric ?? 'cpu';
  late var _style = widget.settings?.style ?? 'ring';
  late String? _machine = widget.settings?.machine;
  late var _step = widget.settings == null ? 0 : 1;
  bool _busy = false;

  /// The launcher already decided the size of a widget that exists.
  int get _first => widget.settings == null ? 0 : 1;

  List<(String, String)> get _styles => _kind == 'alerts'
      ? [('list', tr('List')), ('count', tr('Large number'))]
      : [('ring', tr('Rings')), ('pulse', tr('Pulse')), ('tube', tr('Water tubes')), ('orb', tr('Water orbs'))];

  static Map<String, String> get _metrics =>
      {'cpu': tr('CPU'), 'ram': tr('RAM'), 'disk': tr('Disk'), 'temperature': tr('Temperature')};

  void _setKind(String kind) => setState(() {
        _kind = kind;
        if (!_styles.any((s) => s.$1 == _style)) _style = _styles.first.$1;
      });

  Machine? _chosen(AppState app) =>
      app.machines.where((m) => m.id == _machine).firstOrNull ?? app.machines.firstOrNull;

  Future<void> _finish(Machine machine) async {
    setState(() => _busy = true);
    var done = false;
    await attempt(context, () async {
      final settings = widget.settings;
      done = settings == null
          ? await pinWidget(size: _size, machine: machine.id, kind: _kind, metric: _metric, style: _style)
          : await saveWidget(id: settings.id, machine: machine.id, kind: _kind, metric: _metric, style: _style);
    });
    if (!mounted) return;
    setState(() => _busy = false);
    if (done) {
      Navigator.pop(context);
    } else if (widget.settings == null) {
      say(context, tr('Choose PitoCORE in the home screen widget picker.'));
    }
  }

  @override
  Widget build(BuildContext context) {
    final app = Scope.of(context), machine = _chosen(app);
    if (machine == null) return Text(tr('Open PitoCORE to pair a machine'));
    Widget preview(String style, {double? height}) => _Preview(
        size: _size, machine: machine.id, kind: _kind, metric: _metric, style: style, height: height);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, spacing: 14, children: [
      if (app.machines.length > 1)
        Item(
            icon: Ico.server,
            title: machine.name,
            detail: tr('Choose a machine'),
            end: const Icn(Ico.next),
            onTap: () async {
              final id = await choose<String>(
                  context, tr('Choose a machine'), [for (final m in app.machines) (m.id, m.name, Ico.server)]);
              if (id != null && mounted) setState(() => _machine = id);
            }),
      Container(
          height: 218,
          padding: const EdgeInsets.all(12),
          alignment: Alignment.center,
          decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(26),
              gradient: const LinearGradient(
                  begin: Alignment(-.8, 1),
                  end: Alignment(.9, -1),
                  colors: [Color(0xff8b6b74), Color(0xff3a3d58), Color(0xff7f93bd)])),
          child: preview(_style)),
      Segments([if (_first == 0) tr('Size'), tr('Kind'), tr('Style')],
          index: _step - _first, onChange: (i) => setState(() => _step = i + _first)),
      AnimatedSize(
          duration: Look.time(context, 220),
          curve: Curves.easeOutCubic,
          alignment: Alignment.topCenter,
          child: switch (_step) { 0 => _sizes(), 1 => _kinds(), _ => _looks(preview) }),
      _step < 2
          ? Act(tr('Continue'), onTap: () => setState(() => _step++))
          : Act(widget.settings == null ? tr('Add to home screen') : tr('Save'),
              primary: true, onTap: _busy ? null : () => _finish(machine)),
    ]);
  }

  Widget _pairs(List<Widget> cards) => Column(spacing: 10, children: [
        for (var i = 0; i < cards.length; i += 2)
          Row(spacing: 10, children: [
            for (final card in cards.skip(i).take(2)) Expanded(child: card),
          ]),
      ]);

  Widget _sizes() => _pairs([
        for (final (name, title, columns, rows) in [
          ('small', tr('Small'), 2, 1),
          ('wide', tr('Wide'), 4, 1),
          ('square', tr('Square'), 2, 2),
          ('large', tr('Large'), 4, 2),
        ])
          _Card(
              on: _size == name,
              label: '$title, $columns×$rows',
              onTap: () => setState(() => _size = name),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, spacing: 14, children: [
                _Cells(columns, rows, on: _size == name),
                Row(children: [
                  Expanded(child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: strong)),
                  Text('$columns×$rows', style: small),
                ]),
              ])),
      ]);

  Widget _kinds() => Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 6, children: [
        for (final (name, icon, hue, title, detail) in [
          ('overview', Ico.chart, Hue.blue, tr('Overview'), tr('CPU, RAM, disk and temperature')),
          ('metric', Ico.chip, Hue.orange, tr('One reading'), tr('One large number with its last hour')),
          ('alerts', Ico.warning, Hue.rose, tr('Alerts'), tr('What needs your attention')),
        ])
          Item(
              icon: icon,
              hue: hue,
              lit: _kind == name,
              chosen: _kind == name,
              title: title,
              detail: detail,
              end: _kind == name ? const Icn(Ico.check) : null,
              onTap: () => _setKind(name)),
        if (_kind == 'metric')
          Segments([..._metrics.values],
              index: _metrics.keys.toList().indexOf(_metric),
              onChange: (i) => setState(() => _metric = _metrics.keys.elementAt(i))),
      ]);

  Widget _looks(Widget Function(String style, {double? height}) preview) => _pairs([
        for (final (name, title) in _styles)
          _Card(
              on: _style == name,
              label: title,
              onTap: () => setState(() => _style = name),
              child: Column(spacing: 8, children: [
                ExcludeSemantics(child: SizedBox(height: 92, child: Center(child: preview(name)))),
                Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: strong),
              ])),
      ]);
}

class _Card extends StatelessWidget {
  const _Card({required this.on, required this.label, required this.onTap, required this.child});

  final bool on;
  final String label;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) => Tap(
      onTap: onTap,
      label: label,
      selected: on,
      radius: 22,
      child: Glass(
          radius: 22,
          edge: on ? Look.hueOf(context).light : null,
          padding: const EdgeInsets.all(14),
          child: SizedBox(width: double.infinity, child: child)));
}

/// Home screen cells, with those the widget takes filled in.
class _Cells extends StatelessWidget {
  const _Cells(this.columns, this.rows, {required this.on});

  final int columns, rows;
  final bool on;

  @override
  Widget build(BuildContext context) => Column(spacing: 4, children: [
        for (var row = 0; row < 2; row++)
          Row(mainAxisSize: MainAxisSize.min, spacing: 4, children: [
            for (var column = 0; column < 4; column++)
              Container(
                  width: 17,
                  height: 17,
                  decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(5),
                      gradient: on && row < rows && column < columns ? Look.hueOf(context).gradient : null,
                      color: row < rows && column < columns ? const Color(0x8cffffff) : const Color(0x1fffffff))),
          ]),
      ]);
}

/// The widget itself, drawn by the same code that draws it on the home screen.
class _Preview extends StatefulWidget {
  const _Preview(
      {required this.size, required this.machine, required this.kind, required this.metric, required this.style, this.height});

  final String size, machine, kind, metric, style;
  final double? height;

  @override
  State<_Preview> createState() => _PreviewState();
}

class _PreviewState extends State<_Preview> {
  Uint8List? _image;
  int _asked = 0;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(_Preview old) {
    super.didUpdateWidget(old);
    if ((old.size, old.machine, old.kind, old.metric, old.style) !=
        (widget.size, widget.machine, widget.kind, widget.metric, widget.style)) {
      _load();
    }
  }

  Future<void> _load() async {
    final turn = ++_asked, room = _room[widget.size]!;
    try {
      final image = await widgetPreview(
          size: widget.size,
          machine: widget.machine,
          kind: widget.kind,
          metric: widget.metric,
          style: widget.style,
          width: room.width,
          height: room.height);
      // A slower answer to an earlier choice must not replace this one.
      if (mounted && turn == _asked) setState(() => _image = image);
    } on Exception {
      // The choices still work without a picture.
    }
  }

  @override
  Widget build(BuildContext context) {
    final room = _room[widget.size]!, image = _image;
    return AspectRatio(
        aspectRatio: room.aspectRatio,
        child: image == null
            ? DecoratedBox(
                decoration: BoxDecoration(color: const Color(0xff26282d), borderRadius: BorderRadius.circular(22)))
            : Image.memory(image, gaplessPlayback: true, fit: BoxFit.contain, filterQuality: FilterQuality.medium));
  }
}
