import 'package:flutter/material.dart';

class AppPermissionState {
  const AppPermissionState({
    required this.galleryGranted,
    required this.notificationsGranted,
    required this.batteryUnrestricted,
  });

  final bool galleryGranted;
  final bool notificationsGranted;
  final bool batteryUnrestricted;

  bool get allGranted =>
      galleryGranted && notificationsGranted && batteryUnrestricted;
}

class PermissionsCard extends StatelessWidget {
  const PermissionsCard({
    super.key,
    required this.state,
    required this.onRequestAll,
    required this.onRequestGallery,
    required this.onRequestNotifications,
    required this.onRequestBattery,
    required this.onOpenSettings,
  });

  final AppPermissionState state;
  final VoidCallback onRequestAll;
  final VoidCallback onRequestGallery;
  final VoidCallback onRequestNotifications;
  final VoidCallback onRequestBattery;
  final VoidCallback onOpenSettings;

  @override
  Widget build(BuildContext context) {
    if (state.allGranted) {
      return const SizedBox.shrink();
    }

    final theme = Theme.of(context);
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.verified_user_outlined,
                    color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'App Permissions Required',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: onOpenSettings,
                  child: const Text('Settings'),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              'Allow gallery, notification, and background battery access so Teleback can automatically back up photos and videos.',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 10),
            _PermissionRow(
              icon: Icons.photo_library_outlined,
              label: 'Photos & Videos Access',
              granted: state.galleryGranted,
              onAllow: onRequestGallery,
            ),
            _PermissionRow(
              icon: Icons.notifications_outlined,
              label: 'Notifications',
              granted: state.notificationsGranted,
              onAllow: onRequestNotifications,
            ),
            _PermissionRow(
              icon: Icons.battery_charging_full_outlined,
              label: 'Unrestricted Background Sync',
              granted: state.batteryUnrestricted,
              onAllow: onRequestBattery,
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: onRequestAll,
              icon: const Icon(Icons.security),
              label: const Text('Grant All Permissions'),
            ),
          ],
        ),
      ),
    );
  }
}

class _PermissionRow extends StatelessWidget {
  const _PermissionRow({
    required this.icon,
    required this.label,
    required this.granted,
    required this.onAllow,
  });

  final IconData icon;
  final String label;
  final bool granted;
  final VoidCallback onAllow;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(
        children: [
          Icon(
            granted ? Icons.check_circle : icon,
            size: 20,
            color: granted
                ? Colors.green
                : Theme.of(context).colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 10),
          Expanded(child: Text(label)),
          if (granted)
            const Text(
              'Allowed',
              style: TextStyle(
                color: Colors.green,
                fontWeight: FontWeight.w600,
                fontSize: 12,
              ),
            )
          else
            TextButton(
              onPressed: onAllow,
              child: const Text('Allow'),
            ),
        ],
      ),
    );
  }
}
