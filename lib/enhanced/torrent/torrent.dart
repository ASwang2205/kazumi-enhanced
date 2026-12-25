import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:kazumi/enhanced/adapter/adapters.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/enhanced/player/launch.dart';
import 'torrent_engine.dart';
export 'torrent_engine.dart';

part 'torrent_import.dart';
part 'torrent_settings.dart';

final _engine = TorrentEngine.instance;

void _showError(BuildContext context, Object error) {
  if (!context.mounted) return;
  ScaffoldMessenger.of(context).showSnackBar(
    SnackBar(
      content: Text(
        error is TorrentFailure ? error.message : 'BT 操作失败，请检查资源和设置后重试。',
      ),
    ),
  );
}

String _size(int n) {
  if (n < 1024) return '$n B';
  if (n < 1048576) return '${(n / 1024).toStringAsFixed(1)} KiB';
  if (n < 1073741824) return '${(n / 1048576).toStringAsFixed(1)} MiB';
  return '${(n / 1073741824).toStringAsFixed(2)} GiB';
}

class TorrentPane extends StatefulWidget {
  const TorrentPane({super.key, this.seriesId, this.title, this.episodeKey});
  final String? seriesId, title;
  final EpisodeKey? episodeKey;
  @override
  State<TorrentPane> createState() => _TorrentPaneState();
}

class _TorrentPaneState extends State<TorrentPane> {
  bool _working = false;
  bool _loadFailed = false;
  bool _all = false;
  bool _bindCurrent = false;

  @override
  void didUpdateWidget(covariant TorrentPane oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.episodeKey != widget.episodeKey) _bindCurrent = false;
  }

  @override
  void initState() {
    super.initState();
    if (TorrentEngine.supported) unawaited(_load());
  }

  Future<void> _load() async {
    await _engine.initialize();
    if (mounted) setState(() => _loadFailed = !_engine.state.value.ready);
  }

  Future<void> _work(Future<void> Function() action) async {
    if (_working) return;
    setState(() => _working = true);
    try {
      await action();
    } catch (error) {
      if (mounted) _showError(context, error);
    } finally {
      if (mounted) setState(() => _working = false);
    }
  }

  Future<void> _play(TorrentTaskView task) async {
    final files = task.files.where((file) => file.playable).toList();
    if (files.isEmpty) throw const TorrentFailure('FILE_NOT_SELECTED');
    final file = files.length == 1
        ? files.single
        : await showDialog<TorrentFileEntry>(
            context: context,
            builder: (dialog) => SimpleDialog(
              title: const Text('选择播放文件'),
              children: [
                for (final file in files)
                  SimpleDialogOption(
                    onPressed: () => Navigator.pop(dialog, file),
                    child: Text(file.name),
                  ),
              ],
            ),
          );
    if (file == null || !mounted) return;
    final source = await _engine.prepare(task.id, fileIndex: file.index);
    if (!mounted) {
      await source.release?.call();
      return;
    }
    await playEnhanced(context, source);
  }

  Future<void> _delete(TorrentTaskView task) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(task.pinned ? '删除固定保存的文件？' : '删除 BT 任务？'),
        content: Text(
          task.pinned
              ? '这会删除此任务的所有固定文件和本地库关联。不会影响外部文件。'
              : '这会取消任务，删除所选文件的临时数据和本地库关联。不会影响外部文件。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed == true)
      await _engine.delete(task.id, confirmedPinned: task.pinned);
  }

  Future<void> _settings(TorrentSettings current) async {
    final changed = await showDialog<TorrentSettings>(
      context: context,
      builder: (_) => _SettingsDialog(current: current),
    );
    if (changed != null) await _engine.setSettings(changed);
  }

  @override
  Widget build(BuildContext context) {
    if (!TorrentEngine.supported)
      return const Center(child: Text('BT 下载目前仅支持 Android。'));
    return ValueListenableBuilder<TorrentState>(
      valueListenable: _engine.state,
      builder: (context, state, _) {
        final tasks =
            state.tasks
                .where(
                  (task) =>
                      _all ||
                      widget.seriesId == null ||
                      task.seriesId == widget.seriesId,
                )
                .toList()
              ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
        if (!state.ready)
          return Center(
            child: _loadFailed
                ? TextButton.icon(
                    onPressed: _load,
                    icon: const Icon(Icons.refresh),
                    label: const Text('读取 BT 状态失败，重试'),
                  )
                : const CircularProgressIndicator(),
          );
        final enabled = state.settings.enabled;
        return RefreshIndicator(
          onRefresh: _load,
          child: ListView(
            physics: const AlwaysScrollableScrollPhysics(),
            padding: const EdgeInsets.all(16),
            children: [
              Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (!enabled)
                    FilledButton(
                      onPressed: _working
                          ? null
                          : () => _work(() async {
                              await _enable(context);
                            }),
                      child: const Text('启用 BT'),
                    ),
                  if (enabled) ...[
                    FilledButton.tonalIcon(
                      onPressed: _working
                          ? null
                          : () => _work(
                              () => _pickTorrent(
                                context,
                                seriesId: widget.seriesId,
                                title: widget.title,
                                episodeKey: _bindCurrent
                                    ? widget.episodeKey
                                    : null,
                              ),
                            ),
                      icon: const Icon(Icons.file_open_outlined),
                      label: const Text('导入种子'),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: _working
                          ? null
                          : () => _work(
                              () => _askForMagnet(
                                context,
                                seriesId: widget.seriesId,
                                title: widget.title,
                                episodeKey: _bindCurrent
                                    ? widget.episodeKey
                                    : null,
                              ),
                            ),
                      icon: const Icon(Icons.link),
                      label: const Text('导入磁力'),
                    ),
                  ],
                  OutlinedButton.icon(
                    onPressed: _working || !enabled
                        ? null
                        : () => _work(() => _settings(state.settings)),
                    icon: const Icon(Icons.settings_outlined),
                    label: const Text('传输设置'),
                  ),
                  if (widget.seriesId != null)
                    FilterChip(
                      label: const Text('全部作品'),
                      selected: _all,
                      onSelected: (value) => setState(() => _all = value),
                    ),
                ],
              ),
              if (widget.episodeKey case final key?
                  when enabled && key.seriesId == widget.seriesId)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text('导入时绑定当前集 · ${key.episodeIndex}'),
                  subtitle: const Text('仅限单个视频文件；导入合集请取消勾选，完成后逐个绑定。'),
                  value: _bindCurrent,
                  onChanged: _working
                      ? null
                      : (value) => setState(() => _bindCurrent = value == true),
                ),
              if (_working)
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: LinearProgressIndicator(),
                ),
              const SizedBox(height: 8),
              if (state.engineError != null)
                Text(TorrentFailure(state.engineError!).message),
              if (enabled) ...[
                Text(
                  '今日 BT 数据 ${_size(state.dailyBytes)}${state.settings.dailyMiB > 0 ? ' / ${state.settings.dailyMiB} MiB' : ''}',
                ),
                if (state.status != null &&
                    (state.status != 'FOREGROUND_REQUIRED' ||
                        tasks.any((task) => !task.complete)))
                  Text(TorrentFailure(state.status!).message),
              ],
              if (tasks.isEmpty)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 40),
                  child: Center(child: Text('暂无 BT 下载任务。')),
                ),
              for (final task in tasks) _taskCard(task, enabled),
            ],
          ),
        );
      },
    );
  }

  Widget _taskCard(TorrentTaskView task, bool enabled) {
    final name = task.metadata?.name ?? 'BT 任务';
    final stateName = switch (task.state) {
      'complete' => task.pinned ? '已固定保存' : '已完成 · 临时缓存',
      'paused' => '已暂停',
      'checking' => '校验中',
      'queued' => '排队中',
      'downloading' => '下载中',
      'metadata' => '正在准备元数据',
      'selecting' => '等待文件选择',
      'blocked' => '受网络或存储策略限制',
      'error' => '失败',
      _ => '处理中',
    };
    final playable =
        task.files.any((file) => file.playable) &&
        (task.complete ||
            (enabled &&
                !{
                  'error',
                  'paused',
                  'blocked',
                  'checking',
                }.contains(task.state)));
    final readError = _engine.readError(task.id);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              name,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 4),
            Text(
              '$stateName · ${task.files.length} 个已选文件${task.inUse ? ' · 正在播放' : ''}',
            ),
            if (task.total > 0) ...[
              const SizedBox(height: 8),
              LinearProgressIndicator(value: task.progress),
              const SizedBox(height: 4),
              Text(
                '${_size(task.downloaded)} / ${_size(task.total)}  ↓ ${_size(task.downRate)}/s  ↑ ${_size(task.upRate)}/s',
              ),
            ],
            if (task.error != null) Text(TorrentFailure(task.error!).message),
            if (readError != null) Text(TorrentFailure(readError).message),
            Wrap(
              spacing: 4,
              children: [
                if (playable)
                  TextButton.icon(
                    onPressed: _working ? null : () => _work(() => _play(task)),
                    icon: const Icon(Icons.play_arrow),
                    label: Text(task.complete ? '播放' : '边下边播'),
                  ),
                if (!task.complete &&
                    enabled &&
                    {
                      'paused',
                      'error',
                      'blocked',
                      'queued',
                    }.contains(task.state))
                  TextButton(
                    onPressed: _working
                        ? null
                        : () => _work(() => _engine.resume(task.id)),
                    child: Text(task.state == 'error' ? '重试' : '恢复'),
                  ),
                if (!task.complete && !{'paused', 'error'}.contains(task.state))
                  TextButton(
                    onPressed: _working
                        ? null
                        : () => _work(() => _engine.pause(task.id)),
                    child: const Text('暂停'),
                  ),
                if (task.state != 'checking' && task.files.isNotEmpty)
                  TextButton(
                    onPressed: _working || task.inUse
                        ? null
                        : () => _work(() => _engine.verify(task.id)),
                    child: const Text('校验'),
                  ),
                if (!task.pinned && task.files.isNotEmpty)
                  TextButton(
                    onPressed: _working
                        ? null
                        : () => _work(() => _engine.save(task.id)),
                    child: const Text('固定保存'),
                  ),
                TextButton(
                  onPressed: _working || task.inUse
                      ? null
                      : () => _work(() => _delete(task)),
                  child: Text(task.complete ? '删除' : '取消并删除'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
