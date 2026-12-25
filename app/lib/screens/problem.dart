import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../core/api.dart';
import '../core/app_state.dart';
import '../core/i18n.dart';
import '../core/journal.dart';
import '../core/problem.dart';
import '../ui/common.dart';
import '../ui/glass.dart';
import '../ui/icons.dart';

Future<void> reportProblem(BuildContext context, {bool journal = true}) =>
    sheet<void>(
      context,
      title: tr('Report a problem'),
      width: 660,
      builder: (_) => _Problem(journal),
    );

class ExitNotice extends StatefulWidget {
  const ExitNotice({super.key});
  @override
  State<ExitNotice> createState() => _ExitNoticeState();
}

class _ExitNoticeState extends State<ExitNotice> {
  bool show = RunHistory.unexpected;
  @override
  void initState() {
    super.initState();
    RunHistory.unexpected = false;
  }

  @override
  Widget build(BuildContext context) => show
      ? Item(
          icon: Ico.file,
          title: tr('PitoCORE closed unexpectedly. Review the report.'),
          lines: 2,
          onTap: () {
            setState(() => show = false);
            reportProblem(context);
          },
        )
      : const SizedBox.shrink();
}

class _Problem extends StatefulWidget {
  const _Problem(this.journal);
  final bool journal;
  @override
  State<_Problem> createState() => _ProblemState();
}

class _ProblemState extends State<_Problem> {
  final words = TextEditingController(), preview = TextEditingController();
  final machines = <Machine>{};
  late bool log = widget.journal;
  bool settings = true, busy = false, review = false;
  String description = '';

  @override
  void dispose() {
    words.dispose();
    preview.dispose();
    super.dispose();
  }

  Future<void> prepare(AppState app) async {
    setState(() => busy = true);
    final ok = await attempt(context, () async {
      final sections = [
        words.text.trim(),
        if (settings) environment(app),
        if (log) Journal.lines.join('\n'),
      ];
      var index = 0;
      for (final machine in machines) {
        if (!mounted || !app.hasMachine(machine)) continue;
        final details = await machineReport(app, machine);
        if (app.hasMachine(machine)) sections.add('Core ${++index}\n$details');
      }
      if (!mounted) return;
      description = cleanReport(words.text.trim(), app);
      preview.text = cleanReport(
        sections.where((s) => s.isNotEmpty).join('\n\n'),
        app,
      );
    });
    if (mounted) {
      setState(() {
        busy = false;
        review = ok;
      });
    }
  }

  Future<void> export(AppState app, String action) async {
    final text = preview.text;
    if (busy || text.trim().isEmpty) return;
    setState(() => busy = true);
    await attempt(context, () async {
      if (action == 'save') {
        final saved = await saveReport(text);
        if (mounted) {
          say(context, saved ? tr('Saved') : tr('Report was not saved.'));
        }
        return;
      }
      await Clipboard.setData(ClipboardData(text: text));
      if (!mounted) return;
      say(context, tr('Copied'));
      if (action == 'open') {
        // Never reinsert a description that the person edited out.
        await app.device.open(
          issueUrl(text.startsWith(description) ? description : ''),
        );
      }
    });
    if (mounted) setState(() => busy = false);
  }

  @override
  Widget build(BuildContext context) {
    final app = Scope.of(context);
    Widget box(String label, TextEditingController controller, int lines) =>
        TextField(
          controller: controller,
          enabled: !busy,
          minLines: lines,
          maxLines: lines + 5,
          autocorrect: false,
          enableSuggestions: false,
          style: small,
          decoration: InputDecoration(
            labelText: label,
            border: const OutlineInputBorder(),
          ),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: 12,
      children: [
        Text(
          tr(
            'GitHub issues are public. Automatic hiding can miss private details. Read and edit the full report before sharing it.',
          ),
          style: small,
        ),
        if (!review) ...[
          box(tr('What happened?'), words, 3),
          SwitchItem(
            title: tr('App, device and settings'),
            on: settings,
            onChange: busy ? null : (on) => setState(() => settings = on),
          ),
          SwitchItem(
            title: tr('App error log'),
            on: log,
            onChange: busy ? null : (on) => setState(() => log = on),
          ),
          if (app.machines.isNotEmpty)
            Text(
              tr(
                'Choose machines to include. Reading diagnostics may require an unlock.',
              ),
              style: small,
            ),
          for (final machine in app.machines)
            SwitchItem(
              title: machine.name,
              on: machines.contains(machine),
              onChange: busy
                  ? null
                  : (on) => setState(() {
                      on ? machines.add(machine) : machines.remove(machine);
                    }),
            ),
          Act(
            busy ? tr('Preparing report…') : tr('Review report'),
            primary: true,
            onTap: busy ? null : () => prepare(app),
          ),
        ] else ...[
          box(tr('Full report'), preview, 10),
          Act(
            tr('Choose parts again'),
            onTap: busy ? null : () => setState(() => review = false),
          ),
          Act(
            tr('Copy'),
            icon: Ico.clipboard,
            onTap: busy ? null : () => export(app, 'copy'),
          ),
          Act(
            tr('Save as a file'),
            icon: Ico.file,
            onTap: busy ? null : () => export(app, 'save'),
          ),
          Text(
            tr(
              'This copies the report and opens a draft on GitHub. Paste it there and submit it yourself.',
            ),
            style: small,
          ),
          Act(
            tr('Open GitHub'),
            primary: true,
            onTap: busy ? null : () => export(app, 'open'),
          ),
        ],
      ],
    );
  }
}
