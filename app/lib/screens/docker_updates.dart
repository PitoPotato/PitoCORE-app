import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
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
        ? const Tooltip(
            message: 'Có image mới',
            child: Icn(Ico.up, color: Tint.edge, size: 17),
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
      label: 'Kiểm tra image mới',
      onTap: () async {
        await updates.refresh();
        if (context.mounted) {
          await sheet<void>(context, title: 'Image mới', builder: (_) => _ImageSettings(updates));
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
        title: 'Kiểm tra image',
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
            Note('${_updates.error}', icon: Ico.warning, action: 'Thử lại', onTap: _updates.refresh)
          else
            Text(
              checked == null
                  ? 'Chưa kiểm tra image.'
                  : '$count container có image mới · ${when(fromSeconds(checked))}',
              style: small,
            ),
          SwitchItem(
            title: 'Kiểm tra hằng ngày',
            detail: 'Bạn chọn lúc cập nhật container.',
            on: _updates.status?['mode'] == 'daily',
            onChange: !_api.can('control') || _busy || _updates.status == null ? null : _mode,
          ),
          if (_api.can('control')) Act('Kiểm tra ngay', icon: Ico.restart, primary: true, onTap: _busy ? null : _check),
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
      'Cập nhật $name?',
      [
        if (offerBackup) ('backup', 'Sao lưu trước', Ico.backup),
        ('update', needsBackup ? 'Cập nhật dù chưa có bản sao mới' : 'Cập nhật', Ico.up),
      ],
      note: [
        'Compose sẽ tải image và có thể tạo lại container. Dịch vụ có thể gián đoạn trong lúc kiểm tra.',
        if (last != null) 'Bản sao gần nhất: ${when(fromSeconds(last))}.' else 'Chưa có bản sao của container này.',
        if (needsBackup) 'Cơ sở dữ liệu cần bản sao trong 24 giờ qua.',
        if (database != null)
          'Khi đưa image cũ trở lại, các file dữ liệu đã đổi vẫn có thể khiến cơ sở dữ liệu cũ không mở được.',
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
    final typed = protected ? await askText(context, 'Gõ tên $name', exact: name, action: 'Xác nhận') : null;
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
        title: 'Cập nhật $name',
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
          'available' => ('Có image mới', null),
          'current' => ('Image đã mới nhất', null),
          'pinned' => ('Image ghim theo mã digest', 'Hãy đổi digest trong file Compose khi muốn cập nhật.'),
          'local' => ('Image cục bộ', 'Cập nhật bằng cách bạn đã dùng để tạo image.'),
          _ => (
            'Chưa rõ có image mới hay không',
            switch (update['reason']) {
              'buildx_unavailable' => 'Máy chủ chưa có Docker Buildx.',
              'registry_unavailable' => 'Kho image chưa trả lời.',
              _ => null,
            },
          ),
        };
        final problem = switch (update['problem']) {
          'not_compose' => 'Dùng cách đã triển khai container này hoặc kiểm tra các file Compose trên máy chủ.',
          'replicas' => 'Cập nhật các bản chạy của dịch vụ này qua Compose.',
          'read_only' => 'Nguồn Docker này chỉ cho xem.',
          _ => null,
        };
        final available = update['state'] == 'available';
        final canUpdate = update['can_update'] == true && _api.can('control') && _api.can('terminal');
        return Item(
          icon: Ico.image,
          title: title,
          detail: detail ?? (available ? problem : null),
          end: canUpdate ? Act('Cập nhật', primary: true, onTap: _busy ? null : () => _update(update)) : null,
        );
      },
    );
  }
}
