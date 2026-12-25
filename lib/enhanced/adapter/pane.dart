import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'crawler.dart';
import 'manager.dart';
import 'package.dart';
import 'safe_http.dart';

class AdapterPane extends StatefulWidget {
  const AdapterPane({super.key});
  @override
  State<AdapterPane> createState() => _AdapterPaneState();
}

class _AdapterPaneState extends State<AdapterPane> {
  final _manager = TorrentAdapterManager.instance;
  List<AdapterInstallation> _installations = const [];
  List<AdapterRepository> _repositories = const [];
  bool _automatic = false;
  String? _operation, _unavailable;
  AdapterCancel? _cancel;

  @override
  void initState() {
    super.initState();
    _loadInitial();
  }

  @override
  void dispose() {
    _cancel?.cancel();
    super.dispose();
  }

  Future<void> _loadInitial() => _run('读取适配器', (cancel) async {
    await _reload();
    await _manager.checkAutomaticUpdates();
    if (mounted) await _reload();
  });

  Future<void> _reload() async {
    try {
      final installed = await _manager.installations();
      final repositories = await _manager.repositories();
      final auto = await _manager.automaticUpdates();
      if (mounted)
        setState(() {
          _installations = installed;
          _repositories = repositories;
          _automatic = auto;
          _unavailable = null;
        });
    } catch (error) {
      if (mounted) setState(() => _unavailable = '无法读取本地适配器记录，请重试。');
    }
  }

  Future<void> _run(
    String name,
    Future<void> Function(AdapterCancel) action,
  ) async {
    if (_operation != null || !mounted) return;
    final cancel = AdapterCancel();
    setState(() {
      _operation = name;
      _cancel = cancel;
    });
    try {
      await action(cancel);
    } on AdapterFailure catch (e) {
      if (e.kind != AdapterFailureKind.cancelled) _notify(e.toString());
    } catch (_) {
      _notify('未能完成操作，请重试。');
    } finally {
      if (mounted)
        setState(() {
          _operation = null;
          _cancel = null;
        });
    }
  }

  void _notify(String message) {
    if (mounted)
      ScaffoldMessenger.maybeOf(
        context,
      )?.showSnackBar(SnackBar(content: Text(message)));
  }

  Future<bool> _confirm(String title, Widget content, String label) async {
    if (!mounted) return false;
    return await showDialog<bool>(
          context: context,
          builder: (dialog) => AlertDialog(
            title: Text(title),
            content: SingleChildScrollView(child: content),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialog, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialog, true),
                child: Text(label),
              ),
            ],
          ),
        ) ??
        false;
  }

  Future<void> _showPreview(
    AdapterInstallPreview preview,
    AdapterCancel cancel,
  ) async {
    final pkg = preview.package;
    final origins = (preview.addedOrigins.toList()..sort()).join('、');
    final accepted = await _confirm(
      preview.isUpdate ? '更新适配器' : '安装适配器',
      Text(
        [
          '${pkg.name} ${pkg.version} · ${pkg.author}',
          pkg.description,
          preview.changes,
          '来源：${preview.repository?.displayName ?? '用户导入的本地文件'}',
          'SHA-256 与离线样本校验已通过；校验不代表发布方身份认证。',
          if (origins.isNotEmpty) '授权访问以下网络来源：$origins',
          if (preview.addedData.isNotEmpty)
            '搜索时新发送的查询数据：${preview.addedData.map(_dataLabel).join('、')}',
          if (preview.isUpdate) '更新前会进行有限的在线检查，失败时保留旧版。' else '新安装默认关闭，可手动启用。',
        ].join('\n\n'),
      ),
      '确认',
    );
    if (!accepted || cancel.isCancelled) return;
    await _manager.install(
      preview,
      allowNewOrigins: true,
      allowNewData: true,
      cancel: cancel,
    );
    await _reload();
    _notify(preview.isUpdate ? '更新完成，可回滚至上一版本。' : '已安装。');
  }

  String _dataLabel(String key) => switch (key) {
    'seriesId' => '作品 ID',
    'episodeIndex' => '集数',
    'seasonIndex' => '季数',
    'episodeType' => '分集类型',
    _ => '搜索关键词',
  };

  Future<void> _import() => _run('导入适配器', (cancel) async {
    final selected = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['json'],
      withData: false,
      withReadStream: true,
    );
    if (selected == null || selected.files.isEmpty || cancel.isCancelled)
      return;
    final file = selected.files.single;
    if (file.size < 1 || file.size > TorrentAdapterPackage.maxPackageBytes) {
      invalidAdapter('文件大小超出限制');
    }
    final stream =
        file.readStream ??
        (file.path == null ? null : File(file.path!).openRead());
    if (stream == null) invalidAdapter('无法读取文件内容');
    final bytes = <int>[];
    await for (final data in stream) {
      cancel.check('文件导入');
      if (bytes.length + data.length > TorrentAdapterPackage.maxPackageBytes) {
        invalidAdapter('文件大小超出限制');
      }
      bytes.addAll(data);
    }
    await _showPreview(await _manager.previewFile(bytes), cancel);
  });

  Future<void> _addRepository() => _run('添加仓库', (_) async {
    var value = '';
    final result = await showDialog<String>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('添加社区适配器仓库'),
        content: TextField(
          onChanged: (text) => value = text,
          autofocus: true,
          maxLength: 2000,
          keyboardType: TextInputType.url,
          decoration: const InputDecoration(
            labelText: 'HTTPS JSON 清单地址',
            helperText: '仅添加你信任的发布方；不会自动安装包。',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, value),
            child: const Text('添加'),
          ),
        ],
      ),
    );
    if (result == null || result.trim().isEmpty) return;
    await _manager.setRepository(AdapterRepository.parse(result), add: true);
    await _reload();
  });

  Future<void> _browse(AdapterRepository repo) => _run('读取仓库', (cancel) async {
    final versions = await _manager.readRepository(repo, cancel: cancel);
    if (!mounted || cancel.isCancelled) return;
    if (versions.isEmpty) {
      _notify('仓库暂无可安装的版本。');
      return;
    }
    final chosen = await showDialog<AdapterRepositoryVersion>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: Text(repo.displayName),
        content: SizedBox(
          width: 440,
          height: 340,
          child: ListView.builder(
            itemCount: versions.length,
            itemBuilder: (_, index) {
              final version = versions[index];
              return ListTile(
                title: Text('${version.name} ${version.version}'),
                subtitle: Text(
                  version.changes,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                onTap: () => Navigator.pop(dialog, version),
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
    if (chosen != null && !cancel.isCancelled) {
      await _showPreview(
        await _manager.previewVersion(chosen, cancel: cancel),
        cancel,
      );
    }
  });

  Future<void> _adapterAction(
    AdapterInstallation installed,
    String action,
  ) => _run(action, (cancel) async {
    final pkg = installed.package;
    switch (action) {
      case '离线结构测试':
      case '在线冒烟测试':
        final online = action == '在线冒烟测试';
        final report = await _manager.test(
          pkg.id,
          online: online,
          cancel: cancel,
        );
        _notify(
          report.passed ? report.message : '${report.stage}：${report.message}',
        );
      case '检查更新':
        final version = await _manager.checkUpdate(installed, cancel: cancel);
        if (version == null) {
          _notify('没有可用的新版本。');
          return;
        }
        await _showPreview(
          await _manager.previewVersion(version, cancel: cancel),
          cancel,
        );
      case '回滚':
        if (await _confirm(
          '回滚适配器',
          Text('恢复 ${pkg.name} ${installed.previous!.version}？'),
          '回滚',
        )) {
          await _manager.rollback(pkg.id);
        }
      case '卸载':
        if (await _confirm(
          '卸载适配器',
          Text('移除 ${pkg.name} 和本地适配器测试记录？下载不会被删除。'),
          '卸载',
        )) {
          await _manager.remove(pkg.id);
        }
    }
    await _reload();
  });

  String _report(String name, AdapterTestReport? report) {
    if (report == null) return '$name：未测试';
    final localization = MaterialLocalizations.of(context);
    String format(DateTime time) =>
        '${localization.formatCompactDate(time.toLocal())} ${localization.formatTimeOfDay(TimeOfDay.fromDateTime(time.toLocal()))}';
    return '$name：${report.passed ? '通过' : '${report.stage} / ${report.message}'}'
        ' · ${format(report.testedAt)}'
        '${!report.passed && report.lastSuccessAt != null ? '（上次成功 ${format(report.lastSuccessAt!)}）' : ''}';
  }

  @override
  Widget build(BuildContext context) {
    final busy = _operation != null;
    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 24),
      children: [
        const Padding(
          padding: EdgeInsets.all(8),
          child: Text('BT 来源由用户导入的声明式适配器提供。应用不会内置索引、执行脚本或自动创建下载。'),
        ),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            FilledButton.tonalIcon(
              onPressed: busy ? null : _import,
              icon: const Icon(Icons.file_open_outlined),
              label: const Text('导入 JSON'),
            ),
            OutlinedButton.icon(
              onPressed: busy ? null : _addRepository,
              icon: const Icon(Icons.add_link),
              label: const Text('添加仓库'),
            ),
          ],
        ),
        if (busy) ...[
          const SizedBox(height: 12),
          const LinearProgressIndicator(),
          ListTile(
            title: Text(_operation!),
            trailing: TextButton(
              onPressed: _cancel?.cancel,
              child: const Text('停止'),
            ),
          ),
        ],
        if (_unavailable != null)
          ListTile(
            title: Text(_unavailable!),
            trailing: TextButton(
              onPressed: busy ? null : _loadInitial,
              child: const Text('重试'),
            ),
          ),
        SwitchListTile(
          title: const Text('自动安装适配器更新'),
          subtitle: const Text('仅更新来自已订阅仓库的已启用适配器，不扩大网络权限；测试失败保留旧版。'),
          value: _automatic,
          onChanged: busy
              ? null
              : (enabled) => _run('自动更新设置', (_) async {
                  if (enabled &&
                      !await _confirm(
                        '启用自动更新',
                        const Text('应用会定期检查你订阅的仓库，测试并安装权限未扩大的更新。'),
                        '启用',
                      ))
                    return;
                  await _manager.setAutomaticUpdates(enabled);
                  await _reload();
                  if (enabled) {
                    await _manager.checkAutomaticUpdates();
                    await _reload();
                  }
                }),
        ),
        const Divider(),
        const ListTile(title: Text('已安装适配器')),
        if (_installations.isEmpty)
          const ListTile(subtitle: Text('没有已安装的 BT 来源。')),
        for (final installed in _installations)
          Card(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Column(
                children: [
                  SwitchListTile(
                    title: Text(
                      '${installed.package.name} · ${installed.package.version}',
                    ),
                    subtitle: Text(
                      '${installed.package.author} · ${installed.repository?.displayName ?? '本地导入'}',
                    ),
                    value: installed.enabled,
                    onChanged: busy
                        ? null
                        : (enabled) => _run('切换来源', (_) async {
                            await _manager.setEnabled(
                              installed.package.id,
                              enabled,
                            );
                            await _reload();
                          }),
                  ),
                  if (Platform.isWindows &&
                      installed.package.network.origins.every(
                        (s) => s.startsWith('https://'),
                      ))
                    SwitchListTile(
                      title: const Text('本站使用 Windows 系统代理'),
                      subtitle: Text(
                        installed.useSystemProxy
                            ? '已启用 · 使用本机 HTTP 代理，代理不可用时不回退直连'
                            : '默认直连。搜索超时时，可启用本机代理并重新测试。',
                      ),
                      value: installed.useSystemProxy,
                      onChanged: busy
                          ? null
                          : (enabled) => _run('更改本站代理', (cancel) async {
                              if (enabled &&
                                  !await _confirm(
                                    '仅为此站启用系统代理？',
                                    Text(
                                      '适用域名：${installed.package.network.origins.join('、')}\n\n使用 Windows 配置的本机 HTTP 代理进行 HTTPS 检索和详情请求。代理可见域名并负责出口解析。仅在信任代理时开启。不会改变仓库下载、其他站点或 BT 传输。',
                                    ),
                                    '启用并测试',
                                  ))
                                return;
                              await _manager.setSystemProxy(
                                installed.package.id,
                                enabled,
                              );
                              await _reload();
                              if (!mounted || cancel.isCancelled) return;
                              if (enabled && installed.enabled) {
                                final check = await _manager.test(
                                  installed.package.id,
                                  online: true,
                                  cancel: cancel,
                                );
                                await _reload();
                                _notify(
                                  check.passed
                                      ? '本站代理测试通过，请重新搜索'
                                      : '${check.stage}：${check.message}',
                                );
                              } else {
                                _notify(enabled ? '已保存本站代理，请打开站点开关' : '已切换到直连');
                              }
                            }),
                    ),
                  ListTile(
                    dense: true,
                    title: Text(_report('离线', installed.offline)),
                    subtitle: Text(_report('在线', installed.online)),
                    trailing: PopupMenuButton<String>(
                      enabled: !busy,
                      onSelected: (action) => _adapterAction(installed, action),
                      itemBuilder: (_) => [
                        const PopupMenuItem(
                          value: '离线结构测试',
                          child: Text('离线结构测试'),
                        ),
                        const PopupMenuItem(
                          value: '在线冒烟测试',
                          child: Text('在线冒烟测试'),
                        ),
                        if (installed.repository != null)
                          const PopupMenuItem(
                            value: '检查更新',
                            child: Text('检查更新'),
                          ),
                        if (installed.canRollback)
                          const PopupMenuItem(value: '回滚', child: Text('回滚')),
                        const PopupMenuItem(value: '卸载', child: Text('卸载')),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ),
        const Divider(),
        const ListTile(title: Text('适配器仓库')),
        if (_repositories.isEmpty)
          const ListTile(subtitle: Text('未订阅仓库，可从本地导入。')),
        for (final repo in _repositories)
          ListTile(
            leading: const Icon(Icons.storage_outlined),
            title: Text(repo.displayName),
            onTap: busy ? null : () => _browse(repo),
            trailing: IconButton(
              tooltip: '移除仓库',
              icon: const Icon(Icons.link_off),
              onPressed: busy
                  ? null
                  : () => _run('移除仓库', (_) async {
                      if (await _confirm(
                        '移除仓库',
                        const Text('移除订阅不会卸载适配器，且将停止此仓库的自动更新。'),
                        '移除',
                      )) {
                        await _manager.setRepository(repo, add: false);
                        await _reload();
                      }
                    }),
            ),
          ),
      ],
    );
  }
}
