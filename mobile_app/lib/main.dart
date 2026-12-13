import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:url_launcher/url_launcher.dart';

import 'db.dart';
import 'prefs.dart';
import 'sync_engine.dart';
import 'telegram_api.dart';
import 'widgets/bot_settings_dialog.dart';
import 'widgets/channel_card.dart';
import 'widgets/folder_picker_sheet.dart';
import 'widgets/permissions_card.dart';
import 'widgets/splash_intro.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final prefs = await AppPrefs.load();
  await SyncEngine.initializeWorkmanager(wifiOnly: prefs.wifiOnly);
  runApp(const TelebackApp());
}

class TelebackApp extends StatelessWidget {
  const TelebackApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Teleback',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF2AABEE)),
        useMaterial3: true,
      ),
      home: const SplashGate(child: TelebackHomePage()),
    );
  }
}

class TelebackHomePage extends StatefulWidget {
  const TelebackHomePage({super.key});

  @override
  State<TelebackHomePage> createState() => _TelebackHomePageState();
}

class _TelebackHomePageState extends State<TelebackHomePage>
    with WidgetsBindingObserver {
  final TelebackDb _db = TelebackDb.instance;
  final TextEditingController _botTokenController = TextEditingController();

  AppPrefs? _prefs;
  bool _hasBot = false;
  String? _botUsername;
  bool _linked = false;
  String? _linkedUserLabel;
  bool _wifiOnly = true;
  UploadOrder _uploadOrder = UploadOrder.newestFirst;
  bool _savingBot = false;
  bool _pollingUpdates = false;
  bool _syncing = false;
  String? _syncStatus;
  List<SyncRule> _rules = const [];
  Map<int, int> _uploadedCounts = const {};
  AppPermissionState _permissions = const AppPermissionState(
    galleryGranted: false,
    notificationsGranted: false,
    batteryUnrestricted: false,
  );

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _initialize();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _botTokenController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _checkPermissionsStatus();
      _pollTelegramUpdates();
    }
  }

  Future<void> _initialize() async {
    final prefs = await AppPrefs.load();
    if (!mounted) return;
    setState(() {
      _prefs = prefs;
      _hasBot = prefs.hasBot;
      _botUsername = prefs.botUsername;
      _linked = prefs.isAccountLinked;
      _linkedUserLabel = prefs.tgDisplayName;
      _wifiOnly = prefs.wifiOnly;
      _uploadOrder = prefs.uploadOrder;
    });
    await _requestAllPermissions();
    await _loadLocalState();
    await _pollTelegramUpdates();
  }

  Future<void> _checkPermissionsStatus() async {
    final photosStatus = await Permission.photos.status;
    final videosStatus = await Permission.videos.status;
    final storageStatus = await Permission.storage.status;
    final notificationStatus = await Permission.notification.status;
    final batteryStatus = await Permission.ignoreBatteryOptimizations.status;

    final galleryOk = (photosStatus.isGranted && videosStatus.isGranted) ||
        storageStatus.isGranted;

    if (!mounted) return;
    setState(() {
      _permissions = AppPermissionState(
        galleryGranted: galleryOk,
        notificationsGranted: notificationStatus.isGranted,
        batteryUnrestricted: batteryStatus.isGranted,
      );
    });
  }

  Future<void> _requestGalleryPermission() async {
    final perm = await PhotoManager.requestPermissionExtend(
      requestOption: const PermissionRequestOption(
        androidPermission: AndroidPermission(
          type: RequestType.common,
          mediaLocation: false,
        ),
      ),
    );
    if (perm != PermissionState.authorized) {
      await [
        Permission.photos,
        Permission.videos,
        Permission.storage,
      ].request();
    }
    await _checkPermissionsStatus();
    if (perm == PermissionState.authorized &&
        !_permissions.galleryGranted &&
        mounted) {
      setState(() {
        _permissions = AppPermissionState(
          galleryGranted: true,
          notificationsGranted: _permissions.notificationsGranted,
          batteryUnrestricted: _permissions.batteryUnrestricted,
        );
      });
    }
  }

  Future<void> _requestNotificationPermission() async {
    final status = await Permission.notification.request();
    if (status.isPermanentlyDenied) {
      await openAppSettings();
    }
    await _checkPermissionsStatus();
  }

  Future<void> _requestBatteryPermission() async {
    final status = await Permission.ignoreBatteryOptimizations.request();
    if (status.isPermanentlyDenied) {
      await openAppSettings();
    }
    await _checkPermissionsStatus();
  }

  Future<void> _requestAllPermissions() async {
    final perm = await PhotoManager.requestPermissionExtend(
      requestOption: const PermissionRequestOption(
        androidPermission: AndroidPermission(
          type: RequestType.common,
          mediaLocation: false,
        ),
      ),
    );
    await [
      Permission.notification,
      Permission.photos,
      Permission.videos,
      Permission.ignoreBatteryOptimizations,
    ].request();
    await _checkPermissionsStatus();
    if (perm == PermissionState.authorized &&
        !_permissions.galleryGranted &&
        mounted) {
      setState(() {
        _permissions = AppPermissionState(
          galleryGranted: true,
          notificationsGranted: _permissions.notificationsGranted,
          batteryUnrestricted: _permissions.batteryUnrestricted,
        );
      });
    }
  }

  Future<void> _loadLocalState() async {
    final rules = await _db.getAllRules();
    final counts = await _db.getUploadedCountsByChannel();
    if (!mounted) return;
    setState(() {
      _rules = rules;
      _uploadedCounts = counts;
    });
  }

  Future<void> _saveBotToken() async {
    final token = _botTokenController.text.trim();
    if (token.isEmpty || !token.contains(':')) {
      _showSnack('Paste a valid Bot Token from @BotFather.');
      return;
    }

    final prefs = _prefs ?? await AppPrefs.load();
    setState(() => _savingBot = true);
    try {
      final api = TelegramBotClient(
        botToken: token,
        baseUrl: prefs.tgApiBaseUrl,
      );
      final bot = await api.getMe();
      await api.deleteWebhook();
      await prefs.saveBot(
        botToken: token,
        botUsername: bot.username,
        botName: bot.firstName,
      );
      await prefs.ensureAuthToken();
      _botTokenController.clear();
      if (!mounted) return;
      setState(() {
        _hasBot = true;
        _botUsername = bot.username;
      });
      _showSnack('Bot @${bot.username} verified!');
    } catch (e) {
      _showSnack('Could not verify Bot Token: $e');
    } finally {
      if (mounted) setState(() => _savingBot = false);
    }
  }

  Future<void> _pollTelegramUpdates() async {
    final prefs = _prefs ?? await AppPrefs.load();
    final botToken = prefs.botToken;
    if (botToken == null || botToken.isEmpty || !prefs.hasBot) {
      return;
    }

    if (mounted) setState(() => _pollingUpdates = true);
    try {
      final authToken = await prefs.ensureAuthToken();
      final api = TelegramBotClient(
        botToken: botToken,
        baseUrl: prefs.tgApiBaseUrl,
      );
      final result = await api.pollUpdates(
        offset: prefs.lastUpdateOffset,
        expectedAuthToken: authToken,
        existingLinkedUserId: prefs.tgUserId,
      );

      if (result.nextOffset != null) {
        await prefs.setLastUpdateOffset(result.nextOffset!);
      }

      if (result.linkedUserId != null &&
          result.linkedUserId != prefs.tgUserId) {
        await prefs.saveLinkedAccount(
          tgUserId: result.linkedUserId!,
          displayName: result.linkedDisplayName,
        );
        await api.sendMessage(
          result.linkedUserId!,
          'Your Telegram account is now linked to Teleback! Return to the app and tap "Connect Your Telegram Channel".',
        );
      }

      for (final entry in result.addedChannels.entries) {
        await _db.upsertChannel(entry.key, entry.value);
      }
      for (final removedId in result.removedChannelIds) {
        await _db.deleteChannel(removedId);
      }

      await _loadLocalState();
      if (!mounted) return;
      setState(() {
        _linked = prefs.isAccountLinked;
        _linkedUserLabel = prefs.tgDisplayName;
      });
    } catch (e) {
      _showSnack('Telegram sync error: $e');
    } finally {
      if (mounted) setState(() => _pollingUpdates = false);
    }
  }

  Future<void> _openBotFather() async {
    await _openTelegramDeepLink(
      tgUrl: 'tg://resolve?domain=BotFather',
      fallbackHttpsUrl: 'https://t.me/BotFather',
    );
  }

  Future<void> _connectTelegramAccount() async {
    final prefs = _prefs ?? await AppPrefs.load();
    final botUsername = prefs.botUsername;
    if (botUsername == null || botUsername.isEmpty) {
      _showSnack('Verify your Bot Token first.');
      return;
    }
    final authToken = await prefs.ensureAuthToken();
    await _openTelegramDeepLink(
      tgUrl: TelegramBotClient.tgConnectDeepLink(botUsername, authToken),
      fallbackHttpsUrl:
          TelegramBotClient.httpsConnectDeepLink(botUsername, authToken),
    );
  }

  Future<void> _connectTelegramChannel() async {
    final prefs = _prefs ?? await AppPrefs.load();
    final botUsername = prefs.botUsername;
    if (botUsername == null || botUsername.isEmpty) {
      _showSnack('Verify your Bot Token first.');
      return;
    }
    if (!prefs.isAccountLinked) {
      _showSnack(
        'Step 1: Tap "Start" in Telegram to link your account, then return and tap "Connect Your Telegram Channel".',
      );
      await _connectTelegramAccount();
      return;
    }

    await _openTelegramDeepLink(
      tgUrl: TelegramBotClient.tgAddChannelDeepLink(botUsername),
      fallbackHttpsUrl: TelegramBotClient.httpsAddChannelDeepLink(botUsername),
    );
  }

  Future<void> _openTelegramDeepLink({
    required String tgUrl,
    required String fallbackHttpsUrl,
  }) async {
    final tgUri = Uri.parse(tgUrl);
    if (await canLaunchUrl(tgUri)) {
      final opened = await launchUrl(
        tgUri,
        mode: LaunchMode.externalApplication,
      );
      if (opened) return;
    }

    final httpsUri = Uri.parse(fallbackHttpsUrl);
    final opened = await launchUrl(
      httpsUri,
      mode: LaunchMode.externalApplication,
    );
    if (!opened) {
      _showSnack(
          'Telegram app is not installed. Please install Telegram first.');
    }
  }

  Future<void> _runForegroundSync() async {
    if (_syncing) return;
    setState(() {
      _syncing = true;
      _syncStatus = 'Preparing sync...';
    });

    try {
      final summary = await SyncEngine.runSync(
        isBackground: false,
        onProgress: (status) {
          if (mounted) setState(() => _syncStatus = status);
        },
      );
      await _loadLocalState();
      if (summary.skippedReason != null) {
        _showSnack(summary.skippedReason!);
      } else if (summary.stoppedByNetworkError) {
        final msg = summary.lastError ?? 'Network connection error.';
        _showSnack(
          'Sync stopped due to network issue (${summary.uploadedCount} uploaded): $msg',
        );
      } else {
        final detail = (summary.failedCount > 0 && summary.lastError != null)
            ? ' (${summary.lastError})'
            : '';
        _showSnack(
          'Sync complete: ${summary.uploadedCount} uploaded, ${summary.failedCount} failed$detail',
        );
      }
    } catch (e) {
      _showSnack('Sync error: $e');
    } finally {
      if (mounted) {
        setState(() {
          _syncing = false;
          _syncStatus = null;
        });
      }
    }
  }

  Future<void> _toggleWifiOnly(bool value) async {
    final prefs = _prefs ?? await AppPrefs.load();
    await prefs.setWifiOnly(value);
    await SyncEngine.schedulePeriodicSync(wifiOnly: value);
    if (!mounted) return;
    setState(() => _wifiOnly = value);
  }

  Future<void> _openBotSettings() async {
    final prefs = _prefs ?? await AppPrefs.load();
    if (!mounted) return;
    final result = await BotSettingsDialog.show(
      context,
      initialApiBaseUrl: prefs.tgApiBaseUrl,
      botUsername: prefs.botUsername,
    );
    if (result == null) return;

    await prefs.setTgApiBaseUrl(result.apiBaseUrl);
    if (result.resetBot) {
      await prefs.clearBot();
      await _db.clearAllChannels();
      await _loadLocalState();
      if (mounted) {
        setState(() {
          _hasBot = false;
          _botUsername = null;
          _linked = false;
          _linkedUserLabel = null;
        });
      }
      _showSnack('Bot settings cleared.');
    } else if (result.unlinkAccount) {
      await prefs.clearAccountLink();
      await _db.clearAllChannels();
      await _loadLocalState();
      if (mounted) {
        setState(() {
          _linked = false;
          _linkedUserLabel = null;
        });
      }
      _showSnack('Telegram account disconnected.');
    } else {
      await _pollTelegramUpdates();
    }
  }

  Future<void> _pickFolderForRule(SyncRule rule) async {
    final selected = await FolderPickerSheet.show(
      context,
      currentAlbumId: rule.albumId,
    );
    if (selected == null) return;
    await _db.updateRuleFolder(rule.channelId, selected.id, selected.name);
    await _loadLocalState();
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Teleback'),
        actions: [
          IconButton(
            tooltip: 'Check Telegram Updates',
            onPressed: _pollingUpdates ? null : _pollTelegramUpdates,
            icon: _pollingUpdates
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
          ),
          IconButton(
            tooltip: 'Bot & API Settings',
            onPressed: _openBotSettings,
            icon: const Icon(Icons.settings_outlined),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          PermissionsCard(
            state: _permissions,
            onRequestAll: _requestAllPermissions,
            onRequestGallery: _requestGalleryPermission,
            onRequestNotifications: _requestNotificationPermission,
            onRequestBattery: _requestBatteryPermission,
            onOpenSettings: openAppSettings,
          ),
          _buildSetupOrConnectionCard(),
          const SizedBox(height: 12),
          _buildGlobalControls(),
          const SizedBox(height: 20),
          Text(
            'Connected Channels',
            style: Theme.of(context).textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
          ),
          const SizedBox(height: 8),
          if (_rules.isEmpty)
            Card(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Text(
                  !_hasBot
                      ? 'Add your personal @BotFather token above to run Teleback 100% locally on your phone.'
                      : _linked
                          ? 'No channels connected yet. Tap "Connect Channel" above and add @$_botUsername as administrator.'
                          : 'Tap "Connect Telegram Account" and then "Connect Your Telegram Channel" above.',
                  textAlign: TextAlign.center,
                ),
              ),
            )
          else
            ..._rules.map(
              (rule) => ChannelCard(
                rule: rule,
                uploadedCount: _uploadedCounts[rule.channelId] ?? 0,
                onToggleEnabled: (enabled) async {
                  await _db.updateRuleEnabled(rule.channelId, enabled);
                  await _loadLocalState();
                },
                onPickFolder: () => _pickFolderForRule(rule),
                onMediaFilterChanged: (filter) async {
                  await _db.updateRuleMediaType(rule.channelId, filter);
                  await _loadLocalState();
                },
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildSetupOrConnectionCard() {
    final theme = Theme.of(context);
    if (!_hasBot) {
      return Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Step 1: Add Your Telegram Bot (1-Time)',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                'Teleback runs 100% locally on your phone with zero cloud server. Create a free bot in @BotFather and paste its token below:',
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: _openBotFather,
                icon: const Icon(Icons.smart_toy_outlined),
                label: const Text('Open @BotFather in Telegram'),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _botTokenController,
                obscureText: true,
                decoration: const InputDecoration(
                  labelText: 'Bot Token',
                  hintText: '123456789:ABCdefGHIjklMNO...',
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: _savingBot ? null : _saveBotToken,
                icon: _savingBot
                    ? const SizedBox(
                        width: 18,
                        height: 18,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : const Icon(Icons.check),
                label: Text(_savingBot ? 'Verifying...' : 'Verify & Save Bot'),
              ),
            ],
          ),
        ),
      );
    }

    if (!_linked) {
      return Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                'Connect Telegram (@$_botUsername)',
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                '1. Tap "Connect Telegram Account" and press Start in Telegram.\n'
                '2. Return here and tap "Connect Your Telegram Channel".',
              ),
              const SizedBox(height: 14),
              FilledButton.icon(
                onPressed: _connectTelegramAccount,
                icon: const Icon(Icons.send),
                label: const Text('Connect Telegram Account'),
              ),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                onPressed: _connectTelegramChannel,
                icon: const Icon(Icons.add_circle_outline),
                label: const Text('Connect Your Telegram Channel'),
              ),
            ],
          ),
        ),
      );
    }

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                const Icon(Icons.verified_user, color: Colors.green),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    _linkedUserLabel != null
                        ? 'Linked: $_linkedUserLabel'
                        : 'Telegram Account Linked',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton.icon(
                    onPressed: _connectTelegramChannel,
                    icon: const Icon(Icons.add_circle_outline),
                    label: const Text('Connect Channel'),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton.icon(
                    onPressed: _syncing ? null : _runForegroundSync,
                    icon: _syncing
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Icon(Icons.cloud_upload_outlined),
                    label: Text(_syncing ? 'Syncing...' : 'Sync Now'),
                  ),
                ),
              ],
            ),
            if (_syncStatus != null) ...[
              const SizedBox(height: 10),
              Text(
                _syncStatus!,
                style: theme.textTheme.bodySmall,
              ),
            ],
          ],
        ),
      ),
    );
  }

  Future<void> _setUploadOrder(UploadOrder order) async {
    final prefs = _prefs ?? await AppPrefs.load();
    await prefs.setUploadOrder(order);
    if (!mounted) return;
    setState(() => _uploadOrder = order);
  }

  Widget _buildGlobalControls() {
    final theme = Theme.of(context);
    return Card(
      child: Column(
        children: [
          SwitchListTile(
            title: const Text('Wi-Fi Only Background Sync'),
            subtitle: const Text(
              'Runs every 15 minutes only on unmetered Wi-Fi when enabled',
            ),
            value: _wifiOnly,
            onChanged: _toggleWifiOnly,
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  'Upload Order',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 4),
                Text(
                  _uploadOrder == UploadOrder.newestFirst
                      ? 'Uploads latest photos and videos first.'
                      : 'Uploads oldest items first for chronological channel order.',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 10),
                SegmentedButton<UploadOrder>(
                  showSelectedIcon: false,
                  segments: UploadOrder.values
                      .map(
                        (order) => ButtonSegment<UploadOrder>(
                          value: order,
                          label: Text(order.label),
                        ),
                      )
                      .toList(),
                  selected: {_uploadOrder},
                  onSelectionChanged: (selection) {
                    if (selection.isNotEmpty) {
                      _setUploadOrder(selection.first);
                    }
                  },
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
