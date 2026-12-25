import 'dart:io';
import 'dart:math';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/i18n.dart';
import '../core/api.dart';
import '../core/app_state.dart';
import '../core/live.dart';
import '../ui/code.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/layouts.dart';
import '../ui/nav.dart';
import '../ui/words.dart';
import 'terminal.dart';

bool _drivePath(String path) => RegExp(r'^[a-z]:[\\/]', caseSensitive: false).hasMatch(path);

String remoteParent(String path) {
  if (_drivePath(path)) {
    final value = path.replaceAll('/', r'\');
    final last = value.lastIndexOf(r'\');
    return value.substring(0, max(3, last));
  }
  final last = path.lastIndexOf('/');
  return last <= 0 ? '/' : path.substring(0, last);
}

String _remoteJoin(String folder, String name) => folder.endsWith(r'\') ? '$folder$name' : '$folder\\$name';

bool _within(String path, String root) {
  if (_drivePath(root)) {
    final base = root.replaceAll('/', r'\').toLowerCase();
    final target = path.replaceAll('/', r'\').toLowerCase();
    return target == base || target.startsWith(base.endsWith(r'\') ? base : '$base\\');
  }
  return path == root || path.startsWith(root.endsWith('/') ? root : '$root/');
}

Ico fileIcon(Json entry) {
  if (entry['blocked'] != null || entry['sensitive'] == true) return Ico.lock;
  if (entry['folder'] == true) return Ico.folder;
  return '${entry['type']}'.startsWith('image/') ? Ico.image : Ico.file;
}

/// Opens a hidden item only after a clear yes.
Future<bool> reveal(BuildContext context, Json entry) async =>
    entry['sensitive'] != true ||
    await confirm(context, tr('Open {name}?', {'name': entry['name']}), tr('This item may contain passwords or keys. Its contents will appear on screen.'), tr('Open anyway'));

class FilesScreen extends StatefulWidget {
  const FilesScreen(this.live, {super.key});

  final Live live;

  @override
  State<FilesScreen> createState() => _FilesScreenState();
}

class _FilesScreenState extends State<FilesScreen> {
  final _search = TextEditingController();
  String _query = '';
  Json? _listing;
  List<String> _places = const [];
  String? _progress;
  var _version = 0;

  /// Folders the person agreed to open although they may hold secrets.
  final _revealed = <String>{};

  Api get _api => widget.live.api;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Future<Json> _list(String? folder, bool ask) async {
    if (_places.isEmpty) {
      _places = ((await _api.get('/files/places', ask: ask))['places'] as List).cast<String>();
    }
    final path = folder ?? _places.firstOrNull;
    if (path == null) return {'entries': <Json>[], 'parent': null};
    final data = _query.isNotEmpty
        ? {...await _api.get('/files/search', query: {'path': path, 'q': _query}, ask: ask), 'path': path}
        : await _api.get('/files/list',
            query: {'path': path, if (_revealed.any((r) => _within(path, r))) 'reveal': 'true'}, ask: ask);
    if (mounted) setState(() => _listing = data);
    return data;
  }

  void _reload() => setState(() => _version++);

  void _clearSearch() {
    _search.clear();
    _query = '';
  }

  Future<void> _open(Json entry) async {
    final nav = NavScope.read(context);
    if (entry['blocked'] != null && !(widget.live.windows && entry['blocked'] == 'sensitive')) {
      return say(context, '${ApiError(entry['blocked'] as String)}');
    }
    if (!await reveal(context, entry) || !mounted) return;
    await nav.go(() {
      if (entry['folder'] == true) {
        if (entry['sensitive'] == true) _revealed.add(entry['path'] as String);
        _clearSearch();
        nav.folder = entry['path'] as String;
      } else {
        nav.file = entry;
      }
    });
  }

  Future<void> _up() async {
    final nav = NavScope.read(context);
    final parent = _listing?['parent'] as String?;
    if (parent != null) {
      await nav.go(() {
        _clearSearch();
        nav.folder = parent;
      });
    } else if (_places.length > 1) {
      final place = await choose(context, tr('Other locations'), [for (final p in _places) (p, shortPath(p), Ico.folder)]);
      if (place != null) await nav.go(() => nav.folder = place);
    }
  }

  Future<void> _upload(String folder) async {
    final device = Scope.read(context).device;
    await attempt(context, () async {
      for (final path in await device.pickFiles()) {
        final name = baseName(path);
        await _api.upload(File(path), name, {
          'path': folder, if (widget.live.windows && _revealed.any((r) => _within(folder, r))) 'reveal': 'true',
        },
            progress: (part) => mounted ? setState(() => _progress = '$name ${(part * 100).round()}%') : null);
      }
    });
    if (!mounted) return;
    setState(() => _progress = null);
    _reload();
  }

  Future<void> _add(String folder) async {
    final picked = await choose(context, baseName(folder), [
      ('upload', tr('Upload file'), Ico.up),
      ('folder', tr('New folder'), Ico.folder),
      ('terminal', tr('Open terminal here'), Ico.terminal),
      if (sectionsOf(widget.live).contains(Section.ai)) ('ai', tr('Open AI'), Ico.spark),
    ]);
    if (picked == null || !mounted) return;
    switch (picked) {
      case 'upload':
        await _upload(folder);
      case 'folder':
        final name = await askText(context, tr('New folder'), action: tr('Make folder'));
        if (name == null || !mounted) return;
        await attempt(context, () => _api.call('POST', '/files/folder', body: {
          'path': folder, 'name': name, if (widget.live.windows && _revealed.any((r) => _within(folder, r))) 'reveal': true,
        }));
        _reload();
      case 'terminal':
        await newSession(context, widget.live, folder: folder);
      case 'ai':
        final nav = NavScope.read(context);
        await nav.go(() {
          nav.section = Section.ai;
          nav.thread = null;
          nav.folder = folder;
        });
    }
  }

  Future<void> _menu(Json entry) async {
    if (entry['blocked'] != null && !(widget.live.windows && entry['blocked'] == 'sensitive')) return;
    final path = entry['path'] as String, name = entry['name'] as String, folder = entry['folder'] == true;
    final picked = await choose(context, name, [
      if (!folder) ('download', tr('Download to this device'), Ico.down),
      if (!widget.live.windows || _api.can('control')) ('rename', tr('Rename'), Ico.edit),
      if (!widget.live.windows || _api.can('control')) ('move', tr('Move to another folder'), Ico.folder),
      ('copy', tr('Copy path'), Ico.clipboard),
      if (folder) ('terminal', tr('Open terminal here'), Ico.terminal),
      if (!widget.live.windows) ('trash', tr('Move to trash'), Ico.trash),
    ]);
    if (picked == null || !mounted) return;
    final secret = entry['sensitive'] == true;
    if (secret && picked != 'copy' && !await reveal(context, entry) || !mounted) return;
    switch (picked) {
      case 'download':
        await download(context, _api, entry, (text) => mounted ? setState(() => _progress = text) : null);
        return;
      case 'copy':
        await Clipboard.setData(ClipboardData(text: path));
        return;
      case 'terminal':
        return newSession(context, widget.live, folder: path);
      case 'rename':
        final next = await askText(context, tr('Rename'), initial: name);
        if (next == null || next == name || !mounted) return;
        await attempt(context, () => _api.call('PATCH', '/files/item', body: {'path': path, 'name': next, 'reveal': secret}));
      case 'move':
        final target = await sheet<String>(context,
            title: tr('Move {name} to', {'name': name}), builder: (context) => FolderPicker(_api, start: _listing!['path'] as String));
        if (target == null || !mounted) return;
        await attempt(context, () => _api.call('PATCH', '/files/item', body: {'path': path, 'folder': target, 'reveal': secret}));
      case 'trash':
        if (!await confirm(context, tr('Move {name} to trash?', {'name': name}), tr('You can recover it from the trash on the server.'), tr('Move')) ||
            !mounted) {
          return;
        }
        await attempt(context,
            () => _api.call('DELETE', '/files/item', query: {'path': path, if (secret) 'reveal': 'true'}));
    }
    _reload();
  }

  Widget _entries(String? folder) => Load<Json>(
      key: ValueKey((_api.machine.id, folder, _query, _version)),
      api: _api,
      from: (ask) => _list(folder, ask),
      builder: (context, data, reload) {
        final chosen = NavScope.of(context).file?['path'];
        final entries = (data['entries'] as List).cast<Json>();
        if (_query.isEmpty) {
          entries.sort((a, b) => a['folder'] != b['folder']
              ? (a['folder'] == true ? -1 : 1)
              : '${a['name']}'.toLowerCase().compareTo('${b['name']}'.toLowerCase()));
        }
        if (entries.isEmpty) return Note(_query.isEmpty ? tr('This folder is empty.') : tr('No files found.'));
        return RefreshIndicator(
            onRefresh: reload,
            color: Look.hueOf(context).ink,
            backgroundColor: Look.hueOf(context).light,
            child: CustomScrollView(slivers: [
              if (layoutOf(context, Part.files) == Layout.grid)
                SliverGrid.builder(
                    gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                        maxCrossAxisExtent: 150, mainAxisExtent: 92 + MediaQuery.textScalerOf(context).scale(38), crossAxisSpacing: 6, mainAxisSpacing: 6),
                    itemCount: entries.length,
                    itemBuilder: (context, i) => _Entry(entries[i],
                        tile: true, chosen: entries[i]['path'] == chosen, onTap: () => _open(entries[i]), onMenu: () => _menu(entries[i])))
              else
                SliverList.builder(
                    itemCount: entries.length,
                    itemBuilder: (context, i) => _Entry(entries[i],
                        chosen: entries[i]['path'] == chosen,
                        place: _query.isEmpty ? null : shortPath(remoteParent(entries[i]['path'] as String)),
                        onTap: () => _open(entries[i]),
                        onMenu: () => _menu(entries[i]))),
              if (data['more'] == true)
                SliverToBoxAdapter(
                    child: Padding(
                        padding: const EdgeInsets.all(14),
                        child: Text(tr('More results are available. Search by name to narrow them down.'), style: small))),
            ]));
      });

  Widget _crumbs(String folder, Nav nav) {
    final root = _places.where((p) => _within(folder, p)).firstOrNull;
    if (root == null) return const SizedBox.shrink();
    final paths = [root];
    for (final name in folder.substring(root.length).split(r'\').where((part) => part.isNotEmpty)) {
      paths.add(_remoteJoin(paths.last, name));
    }
    return SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(children: [
          for (final path in paths) ...[
            if (path != root) const Padding(padding: EdgeInsets.symmetric(horizontal: 5), child: Icn(Ico.next, size: 12)),
            Tap(label: path, onTap: () => nav.go(() {
              _clearSearch();
              nav.folder = path;
            }), child: Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Text(baseName(path), style: small))),
          ],
        ]));
  }

  @override
  Widget build(BuildContext context) => Gate(
      api: _api,
      permission: 'files',
      builder: (context) {
        final nav = NavScope.of(context), file = nav.file;
        final folder = _listing?['path'] as String? ?? nav.folder;
        final title = folder == null ? tr('Files') : baseName(folder);
        final canUp = _listing?['parent'] != null || _places.length > 1;
        final search = Field(_search,
            hint: tr('Search files in {folder}', {'folder': title}),
            icon: Ico.search,
            onChange: (text) {
              if (text.trim().isEmpty && _query.isNotEmpty) setState(() => _query = '');
            },
            onSubmit: (text) => setState(() => _query = text.trim().length < 2 ? '' : text.trim()));
        final up = Round(Ico.up, size: wide(context) ? 44 : 48, label: tr('Parent folder'), onTap: canUp ? _up : null);
        final add = Round(Ico.plus,
            size: wide(context) ? 44 : 48,
            on: true,
            label: tr('Add here'),
            onTap: folder == null || _progress != null || widget.live.windows && !_api.can('control') ? null : () => _add(folder));
        final crumbs = folder != null && widget.live.windows ? _crumbs(folder, nav) : null;
        if (wide(context) && layoutOf(context, Part.files) == Layout.grid) {
          if (file == null) {
            return Panel(
                title: title,
                detail: _progress ?? shortPath(folder),
                end: Row(children: [SizedBox(width: 280, child: search), const SizedBox(width: 10), up, const SizedBox(width: 8), add]),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [?crumbs, Expanded(child: _entries(nav.folder))]));
          }
          return Glass(
              pane: true,
              padding: const EdgeInsets.all(18),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Act(tr('Back to {folder}', {'folder': title}), icon: Ico.back, height: 44, onTap: () => nav.go(() => nav.file = null)),
                const SizedBox(height: 12),
                Expanded(child: FileView(widget.live, file, key: ValueKey(file['path']), onSaved: _reload)),
              ]));
        }
        if (wide(context)) {
          return Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            SizedBox(
                width: 340,
                child: Panel(
                    title: title,
                    detail: _progress ?? shortPath(folder),
                    end: Row(children: [up, const SizedBox(width: 8), add]),
                    child: Column(children: [?crumbs, search, const SizedBox(height: 10), Expanded(child: _entries(nav.folder))]))),
            const SizedBox(width: 16),
            Expanded(
                child: file == null
                    ? Glass(pane: true, child: Note(tr('Choose a file to view or edit.'), icon: Ico.file))
                    : Glass(
                        pane: true,
                        padding: const EdgeInsets.all(18),
                        child: FileView(widget.live, file, key: ValueKey(file['path']), onSaved: _reload))),
          ]);
        }
        if (file != null) return FileView(widget.live, file, key: ValueKey(file['path']), onSaved: () {});
        return Screen(
            title: tr('Files'),
            detail: _progress ?? '${_api.machine.name}, ${folder == null ? '…' : shortPath(folder)}',
            actions: [up, add],
            body: Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 100),
                child: Column(children: [
                  ?crumbs,
                  search,
                  const SizedBox(height: 14),
                  Expanded(
                      child: Glass(
                          pane: true, radius: 26, padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 8), child: _entries(nav.folder))),
                ])));
      });
}

class _Entry extends StatelessWidget {
  const _Entry(this.entry, {required this.chosen, this.place, this.tile = false, required this.onTap, required this.onMenu});

  final Json entry;
  final bool chosen;
  final String? place;

  /// A large mark with the name below it.
  final bool tile;
  final VoidCallback onTap, onMenu;

  @override
  Widget build(BuildContext context) {
    final folder = entry['folder'] == true, modified = entry['modified'] as num?;
    final end = entry['blocked'] != null
        ? tr('Could not open')
        : entry['sensitive'] == true
            ? tr('Hidden')
            : folder
                ? (modified == null ? '' : when(fromSeconds(modified), daily: true))
                : size(entry['size'] as num? ?? 0);
    if (tile) {
      final hue = Look.hueOf(context), radius = Look.corner(context, 18);
      return Tap(
          onTap: onTap,
          onLongPress: onMenu,
          radius: 18,
          child: Container(
              padding: const EdgeInsets.fromLTRB(8, 12, 8, 6),
              decoration: BoxDecoration(color: chosen ? const Color(0x33ffffff) : null, borderRadius: BorderRadius.circular(radius)),
              child: Column(children: [
                Container(
                    width: 64,
                    height: 52,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                        color: folder ? hue.deep.withValues(alpha: .3) : const Color(0x14ffffff), borderRadius: BorderRadius.circular(14)),
                    child: Icn(fileIcon(entry), size: 25, color: folder ? hue.light : Colors.white)),
                const SizedBox(height: 7),
                Text('${entry['name']}',
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14, height: 1.3, fontWeight: FontWeight.w500)),
                Text(end, maxLines: 1, overflow: TextOverflow.ellipsis, style: small.copyWith(fontSize: 12.5)),
              ])));
    }
    return Tap(
        onTap: onTap,
        onLongPress: onMenu,
        radius: 16,
        child: Container(
            constraints: const BoxConstraints(minHeight: 50),
            padding: const EdgeInsetsDirectional.only(start: 12),
            decoration:
                BoxDecoration(color: chosen ? const Color(0x33ffffff) : null, borderRadius: BorderRadius.circular(16)),
            child: Row(children: [
              Icn(fileIcon(entry)),
              const SizedBox(width: 13),
              Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('${entry['name']}',
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w500)),
                if (place != null) Text(place!, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
              ])),
              const SizedBox(width: 8),
              Text(end, style: small),
              Tap(
                  onTap: onMenu,
                  label: tr('Options for {name}', {'name': entry['name']}),
                  child: const SizedBox(width: 40, height: 44, child: Center(child: Icn(Ico.more, size: 18, color: Tint.muted)))),
            ])));
  }
}

Future<void> download(BuildContext context, Api api, Json entry, void Function(String?) progress) async {
  final state = Scope.read(context), name = entry['name'] as String;
  // Windows forbids some characters that Linux allows.
  final safe = name.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_');
  final ok = await attempt(context, () async {
    final target = File('${state.cache}${Platform.pathSeparator}$safe');
    await api.download(entry['path'] as String, target,
        reveal: entry['sensitive'] == true, progress: (part) => progress('$name ${(part * 100).round()}%'));
    await state.device.publish(target.path, safe);
  });
  progress(null);
  if (ok && context.mounted) say(context, tr('Downloaded {name} to Downloads.', {'name': name}));
}

Future<String?> chooseAgentFolder(BuildContext context, Live live) {
  final start = NavScope.read(context).folder;
  if (!live.api.can('files')) {
    return askText(context, tr('Folder on the server'), initial: start ?? '', action: tr('Choose this folder'));
  }
  return sheet<String>(context, title: tr('Choose folder'), builder: (_) => FolderPicker(live.api, start: start));
}

class FolderPicker extends StatefulWidget {
  const FolderPicker(this.api, {super.key, this.start});

  final Api api;
  final String? start;

  @override
  State<FolderPicker> createState() => _FolderPickerState();
}

class _FolderPickerState extends State<FolderPicker> {
  late String? _path = widget.start;
  List<String>? _places;

  @override
  Widget build(BuildContext context) => SizedBox(
      height: min(440, MediaQuery.sizeOf(context).height * .55),
      child: Load<Json>(
          key: ValueKey(_path),
          api: widget.api,
          from: (ask) async {
            if (_path == null || _drivePath(_path!)) {
              _places ??= ((await widget.api.get('/files/places', ask: ask))['places'] as List).cast<String>();
            }
            final path = _path ?? _places?.firstOrNull;
            if (path == null) throw const ApiError('outside');
            return widget.api.get('/files/list', query: {'path': path}, ask: ask);
          },
          builder: (context, data, _) {
            final path = data['path'] as String, parent = data['parent'] as String?;
            final folders = [
              for (final e in (data['entries'] as List).cast<Json>())
                if (e['folder'] == true && e['blocked'] == null && e['sensitive'] != true) e
            ]..sort((a, b) => '${a['name']}'.toLowerCase().compareTo('${b['name']}'.toLowerCase()));
            return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(shortPath(path), textDirection: TextDirection.ltr, maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
              const SizedBox(height: 6),
              Expanded(
                  child: ListView(children: [
                if (parent != null) Item(icon: Ico.up, title: tr('Parent folder'), onTap: () => setState(() => _path = parent)),
                if (parent == null && _drivePath(path))
                  for (final place in _places ?? const <String>[])
                    if (place.toLowerCase() != path.toLowerCase())
                      Item(icon: Ico.folder, title: place, onTap: () => setState(() => _path = place)),
                for (final f in folders)
                  Item(icon: Ico.folder, title: '${f['name']}', onTap: () => setState(() => _path = f['path'] as String)),
              ])),
              const SizedBox(height: 10),
              Act(tr('Choose {folder}', {'folder': baseName(path)}), primary: true, onTap: () => Navigator.pop(context, path)),
            ]);
          }));
}

/// Shows a picture, or text that can be edited.
class FileView extends StatefulWidget {
  const FileView(this.live, this.entry, {super.key, required this.onSaved});

  final Live live;
  final Json entry;
  final VoidCallback onSaved;

  @override
  State<FileView> createState() => _FileViewState();
}

class _FileViewState extends State<FileView> {
  final _undo = UndoHistoryController();
  late final _text = CodeController(widget.entry['name'] as String);
  late final Nav _nav;
  File? _picture;
  Json? _data;
  ApiError? _error;
  String _saved = '';
  String? _progress;
  var _tab = 0, _saving = false, _dirty = false;

  Api get _api => widget.live.api;
  String get _name => widget.entry['name'] as String;
  String get _path => widget.entry['path'] as String;
  bool get _secret => widget.entry['sensitive'] == true;
  bool get _isPicture => RegExp(r'^image/(png|jpeg|gif|webp|bmp)$').hasMatch('${widget.entry['type']}');
  bool get _markdown => _name.toLowerCase().endsWith('.md');
  bool get _canSave => _data?['version'] != null && (!widget.live.windows || _api.can('control'));

  @override
  void initState() {
    super.initState();
    _nav = NavScope.read(context);
    _text.addListener(_changed);
    _load();
  }

  void _changed() {
    final dirty = _text.text != _saved;
    if (dirty == _dirty) return;
    _dirty = dirty;
    _nav.leaving = dirty ? _leave : null;
    setState(() {});
  }

  Future<bool> _leave() async =>
      !mounted || await confirm(context, tr('Discard unsaved changes?'), tr('{name} has unsaved changes.', {'name': _name}), tr('Discard'));

  Future<void> _load() async {
    setState(() => _error = null);
    try {
      if (_isPicture) {
        if ((widget.entry['size'] as num? ?? 0) > 30 << 20) throw const ApiError('too_large');
        final cache = Scope.read(context).cache;
        final file = File('$cache${Platform.pathSeparator}view-${_path.hashCode}');
        await _api.download(_path, file, reveal: _secret);
        final old = _picture;
        if (!mounted) {
          await file.delete();
          return;
        }
        if (old != null) await FileImage(old).evict();
        setState(() => _picture = file);
        return;
      }
      final data = await _api.get('/files/text', query: {'path': _path, if (_secret) 'reveal': 'true'});
      if (!mounted) return;
      _saved = data['text'] as String;
      _data = data;
      _text.text = _saved;
      _dirty = false;
      _nav.leaving = null;
      setState(() {});
    } on ApiError catch (error) {
      if (mounted) setState(() => _error = error);
    }
  }

  Future<void> _save() async {
    if (!_canSave || !_dirty || _saving) return;
    setState(() => _saving = true);
    final text = _text.text;
    await attempt(context, () async {
      final data = await _api.call('PUT', '/files/text',
          query: {'path': _path, 'version': _data!['version'] as String, if (_secret) 'reveal': 'true'}, body: text) as Json;
      if (!mounted) return;
      _data = data;
      _saved = text;
      _dirty = _text.text != _saved;
      _nav.leaving = _dirty ? _leave : null;
      widget.onSaved();
    });
    if (mounted) setState(() => _saving = false);
  }

  void _insert(String text) {
    final at = _text.selection.isValid ? _text.selection : TextSelection.collapsed(offset: _text.text.length);
    _text.value = _text.value.replaced(TextRange(start: at.start, end: at.end), text);
  }

  void _move(int by) {
    final at = (_text.selection.extentOffset + by).clamp(0, _text.text.length);
    _text.selection = TextSelection.collapsed(offset: at);
  }

  Future<void> _askAi() => _nav.go(() {
        Clipboard.setData(ClipboardData(text: _path));
        _nav.section = Section.ai;
        _nav.thread = null;
        _nav.folder = remoteParent(_path);
        say(context, tr('File path copied. You can paste it into the AI session.'));
      });

  Future<void> _openCode() async {
    final user = RegExp(r'^/home/([^/]+)/').firstMatch(_path)?[1];
    final host = Uri.parse(_api.machine.url).host;
    final uri = Uri(
        scheme: 'vscode', host: 'vscode-remote', path: '/ssh-remote+${user == null ? '' : '$user@'}$host$_path');
    await attempt(context, () => Scope.read(context).device.open('$uri'));
  }

  @override
  void dispose() {
    _nav.leaving = null;
    _text.dispose();
    _undo.dispose();
    _picture?.delete().ignore();
    super.dispose();
  }

  Widget _content() {
    final error = _error;
    if (error != null) {
      return Note('$error', icon: Ico.warning, action: tr('Download to this device'),
          onTap: () => download(context, _api, widget.entry, (text) => mounted ? setState(() => _progress = text) : null));
    }
    if (_picture != null) {
      return ClipRRect(
          borderRadius: BorderRadius.circular(20),
          child: InteractiveViewer(
              maxScale: 8,
              child: Center(
                  child: Image.file(_picture!,
                      errorBuilder: (_, _, _) => Note(tr('Could not read this image.'), icon: Ico.image)))));
    }
    if (_data == null) return const Busy();
    return switch (_tab) {
      1 => Container(
          decoration: BoxDecoration(color: Tint.well, borderRadius: BorderRadius.circular(24)),
          child: ListView(padding: const EdgeInsets.all(18), children: [Directionality(textDirection: TextDirection.ltr, child: Changes(_saved, _text.text))])),
      2 => Glass(radius: 24, child: ListView(padding: const EdgeInsets.all(20), children: markdown(_text.text))),
      _ => Directionality(
          textDirection: TextDirection.ltr,
          child: CodeEditor(_text, undo: _undo, readOnly: !_canSave)),
    };
  }

  @override
  Widget build(BuildContext context) {
    final big = wide(context), typing = MediaQuery.viewInsetsOf(context).bottom > 0;
    final folder = shortPath(remoteParent(_path));
    final state = _progress ??
        (_saving
            ? tr('Saving')
            : _dirty
                ? tr('Unsaved')
                : _data?['cut'] == true
                    ? tr('Preview only, file too large to edit')
                    : tr('Saved'));
    // Next to the list of a small window there is little room for words.
    final tight = big && MediaQuery.sizeOf(context).width < 1100, onSave = _dirty && _canSave && !_saving ? _save : null;
    final save = tight
        ? Round(Ico.check, size: 44, label: tr('Save'), on: onSave != null, onTap: onSave)
        : Act(tr('Save'), primary: true, height: big ? 44 : 48, onTap: onSave);
    final tabs = Segments([tr('Edit'), tr('Changes'), if (_markdown) tr('Preview')],
        index: _tab, onChange: (i) => setState(() => _tab = i));
    final keys = Row(textDirection: TextDirection.ltr, children: [
      for (final (i, key) in [
        KeyCap(text: 'Tab', onTap: () => _insert('  ')),
        KeyCap(text: ':', onTap: () => _insert(':')),
        KeyCap(text: '-', onTap: () => _insert('-')),
        KeyCap(text: '"', onTap: () => _insert('"')),
        KeyCap(icon: Ico.left, label: tr('Left'), onTap: () => _move(-1)),
        KeyCap(icon: Ico.right, label: tr('Right'), onTap: () => _move(1)),
        KeyCap(icon: Ico.restart, label: tr('Undo'), onTap: _undo.undo),
      ].indexed) ...[if (i > 0) const SizedBox(width: 7), Expanded(child: key)],
    ]);
    final content = CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.keyS, control: true): _save}, child: _content());
    final words = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(_name, maxLines: 1, overflow: TextOverflow.ellipsis, style: heading.copyWith(fontSize: 18)),
      Text(_isPicture ? folder : '$folder, $state', maxLines: 1, overflow: TextOverflow.ellipsis, style: small),
    ]);
    if (big) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Expanded(child: words),
          if (_data != null) SizedBox(width: tight ? 200 : _markdown ? 330 : 220, child: tabs),
          const SizedBox(width: 10),
          if (Platform.isWindows && !widget.live.windows) ...[
            Round(Ico.code, size: 44, label: tr('Open in VS Code'), onTap: _openCode),
            const SizedBox(width: 10),
          ],
          if (!_isPicture) save,
        ]),
        const SizedBox(height: 12),
        Expanded(child: content),
      ]);
    }
    return Column(children: [
      Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 12),
          child: Row(children: [
            Round(Ico.back, label: tr('Back'), onTap: _nav.back),
            const SizedBox(width: 12),
            Expanded(child: words),
            const SizedBox(width: 10),
            if (!_isPicture) save,
          ])),
      if (_data != null && !typing) Padding(padding: const EdgeInsets.fromLTRB(20, 0, 20, 12), child: tabs),
      Expanded(child: Padding(padding: const EdgeInsets.symmetric(horizontal: 14), child: content)),
      if (_canSave && _tab == 0) Padding(padding: const EdgeInsets.fromLTRB(20, 10, 20, 0), child: keys),
      if (!typing && sectionsOf(widget.live).contains(Section.ai))
        Padding(padding: const EdgeInsets.fromLTRB(20, 10, 20, 0), child: Act(tr('Ask AI about this file'), icon: Ico.spark, onTap: _askAi)),
      SizedBox(height: typing ? 8 : 100),
    ]);
  }
}
