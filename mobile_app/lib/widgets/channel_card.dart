import 'package:flutter/material.dart';

import '../db.dart';

class ChannelCard extends StatelessWidget {
  const ChannelCard({
    super.key,
    required this.rule,
    required this.uploadedCount,
    required this.isBackingUp,
    required this.onBlockedDuringBackup,
    required this.onToggleEnabled,
    required this.onPickFolder,
    required this.onMediaFilterChanged,
  });

  final SyncRule rule;
  final int uploadedCount;
  final bool isBackingUp;
  final VoidCallback onBlockedDuringBackup;
  final ValueChanged<bool> onToggleEnabled;
  final VoidCallback onPickFolder;
  final ValueChanged<MediaFilter> onMediaFilterChanged;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final folderLabel = rule.albumName ?? 'Select Gallery Folder';
    final statusPrefix = rule.enabled ? 'Active' : 'Paused';

    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.campaign_outlined,
                  color: rule.enabled
                      ? theme.colorScheme.primary
                      : theme.colorScheme.outline,
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        rule.title,
                        style: theme.textTheme.titleMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '$statusPrefix • $uploadedCount items backed up',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                Switch(
                  value: rule.enabled,
                  onChanged: (value) {
                    if (isBackingUp) {
                      onBlockedDuringBackup();
                      return;
                    }
                    onToggleEnabled(value);
                  },
                ),
              ],
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: isBackingUp ? onBlockedDuringBackup : onPickFolder,
                icon: Icon(
                  isBackingUp ? Icons.lock_outline : Icons.folder_open_outlined,
                ),
                label: Text(folderLabel, overflow: TextOverflow.ellipsis),
                style: OutlinedButton.styleFrom(
                  alignment: Alignment.centerLeft,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                ),
              ),
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: SegmentedButton<MediaFilter>(
                showSelectedIcon: false,
                segments: MediaFilter.values
                    .map(
                      (filter) => ButtonSegment<MediaFilter>(
                        value: filter,
                        label: Text(
                          filter.label,
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                    )
                    .toList(),
                selected: {rule.mediaType},
                onSelectionChanged: (selection) {
                  if (isBackingUp) {
                    onBlockedDuringBackup();
                    return;
                  }
                  if (selection.isNotEmpty) {
                    onMediaFilterChanged(selection.first);
                  }
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
