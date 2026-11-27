import 'package:flutter/material.dart';
import 'package:kazumi/bean/settings/settings_detail_scaffold.dart';
import 'package:kazumi/bean/widget/tonal_card.dart';
import 'package:kazumi/l10n/l10n.dart';
import 'package:kazumi/pages/settings/sync/sync_settings_widgets.dart';
import 'package:kazumi/services/storage/storage.dart';
import 'package:kazumi/services/sync/webhook_service.dart';

class WebhookPage extends StatefulWidget {
  const WebhookPage({super.key});

  @override
  State<WebhookPage> createState() => _WebhookPageState();
}

class _WebhookPageState extends State<WebhookPage> {
  final _service = WebhookService.instance;
  final _form = GlobalKey<FormState>();
  late final _url = TextEditingController(text: WebhookConfig.current.url);
  late final _secret = TextEditingController(
    text: WebhookConfig.current.secret,
  );
  bool _enabled = WebhookConfig.current.enabled;
  bool _saving = false;
  bool? _saved;

  @override
  void dispose() {
    _url.dispose();
    _secret.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_saving || !_form.currentState!.validate()) return;
    final config = WebhookConfig.parse(_enabled, _url.text, _secret.text)!;
    setState(() => _saving = true);
    try {
      await config.save();
      if (!mounted) return;
      _url.text = config.url;
      _secret.text = config.secret;
      _saved = true;
    } catch (_) {
      _saved = false;
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _retry(int key, Map row) async {
    if (row['error'] != 'coordinates') {
      await _service.retry(key);
      return;
    }
    final coordinates = await showDialog<(int, int)>(
      context: context,
      builder: (context) => _EpisodeDialog(row: row),
    );
    if (coordinates != null) {
      await _service.retry(
        key,
        season: coordinates.$1,
        episode: coordinates.$2,
      );
    }
  }

  Future<void> _discard(int key) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text(context.l10n.webhookDiscard),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: Text(context.l10n.cancel),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.l10n.delete),
          ),
        ],
      ),
    );
    if (result == true) await _service.discard(key);
  }

  Widget _eventTile(int key, bool enabled) {
    final row = GStorage.webhookOutbox.get(key)!;
    final event = row['event'];
    final l10n = context.l10n;
    final reason = switch (row['error']) {
      'network' => l10n.webhookNetwork,
      'earlier' => l10n.webhookEarlier,
      'platform' => l10n.webhookPlatform,
      'coordinates' => l10n.webhookCoordinates,
      final String error => error,
      _ => '',
    };
    return ListTile(
      title: Text(
        [
          event['media']['title'],
          if (row['label'] != null) row['label'],
        ].join(' · '),
      ),
      subtitle: Text(
        [event['event_type'], if (reason.isNotEmpty) reason].join('\n'),
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            tooltip: l10n.retry,
            icon: const Icon(Icons.refresh),
            onPressed: enabled && !_service.busy
                ? () => _retry(key, row)
                : null,
          ),
          IconButton(
            tooltip: l10n.delete,
            icon: const Icon(Icons.close),
            onPressed: _service.busy ? null : () => _discard(key),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return SettingsDetailScaffold(
      title: const Text('Webhook'),
      body: SyncPageBody(
        maxWidth: 640,
        children: [
          SyncPageIntro(
            icon: Icons.webhook_rounded,
            title: 'MediaSync',
            description: l10n.webhookDescription,
          ),
          TonalCard(
            padding: const EdgeInsets.all(20),
            child: Form(
              key: _form,
              onChanged: () {
                if (_saved != null) setState(() => _saved = null);
              },
              child: Column(
                spacing: 16,
                children: [
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(l10n.webhookEnable),
                    value: _enabled,
                    onChanged: _saving
                        ? null
                        : (v) => setState(() {
                            _enabled = v;
                            _saved = null;
                          }),
                  ),
                  TextFormField(
                    controller: _url,
                    enabled: !_saving,
                    keyboardType: TextInputType.url,
                    textInputAction: TextInputAction.next,
                    autocorrect: false,
                    decoration: InputDecoration(
                      labelText: l10n.serverAddress,
                      hintText: 'https://example.com/webhooks/standard',
                      border: const OutlineInputBorder(),
                      errorMaxLines: 3,
                    ),
                    validator: (v) =>
                        WebhookConfig.parse(_enabled, v ?? '', _secret.text) ==
                            null
                        ? l10n.webhookUrlError
                        : null,
                  ),
                  TextFormField(
                    controller: _secret,
                    enabled: !_saving,
                    obscureText: true,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: InputDecoration(
                      labelText: l10n.webhookSecret,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ],
              ),
            ),
          ),
          FilledButton(
            onPressed: _saving ? null : _save,
            child: Text(l10n.save),
          ),
          if (_saved != null)
            SyncFeedback(
              message: _saved! ? l10n.webhookSaved : l10n.webhookSaveError,
              error: !_saved!,
            ),
          ListenableBuilder(
            listenable: _service,
            builder: (context, _) {
              final config = WebhookConfig.current;
              final pending = _service.pending(config.url);
              if (pending.isEmpty) return const SizedBox.shrink();
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    l10n.webhookPending,
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  if (_service.busy) const LinearProgressIndicator(),
                  for (final key in pending) _eventTile(key, config.enabled),
                ],
              );
            },
          ),
        ],
      ),
    );
  }
}

class _EpisodeDialog extends StatefulWidget {
  const _EpisodeDialog({required this.row});
  final Map row;

  @override
  State<_EpisodeDialog> createState() => _EpisodeDialogState();
}

class _EpisodeDialogState extends State<_EpisodeDialog> {
  final form = GlobalKey<FormState>();
  int? season, episode;

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    Widget field(String key, String label, ValueChanged<int?> save) =>
        TextFormField(
          initialValue: widget.row[key]?.toString(),
          keyboardType: TextInputType.number,
          decoration: InputDecoration(labelText: label),
          validator: (value) => (int.tryParse(value ?? '') ?? 0) > 0
              ? null
              : l10n.webhookPositive,
          onSaved: (value) => save(int.parse(value!)),
        );
    return AlertDialog(
      title: Text(widget.row['event']['media']['title'] as String),
      content: Form(
        key: form,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(widget.row['label'] as String),
            field('season', l10n.webhookSeason, (v) => season = v),
            field('episode', l10n.webhookEpisode, (v) => episode = v),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          onPressed: () {
            if (!form.currentState!.validate()) return;
            form.currentState!.save();
            Navigator.pop(context, (season!, episode!));
          },
          child: Text(l10n.confirm),
        ),
      ],
    );
  }
}
