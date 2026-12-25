import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../core/page_work.dart';
import '../ui/agent.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';
import '../ui/words.dart';
import 'ai.dart' show lockedNote;
import 'codex_chat.dart';
import 'files.dart';

String threadTitle(Json row) => switch (row['title']) {
  final String title when title.isNotEmpty => title,
  _ => tr('New conversation'),
};

/// The conversations and project folders of one machine, shared by the list, the chat and a new conversation.
class ChatBook extends ChangeNotifier {
  ChatBook(this.live, ValueListenable<bool>? visibility) {
    _work = PageWork(visibility, resume: () {
      if (started || _pendingSearch) fetch(quiet: !_pendingSearch);
    });
    _work.start();
  }

  Live live;
  final rows = <String, Json>{};
  List<Json> projects = const [];

  /// Conversations started here that the machine does not list yet.
  final _new = <String, Json>{};
  final search = TextEditingController();

  /// Folders whose conversations are all listed.
  final opened = <String>{};
  bool searching = false, archived = false, loading = false, started = false;
  bool _paged = false, _gone = false;
  String? cursor;
  ApiError? error;
  int _generation = 0;
  late final PageWork _work;
  bool _pendingSearch = false;

  Api get api => live.api;

  /// Whether this core keeps project folders and can rename and archive.
  bool get managed => live.core?.has('projects') == true;

  /// Windows ignores the case of a path.
  String key(String folder) => live.windows ? folder.toLowerCase() : folder;

  @override
  void dispose() {
    _gone = true;
    _work.dispose();
    search.dispose();
    super.dispose();
  }

  void _tell() {
    if (!_gone) notifyListeners();
  }

  void changed() => _tell();

  void searchSoon() {
    _generation++;
    _pendingSearch = true;
    _work.after(const Duration(milliseconds: 300), fetch);
  }

  /// Reads the newest conversations and the folders. A [quiet] read keeps what is on screen.
  Future<void> fetch({bool more = false, bool quiet = false}) async {
    if (!_work.visible) return;
    _pendingSearch = false;
    started = true;
    final generation = ++_generation, query = search.text.trim();
    if (!quiet) loading = true;
    error = null;
    if (!more && !quiet) {
      rows.clear();
      opened.clear();
      _paged = false;
    }
    _tell();
    try {
      final found = managed && !more ? (await api.get('/projects', ask: false))['projects'] as List : null;
      final page = await api.get(
        '/codex/threads',
        query: {
          if (query.isNotEmpty) 'search': query,
          if (archived) 'archived': 'true',
          if (more) 'cursor': cursor!,
        },
      );
      if (_gone || generation != _generation) return;
      if (found != null) projects = found.cast<Json>();
      if (quiet && !_paged && opened.isEmpty) rows.clear();
      _add(page);
      _new.removeWhere((id, _) => rows.containsKey(id));
      if (query.isEmpty && !archived) rows.addAll(_new);
      if (!quiet || !_paged) cursor = page['cursor'] as String?;
      _paged |= more;
    } on ApiError catch (e) {
      if (generation == _generation && !quiet) error = e;
    } finally {
      if (!_gone && generation == _generation) {
        loading = false;
        _tell();
      }
    }
  }

  void _add(Json page) {
    for (final row in (page['threads'] as List).cast<Json>()) {
      rows[row['id'] as String] = row;
    }
  }

  /// Lists every conversation of a folder.
  Future<void> open(String folder) async {
    opened.add(key(folder));
    _tell();
    if (!managed || archived || search.text.isNotEmpty) return;
    String? next;
    // Enough for one folder. The search finds what is older.
    for (var page = 0; page < 4; page++) {
      final answer = await api.get('/codex/threads', query: {'folder': folder, 'cursor': ?next});
      if (_gone) return;
      _add(answer);
      _tell();
      next = answer['cursor'] as String?;
      if (next == null) return;
    }
  }

  Json project(String folder) =>
      projects.where((p) => key(p['folder'] as String) == key(folder)).firstOrNull ?? {'folder': folder};

  String projectName(String folder) => project(folder)['name'] as String? ?? baseName(folder);

  String where(Json row) => [projectName(row['folder'] as String), ?row['branch']].join(' · ');

  List<(Json, List<Json>)> get groups {
    final all = rows.values.toList()..sort((a, b) => (b['updated'] as num).compareTo(a['updated'] as num));
    final result = <String, (Json, List<Json>)>{
      if (!archived && search.text.isEmpty)
        for (final p in projects) key(p['folder'] as String): (p, []),
    };
    for (final row in all) {
      final folder = row['folder'] as String;
      result.putIfAbsent(key(folder), () => (project(folder), [])).$2.add(row);
    }
    return result.values.toList();
  }

  void made(Json row, String text) {
    final id = row['id'] as String;
    rows[id] = _new[id] = {...row, if ('${row['title'] ?? ''}'.isEmpty) 'title': text.trim().split('\n').first};
    _tell();
  }

  Future<void> patch(String id, Json change) async {
    await api.call('PATCH', '/codex/threads/${segment(id)}', body: change);
    if (change.containsKey('archived')) {
      _new.remove(id);
      rows.remove(id);
    } else if (rows[id] case final row?) {
      rows[id] = {...row, 'title': change['name']};
    }
    _tell();
  }

  Future<void> save(String folder, {bool saved = true, Json name = const {}}) async {
    await api.call('PUT', '/projects', body: {'folder': folder, 'saved': saved, ...name});
    projects = ((await api.get('/projects', ask: false))['projects'] as List).cast<Json>();
    _tell();
  }

  /// Lets the person pick a folder of the machine and keeps it as a project. Answers its path.
  Future<String?> add(BuildContext context) async {
    final path = await chooseAgentFolder(context, live);
    if (path == null || !context.mounted) return null;
    if (managed && !await attempt(context, () => save(path))) return null;
    return path;
  }
}

/// Rename or put away one conversation. Answers true once it left the list.
Future<bool> threadMenu(BuildContext context, ChatBook book, String id) async {
  final title = threadTitle(book.rows[id] ?? const {});
  final picked = await choose(context, title, [
    ('name', tr('Rename'), Ico.edit),
    ('archive', book.archived ? tr('Restore') : tr('Archive'), Ico.backup),
  ]);
  if (picked == null || !context.mounted) return false;
  if (picked == 'archive') return attempt(context, () => book.patch(id, {'archived': !book.archived}));
  final name = await askText(context, tr('Rename'), initial: title, action: tr('Save'));
  if (name != null && context.mounted) await attempt(context, () => book.patch(id, {'name': name}));
  return false;
}

/// Everything about Codex: the list, a new conversation and an open one. A wide window shows the list beside them.
class CodexRoom extends StatefulWidget {
  const CodexRoom(this.live, {super.key});
  final Live live;

  @override
  State<CodexRoom> createState() => _CodexRoomState();
}

class _CodexRoomState extends State<CodexRoom> {
  late final ChatBook _book;
  late String _seen = _states();

  /// Changes whenever a turn starts, waits or ends.
  String _states() => [for (final row in widget.live.codex) '${row['id']} ${row['state']} ${row['since']}'].join(',');

  @override
  void initState() {
    super.initState();
    _book = ChatBook(widget.live, Scope.pageVisibilityOf(context));
  }

  @override
  void didUpdateWidget(CodexRoom old) {
    super.didUpdateWidget(old);
    _book.live = widget.live;
    final now = _states();
    if (now != _seen && _book.started) _book.fetch(quiet: true);
    _seen = now;
  }

  @override
  void dispose() {
    _book.dispose();
    super.dispose();
  }

  Widget _ready(Widget Function(List<Json> models) page) => Gate(
    api: widget.live.api,
    permission: 'agents',
    builder: (context) => !widget.live.api.unlocked.value
        ? lockedNote(context, widget.live)
        : Load<Json>(
            api: widget.live.api,
            from: (ask) => widget.live.api.get('/codex', ask: ask),
            builder: (context, data, reload) {
              if (data['signed_in'] == true) {
                return _Start(_book, child: page((data['models'] as List).cast<Json>()));
              }
              return Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Note(
                    data['installed'] == true
                        ? tr('Run codex login in a terminal on this machine.')
                        : tr('Install Codex on this machine.'),
                    action: tr('Go to terminal'),
                    onTap: () => NavScope.read(context).open(Section.terminal),
                  ),
                  Flat(tr('Try again'), onTap: reload),
                ],
              );
            },
          ),
  );

  Widget _chat(String id, List<Json> models) =>
      Conversation(widget.live, id, models, folder: _book.rows[id]?['folder'] as String?, key: ValueKey(id));

  @override
  Widget build(BuildContext context) {
    final nav = NavScope.of(context), live = widget.live;
    return Room(
      Agent.codex,
      child: ListenableBuilder(
        listenable: _book,
        builder: (context, _) {
          final id = nav.thread, row = _book.rows[id];
          final title = id == null ? tr('New conversation') : (row == null ? 'Codex' : threadTitle(row));
          final more = [
            if (id != null && row != null && _book.managed)
              Quiet(
                Ico.more,
                label: tr('More'),
                onTap: () async {
                  if (await threadMenu(context, _book, id) && nav.thread == id) await nav.back();
                },
              ),
          ];
          if (wide(context)) {
            return _ready(
              (models) => Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Container(
                    width: 280,
                    color: const Color(0xff202020),
                    child: Column(children: [_ListBar(_book), Expanded(child: _Threads(_book))]),
                  ),
                  Expanded(
                    child: Column(
                      children: [
                        if (id != null) RoomBar(title, detail: row == null ? null : _book.where(row), actions: more),
                        Expanded(child: id != null ? _chat(id, models) : _Draft(_book, models)),
                      ],
                    ),
                  ),
                ],
              ),
            );
          }
          final list = id == null && !nav.drafting;
          return Column(
            children: [
              if (list)
                _ListBar(_book)
              else
                RoomBar(
                  title,
                  detail: row == null ? live.api.machine.name : _book.where(row),
                  onBack: nav.back,
                  actions: more,
                ),
              Expanded(
                child: _ready(
                  (models) => list
                      ? _Threads(_book)
                      : id != null
                      ? _chat(id, models)
                      : _Draft(_book, models),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Reads the list once Codex can answer.
class _Start extends StatefulWidget {
  const _Start(this.book, {required this.child});
  final ChatBook book;
  final Widget child;

  @override
  State<_Start> createState() => _StartState();
}

class _StartState extends State<_Start> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !widget.book.started) widget.book.fetch();
    });
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _ListBar extends StatelessWidget {
  const _ListBar(this.book);
  final ChatBook book;

  @override
  Widget build(BuildContext context) => RoomBar(
    book.archived ? tr('Archived') : 'Codex',
    detail: wide(context) ? null : book.api.machine.name,
    onBack: () {
      if (!book.archived) {
        NavScope.read(context).closeRoom();
        return;
      }
      book
        ..archived = false
        ..fetch();
    },
    actions: [
      if (book.managed && !book.archived)
        Quiet(
          Ico.backup,
          label: tr('Archived'),
          onTap: () => book
            ..archived = true
            ..fetch(),
        ),
      Quiet(
        book.searching ? Ico.close : Ico.search,
        label: book.searching ? tr('Close') : tr('Search conversations'),
        onTap: () {
          book.searching = !book.searching;
          if (!book.searching && book.search.text.isNotEmpty) {
            book.search.clear();
            book.fetch();
          } else {
            book.changed();
          }
        },
      ),
    ],
  );
}

class _Threads extends StatelessWidget {
  const _Threads(this.book);
  final ChatBook book;

  static const _few = 5;

  Future<void> _addFolder(BuildContext context) async {
    final nav = NavScope.read(context), path = await book.add(context);
    if (path != null) await nav.draft(path);
  }

  Future<void> _projectMenu(BuildContext context, Json project) async {
    final folder = project['folder'] as String, nav = NavScope.read(context);
    final picked = await choose(context, book.projectName(folder), [
      ('new', tr('New conversation'), Ico.edit),
      if (book.api.can('files')) ('files', tr('Open in Files'), Ico.folder),
      if (book.managed) ('name', tr('Rename'), Ico.tune),
      if (book.managed)
        project['saved'] == true ? ('drop', tr('Remove from list'), Ico.close) : ('keep', tr('Keep in list'), Ico.check),
    ], note: folder);
    if (picked == null || !context.mounted) return;
    switch (picked) {
      case 'new':
        await nav.draft(folder);
      case 'files':
        await nav.go(
          () => nav
            ..section = Section.files
            ..file = null
            ..folder = folder,
        );
      case 'name':
        final name = await askText(
          context,
          tr('Rename'),
          note: tr('Only the name in this app changes. The folder keeps its own.'),
          initial: book.projectName(folder),
          action: tr('Save'),
        );
        if (name != null && context.mounted) await attempt(context, () => book.save(folder, name: {'name': name}));
      default:
        await attempt(context, () => book.save(folder, saved: picked == 'keep'));
    }
  }

  List<Widget> _group(BuildContext context, Json project, List<Json> rows, Map<Object?, Object?> states) {
    final nav = NavScope.of(context), folder = project['folder'] as String;
    final all = book.opened.contains(book.key(folder)) || book.archived || book.search.text.isNotEmpty;
    return [
      Padding(
        padding: const EdgeInsetsDirectional.only(top: 10),
        child: Row(
          children: [
            Expanded(
              child: Tap(
                onTap: () => _projectMenu(context, project),
                radius: 12,
                child: Container(
                  height: 44,
                  padding: const EdgeInsetsDirectional.only(start: 12),
                  child: Row(
                    spacing: 9,
                    children: [
                      const Icn(Ico.folder, size: 18, color: Tint.muted),
                      Flexible(
                        child: Text(
                          book.projectName(folder),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, height: 1.35),
                        ),
                      ),
                      if (project['branch'] case final String branch)
                        Flexible(child: Text(branch, maxLines: 1, overflow: TextOverflow.ellipsis, style: small)),
                    ],
                  ),
                ),
              ),
            ),
            if (!book.archived)
              Quiet(
                Ico.plus,
                size: 18,
                label: tr('New conversation in {folder}', {'folder': book.projectName(folder)}),
                onTap: () => nav.draft(folder),
              ),
          ],
        ),
      ),
      for (final row in all ? rows : rows.take(_few))
        ThreadRow(
          threadTitle(row),
          key: ValueKey(row['id']),
          time: when(fromSeconds(row['updated'] as num)),
          state: states[row['id']] ?? row['state'],
          chosen: nav.thread == row['id'],
          onTap: () => book.archived ? threadMenu(context, book, row['id'] as String) : nav.openThread(row['id'] as String),
          onHold: book.managed ? () => threadMenu(context, book, row['id'] as String) : null,
        ),
      if (!all && (rows.length > _few || rows.isEmpty && project['updated'] != null))
        ThreadRow(
          tr('Show more'),
          time: '',
          onTap: () => attempt(context, () => book.open(folder)),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final nav = NavScope.of(context), roomy = wide(context), live = book.live;
    final states = {for (final r in live.codex) r['id']: r['state']};
    final empty = book.rows.isEmpty, finding = book.archived || book.search.text.isNotEmpty;
    Widget line(Ico icon, String text, VoidCallback onTap) => Tap(
      onTap: onTap,
      radius: 12,
      child: Container(
        height: 44,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        child: Row(
          spacing: 11,
          children: [
            Icn(icon, size: 18),
            Expanded(child: Text(text, maxLines: 1, overflow: TextOverflow.ellipsis)),
          ],
        ),
      ),
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (book.searching)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: Field(
              book.search,
              icon: Ico.search,
              hint: tr('Search conversations'),
              autofocus: true,
              onChange: (_) => book.searchSoon(),
            ),
          ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
            children: [
              if (roomy && !book.archived) ...[
                line(Ico.edit, tr('New conversation'), nav.draft),
                line(Ico.folder, tr('Add project folder'), () => _addFolder(context)),
              ],
              for (final r in live.waitingChats)
                if (!book.rows.containsKey(r['id']) && !finding && !book.loading)
                  ThreadRow(
                    tr('Waiting for you'),
                    time: '',
                    state: 'waiting',
                    onTap: () => nav.openThread(r['id'] as String),
                  ),
              for (final (project, rows) in book.groups) ..._group(context, project, rows, states),
              if (book.loading)
                const Busy()
              else if (book.error != null)
                Note('${book.error}', action: tr('Try again'), onTap: book.fetch)
              else if (empty && (finding || book.projects.isEmpty))
                Note(tr('No conversations found.')),
              if (book.cursor != null && !book.loading && book.error == null)
                ThreadRow(tr('Show older conversations'), time: '', onTap: () => book.fetch(more: true)),
              if (!roomy && !finding) line(Ico.plus, tr('Add project folder'), () => _addFolder(context)),
            ],
          ),
        ),
        if (!roomy)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 14),
            child: Flat(tr('New conversation'), icon: Ico.edit, agent: Agent.codex, height: 52, onTap: nav.draft),
          )
        else if (live.core?.has('ai_usage') == true || live.core?.has('agents') == true)
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 10, 20, 18),
            child: Quietly(
              book.api,
              const ['/agents/usage'],
              builder: (context, answers) => Quota(answers.single?['codex'] as Json?),
            ),
          ),
      ],
    );
  }
}

/// A conversation that starts with its first message.
class _Draft extends StatelessWidget {
  const _Draft(this.book, this.models);
  final ChatBook book;
  final List<Json> models;

  String? _folder(Nav nav) =>
      nav.project ?? book.groups.firstOrNull?.$1['folder'] as String?;

  Future<void> _choose(BuildContext context) async {
    final nav = NavScope.read(context), current = _folder(nav);
    final folders = [for (final (project, _) in book.groups) project['folder'] as String];
    if (current != null && !folders.any((f) => book.key(f) == book.key(current))) folders.insert(0, current);
    final picked = await sheet<String>(
      context,
      title: tr('Project folder'),
      builder: (context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final folder in folders)
            Item(
              icon: Ico.folder,
              title: book.projectName(folder),
              detail: shortPath(folder),
              chosen: folder == current,
              end: folder == current ? const Icn(Ico.check) : null,
              onTap: () => Navigator.pop(context, folder),
            ),
          Item(icon: Ico.plus, title: tr('Add project folder'), onTap: () => Navigator.pop(context, '')),
        ],
      ),
    );
    if (picked == null || !context.mounted) return;
    final folder = picked.isEmpty ? await book.add(context) : picked;
    if (folder != null) await nav.draft(folder);
  }

  Future<bool> _send(BuildContext context, Json body) async {
    final nav = NavScope.read(context), live = book.live, folder = _folder(nav);
    if (folder == null) {
      await _choose(context);
      return false;
    }
    final settings = {for (final key in ['model', 'effort', 'access']) key: ?body[key]};
    final made = await live.api.call('POST', '/codex/threads', body: {'folder': folder, ...settings}) as Json;
    final id = made['id'] as String;
    book.made(made, body['text'] as String);
    // The text waits in the new conversation if it cannot be sent.
    live.drafts[id] = body['text'] as String;
    if (body['files'] case final List files) live.attachments[id] = [...files.cast<String>()];
    try {
      await live.api.call('POST', '/codex/threads/${segment(id)}/messages', body: body);
      live.drafts.remove(id);
      live.attachments.remove(id);
    } finally {
      live.drafts.remove(newChat);
      live.attachments.remove(newChat);
      if (context.mounted) await nav.openThread(id);
    }
    return true;
  }

  @override
  Widget build(BuildContext context) {
    final folder = _folder(NavScope.of(context));
    return ChatColumn(
      body: Center(
        child: SingleChildScrollView(
          child: Column(
            children: [
              const AgentMark(Agent.codex, size: 60),
              const SizedBox(height: 16),
              Text(
                tr('What should we work on?'),
                textAlign: TextAlign.center,
                style: const TextStyle(fontSize: 24, fontWeight: FontWeight.w600, height: 1.3),
              ),
              const SizedBox(height: 12),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 320),
                child: Flat(
                  folder == null ? tr('Choose folder') : book.projectName(folder),
                  icon: Ico.folder,
                  after: Ico.swap,
                  onTap: () => _choose(context),
                ),
              ),
            ],
          ),
        ),
      ),
      foot: Composer(
        book.live,
        newChat,
        models,
        hint: tr('Ask Codex to do something…'),
        send: (body) => _send(context, body),
      ),
    );
  }
}
