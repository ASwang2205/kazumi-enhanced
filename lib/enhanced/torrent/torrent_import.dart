part of 'torrent.dart';

const _maxMetainfo = 8 * 1024 * 1024;

Future<bool> _enable(BuildContext context) async {
  await _engine.refresh();
  if (!context.mounted) return false;
  final settings = _engine.state.value.settings;
  if (settings.enabled) return true;
  final approved = await showDialog<bool>(
    context: context,
    builder: (dialog) => AlertDialog(
      title: const Text('启用 BT 下载？'),
      content: const Text(
        'BT 会直接连接节点与 Tracker，并向对方公开你的 IP 地址。默认仅允许不计费网络，不主动上传文件数据、完成后做种或自动预读。明确选择文件后才会创建任务。数据在应用私有目录，卸载时会被系统移除。',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(dialog, false),
          child: const Text('暂不启用'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(dialog, true),
          child: const Text('启用 BT'),
        ),
      ],
    ),
  );
  if (approved != true) return false;
  await _engine.setSettings(const TorrentSettings(enabled: true));
  try {
    await _engine.requestNotifications();
  } catch (_) {
    /* Optional OS permission. */
  }
  return true;
}

Future<void> importTorrent(
  BuildContext context,
  String locator, {
  String? seriesId,
  String? title,
  String? sourceId,
  EpisodeKey? episodeKey,
  VoidCallback? onTaskCreated,
}) async {
  if (!TorrentEngine.supported) {
    _showError(context, const TorrentFailure('UNSUPPORTED'));
    return;
  }
  try {
    if (!await _enable(context) || !context.mounted) return;
    final value = locator.trim();
    final scheme = Uri.tryParse(value)?.scheme;
    if (scheme == 'magnet') {
      final preview = await _engine.preview(value);
      try {
        if (!context.mounted) return;
        final selected = await showDialog<Set<int>>(
          context: context,
          builder: (_) => _SelectFiles(
            seed: preview.metadata,
            previewId: preview.id,
            singleFile: episodeKey != null,
            title: title,
          ),
        );
        if (selected == null || !context.mounted) return;
        await _engine.create(
          previewId: preview.id,
          files: selected,
          seriesId: seriesId,
          episodeKey: episodeKey,
        );
      } finally {
        try {
          await _engine.cancelPreview(preview.id);
        } catch (_) {}
      }
    } else if (scheme == 'https' || scheme == 'http') {
      if (sourceId == null || sourceId.isEmpty)
        throw const TorrentFailure('SOURCE_REQUIRED');
      await _engine.checkMetadataNetwork();
      if (!context.mounted) return;
      final bytes = await TorrentAdapterManager.instance.fetchTorrent(
        sourceId: sourceId,
        locator: value,
      );
      if (!context.mounted ||
          !await _importBytes(
            context,
            bytes,
            seriesId: seriesId,
            title: title,
            episodeKey: episodeKey,
          ))
        return;
    } else {
      throw const TorrentFailure('INVALID_MAGNET');
    }
    onTaskCreated?.call();
    if (context.mounted)
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已创建 BT 下载任务')));
  } catch (error) {
    if (context.mounted) _showError(context, error);
  }
}

Future<void> _pickTorrent(
  BuildContext context, {
  String? seriesId,
  String? title,
  EpisodeKey? episodeKey,
}) async {
  if (!await _enable(context) || !context.mounted) return;
  final result = await FilePicker.platform.pickFiles(
    type: FileType.custom,
    allowedExtensions: ['torrent'],
    withData: false,
  );
  if (result == null || result.files.isEmpty || !context.mounted) return;
  final entry = result.files.single;
  if (entry.size > _maxMetainfo || entry.path == null)
    throw const TorrentFailure('INVALID_METAINFO');
  final file = File(entry.path!);
  final reader = await file.open();
  final Uint8List bytes;
  try {
    bytes = await reader.read(_maxMetainfo + 1);
  } finally {
    await reader.close();
  }
  if (!context.mounted) return;
  if (await _importBytes(
        context,
        bytes,
        seriesId: seriesId,
        title: title,
        episodeKey: episodeKey,
      ) &&
      context.mounted) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(const SnackBar(content: Text('已创建 BT 下载任务')));
  }
}

Future<void> _askForMagnet(
  BuildContext context, {
  String? seriesId,
  String? title,
  EpisodeKey? episodeKey,
}) async {
  final value = await showDialog<String>(
    context: context,
    builder: (_) => const _MagnetDialog(),
  );
  if (value != null && context.mounted)
    await importTorrent(
      context,
      value,
      seriesId: seriesId,
      title: title,
      episodeKey: episodeKey,
    );
}

Future<bool> _importBytes(
  BuildContext context,
  Uint8List bytes, {
  String? seriesId,
  String? title,
  EpisodeKey? episodeKey,
}) async {
  if (bytes.isEmpty || bytes.length > _maxMetainfo)
    throw const TorrentFailure('INVALID_METAINFO');
  final info = await _engine.inspect(bytes);
  if (!context.mounted) return false;
  final selected = await showDialog<Set<int>>(
    context: context,
    builder: (_) =>
        _SelectFiles(seed: info, singleFile: episodeKey != null, title: title),
  );
  if (selected == null || !context.mounted) return false;
  await _engine.create(
    bytes: bytes,
    files: selected,
    seriesId: seriesId,
    episodeKey: episodeKey,
  );
  return true;
}

class _SelectFiles extends StatefulWidget {
  const _SelectFiles({
    this.seed,
    this.previewId,
    this.title,
    required this.singleFile,
  });
  final TorrentMetadataView? seed;
  final String? previewId, title;
  final bool singleFile;
  @override
  State<_SelectFiles> createState() => _SelectFilesState();
}

class _SelectFilesState extends State<_SelectFiles> {
  final _selected = <int>{};
  TorrentMetadataView? _metadata;
  String? _error;
  bool _running = false;
  @override
  void initState() {
    super.initState();
    _metadata = widget.seed;
    if (_metadata == null && widget.previewId != null) unawaited(_watch());
  }

  Future<void> _watch() async {
    if (_running) return;
    _running = true;
    final elapsed = Stopwatch()..start();
    try {
      while (mounted && elapsed.elapsed < const Duration(seconds: 45)) {
        final value = await _engine.previewState(widget.previewId!);
        if (!mounted) return;
        if (value.metadata != null) {
          setState(() {
            _metadata = value.metadata;
            _error = null;
          });
          return;
        }
        if (value.error != null) throw TorrentFailure(value.error!);
        await Future<void>.delayed(const Duration(seconds: 1));
      }
      throw const TorrentFailure('METADATA_TIMEOUT');
    } catch (error) {
      if (mounted)
        setState(
          () => _error = error is TorrentFailure ? error.message : '无法读取种子信息',
        );
    } finally {
      _running = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final info = _metadata;
    final selectedSize =
        info?.files
            .where((file) => _selected.contains(file.index))
            .fold(0, (sum, file) => sum + file.length) ??
        0;
    return AlertDialog(
      title: Text(widget.singleFile ? '选择此集的文件' : '选择要下载的文件'),
      content: SizedBox(
        width: 620,
        height: 380,
        child: info == null
            ? Center(
                child: _error == null
                    ? const Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          CircularProgressIndicator(),
                          SizedBox(height: 16),
                          Text('正在连接节点以获取种子元数据…'),
                          SizedBox(height: 8),
                          Text('此阶段尚未下载所含文件。'),
                        ],
                      )
                    : Text(_error!, textAlign: TextAlign.center),
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (widget.title != null)
                    Text(
                      widget.title!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  Text(
                    info.name,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: Theme.of(context).textTheme.titleSmall,
                  ),
                  Text(
                    '${info.files.length} 个文件 · 已选 ${_selected.length} 个 · ${_size(selectedSize)}',
                  ),
                  const Divider(),
                  Expanded(
                    child: ListView.builder(
                      itemCount: info.files.length,
                      itemBuilder: (context, index) {
                        final file = info.files[index];
                        return CheckboxListTile(
                          value: _selected.contains(file.index),
                          controlAffinity: ListTileControlAffinity.leading,
                          title: Text(
                            file.name,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                          subtitle: Text(
                            '${_size(file.length)}${file.playable ? ' · 媒体' : ''}',
                          ),
                          onChanged: widget.singleFile && !file.playable
                              ? null
                              : (checked) => setState(() {
                                  if (checked != true) {
                                    _selected.remove(file.index);
                                    return;
                                  }
                                  if (widget.singleFile) _selected.clear();
                                  if (_selected.length < 128)
                                    _selected.add(file.index);
                                }),
                        );
                      },
                    ),
                  ),
                ],
              ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        if (_error != null)
          TextButton(
            onPressed: () {
              setState(() => _error = null);
              unawaited(_watch());
            },
            child: const Text('再等待'),
          ),
        FilledButton(
          onPressed: _selected.isEmpty
              ? null
              : () => Navigator.pop(context, Set<int>.of(_selected)),
          child: const Text('创建下载'),
        ),
      ],
    );
  }
}

class _MagnetDialog extends StatefulWidget {
  const _MagnetDialog();
  @override
  State<_MagnetDialog> createState() => _MagnetDialogState();
}

class _MagnetDialogState extends State<_MagnetDialog> {
  final _controller = TextEditingController();
  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('导入磁力链接'),
    content: TextField(
      controller: _controller,
      maxLines: 3,
      autocorrect: false,
      enableSuggestions: false,
      decoration: const InputDecoration(
        hintText: 'magnet:?xt=…',
        helperText: '继续后仅获取元数据，不会自动创建下载。',
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context),
        child: const Text('取消'),
      ),
      FilledButton(
        onPressed: () => Navigator.pop(context, _controller.text.trim()),
        child: const Text('获取元数据'),
      ),
    ],
  );
}
