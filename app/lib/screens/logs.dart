import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../core/page_work.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/words.dart';

Future<void> openLogs(BuildContext context, Live live, {String? service, DateTime? at}) => sheet<void>(
  context,
  title: tr('Logs'),
  width: 920,
  builder: (_) => Logs(live, service: service, at: at),
);

class Logs extends StatefulWidget {
  const Logs(this.live, {super.key, this.service, this.at});
  final Live live;
  final String? service;
  final DateTime? at;
  @override
  State<Logs> createState() => _LogsState();
}

class _LogsState extends State<Logs> {
  final _search = TextEditingController();
  final _rows = <Json>[];
  final _scroll = ScrollController();
  late Set<String> _ids;
  WebSocket? _socket;
  late final PageWork _work;
  int? _resumeFrom;
  int _level = 0, _range = 0, _serial = 0, _dropped = 0;
  bool _live = false, _cut = false, _busy = false;
  bool _shown = false;
  String? _error;
  Api get api => widget.live.api;

  @override
  void initState() {
    super.initState();
    _ids = widget.service == null ? {...Scope.read(context).logServices(api.machine.id)} : {widget.service!};
    _work = PageWork(Scope.pageVisibilityOf(context), pause: _pause, resume: () {
      if (_ids.isNotEmpty && (!_shown || _live || _busy)) _load(resume: _shown);
      _shown = true;
    });
    _work.start();
  }

  void _pause() {
    _serial++;
    unawaited(_socket?.close());
    _socket = null;
  }

  @override
  void dispose() {
    _work.dispose();
    _pause();
    _scroll.dispose();
    _search.dispose();
    super.dispose();
  }

  Future<void> _choose() async {
    final selected = {..._ids};
    final ids = {..._ids, for (final row in widget.live.services) row['id'] as String};
    final chosen = await sheet<bool>(
      context,
      title: tr('Services'),
      builder: (context) => StatefulBuilder(
        builder: (context, update) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (final id in ids)
              SwitchItem(
                title: id,
                on: selected.contains(id),
                onChange: selected.length >= 30 && !selected.contains(id)
                    ? null
                    : (on) => update(() => on ? selected.add(id) : selected.remove(id)),
              ),
            Act(tr('Apply'), primary: true, onTap: () => Navigator.pop(context, true)),
          ],
        ),
      ),
    );
    if (chosen != true || !mounted) return;
    _ids = selected;
    Scope.read(context).saveLogServices(api.machine.id, selected);
    await _load();
  }

  void _append(Json page) {
    setState(() {
      _busy = false;
      _cut |= page['cut'] == true;
      _dropped += page['dropped'] as int;
      final errors = page['errors'] as Json;
      _error = errors.isEmpty ? null : "${tr("Couldn't read the logs.")} ${errors.keys.join(', ')}";
      _rows.addAll((page['rows'] as List).cast<Json>());
      if (_rows.length > 5000) {
        _dropped += _rows.length - 5000;
        _rows.removeRange(0, _rows.length - 5000);
      }
    });
  }

  Future<void> _load({bool resume = false}) async {
    if (!_work.visible) return;
    _pause();
    final serial = _serial;
    final at = widget.at?.millisecondsSinceEpoch, now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final end = at != null && _range == 0 && !_live ? at ~/ 1000 + 300 : now;
    final range = const [600, 3600, 86400][_range];
    final cursor = resume && _live ? _resumeFrom : null;
    final catchUp = cursor != null && cursor <= end && end - cursor < range;
    final start = catchUp ? cursor : end - range;
    if (!catchUp) _resumeFrom = null;
    setState(() {
      _busy = _ids.isNotEmpty;
      _error = null;
      if (!catchUp) {
        _rows.clear();
        _cut = false;
        _dropped = 0;
      }
    });
    if (_ids.isEmpty) return;
    final query = {
      'id': _ids.join(','),
      'lines': '5000',
      'since': '$start',
      'until': '$end',
      if (_level > 0) 'level': const ['', 'error', 'warning', 'other'][_level],
      if (_search.text.isNotEmpty) 'search': _search.text,
    };
    try {
      if (start < end) {
        final page = await api.get('/logs', query: query, ask: !resume);
        if (serial != _serial) return;
        if (catchUp && (page['cut'] == true || (page['errors'] as Json).isNotEmpty)) {
          _resumeFrom = null;
          await _load(resume: true);
          return;
        }
        _append(page);
      } else {
        setState(() => _busy = false);
      }
      _resumeFrom = end;
      if (!_live) return;
      // Resume at the exclusive end, including time spent loading the first page.
      final socket = await api.socket('/logs/live', query: {...query, 'since': '$end'}..remove('until'), ask: !resume);
      if (serial != _serial) {
        await socket.close();
        return;
      }
      _socket = socket;
      await for (final raw in socket) {
        if (serial != _serial) return;
        final page = jsonDecode(raw as String) as Json;
        _append(page);
        _resumeFrom = page['until'] as int?;
      }
      if (serial == _serial) {
        setState(() {
          _live = false;
          _error = tr('Disconnected');
        });
      }
    } on Exception catch (e) {
      if (serial == _serial) {
        setState(() {
          _busy = false;
          _live = false;
          _error = '$e';
        });
      }
    }
  }

  Future<void> _export() async {
    final snapshot = _rows
        .map((r) => "${fromSeconds(r['time'] as num).toLocal()}  ${r['id']}  ${r['text']}")
        .join('\n');
    await attempt(context, () async {
      final result = await api.call('POST', '/logs/redact', body: snapshot) as Json;
      if (!mounted) return;
      final text = result['text'] as String;
      final lines = const LineSplitter().convert(text);
      final share = await sheet<bool>(
        context,
        title: tr('Logs'),
        width: 760,
        builder: (context) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 10,
          children: [
            Text(
              tr('Filtering can miss sensitive information. Check the text before copying or sharing it.'),
            ),
            SizedBox(
              height: MediaQuery.sizeOf(context).height * .42,
              child: ListView.builder(
                itemCount: lines.length,
                itemBuilder: (_, i) => Text(lines[i], style: mono),
              ),
            ),
            Row(
              spacing: 8,
              children: [
                Expanded(
                  child: Act(tr('Copy'), icon: Ico.clipboard, onTap: () => Navigator.pop(context, false)),
                ),
                Expanded(
                  child: Act(tr('Share'), icon: Ico.share, onTap: () => Navigator.pop(context, true)),
                ),
              ],
            ),
          ],
        ),
      );
      if (share == null || !mounted) return;
      if (share) {
        await const MethodChannel('pitocore/device')
            .invokeMethod<void>('shareText', {'text': text, 'title': tr('Logs')});
      } else if (Platform.isAndroid && text.length > 100000) {
        await const MethodChannel('pitocore/device').invokeMethod<void>('copyExcerpt', {'text': text});
      } else {
        await Clipboard.setData(ClipboardData(text: text));
      }
    });
  }

  Future<void> _around(Json row) async {
    final time = (row['time'] as num).floor(), id = row['id'] as String;
    await sheet<void>(
      context,
      title: id,
      width: 800,
      builder: (_) => Load<Json>(
        api: api,
        from: (ask) => api.get(
          '/logs',
          ask: ask,
          query: {'id': id, 'since': '${time - 15}', 'until': '${time + 16}', 'lines': '5000'},
        ),
        builder: (_, data, _) {
          final rows = (data['rows'] as List).cast<Json>();
          if ((data['errors'] as Json).isNotEmpty) return Note(tr("Couldn't read the logs."));
          if (rows.isEmpty) return Note(tr('No log lines'));
          return Text(
            rows.map((r) => "${fromSeconds(r['time'] as num)}  ${r['text']}").join('\n'),
            style: mono,
          );
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final at = widget.at;
    return SizedBox(
      height: MediaQuery.sizeOf(context).height * .71,
      child: Column(
        spacing: 6,
        children: [
          Row(
            children: [
              Expanded(
                child: Act("${tr('Services')} (${_ids.length})", icon: Ico.layers, onTap: _choose),
              ),
              Expanded(
                child: SwitchItem(
                  title: tr('Live'),
                  on: _live,
                  onChange: (on) {
                    _live = on;
                    _load();
                  },
                ),
              ),
            ],
          ),
          Segments(
            [if (at != null && !_live) when(at) else span(600), span(3600), span(86400)],
            index: _range,
            onChange: (i) {
              _range = i;
              _load();
            },
          ),
          Segments(
            [tr('All'), tr('Error'), tr('Warning'), tr('Other')],
            scroll: true,
            index: _level,
            onChange: (i) {
              _level = i;
              _load();
            },
          ),
          Row(
            children: [
              Expanded(
                child: Field(_search, hint: tr('Search'), onSubmit: (_) => _load()),
              ),
              Round(Ico.search, label: tr('Search'), onTap: _load),
              if (_rows.isNotEmpty) Round(Ico.share, label: tr('Copy or share logs'), onTap: _export),
            ],
          ),
          if (_error != null) Text(_error!, style: small, maxLines: 2, overflow: TextOverflow.ellipsis),
          if (_cut || _dropped > 0)
            Text([tr('Some content was cut off.'), if (_dropped > 0) '+$_dropped'].join(' '), style: small),
          Expanded(
            child: _busy
                ? const Busy()
                : _rows.isEmpty
                ? Center(child: Text(tr('No log lines')))
                : ListView.builder(
                    reverse: true,
                    controller: _scroll,
                    itemCount: _rows.length,
                    itemBuilder: (_, i) {
                      final row = _rows[_rows.length - 1 - i],
                          id = row['id'] as String,
                          time = fromSeconds(row['time'] as num);
                      return Tap(
                        onTap: () => _around(row),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Text(
                                '${time.toString().substring(5, 19)} · ${id.split(':').skip(2).join(':')}',
                                style: small.copyWith(
                                  color:
                                      Hue.values[_ids.toList().indexOf(id).abs() % Hue.values.length].light,
                                ),
                              ),
                              Text(
                                row['text'] as String,
                                style: mono.copyWith(
                                  color: switch (row['level']) {
                                    'error' => Tint.removed,
                                    'warning' => Tint.edge,
                                    _ => Colors.white,
                                  },
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
