import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/i18n.dart';
import '../core/live.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/words.dart';
import 'backups.dart';

/// Owned by the open Docker page and refreshed with its container list.
class DockerImageUpdates extends ChangeNotifier {
  DockerImageUpdates(this.live);

  final Live live;
  Json? status;
  ApiError? error;
  var _busy = false, _disposed = false;

  bool get supported => live.core?.has('image_updates') == true;
  Iterable<Json> get containers => (status?['containers'] as List? ?? const []).cast<Json>();
  Json? find(Object? id) => containers.where((row) => row['id'] == id).firstOrNull;

  Future<void> refresh() async {
    if (!supported || _disposed || _busy) return;
    _busy = true;
    try {
      status = await live.api.get('/docker/updates', ask: false);
      error = null;
    } on ApiError catch (problem) {
      error = problem;
    } finally {
      _busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// A small marker beside the existing container state.
class DockerUpdateMark extends StatelessWidget {
  const DockerUpdateMark(this.updates, this.id, {super.key});

  final DockerImageUpdates updates;
  final Object? id;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: updates,
    builder: (_, _) => updates.supported && updates.find(id)?['state'] == 'available'
        ? Tooltip(
            message: tr('New image available'),
            child: const Icn(Ico.up, color: Tint.edge, size: 17),
          )
        : const SizedBox.shrink(),
  );
}

class DockerUpdateControls extends StatelessWidget {
  const DockerUpdateControls(this.updates, {super.key});

  final DockerImageUpdates updates;

  @override
  Widget build(BuildContext context) {
    if (!updates.supported) return const SizedBox.shrink();
    return Round(
      Ico.image,
      label: tr('Check for image updates'),
      onTap: () async {
        await updates.refresh();
        if (context.mounted) {
          await sheet<void>(context, title: tr('Image updates'), builder: (_) => _ImageSettings(updates));
        }
      },
    );
  }
}

class _ImageSettings extends StatefulWidget {
  const _ImageSettings(this.updates);

  final DockerImageUpdates updates;

  @override
  State<_ImageSettings> createState() => _ImageSettingsState();
}

class _ImageSettingsState extends State<_ImageSettings> {
  var _busy = false;
  DockerImageUpdates get _updates => widget.updates;
  Api get _api => _updates.live.api;

  Future<void> _mode(bool daily) async {
    setState(() => _busy = true);
    await attempt(
      context,
      () async => _api.call('PUT', '/docker/updates/settings', body: {'mode': daily ? 'daily' : 'off'}),
    );
    await _updates.refresh();
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _check() async {
    setState(() => _busy = true);
    Json? job;
    final ok = await attempt(context, () async => job = await _api.call('POST', '/docker/updates/check') as Json);
    if (ok && mounted) {
      await sheet<bool>(
        context,
        title: tr('Check images'),
        builder: (_) => UpgradeJob(_api, '/docker/jobs/${segment(job!['id']!)}'),
      );
    }
    await _updates.refresh();
    if (mounted) setState(() => _busy = false);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: _updates,
    builder: (context, _) {
      final checked = _updates.status?['checked'] as num?;
      final count = _updates.containers.where((row) => row['state'] == 'available').length;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 10,
        children: [
          if (_updates.error != null)
            Note('${_updates.error}', icon: Ico.warning, action: tr('Try again'), onTap: _updates.refresh)
          else
            Text(
              checked == null
                  ? tr('Images haven’t been checked yet.')
                  : trn(count, '{n} container has a new image · {date}', '{n} containers have new images · {date}', {'date': when(fromSeconds(checked))}),
              style: small,
            ),
          SwitchItem(
            title: tr('Check daily'),
            detail: tr('You choose when to update containers.'),
            on: _updates.status?['mode'] == 'daily',
            onChange: !_api.can('control') || _busy || _updates.status == null ? null : _mode,
          ),
          if (_api.can('control')) Act(tr('Check now'), icon: Ico.restart, primary: true, onTap: _busy ? null : _check),
        ],
      );
    },
  );
}

/// Adds status and the update action to a container's existing detail view.
class DockerContainerUpdate extends StatefulWidget {
  const DockerContainerUpdate(this.updates, this.container, {super.key, this.onChanged});

  final DockerImageUpdates updates;
  final Json container;
  final Future<void> Function()? onChanged;

  @override
  State<DockerContainerUpdate> createState() => _DockerContainerUpdateState();
}

class _DockerContainerUpdateState extends State<DockerContainerUpdate> {
  var _busy = false;
  DockerImageUpdates get _updates => widget.updates;
  Api get _api => _updates.live.api;

  Future<void> _update(Json update) async {
    setState(() => _busy = true);
    try {
      await _confirmAndRun(update);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmAndRun(Json update) async {
    final row = widget.container, id = row['id'] as String, name = row['name'] as String;
    final database = update['database'] as String?, last = update['last_backup'] as num?;
    final age = last == null ? null : DateTime.now().difference(fromSeconds(last));
    final needsBackup = database != null && (age == null || age.isNegative || age.inHours >= 24);
    final offerBackup = _updates.live.core?.has('backups') == true && _api.can('files');
    final action = await choose(
      context,
      tr('Update {name}?', {'name': name}),
      [
        if (offerBackup) ('backup', tr('Back up first'), Ico.backup),
        ('update', needsBackup ? tr('Update without a recent backup') : tr('Update'), Ico.up),
      ],
      note: [
        tr('Compose will pull the image and may recreate the container. Service may be interrupted during the check.'),
        if (last != null) tr('Last backup: {date}.', {'date': when(fromSeconds(last))}) else tr('This container has no backups yet.'),
        if (needsBackup) tr('The database needs a backup from the last 24 hours.'),
        if (database != null)
          tr('If you restore the old image, changes to the data files may prevent the old database from opening.'),
      ].join('\n\n'),
    );
    if (action == null || !mounted) return;
    if (action == 'backup') {
      final backedUp = await backupBeforeUpdate(context, _updates.live, id);
      await _updates.refresh();
      if (backedUp && mounted) {
        final fresh = _updates.find(id);
        if (fresh != null && fresh['last_backup'] != last) {
          await _confirmAndRun(fresh);
        }
      }
      return;
    }
    final protected = row['protected'] == true;
    final typed = protected ? await askText(context, tr('Enter the name {name}', {'name': name}), exact: name, action: tr('Confirm')) : null;
    if (!mounted || protected && typed == null) return;
    Json? job;
    final ok = await attempt(context, () async {
      job = await _api.call(
        'POST',
        '/docker/containers/${segment(id)}/update',
        body: {'instance': row['instance'], 'confirm': ?typed, 'without_backup': needsBackup},
      ) as Json;
    });
    if (ok && mounted) {
      await sheet<bool>(
        context,
        title: tr('Update {name}', {'name': name}),
        builder: (_) => UpgradeJob(_api, '/docker/jobs/${segment(job!['id']!)}'),
      );
    }
    await _updates.refresh();
    if (mounted) await widget.onChanged?.call();
  }

  @override
  Widget build(BuildContext context) {
    if (!_updates.supported) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: _updates,
      builder: (context, _) {
        final update = _updates.find(widget.container['id']);
        if (update == null) return const SizedBox.shrink();
        final (title, detail) = switch (update['state']) {
          'available' => (tr('New image available'), null),
          'current' => (tr('Image is up to date'), null),
          'pinned' => (tr('Image pinned by digest'), tr('To update, change the digest in the Compose file.')),
          'local' => (tr('Local image'), tr('Update the image the same way you created it.')),
          _ => (
            tr('Image update status unknown'),
            switch (update['reason']) {
              'buildx_unavailable' => tr('Docker Buildx is unavailable on the server.'),
              'registry_unavailable' => tr('The image registry didn’t respond.'),
              _ => null,
            },
          ),
        };
        final problem = switch (update['problem']) {
          'not_compose' => tr('Use the original deployment method or check the Compose files on the server.'),
          'replicas' => tr('Update this service’s replicas through Compose.'),
          'read_only' => tr('This Docker source is read-only.'),
          _ => null,
        };
        final available = update['state'] == 'available';
        final canUpdate = update['can_update'] == true && _api.can('control') && _api.can('terminal');
        return Item(
          icon: Ico.image,
          title: title,
          detail: detail ?? (available ? problem : null),
          end: canUpdate ? Act(tr('Update'), primary: true, onTap: _busy ? null : () => _update(update)) : null,
        );
      },
    );
  }
}
