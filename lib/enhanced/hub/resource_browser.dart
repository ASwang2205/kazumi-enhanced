import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_modular/flutter_modular.dart';
import 'package:kazumi/bean/dialog/adaptive_bottom_sheet.dart';
import 'package:kazumi/bean/dialog/material_bottom_sheet.dart';
import 'package:kazumi/enhanced/adapter/adapters.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/enhanced/hub/resource_sources.dart';
import 'package:kazumi/enhanced/library/library.dart';
import 'package:kazumi/enhanced/player/launch.dart';
import 'package:kazumi/enhanced/torrent/torrent.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/pages/video/video_playback_args.dart';
import 'package:kazumi/plugins/plugins_controller.dart';
import 'package:kazumi/utils/format.dart';

const _deadline = Duration(seconds: 20);

class ResourceBrowser extends StatefulWidget {
  const ResourceBrowser({
    super.key,
    required this.seriesId,
    required this.title,
    required this.bangumiItem,
    required this.episodeKey,
    required this.pluginsController,
    required this.onOpenTab,
    required this.onLibraryChanged,
    required this.libraryRevision,
    this.loadAssets,
    this.loadTorrents,
    this.readPreference,
  });

  final String? seriesId;
  final String? title;
  final BangumiItem? bangumiItem;
  final EpisodeKey? episodeKey;
  final PluginsController? pluginsController;
  final ValueChanged<int> onOpenTab;
  final VoidCallback onLibraryChanged;
  final int libraryRevision;
  // Dependency seams also let tests avoid accessing any real networks or files.
  final Future<List<Asset>> Function()? loadAssets;
  final Future<List<SourceAdapter>> Function()? loadTorrents;
  final Future<ResourcePreference?> Function(String? seriesId)? readPreference;

  @override
  State<ResourceBrowser> createState() => _ResourceBrowserState();
}

class _ResourceBrowserState extends State<ResourceBrowser> {
  late final _keyword = TextEditingController(
    text: safeResourceText(widget.title, fallback: ''),
  );
  LocalResourceAdapter? _local;
  StreamSubscription<void>? _libraryUpdates;
  final _pages = <String, _SearchProgress>{};
  ResourcePreference? _preference;
  ResourceCategory _category = ResourceCategory.all;
  String _currentQuery = '';
  String? _searchNotice;
  bool _userChoseCategory = false;
  bool _searched = false;
  bool _discovering = false;
  bool _acting = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    if (widget.loadAssets == null) {
      _libraryUpdates = LocalLibrary.instance.updates.listen(
        (_) => _refreshLocal(),
      );
    }
    unawaited(_readPreference());
    unawaited(_search(localOnly: true));
  }

  @override
  void didUpdateWidget(covariant ResourceBrowser oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.libraryRevision != widget.libraryRevision) {
      _refreshLocal();
    }
  }

  void _refreshLocal() {
    if (!mounted) return;
    final state = _pages[_local?.sourceId];
    if (state == null) return;
    if (state.loading) {
      state.refreshQueued = true;
    } else {
      unawaited(_querySource(state, reset: true));
    }
  }

  @override
  void dispose() {
    unawaited(_libraryUpdates?.cancel());
    _keyword.dispose();
    super.dispose();
  }

  Future<void> _readPreference() async {
    try {
      final preference =
          await (widget.readPreference ?? ResourcePreference.read)(
            widget.seriesId,
          ).timeout(_deadline);
      if (preference == null || !mounted || _preference != null) return;
      setState(() {
        _preference = preference;
        if (!_userChoseCategory &&
            !_searched &&
            (preference.category != ResourceCategory.online ||
                widget.pluginsController != null)) {
          _category = preference.category;
        }
      });
    } catch (_) {
      // Preferences must never prevent access to the original sources.
    }
  }

  Future<void> _remember(ResourceCategory category, String sourceId) async {
    final next = ResourcePreference(category, sourceId);
    if (mounted) setState(() => _preference = next);
    try {
      await next.save(widget.seriesId).timeout(_deadline);
    } catch (_) {
      _notify('资源可用，但无法保存来源偏好');
    }
  }

  Future<void> _search({bool localOnly = false}) async {
    final query = _keyword.text.trim();
    if (!localOnly && _category != ResourceCategory.local && query.isEmpty) {
      _notify('请输入番剧标题或检索关键词');
      return;
    }
    if (!localOnly && (query.length > 200 || containsResourceLocator(query))) {
      _notify('请使用不含链接或路径的标题；可在媒体库或 BT 任务中导入文件');
      return;
    }
    final generation = ++_generation;
    final category = localOnly ? ResourceCategory.local : _category;
    setState(() {
      if (!localOnly) _searched = true;
      _discovering = true;
      _searchNotice = null;
      _currentQuery = query;
      _local = null;
      _pages.clear();
    });

    final errors = <String>[];
    final pending = <Future<void>>[];
    void add(SourceAdapter adapter, ResourceCategory type) {
      if (!mounted ||
          generation != _generation ||
          _pages.containsKey(adapter.sourceId))
        return;
      final progress = _SearchProgress(adapter, type);
      setState(() {
        _pages[adapter.sourceId] = progress;
      });
      pending.add(_querySource(progress, reset: true));
    }

    if (category == ResourceCategory.all ||
        category == ResourceCategory.local) {
      final local = LocalResourceAdapter(
        widget.loadAssets ?? LocalLibrary.instance.list,
      );
      _local = local;
      add(local, ResourceCategory.local);
    }
    if (category == ResourceCategory.all ||
        category == ResourceCategory.online) {
      final controller = widget.pluginsController;
      if (controller != null) {
        try {
          final rules = enabledRuleSources(controller);
          if (rules.isEmpty) errors.add('没有启用的在线播放规则');
          for (final source in rules) {
            add(source, ResourceCategory.online);
          }
        } catch (_) {
          errors.add('读取在线播放规则失败；可返回使用原版来源');
        }
      }
    }
    if (category == ResourceCategory.all ||
        category == ResourceCategory.torrent) {
      try {
        final torrentSources =
            await (widget.loadTorrents ??
                    TorrentAdapterManager.instance.enabledSources)()
                .timeout(_deadline);
        if (!mounted || generation != _generation) return;
        if (torrentSources.isEmpty) errors.add('没有启用的 BT 适配器');
        for (final source in torrentSources) {
          add(source, ResourceCategory.torrent);
        }
      } catch (_) {
        errors.add('读取 BT 适配器失败；其他来源可继续使用');
      }
    }
    if (!mounted || generation != _generation) return;
    setState(() {
      _discovering = false;
      _searchNotice = errors.isEmpty ? null : errors.join(' · ');
    });
    await Future.wait(pending);
  }

  Future<void> _querySource(
    _SearchProgress progress, {
    required bool reset,
  }) async {
    final generation = _generation;
    if (progress.loading) return;
    final next = reset ? null : progress.next;
    // An empty or repeated page token must not loop the network request.
    if (!reset && next == null) return;
    setState(() {
      progress.loading = true;
      progress.error = null;
    });
    try {
      final results =
          await UnifiedSearch([progress.adapter], timeout: _deadline).search(
            _currentQuery,
            filters: SearchFilters(
              seriesId: widget.seriesId,
              episodeKey: widget.episodeKey,
            ),
            pageTokens: {if (next != null) progress.adapter.sourceId: next},
          );
      if (!mounted ||
          generation != _generation ||
          !identical(_pages[progress.adapter.sourceId], progress))
        return;
      if (results.isEmpty) {
        setState(() => progress.error = '检索 · 来源未返回状态');
        return;
      }
      final result = results.single;
      final page = result.page;
      setState(() {
        if (result.failure case final failure?) {
          progress.error = sourceFailureLabel(failure);
        } else if (page != null) {
          if (reset) {
            progress.items.clear();
            progress.tokens.clear();
          }
          if (next != null) progress.tokens.add(next);
          for (final candidate in page.items) {
            progress.items[candidate.candidateId] = candidate;
          }
          final token = page.nextPageToken;
          progress.next =
              token != null &&
                  token.trim().isNotEmpty &&
                  !progress.tokens.contains(token)
              ? token
              : null;
        } else {
          progress.error = '检索 · 来源未返回结果页';
        }
      });
    } on TimeoutException {
      if (mounted && generation == _generation) {
        setState(() => progress.error = '检索 · 请求超时，可重试');
      }
    } catch (_) {
      if (mounted && generation == _generation) {
        setState(() => progress.error = '检索 · 来源处理失败，可重试');
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => progress.loading = false);
        if (progress.refreshQueued) {
          progress.refreshQueued = false;
          unawaited(_querySource(progress, reset: true));
        }
      }
    }
  }

  void _notify(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _importLocal() async {
    if (_acting) return;
    setState(() => _acting = true);
    try {
      await importLocalMedia(
        context,
        seriesId: widget.seriesId,
        title: widget.title,
      );
      if (mounted) widget.onLibraryChanged();
    } catch (_) {
      _notify('无法导入文件，请检查系统文件权限后重试');
    } finally {
      if (mounted) setState(() => _acting = false);
    }
  }

  Future<void> _openCandidate(
    RankedCandidate ranked,
    SourceAdapter adapter,
    ResourceCategory category,
  ) async {
    if (_acting) return;
    setState(() => _acting = true);
    final candidate = ranked.candidate;
    final item = widget.bangumiItem;
    final target = widget.episodeKey;
    try {
      final choice = await showAdaptiveBottomSheet<_CandidateChoice>(
        context: context,
        maxHeightFactor: .86,
        builder: (_) => _CandidateDetailsSheet(
          ranked: ranked,
          adapter: adapter,
          category: category,
          target: target,
          asset: adapter is LocalResourceAdapter
              ? adapter.assetFor(candidate.candidateId)
              : null,
        ),
      );
      if (!mounted || choice == null) return;
      if (choice.source.kind == SourceKind.rule &&
          adapter is RuleSourceAdapter &&
          item != null) {
        final plugin = adapter.plugin;
        final roads = await adapter
            .loadRoads(candidate.candidateId)
            .timeout(_deadline);
        if (!mounted) return;
        if (roads.isEmpty) {
          _notify('播放列表 · 没有线路，可返回选择其他结果');
          return;
        }
        unawaited(_remember(category, adapter.sourceId));
        unawaited(
          context.pushNamed(
            '/video/',
            arguments: OnlineVideoPlaybackArgs(
              bangumiItem: item,
              plugin: plugin,
              title: safeResourceText(candidate.title, fallback: item.name),
              src: choice.source.locator,
              roads: roads,
            ),
          ),
        );
      } else if (choice.source.kind == SourceKind.local &&
          adapter is LocalResourceAdapter) {
        final asset = adapter.assetFor(choice.source.locator);
        final pending = LocalLibrary.instance.prepare(asset);
        final source = await pending.timeout(
          _deadline,
          onTimeout: () {
            // A late SAF handle must be closed even after this request has failed.
            unawaited(
              pending.then<void>((lateSource) async {
                try {
                  await lateSource.release?.call();
                } catch (_) {}
              }, onError: (Object _, StackTrace __) {}),
            );
            throw TimeoutException('Preparing local media timed out');
          },
        );
        if (!mounted) {
          await source.release?.call();
          return;
        }
        unawaited(_remember(category, adapter.sourceId));
        await playEnhanced(context, source, bangumiItem: item);
      } else if (category == ResourceCategory.torrent &&
          (choice.source.kind == SourceKind.magnet ||
              choice.source.kind == SourceKind.torrent)) {
        await importTorrent(
          context,
          choice.source.locator,
          seriesId: widget.seriesId,
          title: widget.title,
          sourceId: choice.source.adapterId ?? adapter.sourceId,
          episodeKey: choice.bindToEpisode ? target : null,
          onTaskCreated: () {
            unawaited(_remember(category, adapter.sourceId));
            if (mounted) widget.onOpenTab(2);
          },
        );
      } else {
        _notify('资源类型与来源不匹配，请选择其他结果');
      }
    } on TimeoutException {
      _notify(
        '${category == ResourceCategory.online ? '播放列表' : '准备资源'} · 请求超时，可重试',
      );
    } on SourceFailure catch (failure) {
      _notify(sourceFailureLabel(failure));
    } catch (_) {
      _notify(
        '${category == ResourceCategory.online ? '播放列表' : '准备资源'} · 失败，请检查来源或选择其他结果',
      );
    } finally {
      if (mounted) setState(() => _acting = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final available = ResourceCategory.values.where(
      (c) => c != ResourceCategory.online || widget.pluginsController != null,
    );
    final visible = _pages.values
        .where(
          (p) => _category == ResourceCategory.all || p.category == _category,
        )
        .toList();
    final byCandidate = <ReleaseCandidate, _SearchProgress>{
      for (final page in visible)
        for (final candidate in page.items.values) candidate: page,
    };
    final ranked = const EpisodeResolver().rank(
      byCandidate.keys.toList(),
      episodeKey: widget.episodeKey,
    );
    final previousSource = _preference?.sourceId;
    if (previousSource != null) {
      ranked.sort((a, b) {
        final byMatch = b.score.compareTo(a.score);
        if (byMatch != 0) return byMatch;
        int preferred(RankedCandidate row) =>
            byCandidate[row.candidate]?.adapter.sourceId == previousSource
            ? 1
            : 0;
        final byPreference = preferred(b).compareTo(preferred(a));
        if (byPreference != 0) return byPreference;
        final bySource = a.candidate.sourceId.compareTo(b.candidate.sourceId);
        if (bySource != 0) return bySource;
        return a.candidate.candidateId.compareTo(b.candidate.candidateId);
      });
    }
    final busy = _discovering || visible.any((p) => p.loading);
    final name = safeResourceText(widget.title, fallback: '');
    final target = widget.episodeKey;
    final canImportLocal = LocalLibrary.instance.canImport;
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 840),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
          children: [
            if (name.isNotEmpty) Text(name, style: theme.textTheme.titleMedium),
            if (target != null) Text('当前逻辑集：${_episodeLabel(target)}'),
            const SizedBox(height: 8),
            TextField(
              controller: _keyword,
              textInputAction: TextInputAction.search,
              onSubmitted: _acting ? null : (_) => _search(),
              decoration: InputDecoration(
                labelText: '番剧标题或关键词',
                prefixIcon: const Icon(Icons.search_rounded),
                suffixIcon: IconButton(
                  onPressed: _acting ? null : () => _search(),
                  tooltip: '搜索资源',
                  icon: const Icon(Icons.arrow_forward_rounded),
                ),
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: [
                for (final category in available)
                  ChoiceChip(
                    label: Text(category.label),
                    selected: _category == category,
                    onSelected: (_) => setState(() {
                      _userChoseCategory = true;
                      _category = category;
                    }),
                  ),
              ],
            ),
            Wrap(
              spacing: 8,
              children: [
                TextButton.icon(
                  onPressed: _acting || !canImportLocal ? null : _importLocal,
                  icon: const Icon(Icons.video_file_outlined),
                  label: const Text('导入本地媒体'),
                ),
                TextButton.icon(
                  onPressed: () => widget.onOpenTab(2),
                  icon: const Icon(Icons.downloading_rounded),
                  label: const Text('导入种子 / 磁链'),
                ),
              ],
            ),
            if (!canImportLocal) const Text('此平台不支持持久化导入本地文件。'),
            if (!TorrentEngine.supported)
              const Text('可查看 BT 搜索结果；下载和边下边播仅在 Android 提供。'),
            if (widget.bangumiItem == null && widget.seriesId == null)
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  onPressed: () => context.pushNamed('/search/'),
                  icon: const Icon(Icons.travel_explore_rounded),
                  label: const Text('在番剧目录选番，检索在线播放来源'),
                ),
              ),
            if (busy) const LinearProgressIndicator(semanticsLabel: '正在检索来源'),
            if (_acting) const Text('正在准备资源…', semanticsLabel: '正在准备资源'),
            if (!_searched && _category != ResourceCategory.local)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Text('点击搜索才访问已启用的在线来源；检索不会创建下载任务。'),
              ),
            if (_searchNotice case final notice?)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 8),
                child: Text(notice),
              ),
            if (widget.pluginsController != null &&
                widget.pluginsController!.enabledPluginList.isEmpty)
              Align(
                alignment: AlignmentDirectional.centerStart,
                child: TextButton.icon(
                  onPressed: () => context.pushNamed('/settings/plugin/'),
                  icon: const Icon(Icons.extension_outlined),
                  label: const Text('管理在线播放规则'),
                ),
              ),
            if (ranked.isEmpty && !busy && _searched)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Text('当前没有结果，可更换关键词、切换来源或重新搜索。'),
              ),
            if (ranked.isEmpty &&
                !busy &&
                !_searched &&
                _category == ResourceCategory.local)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 8),
                child: Text('没有匹配的本地文件，可导入媒体或更换关键词。'),
              ),
            for (final result in ranked)
              if (byCandidate[result.candidate] case final source?)
                Card(
                  margin: const EdgeInsets.only(top: 8),
                  child: ListTile(
                    leading: Icon(_categoryIcon(source.category)),
                    title: Text(
                      safeResourceText(
                        result.candidate.title,
                        fallback: '未命名资源',
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      [
                        safeResourceText(
                          source.adapter.sourceName,
                          fallback: source.category.label,
                        ),
                        if (previousSource == source.adapter.sourceId) '上次所选来源',
                        safeResourceText(result.reason, fallback: '匹配信息未知'),
                      ].join(' · '),
                    ),
                    trailing: const Icon(Icons.chevron_right_rounded),
                    onTap: _acting
                        ? null
                        : () => _openCandidate(
                            result,
                            source.adapter,
                            source.category,
                          ),
                  ),
                ),
            if (visible.isNotEmpty) ...[
              const SizedBox(height: 16),
              Text('来源状态', style: theme.textTheme.titleSmall),
              for (final progress in visible)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(_categoryIcon(progress.category)),
                  title: Text(
                    safeResourceText(
                      progress.adapter.sourceName,
                      fallback: progress.category.label,
                    ),
                  ),
                  subtitle: Text(
                    progress.error ??
                        (progress.loading
                            ? '正在检索…'
                            : '${progress.items.length} 个结果'),
                  ),
                  trailing: progress.loading
                      ? null
                      : progress.error != null
                      ? TextButton(
                          onPressed: () => _querySource(
                            progress,
                            reset: progress.next == null,
                          ),
                          child: const Text('重试'),
                        )
                      : progress.next != null
                      ? TextButton(
                          onPressed: () => _querySource(progress, reset: false),
                          child: const Text('下一页'),
                        )
                      : null,
                ),
            ],
          ],
        ),
      ),
    );
  }
}

IconData _categoryIcon(ResourceCategory category) => switch (category) {
  ResourceCategory.all => Icons.search_rounded,
  ResourceCategory.online => Icons.public_rounded,
  ResourceCategory.local => Icons.video_library_outlined,
  ResourceCategory.torrent => Icons.downloading_rounded,
};

String _episodeLabel(EpisodeKey key) => [
  if (key.seasonIndex != null) '第 ${key.seasonIndex} 季',
  if (key.episodeType != 'main') safeResourceText(key.episodeType),
  safeResourceText(key.episodeIndex),
].join(' · ');

class _SearchProgress {
  _SearchProgress(this.adapter, this.category);

  final SourceAdapter adapter;
  final ResourceCategory category;
  final items = <String, ReleaseCandidate>{};
  final tokens = <String>{};
  bool loading = false;
  bool refreshQueued = false;
  String? next;
  String? error;
}

class _CandidateChoice {
  const _CandidateChoice(this.source, this.bindToEpisode);

  final ResolvedSource source;
  final bool bindToEpisode;
}

class _CandidateDetailsSheet extends StatefulWidget {
  const _CandidateDetailsSheet({
    required this.ranked,
    required this.adapter,
    required this.category,
    required this.target,
    required this.asset,
  });

  final RankedCandidate ranked;
  final SourceAdapter adapter;
  final ResourceCategory category;
  final EpisodeKey? target;
  final Asset? asset;

  @override
  State<_CandidateDetailsSheet> createState() => _CandidateDetailsSheetState();
}

class _CandidateDetailsSheetState extends State<_CandidateDetailsSheet> {
  ReleaseDetails? _details;
  String? _detailError;
  String? _resolveError;
  bool _loading = true;
  bool _resolving = false;
  bool _bind = false;

  bool get _isTorrent => widget.category == ResourceCategory.torrent;

  @override
  void initState() {
    super.initState();
    unawaited(_loadDetails());
  }

  Future<void> _loadDetails() async {
    setState(() {
      _loading = true;
      _detailError = null;
    });
    try {
      final details = await widget.adapter
          .getDetails(widget.ranked.candidate.candidateId)
          .timeout(_deadline);
      if (mounted) setState(() => _details = details);
    } on SourceFailure catch (failure) {
      if (mounted) setState(() => _detailError = sourceFailureLabel(failure));
    } on TimeoutException {
      if (mounted) setState(() => _detailError = '资源详情 · 请求超时');
    } catch (_) {
      if (mounted) setState(() => _detailError = '资源详情 · 无法读取，仍可尝试定位资源');
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _confirm() async {
    if (_resolving ||
        widget.asset?.available == false ||
        (_isTorrent && !TorrentEngine.supported))
      return;
    setState(() {
      _resolving = true;
      _resolveError = null;
    });
    try {
      final source = await widget.adapter
          .resolve(widget.ranked.candidate.candidateId)
          .timeout(_deadline);
      if (mounted) Navigator.of(context).pop(_CandidateChoice(source, _bind));
    } on SourceFailure catch (failure) {
      if (mounted) setState(() => _resolveError = sourceFailureLabel(failure));
    } on TimeoutException {
      if (mounted) setState(() => _resolveError = '资源定位 · 请求超时');
    } catch (_) {
      if (mounted) setState(() => _resolveError = '资源定位 · 失败，可重试');
    } finally {
      if (mounted) setState(() => _resolving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final candidate = _details?.candidate ?? widget.ranked.candidate;
    final asset = widget.asset;
    final episode = candidate.episodeKey;
    final target = widget.target;
    final version = episode?.editionHint;
    final fields = <String, String>{
      '来源': safeResourceText(
        widget.adapter.sourceName,
        fallback: widget.category.label,
      ),
      '匹配依据': safeResourceText(widget.ranked.reason, fallback: '匹配信息未知'),
      '集数': episode == null ? '未知' : _episodeLabel(episode),
      '字幕组': safeResourceText(candidate.releaseGroup),
      '版本': safeResourceText(version),
      '分辨率': safeResourceText(candidate.resolution),
      '音频语言': safeResourceText(candidate.language),
      '字幕': safeResourceText(candidate.subtitleInfo),
      '编码 / 封装':
          '${safeResourceText(candidate.codec)} / ${safeResourceText(candidate.container)}',
      '大小': candidate.sizeBytes == null
          ? '未知'
          : formatBytes(candidate.sizeBytes!),
      '时长': candidate.durationMs == null
          ? '未知'
          : durationToString(Duration(milliseconds: candidate.durationMs!)),
      if (_isTorrent) ...{
        '做种数': candidate.seeders?.toString() ?? '未知',
        '下载人数': candidate.leechers?.toString() ?? '未知',
      },
      if (asset != null && asset.tracks.isNotEmpty)
        '已探测轨道': asset.tracks
            .take(12)
            .map((track) {
              final mime = track['mime'];
              final language = track['language'];
              return [
                safeResourceText(mime is String ? mime : null),
                if (language is String) safeResourceText(language),
              ].join(' · ');
            })
            .join(' / '),
      if (asset != null)
        '本地状态': !asset.available
            ? '不可用 · 请在媒体库重新授权'
            : asset.pinned
            ? '已固定保存'
            : asset.external
            ? '导入文件'
            : '本地缓存',
    };
    final files = _details?.fileNames ?? const <String>[];
    final episodeLabels = _details?.episodeLabels ?? const <String>[];
    return Column(
      children: [
        MaterialBottomSheetHeader(
          title: '资源详情',
          compact: true,
          onClose: () => Navigator.of(context).pop(),
        ),
        if (_loading || _resolving)
          LinearProgressIndicator(
            semanticsLabel: _resolving ? '正在定位资源' : '正在读取详情',
          ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(24, 6, 24, 16),
            children: [
              Text(
                safeResourceText(candidate.title, fallback: '未命名资源'),
                style: Theme.of(context).textTheme.titleMedium,
              ),
              const SizedBox(height: 8),
              for (final field in fields.entries)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Text('${field.key}：${field.value}'),
                ),
              if (_isTorrent || widget.category == ResourceCategory.online)
                const Text('站点所列版本、音轨与字幕信息仅供参考，播放时以实际媒体为准。'),
              if (episodeLabels.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text('线路集标（${episodeLabels.length} 项）'),
                Text(
                  episodeLabels
                      .take(12)
                      .map((value) => safeResourceText(value))
                      .join(' · '),
                ),
              ],
              if (files.isNotEmpty) ...[
                const SizedBox(height: 12),
                Text('站点文件列表（${files.length} 项）'),
                for (final file in files.take(20))
                  Text(safeResourceText(file, fallback: '文件名不可显示')),
                if (files.length > 20) const Text('其余文件可在种子元数据中查看。'),
              ],
              if (_isTorrent)
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text('下一步仅获取元数据；请核对文件列表，手动选择文件并确认后才创建任务。'),
                ),
              if (_isTorrent && !TorrentEngine.supported)
                const Text('此设备仅可查看候选，创建 BT 任务需要 Android。'),
              if (_isTorrent && target != null)
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('将所选文件绑定到 ${_episodeLabel(target)}'),
                  subtitle: const Text('请先自行确认所选文件对应的集数'),
                  value: _bind,
                  onChanged: _resolving
                      ? null
                      : (value) => setState(() => _bind = value == true),
                ),
              if (_detailError case final error?) ...[
                Text(error),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton(
                    onPressed: _loading || _resolving ? null : _loadDetails,
                    child: const Text('重试详情'),
                  ),
                ),
              ],
              if (_resolveError case final error?) Text(error),
            ],
          ),
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(24, 4, 24, 12),
            child: FilledButton.icon(
              onPressed:
                  _loading ||
                      _resolving ||
                      asset?.available == false ||
                      (_isTorrent && !TorrentEngine.supported)
                  ? null
                  : _confirm,
              icon: Icon(_categoryIcon(widget.category)),
              label: Text(switch (widget.category) {
                ResourceCategory.online => '查看播放列表',
                ResourceCategory.local => '播放此文件',
                ResourceCategory.torrent => '获取元数据并选择文件',
                ResourceCategory.all => '选择资源',
              }),
            ),
          ),
        ),
      ],
    );
  }
}
