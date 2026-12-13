import 'package:flutter/material.dart';

import '../prefs.dart';

class BotSettingsResult {
  const BotSettingsResult({
    required this.apiBaseUrl,
    required this.resetBot,
    required this.unlinkAccount,
  });

  final String apiBaseUrl;
  final bool resetBot;
  final bool unlinkAccount;
}

class BotSettingsDialog extends StatefulWidget {
  const BotSettingsDialog({
    super.key,
    required this.initialApiBaseUrl,
    this.botUsername,
  });

  final String initialApiBaseUrl;
  final String? botUsername;

  static Future<BotSettingsResult?> show(
    BuildContext context, {
    required String initialApiBaseUrl,
    String? botUsername,
  }) {
    return showDialog<BotSettingsResult>(
      context: context,
      builder: (_) => BotSettingsDialog(
        initialApiBaseUrl: initialApiBaseUrl,
        botUsername: botUsername,
      ),
    );
  }

  @override
  State<BotSettingsDialog> createState() => _BotSettingsDialogState();
}

class _BotSettingsDialogState extends State<BotSettingsDialog> {
  late final TextEditingController _apiController;

  @override
  void initState() {
    super.initState();
    _apiController = TextEditingController(text: widget.initialApiBaseUrl);
  }

  @override
  void dispose() {
    _apiController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('Bot & API Settings'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (widget.botUsername != null) ...[
            Text(
              'Active Bot: @${widget.botUsername}',
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
            ),
            const SizedBox(height: 12),
          ],
          TextField(
            controller: _apiController,
            keyboardType: TextInputType.url,
            decoration: const InputDecoration(
              labelText: 'Telegram Bot API Base URL',
              hintText: AppPrefs.defaultTgApiBaseUrl,
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          TextButton.icon(
            onPressed: () {
              Navigator.of(context).pop(
                BotSettingsResult(
                  apiBaseUrl: _apiController.text.trim(),
                  resetBot: false,
                  unlinkAccount: true,
                ),
              );
            },
            icon: const Icon(Icons.link_off),
            label: const Text('Unlink Telegram Account'),
          ),
          TextButton.icon(
            onPressed: () {
              Navigator.of(context).pop(
                BotSettingsResult(
                  apiBaseUrl: _apiController.text.trim(),
                  resetBot: true,
                  unlinkAccount: true,
                ),
              );
            },
            icon: const Icon(Icons.smart_toy_outlined),
            label: const Text('Change Bot Token'),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () {
            Navigator.of(context).pop(
              BotSettingsResult(
                apiBaseUrl: _apiController.text.trim(),
                resetBot: false,
                unlinkAccount: false,
              ),
            );
          },
          child: const Text('Save'),
        ),
      ],
    );
  }
}
