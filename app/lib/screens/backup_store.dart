import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../core/i18n.dart';
import '../core/api.dart';
import '../core/app_state.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';
import '../ui/words.dart';

class BackupStorePanel extends StatelessWidget {
  const BackupStorePanel(this.api, {super.key});

  final Api api;

  @override
  Widget build(BuildContext context) => Load<Json>(
    api: api,
    from: (ask) => api.get('/backup-store', ask: ask),
    builder: (context, data, reload) => Block(
      title: tr('Backup storage'),
      end: Round(Ico.restart, label: tr('Refresh backup storage'), onTap: reload),
      children: [
        Item(
          icon: Ico.backup,
          title: tr('{size} stored', {'size': size(data['size'] as num)}),
          detail: tr('{size} free', {'size': size(data['free'] as num)}),
        ),
        for (final client in (data['clients'] as List).cast<Json>())
          Item(
            title: client['name'] as String,
            detail: client['revoked'] == true
                ? tr('Access revoked')
                : client['last_contact'] == null
                ? tr('Never connected')
                : tr('Last seen {date}, {time}', {'date': dayMonth(fromSeconds(client['last_contact'] as num)), 'time': clock(fromSeconds(client['last_contact'] as num))}),
            end: client['revoked'] != true && api.can('control') && api.can('files')
                ? Round(
                    Ico.lock,
                    label: tr('Revoke access for {name}', {'name': client['name']}),
                    onTap: () async {
                      final name = await askText(
                        context,
                        tr('Enter the machine name to revoke access'),
                        exact: client['name'] as String,
                        note: tr('Saved backups remain on this machine.'),
                      );
                      if (name == null || !context.mounted) return;
                      final ok = await attempt(context, () async {
                        await api.call(
                          'DELETE',
                          '/backup-store/clients/${segment(client['id']!)}',
                          body: {'confirm': name},
                        );
                      });
                      if (ok && context.mounted) await reload();
                    },
                  )
                : null,
          ),
      ],
    ),
  );
}

Future<Machine?> pickBackupStore(BuildContext context, Api sender) async {
  final state = context.getInheritedWidgetOfExactType<Scope>()?.notifier;
  if (state == null) return null;
  final machines = state.machines.where((m) => m.id != sender.machine.id && _tailnet(m.url));
  final candidates = await Future.wait(
    machines.map((machine) async {
      final api = state.connect(machine, state.device);
      try {
        final info = (await api.get('/machine', ask: false))['core'] as Json?;
        return (info?['features'] as List?)?.contains('backup_store') == true && api.can('control') && api.can('files')
            ? machine
            : null;
      } on ApiError {
        return null;
      } finally {
        api.close();
      }
    }),
  );
  if (!context.mounted) return null;
  final choices = candidates.whereType<Machine>().toList();
  if (choices.isEmpty) {
    say(context, tr('No online machine has backup storage. Pair a PC and grant control and file access.'));
    return null;
  }
  return choose(context, tr('Choose machine'), [
    for (final machine in choices)
      (machine, _isThisPc(machine) ? tr('This PC · {machine}', {'machine': machine.name}) : machine.name, Ico.server),
  ]);
}

bool _tailnet(String origin) {
  final uri = Uri.tryParse(origin);
  return uri != null &&
      uri.scheme == 'https' &&
      uri.host.endsWith('.ts.net') &&
      uri.userInfo.isEmpty &&
      (uri.path.isEmpty || uri.path == '/') &&
      !uri.hasQuery &&
      !uri.hasFragment;
}

bool _isThisPc(Machine machine) =>
    Platform.isWindows &&
    Uri.parse(machine.url).host.split('.').first.toLowerCase() == Platform.localHostname.toLowerCase().split('.').first;

Future<Json> provisionBackupStore(Api sender, Api receiver, String name) async {
  final clientName = String.fromCharCodes('${sender.machine.name} · $name'.runes.take(120));
  final credentials = await receiver.call('POST', '/backup-store/clients', body: {'name': clientName}) as Json;
  try {
    return await sender.call(
      'POST',
      '/backups/repositories',
      body: {
        'name': name,
        'kind': 'pitocore',
        'location': receiver.machine.url,
        'machine_id': receiver.machine.id,
        'client_id': credentials['id'],
        'secret': credentials['secret'],
      },
    ) as Json;
  } on ApiError catch (error) {
    // An interrupted response can follow a successful save. Revoke only after a definite rejection.
    if (error.code == 'cancelled' || error.status >= 400 && error.status < 500) {
      try {
        await receiver.call(
          'DELETE',
          '/backup-store/clients/${segment(credentials['id']!)}',
          body: {'confirm': clientName},
          ask: false,
        );
      } on ApiError {
        throw const ApiError('backup_store_cleanup');
      }
    }
    rethrow;
  }
}

String? backupPcMac(BuildContext context, String? machineId) {
  final state = context.getInheritedWidgetOfExactType<Scope>()?.notifier;
  final target = state?.machineOf(machineId);
  final network = target == null ? null : state!.liveOf(target).machine?['network'] as List?;
  return (network ?? const [])
      .whereType<Json>()
      .where((row) => row['wired'] == true)
      .map((row) => row['mac'])
      .whereType<String>()
      .where((value) => RegExp(r'^(?:[0-9a-f]{2}:){5}[0-9a-f]{2}$', caseSensitive: false).hasMatch(value))
      .firstOrNull;
}

Future<void> wakeBackupPc(BuildContext context, Api sender, String? machineId, String mac) async {
  final state = Scope.read(context);
  final relays = [sender.machine, ...state.machines.where((m) => m.id != sender.machine.id && m.id != machineId)];
  Api? chosen;
  try {
    for (final machine in relays) {
      final api = machine.id == sender.machine.id ? sender : state.connect(machine, state.device);
      try {
        final data = await api.get('/machine', ask: false);
        final core = data['core'] as Json?;
        if ((core?['features'] as List?)?.contains('wake') == true && api.can('control')) {
          chosen = api;
          break;
        }
      } on ApiError {
        // Look for another paired machine that can send the wake request.
      } finally {
        if (api != sender && api != chosen) api.close();
      }
    }
    if (!context.mounted) return;
    final relay = chosen;
    if (relay == null) {
      say(context, tr('No machine can wake this PC. Turn it on to resume scheduled backups.'));
    } else if (await attempt(context, () async => relay.call('POST', '/wake', body: {'mac': mac})) && context.mounted) {
      say(context, tr('Wake signal sent. Scheduled backups will retry when the PC is ready.'));
    }
  } finally {
    if (chosen != sender) chosen?.close();
  }
}
