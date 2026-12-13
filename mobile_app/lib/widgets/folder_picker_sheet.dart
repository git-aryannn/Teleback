import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';

import '../sync_engine.dart';

class SelectedAlbum {
  const SelectedAlbum({required this.id, required this.name});

  final String id;
  final String name;
}

class FolderPickerSheet extends StatefulWidget {
  const FolderPickerSheet({super.key, this.currentAlbumId});

  final String? currentAlbumId;

  static Future<SelectedAlbum?> show(
    BuildContext context, {
    String? currentAlbumId,
  }) {
    return showModalBottomSheet<SelectedAlbum>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => FolderPickerSheet(currentAlbumId: currentAlbumId),
    );
  }

  @override
  State<FolderPickerSheet> createState() => _FolderPickerSheetState();
}

class _FolderPickerSheetState extends State<FolderPickerSheet> {
  bool _loading = true;
  String? _error;
  List<_AlbumEntry> _albums = const [];

  @override
  void initState() {
    super.initState();
    _loadAlbums();
  }

  Future<void> _loadAlbums() async {
    final permission = await PhotoManager.requestPermissionExtend();
    if (!permission.hasAccess) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'Gallery permission is required to list albums.';
      });
      return;
    }

    final paths = await PhotoManager.getAssetPathList(
      type: RequestType.common,
      filterOption: SyncEngine.buildFilterOption(),
    );
    final merged = <String, _AlbumEntry>{};
    for (final path in paths) {
      final count = await path.assetCountAsync;
      if (count <= 0) continue;
      final key = path.isAll ? '__all__${path.id}' : 'name:${path.name}';
      final existing = merged[key];
      if (existing == null) {
        merged[key] = _AlbumEntry(
          id: path.id,
          allIds: {path.id},
          name: path.name,
          count: count,
        );
      } else {
        existing.allIds.add(path.id);
        merged[key] = _AlbumEntry(
          id: existing.id,
          allIds: existing.allIds,
          name: existing.name,
          count: existing.count + count,
        );
      }
    }

    if (!mounted) return;
    setState(() {
      _albums = merged.values.toList();
      _loading = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.6,
      minChildSize: 0.4,
      maxChildSize: 0.9,
      builder: (context, scrollController) {
        return Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 12, 8),
              child: Row(
                children: [
                  Text(
                    'Select Gallery Folder',
                    style: theme.textTheme.titleLarge,
                  ),
                  const Spacer(),
                  IconButton(
                    icon: const Icon(Icons.close),
                    onPressed: () => Navigator.of(context).pop(),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(child: _buildBody(scrollController)),
          ],
        );
      },
    );
  }

  Widget _buildBody(ScrollController scrollController) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(_error!, textAlign: TextAlign.center),
        ),
      );
    }
    if (_albums.isEmpty) {
      return const Center(
        child: Text('No gallery folders found on this device.'),
      );
    }

    return ListView.builder(
      controller: scrollController,
      itemCount: _albums.length,
      itemBuilder: (context, index) {
        final entry = _albums[index];
        final isSelected = entry.allIds.contains(widget.currentAlbumId);
        return ListTile(
          leading: Icon(
            Icons.photo_library_outlined,
            color: isSelected ? Theme.of(context).colorScheme.primary : null,
          ),
          title: Text(entry.name),
          subtitle: Text('${entry.count} items'),
          trailing: isSelected
              ? Icon(
                  Icons.check_circle,
                  color: Theme.of(context).colorScheme.primary,
                )
              : null,
          onTap: () {
            Navigator.of(context)
                .pop(SelectedAlbum(id: entry.id, name: entry.name));
          },
        );
      },
    );
  }
}

class _AlbumEntry {
  const _AlbumEntry({
    required this.id,
    required this.allIds,
    required this.name,
    required this.count,
  });

  final String id;
  final Set<String> allIds;
  final String name;
  final int count;
}
