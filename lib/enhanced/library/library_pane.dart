import 'dart:async';

import 'package:flutter/material.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/enhanced/player/launch.dart';

import 'local_library.dart';

void _notice(BuildContext context, String message) {
  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
}

String _failure(Object error) =>
    error is LibraryFailure ? error.message : '操作未完成，请检查文件或下载状态后重试';

/// User initiated picker; a context-specific import offers, but never assumes, a binding.
Future<void> importLocalMedia(
  BuildContext context, {
  String? seriesId,
  String? title,
}) async {
  try {
    final asset = await LocalLibrary.instance.importFile();
    if (asset == null || !context.mounted) return;
    if (seriesId != null && asset.episodeKey == null) {
      final key = await _editBinding(
        context,
        asset,
        seriesId: seriesId,
        title: title,
      );
      if (key != null) await LocalLibrary.instance.bind(asset.id, key);
    }
    if (context.mounted) _notice(context, '已加入本地媒体库');
  } catch (error) {
    if (context.mounted) _notice(context, _failure(error));
  }
}

class LibraryPane extends StatefulWidget {
  const LibraryPane({super.key, this.seriesId, this.title});
  final String? seriesId, title;

  @override
  State<LibraryPane> createState() => _LibraryPaneState();
}

enum _Action { details, bind, unbind, pin, verify, relocate, forget }

class _LibraryPaneState extends State<LibraryPane> with WidgetsBindingObserver {
  final _library = LocalLibrary.instance;
  late StreamSubscription<void> _subscription;
  late Future<List<Asset>> _assets;
  bool _busy = false;
  bool _onlySeries = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _assets = _library.list();
    _subscription = _library.updates.listen((_) {
      if (mounted) _refresh();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_subscription.cancel());
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && mounted) _refresh();
  }

  void _refresh() => setState(() => _assets = _library.list());

  Future<void> _refreshDownloads() =>
      _act(LocalLibrary.refreshDownloadedAssets);

  Future<void> _act(Future<void> Function() action) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      await action();
    } catch (error) {
      if (mounted) _notice(context, _failure(error));
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _refresh();
      }
    }
  }

  Future<void> _play(Asset asset) async {
    final source = await _library.prepare(asset);
    if (!mounted) {
      await source.release?.call();
      return;
    }
    await playEnhanced(context, source);
  }

  Future<void> _clean() async {
    final approved = await _confirm(
      '清理临时下载缓存',
      '仅清理下载引擎确认未固定、未使用且已完成的缓存。外部文件、固定资产和观看记录不会被删除。',
    );
    if (!mounted || !approved) return;
    final result = await _library.cleanTemporaryCache();
    if (!mounted) return;
    _notice(context, '已清理 ${result.removed} 个缓存任务；${result.retained} 个候选未清理');
  }

  Future<bool> _confirm(String title, String message) async =>
      await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: Text(title),
          content: Text(message),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, true),
              child: const Text('确认'),
            ),
          ],
        ),
      ) ??
      false;

  Future<void> _assetAction(Asset asset, _Action action) async {
    switch (action) {
      case _Action.details:
        await _showDetails(asset);
      case _Action.bind:
        final key = await _editBinding(
          context,
          asset,
          seriesId: widget.seriesId,
          title: widget.title,
        );
        if (key != null && mounted) await _library.bind(asset.id, key);
      case _Action.unbind:
        if (await _confirm('解除剧集绑定', '这不会删除文件或观看记录。')) {
          await _library.bind(asset.id, null);
        }
      case _Action.pin:
        if (asset.taskId == null ||
            await _confirm(
              asset.pinned ? '取消固定下载' : '固定下载',
              '此操作将应用到同一下载任务所选的所有文件。',
            )) {
          await _library.setPinned(asset.id, !asset.pinned);
        }
      case _Action.verify:
        if (mounted) _notice(context, '正在读取完整文件，请稍候');
        await _library.verify(asset.id);
        if (mounted) _notice(context, '完整文件 SHA-256 已更新');
      case _Action.relocate:
        if (!await _confirm('重新定位文件', '此操作保留本地条目和剧集绑定，清除旧版本校验。请选择该剧集对应的新文件。') ||
            !mounted)
          return;
        final relocated = await _library.relocate(asset.id);
        if (mounted && relocated != null) _notice(context, '已更新文件位置与授权');
      case _Action.forget:
        if (await _confirm('移出本地库', '只移除本应用关联并释放不再使用的读取授权，不删除任何文件。')) {
          await _library.forget(asset.id);
        }
    }
  }

  Future<void> _showDetails(Asset asset) => showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(asset.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      content: SizedBox(
        width: 480,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(_summary(asset)),
              const SizedBox(height: 12),
              if (asset.episodeKey case final key?)
                Text('剧集：${key.seriesId} · ${_episode(key)}'),
              if (asset.sizeBytes case final bytes?) Text('大小：${_size(bytes)}'),
              if (asset.sha256 case final checksum?)
                SelectableText('SHA-256：$checksum')
              else
                const Text('未记录完整文件 SHA-256'),
              if (asset.tracks.isNotEmpty) const SizedBox(height: 12),
              for (final track in asset.tracks)
                Text(
                  [
                    track['mime'] ?? '轨道',
                    track['language'],
                    if (track['channels'] != null) '${track['channels']} 声道',
                  ].whereType<String>().join(' · '),
                ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('关闭'),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
          child: Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton.tonalIcon(
                onPressed: _busy || !_library.canImport
                    ? null
                    : () => _act(
                        () => importLocalMedia(
                          context,
                          seriesId: widget.seriesId,
                          title: widget.title,
                        ),
                      ),
                icon: const Icon(Icons.video_file_outlined),
                label: const Text('导入视频'),
              ),
              TextButton.icon(
                onPressed: _busy ? null : () => _act(_clean),
                icon: const Icon(Icons.cleaning_services_outlined),
                label: const Text('清理缓存'),
              ),
              IconButton(
                onPressed: _busy ? null : _refreshDownloads,
                icon: const Icon(Icons.refresh),
                tooltip: '刷新文件状态',
              ),
              if (widget.seriesId != null)
                FilterChip(
                  label: const Text('仅当前作品'),
                  selected: _onlySeries,
                  onSelected: (value) => setState(() => _onlySeries = value),
                ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
          child: Text(
            _library.canImport
                ? '外部文件保持原位；固定仅保留索引或下载内容。撤销授权、删除原文件或卸载后可能需要重新导入。'
                : '此平台不支持持久化文件导入。',
            style: Theme.of(
              context,
            ).textTheme.bodySmall?.copyWith(color: colors.onSurfaceVariant),
          ),
        ),
        if (_busy) const LinearProgressIndicator(minHeight: 2),
        Expanded(
          child: FutureBuilder<List<Asset>>(
            future: _assets,
            builder: (context, snapshot) {
              if (snapshot.hasError) {
                return Center(
                  child: TextButton.icon(
                    onPressed: _refresh,
                    icon: const Icon(Icons.refresh),
                    label: const Text('读取媒体库失败，重试'),
                  ),
                );
              }
              if (!snapshot.hasData)
                return const Center(child: CircularProgressIndicator());
              final assets = snapshot.data!
                  .where(
                    (asset) =>
                        !_onlySeries ||
                        asset.episodeKey?.seriesId == widget.seriesId,
                  )
                  .toList();
              if (assets.isEmpty)
                return Center(
                  child: Text(_onlySeries ? '此作品没有已绑定媒体' : '还没有本地媒体'),
                );
              return ListView.builder(
                padding: const EdgeInsets.only(bottom: 12),
                itemCount: assets.length,
                itemBuilder: (context, index) => _tile(assets[index]),
              );
            },
          ),
        ),
      ],
    );
  }

  Widget _tile(Asset asset) {
    final external = asset.external && asset.taskId == null;
    return ListTile(
      onTap: _busy || !asset.available ? null : () => _act(() => _play(asset)),
      leading: Icon(
        asset.available ? Icons.play_circle_outline : Icons.link_off,
      ),
      title: Text(asset.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      subtitle: Text(
        _summary(asset),
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
      ),
      trailing: PopupMenuButton<_Action>(
        tooltip: '管理媒体',
        enabled: !_busy,
        onSelected: (action) => _act(() => _assetAction(asset, action)),
        itemBuilder: (context) => [
          const PopupMenuItem(value: _Action.details, child: Text('媒体信息')),
          const PopupMenuItem(value: _Action.bind, child: Text('绑定剧集')),
          if (asset.episodeKey != null)
            const PopupMenuItem(value: _Action.unbind, child: Text('解除绑定')),
          PopupMenuItem(
            value: _Action.pin,
            child: Text(asset.pinned ? '取消固定' : '固定保存'),
          ),
          if (external && asset.available)
            const PopupMenuItem(value: _Action.verify, child: Text('校验完整文件')),
          if (external)
            const PopupMenuItem(
              value: _Action.relocate,
              child: Text('重新定位 / 授权'),
            ),
          if (asset.taskId == null)
            const PopupMenuItem(value: _Action.forget, child: Text('移出本地库')),
        ],
      ),
    );
  }
}

const _types = {
  'main': '正片',
  'special': '特别篇',
  'ova': 'OVA',
  'movie': '电影',
  'other': '其他',
};

String _episode(EpisodeKey key) {
  final season = key.seasonIndex == null ? '' : '第 ${key.seasonIndex} 季 · ';
  final edition = key.editionHint == null ? '' : ' · ${key.editionHint}';
  return '$season${_types[key.episodeType] ?? key.episodeType} ${key.episodeIndex}$edition';
}

String _size(int bytes) => bytes >= 1024 * 1024
    ? '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MiB'
    : '$bytes B';

String _summary(Asset asset) => [
  if (!asset.available)
    '不可用'
  else if (asset.external)
    '外部文件'
  else if (asset.pinned)
    '已保存下载'
  else
    '完成缓存',
  if (asset.pinned && asset.external) '已固定索引',
  if (asset.episodeKey case final key?) _episode(key) else '未绑定',
  if (asset.width != null && asset.height != null)
    '${asset.width}×${asset.height}',
  if (asset.durationMs case final ms?)
    '${ms ~/ 60000}:${(ms ~/ 1000 % 60).toString().padLeft(2, '0')}',
].join(' · ');

Future<EpisodeKey?> _editBinding(
  BuildContext context,
  Asset asset, {
  String? seriesId,
  String? title,
}) {
  return showDialog<EpisodeKey>(
    context: context,
    builder: (context) =>
        _BindingDialog(asset: asset, seriesId: seriesId, title: title),
  );
}

class _BindingDialog extends StatefulWidget {
  const _BindingDialog({required this.asset, this.seriesId, this.title});
  final Asset asset;
  final String? seriesId, title;

  @override
  State<_BindingDialog> createState() => _BindingDialogState();
}

class _BindingDialogState extends State<_BindingDialog> {
  final _form = GlobalKey<FormState>();
  late final TextEditingController _series, _season, _index, _edition;
  late String _type;

  @override
  void initState() {
    super.initState();
    final key = widget.asset.episodeKey;
    _series = TextEditingController(text: key?.seriesId ?? widget.seriesId);
    _season = TextEditingController(text: key?.seasonIndex?.toString());
    _index = TextEditingController(text: key?.episodeIndex);
    _edition = TextEditingController(text: key?.editionHint);
    _type = _types.containsKey(key?.episodeType) ? key!.episodeType : 'main';
  }

  @override
  void dispose() {
    _series.dispose();
    _season.dispose();
    _index.dispose();
    _edition.dispose();
    super.dispose();
  }

  void _submit() {
    if (!_form.currentState!.validate()) return;
    final edition = _edition.text.trim();
    Navigator.pop(
      context,
      EpisodeKey(
        seriesId: _series.text.trim(),
        seasonIndex: int.tryParse(_season.text.trim()),
        episodeIndex: _index.text.trim(),
        episodeType: _type,
        editionHint: edition.isEmpty ? null : edition,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('手动绑定剧集'),
      content: SizedBox(
        width: 460,
        child: SingleChildScrollView(
          child: Form(
            key: _form,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (widget.title != null)
                  Text(
                    widget.title!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                TextFormField(
                  controller: _series,
                  maxLength: 80,
                  decoration: const InputDecoration(
                    labelText: 'Bangumi 作品 ID / 自定义逻辑 ID',
                  ),
                  validator: (value) =>
                      value?.trim().isNotEmpty == true ? null : '请输入作品 ID',
                ),
                TextFormField(
                  controller: _season,
                  keyboardType: TextInputType.number,
                  maxLength: 5,
                  decoration: const InputDecoration(labelText: '季（可选）'),
                  validator: (value) {
                    final text = value?.trim() ?? '';
                    return text.isEmpty || RegExp(r'^[0-9]+$').hasMatch(text)
                        ? null
                        : '请输入非负整数';
                  },
                ),
                DropdownButtonFormField<String>(
                  initialValue: _type,
                  decoration: const InputDecoration(labelText: '剧集类型'),
                  items: _types.entries
                      .map(
                        (type) => DropdownMenuItem(
                          value: type.key,
                          child: Text(type.value),
                        ),
                      )
                      .toList(),
                  onChanged: (value) {
                    if (value != null) setState(() => _type = value);
                  },
                ),
                TextFormField(
                  controller: _index,
                  maxLength: 40,
                  decoration: const InputDecoration(
                    labelText: '集标（例如 00、12.5、SP）',
                  ),
                  validator: (value) =>
                      value?.trim().isNotEmpty == true ? null : '请输入集标',
                ),
                TextFormField(
                  controller: _edition,
                  maxLength: 80,
                  decoration: const InputDecoration(labelText: '自定义版本标签（可选）'),
                ),
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('绑定')),
      ],
    );
  }
}
