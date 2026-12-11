/// Minimal packs management UI: fetch a signed manifest, list entries, and
/// download/install them.
///
/// Designed to grow: the fetch/download logic is isolated in [_PacksSheetState]
/// around [PackService] + [PackStore] so a future "download packs for this
/// route region / selected bbox" flow can reuse the same service calls with a
/// filtered entry list or a region-specific manifest URL.
library;

import 'package:flutter/material.dart';

import 'app_pack_context.dart';
import 'pack_service.dart';
import 'pack_store.dart';

/// Default manifest URL for the local Boulder County test-packs mirror.
/// Only usable in builds that define `OPENTRAIL_DEV_HTTP_MIRRORS=true`
/// (the pack service enforces the mirror scheme gate).
const String kDefaultManifestUrl = 'http://10.0.0.101:8099/manifest.json';

/// Opens the packs sheet. Returns `true` when any pack was downloaded, so the
/// caller can refresh map/overlay state.
Future<bool> showPacksSheet(
  BuildContext context, {
  required AppPackContext packContext,
}) async {
  final result = await showModalBottomSheet<bool>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (_) => PacksSheet(packContext: packContext),
  );
  return result ?? false;
}

class PacksSheet extends StatefulWidget {
  const PacksSheet({super.key, required this.packContext});

  final AppPackContext packContext;

  @override
  State<PacksSheet> createState() => _PacksSheetState();
}

class _PacksSheetState extends State<PacksSheet> {
  final TextEditingController _urlController = TextEditingController(
    text: kDefaultManifestUrl,
  );

  List<InstalledPack> _installed = const [];
  bool _loadingInstalled = true;
  String? _installedError;

  VerifiedPackManifest? _manifest;
  bool _fetching = false;
  String? _fetchError;

  final Map<String, _EntryDownloadState> _downloads = {};
  bool _downloadingAll = false;
  bool _anyDownloaded = false;

  PackStore get _store => widget.packContext.packStore;

  @override
  void initState() {
    super.initState();
    _refreshInstalled();
  }

  @override
  void dispose() {
    _urlController.dispose();
    super.dispose();
  }

  Future<void> _refreshInstalled() async {
    setState(() {
      _loadingInstalled = true;
      _installedError = null;
    });
    try {
      final packs = await _store.installedPacks();
      if (!mounted) return;
      setState(() {
        _installed = packs;
        _loadingInstalled = false;
      });
    } on Exception catch (e) {
      if (!mounted) return;
      setState(() {
        _installedError = e.toString();
        _loadingInstalled = false;
      });
    }
  }

  Future<void> _fetchManifest() async {
    final urlText = _urlController.text.trim();
    if (urlText.isEmpty) {
      setState(() => _fetchError = 'Enter a manifest URL.');
      return;
    }
    final Uri uri;
    try {
      uri = Uri.parse(urlText);
    } on FormatException catch (e) {
      setState(() => _fetchError = 'Invalid URL: $e');
      return;
    }
    setState(() {
      _fetching = true;
      _fetchError = null;
      _manifest = null;
    });
    try {
      final service = widget.packContext.createPackService();
      final manifest = await service.fetchSignedManifest(uri);
      if (!mounted) return;
      setState(() {
        _manifest = manifest;
        _fetching = false;
      });
    } on Exception catch (e) {
      if (!mounted) return;
      setState(() {
        _fetchError = e.toString();
        _fetching = false;
      });
    }
  }

  bool _isInstalled(String id) => _installed.any((p) => p.id == id);

  Future<void> _downloadEntry(VerifiedPackEntry entry) async {
    if (_downloads[entry.entry.id]?.inProgress == true) return;
    setState(() {
      _downloads[entry.entry.id] = const _EntryDownloadState(
        inProgress: true,
        message: 'Downloading…',
      );
    });
    try {
      final service = widget.packContext.createPackService();
      final file = await service.downloadPack(verified: entry);
      if (!mounted) return;
      setState(() {
        _downloads[entry.entry.id] = _EntryDownloadState(
          inProgress: false,
          message: 'Installed (${_formatBytes(file.lengthSync())})',
          done: true,
        );
        _anyDownloaded = true;
      });
      await _refreshInstalled();
    } on Exception catch (e) {
      if (!mounted) return;
      setState(() {
        _downloads[entry.entry.id] = _EntryDownloadState(
          inProgress: false,
          message: 'Error: $e',
          error: true,
        );
      });
    }
  }

  Future<void> _downloadAll() async {
    final manifest = _manifest;
    if (manifest == null || _downloadingAll) return;
    setState(() => _downloadingAll = true);
    try {
      for (final entry in manifest.entries) {
        if (!mounted) return;
        await _downloadEntry(entry);
      }
    } finally {
      if (mounted) setState(() => _downloadingAll = false);
    }
  }

  void _close() {
    Navigator.of(context).pop(_anyDownloaded);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    return Padding(
      padding: EdgeInsets.fromLTRB(16, 0, 16, 16 + bottomInset),
      child: SizedBox(
        height: MediaQuery.sizeOf(context).height * 0.78,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text('Packs', style: theme.textTheme.titleLarge),
                ),
                IconButton(
                  tooltip: 'Refresh installed packs',
                  onPressed: _loadingInstalled ? null : _refreshInstalled,
                  icon: const Icon(Icons.refresh),
                ),
                IconButton(
                  tooltip: 'Close',
                  onPressed: _close,
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
            Text(
              'Installed packs: ${_installed.length}',
              style: theme.textTheme.bodyMedium,
            ),
            if (_loadingInstalled)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: LinearProgressIndicator(),
              )
            else if (_installedError != null)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(
                  _installedError!,
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              )
            else if (_installed.isNotEmpty)
              SizedBox(
                height: 72,
                child: ListView(
                  children: [
                    for (final p in _installed)
                      Text(
                        '${p.id} (${p.kind}, ${_formatBytes(p.size)})',
                        style: theme.textTheme.bodySmall,
                        overflow: TextOverflow.ellipsis,
                      ),
                  ],
                ),
              ),
            const Divider(),
            Text('Manifest URL', style: theme.textTheme.labelLarge),
            const SizedBox(height: 4),
            TextField(
              controller: _urlController,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                isDense: true,
                hintText: kDefaultManifestUrl,
              ),
              keyboardType: TextInputType.url,
              autocorrect: false,
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                FilledButton.icon(
                  onPressed: _fetching ? null : _fetchManifest,
                  icon: _fetching
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.cloud_download),
                  label: Text(_fetching ? 'Fetching…' : 'Fetch'),
                ),
                const SizedBox(width: 8),
                if (_manifest != null)
                  OutlinedButton(
                    onPressed: _downloadingAll ? null : _downloadAll,
                    child: Text(
                      _downloadingAll ? 'Downloading…' : 'Download all',
                    ),
                  ),
              ],
            ),
            if (_fetchError != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  _fetchError!,
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              ),
            if (_manifest case final manifest?) ...[
              const SizedBox(height: 8),
              Text(
                'Region: ${manifest.manifest.region}  •  '
                '${manifest.entries.length} entries',
                style: theme.textTheme.bodyMedium,
              ),
              const SizedBox(height: 4),
              Expanded(child: _buildManifestList(theme, manifest)),
            ] else
              const Expanded(
                child: Padding(
                  padding: EdgeInsets.only(top: 16),
                  child: Text(
                    'Fetch a signed manifest to see available packs. '
                    'Dev HTTP mirrors are only accepted in dev builds.',
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  Widget _buildManifestList(ThemeData theme, VerifiedPackManifest manifest) {
    return ListView.separated(
      itemCount: manifest.entries.length,
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (context, index) {
        final entry = manifest.entries[index];
        final pack = entry.entry;
        final status = _downloads[pack.id];
        final installed = _isInstalled(pack.id);
        return ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(pack.id, maxLines: 1, overflow: TextOverflow.ellipsis),
          subtitle: Text(
            [
              pack.kind,
              pack.filename,
              _formatBytes(pack.sizeBytes),
              if (installed) 'installed',
              if (status?.message != null) status!.message,
            ].join(' • '),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: status?.error == true
                ? TextStyle(color: theme.colorScheme.error)
                : null,
          ),
          trailing: status?.inProgress == true
              ? const SizedBox(
                  width: 24,
                  height: 24,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : IconButton(
                  tooltip: installed ? 'Re-download' : 'Download',
                  icon: Icon(
                    installed ? Icons.download : Icons.download_for_offline,
                  ),
                  onPressed: () => _downloadEntry(entry),
                ),
        );
      },
    );
  }
}

class _EntryDownloadState {
  const _EntryDownloadState({
    required this.inProgress,
    required this.message,
    this.done = false,
    this.error = false,
  });

  final bool inProgress;
  final String message;
  final bool done;
  final bool error;
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }
  return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
}
