import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/app_updates.dart';
import '../core/live.dart';
import '../core/updates.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/nav.dart';

const updatesPart = 5;

const _androidAsks = 'Android sẽ hỏi bạn xác nhận trước khi cài.';

/// Downloads, checks and installs the newest app. On Windows the app closes and opens again by itself.
Future<void> installUpdate(BuildContext context) =>
    attempt(context, Scope.read(context).updates.install);

/// Offers a new version on top of the current page.
Future<void> offerUpdate(BuildContext context, AppRelease release) async {
  final yes = await confirm(
    context,
    'PitoCORE ${release.version} đã có',
    [
      if (release.notes.isNotEmpty) release.notes.trim(),
      Platform.isAndroid
          ? _androidAsks
          : 'App sẽ tự đóng và mở lại. Các máy đã ghép được giữ nguyên.',
    ].join('\n\n'),
    'Cập nhật ngay',
  );
  if (yes && context.mounted) await installUpdate(context);
}

Widget? updateCard(BuildContext context, List<Live> all) {
  final updates = Scope.of(context).updates, app = updates.available;
  final cores = [
    for (final live in all)
      if (live.machine != null && live.core == null)
        '${live.api.machine.name} dùng lõi cũ'
      else if (live.updates?['core'] case {'available': final String version})
        '${live.api.machine.name} có lõi $version',
  ];
  if (app == null && cores.isEmpty) return null;
  void open() {
    final nav = NavScope.read(context);
    nav.go(() {
      nav.section = Section.settings;
      nav.settings = updatesPart;
    });
  }

  return Block(
    children: [
      if (app != null) ...[
        Item(
          icon: Ico.down,
          lit: true,
          title: 'PitoCORE ${app.version} đã có',
          detail: 'Bạn đang dùng bản $appVersion.',
          end: const Icn(Ico.next),
          onTap: open,
        ),
        const SizedBox(height: 8),
        _InstallButton(updates),
      ],
      if (cores.isNotEmpty)
        Item(
          icon: Ico.server,
          title: 'Cập nhật lõi',
          detail: cores.join('\n'),
          end: const Icn(Ico.next),
          onTap: open,
        ),
    ],
  );
}

class _InstallButton extends StatelessWidget {
  const _InstallButton(this.updates);

  final AppUpdates updates;

  @override
  Widget build(BuildContext context) {
    final progress = updates.progress;
    return Act(
      progress == null ? 'Cập nhật ngay' : 'Đang tải ${(100 * progress).round()}%',
      icon: Ico.down,
      primary: true,
      onTap: progress == null ? () => installUpdate(context) : null,
    );
  }
}

class UpdatesPane extends StatefulWidget {
  const UpdatesPane({super.key});

  @override
  State<UpdatesPane> createState() => _UpdatesPaneState();
}

class _UpdatesPaneState extends State<UpdatesPane> {
  final _starting = <String>{};

  Future<void> _updateCore(Live live, String version) async {
    if (!await confirm(
      context,
      'Cập nhật lõi lên $version?',
      'Kết nối với ${live.api.machine.name} sẽ gián đoạn khoảng một phút.',
      'Cập nhật',
    )) {
      return;
    }
    if (!mounted) return;
    setState(() => _starting.add(live.api.machine.id));
    try {
      await attempt(context, () => live.updateCore(version));
    } finally {
      if (mounted) setState(() => _starting.remove(live.api.machine.id));
    }
  }

  Future<void> _source(AppState state) async {
    final text = await askText(
      context,
      'Nguồn cập nhật',
      note:
          'Địa chỉ HTTPS chứa các bản phát hành. App chỉ cài bản có chữ ký của PitoCORE, dù tải từ đâu.',
      hint: publicSource,
      initial: state.prefs.updateSource,
    );
    if (text == null || !mounted) return;
    final uri = sourceUri(text);
    if (uri == null) {
      say(context, 'Hãy nhập một địa chỉ HTTPS.');
      return;
    }
    _setSource(state, '$uri');
  }

  void _setSource(AppState state, String source) {
    state.updates.sourceChanged();
    state.setPrefs((prefs) => prefs.updateSource = source);
    unawaited(state.updates.check());
  }

  @override
  Widget build(BuildContext context) {
    final state = Scope.of(context),
        all = [for (final m in Scope.of(context).machines) state.liveOf(m)];
    final updates = state.updates, available = updates.available;
    final online = state.prefs.updateSource.isNotEmpty;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 14,
      children: [
        Block(
          title: 'Ứng dụng',
          children: [
            Item(
              icon: Ico.screen,
              title: 'PitoCORE $appVersion',
              detail: updates.checking
                  ? 'Đang tìm bản mới…'
                  : available != null
                  ? 'Bản ${available.version} đã sẵn sàng.'
                  : updates.problem != null
                  ? 'Chưa kiểm tra được. ${updates.problem}'
                  : 'Chưa thấy bản mới hơn.',
            ),
            if (available != null) ...[
              if (available.notes.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.fromLTRB(10, 4, 10, 12),
                  child: Text(available.notes),
                ),
              _InstallButton(updates),
              if (Platform.isAndroid) const Text(_androidAsks, style: small),
            ] else if (online)
              Act(
                'Kiểm tra bản mới',
                icon: Ico.restart,
                onTap: updates.checking
                    ? null
                    : () {
                        for (final live in all) {
                          if (live.core?.has('updates') == true) unawaited(live.loadUpdates(look: true));
                        }
                        updates.check();
                      },
              ),
            SwitchItem(
              title: 'Tìm bản mới trên mạng',
              detail: online
                  ? 'Khi mở app và vài giờ một lần. Không gửi thông tin nào về máy của bạn.'
                  : 'Đang tắt. App chỉ hỏi các máy đã ghép.',
              on: online,
              onChange: (on) => _setSource(state, on ? publicSource : ''),
            ),
            if (online)
              Item(
                icon: Ico.tune,
                title: 'Nguồn cập nhật',
                detail: Uri.parse(state.prefs.updateSource).host,
                end: const Icn(Ico.next),
                onTap: () => _source(state),
              ),
          ],
        ),
        for (final live in all)
          () {
            final info = live.updates?['core'] as Json?;
            final version = info?['available'] as String?;
            final busy =
                info?['state'] == 'updating' ||
                _starting.contains(live.api.machine.id);
            final permitted =
                live.api.can('control') && live.api.can('terminal');
            return Block(
              title: live.api.machine.name,
              children: [
                Item(
                  icon: Ico.server,
                  title: live.core == null
                      ? 'Lõi PitoCORE'
                      : 'Lõi ${live.core!.version}',
                  detail: [
                    if (live.machine == null) 'Chưa kết nối được',
                    if (live.machine != null && live.core == null)
                      'Lõi cũ, cần cập nhật thủ công',
                    if (version != null) 'Bản có sẵn $version',
                    if (info != null &&
                        version == null &&
                        !busy &&
                        info['state'] == null)
                      'Chưa có bản mới',
                  ].join('\n'),
                ),
                if (info?['notes'] case final String notes
                    when notes.isNotEmpty)
                  Text(notes),
                if (busy) const Note('Đang cập nhật. App sẽ tự nối lại.'),
                if (info?['state'] == 'done' && info?['finished'] is num)
                  Note(
                    'Đã cập nhật ngày ${_finishedDate(info!['finished'] as num)}',
                    icon: Ico.check,
                  ),
                if (info?['state'] == 'rolled_back' ||
                    info?['state'] == 'failed')
                  Note(
                    '${info?['state'] == 'rolled_back' ? 'Đã quay về bản cũ' : 'Cập nhật thất bại'}\n${_failure(info?['error'])}',
                    icon: Ico.warning,
                  ),
                if (version != null && !busy)
                  if (info?['can_update'] == true && permitted)
                    Act(
                      'Cập nhật lõi',
                      icon: Ico.down,
                      primary: true,
                      onTap: () => _updateCore(live, version),
                    )
                  else
                    Note(
                      !permitted
                          ? 'Thiết bị cần quyền điều khiển và terminal.'
                          : 'Lõi này cần được cập nhật thủ công.',
                    ),
              ],
            );
          }(),
      ],
    );
  }
}

String _finishedDate(num seconds) {
  final date = DateTime.fromMillisecondsSinceEpoch((seconds * 1000).round());
  return '${date.day}/${date.month}/${date.year}';
}

String _failure(Object? reason) {
  final value = '$reason';
  final text = switch (value) {
    _ when value.contains('running jobs') =>
      'Hãy chờ các tác vụ đang chạy trên máy hoàn tất.',
    _ when value.contains('dependency') => 'Máy thiếu gói phụ thuộc phù hợp.',
    _ when value.contains('wheel has changed') => 'File cập nhật đã thay đổi.',
    _ when value.contains('wheel could not be installed') =>
      'Máy không cài được gói cập nhật.',
    _ when value.contains('pass its check') =>
      'Phiên bản mới không qua kiểm tra.',
    _ when value.contains('interrupted') => 'Trình cập nhật bị gián đoạn.',
    _ when value.contains('read or write') =>
      'Máy không đọc hoặc ghi được file cập nhật.',
    _ => 'Lõi không khởi động ổn định.',
  };
  return value.contains('Rollback failed')
      ? '$text Máy không quay về được bản cũ.'
      : text;
}
