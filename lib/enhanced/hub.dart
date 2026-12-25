import 'package:flutter/material.dart';
import 'package:flutter_modular/flutter_modular.dart';
import 'package:kazumi/bean/appbar/sys_app_bar.dart';
import 'package:kazumi/enhanced/adapter/adapters.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/enhanced/hub/enhanced_tabs.dart';
import 'package:kazumi/enhanced/hub/resource_browser.dart';
import 'package:kazumi/enhanced/library/library.dart';
import 'package:kazumi/enhanced/torrent/torrent.dart';
import 'package:kazumi/modules/bangumi/bangumi_item.dart';
import 'package:kazumi/plugins/plugins_controller.dart';

const enhancedResourcesTab = 0;
const enhancedLibraryTab = 1;
const enhancedTorrentTab = 2;
const enhancedAdaptersTab = 3;

Future<void> openEnhanced(
  BuildContext context, {
  String? seriesId,
  String? title,
  int initialTab = enhancedResourcesTab,
  EpisodeKey? episodeKey,
  BangumiItem? bangumiItem,
}) async {
  seriesId ??=
      episodeKey?.seriesId ??
      (bangumiItem != null && bangumiItem.id > 0 ? '${bangumiItem.id}' : null);
  final id = int.tryParse(seriesId ?? '');
  final name = title?.trim();
  final item =
      bangumiItem != null &&
          bangumiItem.id > 0 &&
          '${bangumiItem.id}' == seriesId
      ? bangumiItem
      : id != null &&
            id > 0 &&
            '$id' == seriesId &&
            name != null &&
            name.isNotEmpty
      ? BangumiItem(
          id: id,
          type: 2,
          name: name,
          nameCn: name,
          summary: '',
          airDate: '',
          airWeekday: 0,
          rank: 0,
          images: {},
          tags: [],
          alias: [],
          ratingScore: 0,
          votes: 0,
          votesCount: [],
          info: '',
        )
      : null;
  PluginsController? plugins;
  if (item != null) {
    try {
      plugins = inject<PluginsController>();
    } catch (_) {
      // The app's My and Info routes pass the controller explicitly.
    }
  }
  await _open(
    context,
    seriesId: seriesId,
    title: item == null ? title : _bangumiTitle(item),
    item: item,
    pluginsController: plugins,
    initialTab: initialTab,
    episodeKey: episodeKey,
  );
}

Future<void> openBangumiResources(
  BuildContext context, {
  required BangumiItem item,
  required PluginsController pluginsController,
  EpisodeKey? episodeKey,
}) => _open(
  context,
  seriesId: item.id.toString(),
  title: _bangumiTitle(item),
  item: item,
  pluginsController: pluginsController,
  initialTab: enhancedResourcesTab,
  episodeKey: episodeKey,
);

String _bangumiTitle(BangumiItem item) =>
    item.nameCn.trim().isEmpty ? item.name : item.nameCn;

Future<void> _open(
  BuildContext context, {
  required String? seriesId,
  required String? title,
  required BangumiItem? item,
  required PluginsController? pluginsController,
  required int initialTab,
  required EpisodeKey? episodeKey,
}) => Navigator.of(context).push<void>(
  MaterialPageRoute<void>(
    builder: (context) => _EnhancedHub(
      seriesId: seriesId,
      title: title,
      item: item,
      pluginsController: pluginsController,
      initialTab: initialTab,
      episodeKey: episodeKey?.seriesId == seriesId ? episodeKey : null,
    ),
  ),
);

class _EnhancedHub extends StatefulWidget {
  const _EnhancedHub({
    required this.seriesId,
    required this.title,
    required this.item,
    required this.pluginsController,
    required this.initialTab,
    required this.episodeKey,
  });

  final String? seriesId;
  final String? title;
  final BangumiItem? item;
  final PluginsController? pluginsController;
  final int initialTab;
  final EpisodeKey? episodeKey;

  @override
  State<_EnhancedHub> createState() => _EnhancedHubState();
}

class _EnhancedHubState extends State<_EnhancedHub> {
  int _libraryRevision = 0;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: SysAppBar(
      title: Text(widget.seriesId == null ? '增强中心' : '换资源'),
      leading: BackButton(onPressed: () => Navigator.of(context).pop()),
    ),
    body: SafeArea(
      top: false,
      child: EnhancedTabs(
        initialTab: widget.initialTab,
        onChanged: (tab) {
          if (tab == enhancedResourcesTab) _refreshLibrary();
        },
        paneBuilder: (tab, openTab) => switch (tab) {
          enhancedResourcesTab => ResourceBrowser(
            seriesId: widget.seriesId,
            title: widget.title,
            bangumiItem: widget.item,
            episodeKey: widget.episodeKey,
            pluginsController: widget.pluginsController,
            onOpenTab: openTab,
            onLibraryChanged: _refreshLibrary,
            libraryRevision: _libraryRevision,
          ),
          enhancedLibraryTab => LibraryPane(
            seriesId: widget.seriesId,
            title: widget.title,
          ),
          enhancedTorrentTab => TorrentPane(
            seriesId: widget.seriesId,
            title: widget.title,
            episodeKey: widget.episodeKey,
          ),
          _ => const AdapterPane(),
        },
      ),
    ),
  );

  void _refreshLibrary() => setState(() => _libraryRevision++);
}
