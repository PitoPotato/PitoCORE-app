part of 'docker.dart';

String _description(String id) => switch (id) {
  'jellyfin' => tr('Stream movies and music'),
  'immich' => tr('Back up photos and videos'),
  'nextcloud' => tr('Store and share files'),
  'uptime-kuma' => tr('Monitor websites and services'),
  'home-assistant' => tr('Control smart home devices'),
  'syncthing' => tr('Sync folders across devices'),
  'audiobookshelf' => tr('Listen to audiobooks and podcasts'),
  'paperless-ngx' => tr('Organize scanned documents'),
  'navidrome' => tr('Stream your music library'),
  _ => '',
};

class _Apps extends StatelessWidget {
  const _Apps(this.data, this.source);
  final DockerData data;
  final String source;

  @override
  Widget build(BuildContext context) => Load<Json>(
    api: data.live.api,
    from: (ask) => data.live.api.get('/apps', query: {'source': source}, ask: ask),
    builder: (context, page, refresh) => Column(
      spacing: 12,
      children: [
        for (final error in (page['errors'] as List? ?? const []).cast<Json>())
          Note(error['message'] as String, icon: Ico.warning),
        for (final app in (page['apps'] as List).cast<Json>())
          Block(
            title: app['name'] as String,
            children: [
              Item(
                icon: Ico.layers,
                title: _description(app['id'] as String),
                lines: 2,
                detail: "RAM ${app['memory_mb']} MB",
                onTap: () {
                  final uri = Uri.tryParse(app['website'] as String);
                  if (uri != null && uri.scheme == 'https' && uri.host.isNotEmpty) {
                    attempt(context, () => data.live.api.device.open(uri.toString()));
                  }
                },
              ),
              for (final row in (app['installed'] as List).cast<Json>())
                Item(icon: Ico.check, title: row['name'] as String, detail: row['folder'] as String?,
                  onTap: !data.live.api.can('ports') ? null : () => attempt(context, () async {
                    final state = Scope.read(context);
                    final opened = await state.openTunnel(data.live, int.parse('${row['port']}'));
                    await state.device.open(opened.url);
                  })),
              Act(
                tr('Install'),
                onTap: () async {
                  await sheet<void>(context, title: app['name'] as String, builder: (_) => _Install(data, source, app, page));
                  await refresh();
                },
              ),
            ],
          ),
      ],
    ),
  );
}

class _Install extends StatefulWidget {
  const _Install(this.data, this.source, this.app, this.page);
  final DockerData data;
  final String source;
  final Json app, page;

  @override
  State<_Install> createState() => _InstallState();
}

class _InstallState extends State<_Install> {
  Json get app => widget.app;
  Live get live => widget.data.live;
  late final fields = {
    for (final key in (app['fields'] as List).cast<String>())
      if (key != 'network')
        key: TextEditingController(
          text: switch (key) {
            'name' => app['id'] as String,
            'folder' when widget.page['folder'] != null => "${widget.page['folder']}/${app['id']}",
            'timezone' => widget.page['timezone'] as String? ?? 'UTC',
            'port' => "${app['port']}",
            _ => '',
          },
        ),
  };
  bool network = false, busy = false;
  String? job;

  @override
  void dispose() {
    for (final field in fields.values) {
      field.dispose();
    }
    super.dispose();
  }

  Future<void> install() async {
    final body = <String, dynamic>{
      'source': widget.source,
      for (final entry in fields.entries)
        entry.key: entry.key == 'port' ? int.tryParse(entry.value.text) : entry.value.text,
      if (fields.containsKey('port')) 'network': network,
    };
    final target = "${body['name']}\n${body['folder']}\n${warning()}";
    if (!await confirm(context, app['name'] as String, target, tr('Install')) || !mounted) return;
    setState(() => busy = true);
    await attempt(context, () async {
      final row = await live.api.call('POST', "/apps/${segment(app['id'] as String)}", body: body) as Json;
      job = row['id'] as String;
    });
    if (mounted) setState(() => busy = false);
  }

  Future<void> pick(String key) async {
    final path = await chooseAgentFolder(context, live);
    if (path == null || !mounted) return;
    setState(() => fields[key]!.text = key == 'folder' ? "${path == '/' ? '' : path}/${fields['name']!.text}" : path);
  }

  String warning() {
    if (app['privileged'] == true) return tr('Uses the host network and runs with privileged access.');
    if (app['host_network'] == true) return tr('Uses the host network. The web page starts on this machine only.');
    return tr('Docker can expose published ports even when ufw blocks them.');
  }

  @override
  Widget build(BuildContext context) {
    final folder = fields['folder']!.text;
    final admin = app['id'] == 'paperless-ngx';
    if (job != null) {
      return _JobView(
        live.api,
        job!,
        done: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(admin ? tr('Sign in as {user}. The password is in {file}.', {'user': 'admin', 'file': '$folder/.env'}) : tr('Open the app now and secure the administrator account.')),
            Act(
              tr('Open in browser'),
              onTap: live.api.can('ports')
                  ? () => attempt(context, () async {
                      final state = Scope.read(context);
                      final tunnel = await state.openTunnel(live, int.parse(fields['port']?.text ?? "${app['port']}"));
                      await state.device.open(tunnel.url);
                    })
                  : null,
            ),
          ],
        ),
      );
    }
    final labels = {
      'name': tr('Project name'),
      'folder': tr('Data folder'),
      'media': tr('Media folder (read only)'),
      'timezone': tr('Time zone'),
      'port': tr('Port'),
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 8,
      children: [
        for (final entry in fields.entries) ...[
          Text(labels[entry.key]!, style: small),
          Row(
            spacing: 6,
            children: [
              Expanded(child: Field(entry.value, onChange: (_) => setState(() {}))),
              if ((entry.key == 'folder' || entry.key == 'media') && live.api.can('files'))
                Round(Ico.folder, label: labels[entry.key]!, onTap: () => pick(entry.key)),
            ],
          ),
        ],
        if (fields.containsKey('port'))
          Segments(
            [tr('This machine only'), tr('My network')],
            index: network ? 1 : 0,
            onChange: (i) => setState(() => network = i == 1),
          ),
        Text(warning(), style: strong),
        if (folder.isNotEmpty) Text('$folder/.env', style: small),
        if (!admin) Text(tr('Open the app now and secure the administrator account.'), style: small),
        Act(
          tr('Install'),
          primary: true,
          onTap: busy || fields.values.any((f) => f.text.trim().isEmpty) ? null : install,
        ),
      ],
    );
  }
}
