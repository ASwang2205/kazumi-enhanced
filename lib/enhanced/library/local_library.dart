import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/enhanced/torrent/torrent.dart';

/// Raw picker and validation operations. The library never deletes external files.
abstract interface class LibraryDocuments {
  bool get canImport;
  Future<LibraryDocument?> pick();
  Future<LibraryDocument?> probe(String uri, {required bool hash});
  Future<List<LibraryDocument?>> statuses(List<String> uris);
  Future<void> releaseGrant(String uri);
}

class LibraryDocument {
  const LibraryDocument({
    required this.uri,
    this.title,
    this.sizeBytes,
    this.modifiedMs,
    this.durationMs,
    this.width,
    this.height,
    this.sha256,
    this.tracks = const [],
  });

  final String uri;
  final String? title, sha256;
  final int? sizeBytes, modifiedMs, durationMs, width, height;
  final List<Map<String, dynamic>> tracks;

  factory LibraryDocument.fromWire(Map<Object?, Object?> map) =>
      LibraryDocument(
        uri: map['uri'] as String,
        title: map['title'] as String?,
        sizeBytes: (map['sizeBytes'] as num?)?.toInt(),
        modifiedMs: (map['modifiedMs'] as num?)?.toInt(),
        durationMs: (map['durationMs'] as num?)?.toInt(),
        width: (map['width'] as num?)?.toInt(),
        height: (map['height'] as num?)?.toInt(),
        sha256: map['sha256'] as String?,
        tracks:
            (map['tracks'] as List?)
                ?.whereType<Map>()
                .map((track) => Map<String, dynamic>.from(track))
                .toList(growable: false) ??
            const [],
      );
}

abstract interface class LibraryIndex {
  Future<List<Map<String, dynamic>>> readAll();
  Future<Map<String, dynamic>?> read(String id);
  Future<void> put(String id, Map<String, dynamic> row);
  Future<void> remove(String id);
  Future<void> update(
    String id,
    Map<String, dynamic> Function(Map<String, dynamic> row) transform,
  );
}

abstract interface class LibraryDownloads {
  /// Emitted after an Asset index change has committed.
  Stream<void> get assetUpdates;
  Future<PlaybackSource> prepare(Asset asset);
  Future<bool> removeCache(Asset asset);
  Future<void> setPinned(Asset asset, bool pinned);
}

class LibraryFailure implements Exception {
  const LibraryFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

class LibraryCleanup {
  const LibraryCleanup({required this.removed, required this.retained});
  final int removed, retained;
}

class LocalLibrary {
  LocalLibrary({
    required LibraryIndex index,
    required LibraryDocuments documents,
    required LibraryDownloads downloads,
  }) : _index = index,
       _documents = documents,
       _downloads = downloads;

  static final instance = LocalLibrary(
    index: _EnhancedIndex(),
    documents: _PlatformDocuments(),
    downloads: _TorrentDownloads(),
  );

  final LibraryIndex _index;
  final LibraryDocuments _documents;
  final LibraryDownloads _downloads;
  late final StreamController<void> _updates = StreamController<void>.broadcast(
    onListen: () {
      _downloadSubscription = _downloads.assetUpdates.listen(
        (_) => _updates.add(null),
      );
    },
    onCancel: () {
      final subscription = _downloadSubscription;
      _downloadSubscription = null;
      if (subscription != null) unawaited(subscription.cancel());
    },
  );
  StreamSubscription<void>? _downloadSubscription;
  final _openDocuments = <String, int>{};
  Future<void> _pending = Future<void>.value();

  Stream<void> get updates => _updates.stream;
  bool get canImport => _documents.canImport;

  static Future<void> refreshDownloadedAssets() async {
    if (Platform.isAndroid) await TorrentEngine.instance.refreshAssets();
  }

  Future<T> _serial<T>(Future<T> Function() work) {
    final job = _pending.then((_) => work());
    _pending = job.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    return job;
  }

  Future<List<Asset>> list() async {
    final rows = await _index.readAll();
    final assets = rows.map(Asset.fromJson).toList();
    final positions = <int>[];
    for (var i = 0; i < assets.length; i++) {
      if (assets[i].taskId == null) positions.add(i);
    }
    for (var start = 0; start < positions.length; start += 64) {
      final group = positions.skip(start).take(64).toList();
      final uris = group.map((i) => assets[i].uri).toList();
      final statuses = await _documents.statuses(uris);
      for (var j = 0; j < group.length; j++) {
        final i = group[j];
        assets[i] = _revalidate(assets[i], rows[i], statuses[j]);
      }
    }
    assets.sort((a, b) {
      if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
      return a.title.toLowerCase().compareTo(b.title.toLowerCase());
    });
    return assets;
  }

  Future<Asset?> get(String assetId) async {
    final row = await _index.read(assetId);
    if (row == null) return null;
    final asset = Asset.fromJson(row);
    if (asset.taskId != null) return asset;
    final status = (await _documents.statuses([asset.uri])).single;
    return _revalidate(asset, row, status);
  }

  Asset _revalidate(
    Asset asset,
    Map<String, dynamic> row,
    LibraryDocument? status,
  ) {
    if (status == null) {
      return asset.copyWith(
        available: false,
        sha256: null,
        mediaFingerprint: null,
      );
    }
    final changed =
        (asset.sizeBytes != null &&
            status.sizeBytes != null &&
            asset.sizeBytes != status.sizeBytes) ||
        (row['modifiedMs'] != null && status.modifiedMs != row['modifiedMs']);
    return changed
        ? asset.copyWith(
            available: true,
            sizeBytes: status.sizeBytes,
            sha256: null,
            mediaFingerprint: null,
            durationMs: null,
            tracks: const [],
            width: null,
            height: null,
            availableRanges: const [],
          )
        : (status.modifiedMs == null || row['modifiedMs'] == null)
        ? asset.copyWith(available: true, sha256: null, mediaFingerprint: null)
        : asset.copyWith(available: true);
  }

  Future<void> save(Asset asset) => _serial(() async {
    final old = await _index.read(asset.id);
    final previous = old == null ? null : Asset.fromJson(old);
    // Resuming a download must not overwrite a manual binding or unpin a copy.
    final value = previous != null && asset.taskId != null
        ? asset.copyWith(
            episodeKey: old!['manualBinding'] == true
                ? previous.episodeKey
                : asset.episodeKey,
            pinned: previous.pinned || asset.pinned,
          )
        : asset;
    await _put(value, old: old);
  });

  Future<void> _put(
    Asset asset, {
    Map<String, dynamic>? old,
    int? modifiedMs,
    bool replaceModified = false,
  }) async {
    await _index.put(asset.id, {
      ...asset.toJson(),
      'modifiedMs': replaceModified ? modifiedMs : old?['modifiedMs'],
      'manualBinding': old?['manualBinding'] ?? false,
    });
    _updates.add(null);
  }

  Future<Map<String, dynamic>> _requireRow(String id) async {
    return await _index.read(id) ?? (throw const LibraryFailure('媒体已从本地库移除'));
  }

  Future<Asset?> importFile() async {
    final document = await _documents.pick();
    if (document == null) return null;
    return _serial(() async {
      final rows = await _index.readAll();
      for (final row in rows) {
        final previous = Asset.fromJson(row);
        if (previous.taskId == null && previous.uri == document.uri) {
          final asset = _fromDocument(
            document,
            previous.id,
            previous: previous,
          );
          await _put(
            asset,
            old: row,
            modifiedMs: document.modifiedMs,
            replaceModified: true,
          );
          return asset;
        }
      }
      // A new local identity has no path and survives relocation.
      final random = Random.secure();
      final suffix = List.generate(
        16,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      final id = 'local:$suffix';
      final asset = _fromDocument(document, id);
      try {
        await _put(
          asset,
          modifiedMs: document.modifiedMs,
          replaceModified: true,
        );
      } catch (_) {
        await _releaseIfUnused(document.uri);
        rethrow;
      }
      return asset;
    });
  }

  Asset _fromDocument(LibraryDocument doc, String id, {Asset? previous}) =>
      Asset(
        id: id,
        uri: doc.uri,
        title: doc.title?.isNotEmpty == true
            ? doc.title!
            : previous?.title ?? '本地视频',
        episodeKey: previous?.episodeKey,
        pinned: previous?.pinned ?? false,
        sizeBytes: doc.sizeBytes,
        durationMs: doc.durationMs,
        width: doc.width,
        height: doc.height,
        tracks: doc.tracks,
        sha256: doc.sha256,
      );

  Future<Asset?> relocate(String assetId) async {
    final document = await _documents.pick();
    if (document == null) return null;
    return _serial(() async {
      try {
        final row = await _requireRow(assetId);
        final old = Asset.fromJson(row);
        if (!old.external ||
            old.taskId != null ||
            (_openDocuments[old.uri] ?? 0) > 0) {
          throw const LibraryFailure('下载任务或正在播放的媒体不能重新定位');
        }
        final content = _fromDocument(document, old.id, previous: old);
        await _put(
          content,
          old: row,
          modifiedMs: document.modifiedMs,
          replaceModified: true,
        );
        if (old.uri != document.uri) await _releaseIfUnused(old.uri);
        return content;
      } catch (_) {
        await _releaseIfUnused(document.uri);
        rethrow;
      }
    });
  }

  Future<Asset> verify(String assetId) => _serial(() async {
    final row = await _requireRow(assetId);
    final previous = Asset.fromJson(row);
    if (previous.taskId != null || !previous.external) {
      throw const LibraryFailure('请在下载管理中校验下载文件');
    }
    final info = await _documents.probe(previous.uri, hash: true);
    if (info == null) throw const LibraryFailure('无法读取媒体，请重新定位');
    final asset = _fromDocument(info, previous.id, previous: previous);
    await _put(
      asset,
      old: row,
      modifiedMs: info.modifiedMs,
      replaceModified: true,
    );
    return asset;
  });

  Future<void> bind(String assetId, EpisodeKey? key) => _serial(() async {
    await _index.update(
      assetId,
      (row) => {...row, 'episodeKey': key?.toJson(), 'manualBinding': true},
    );
    _updates.add(null);
  });

  Future<void> setPinned(String assetId, bool pinned) async {
    final row = await _requireRow(assetId);
    final asset = Asset.fromJson(row);
    if (asset.taskId != null) {
      // The download engine updates all selected files, including this row.
      // Never hold the library queue across a download call which may write back.
      await _downloads.setPinned(asset, pinned);
      _updates.add(null);
      return;
    }
    await _serial(() async {
      final latest = await _requireRow(assetId);
      await _put(Asset.fromJson(latest).copyWith(pinned: pinned), old: latest);
    });
  }

  /// Forget a database association only. Never invokes native or Dart unlink.
  Future<void> forget(String assetId) => _serial(() async {
    final row = await _index.read(assetId);
    if (row == null) return;
    final asset = Asset.fromJson(row);
    await _index.remove(assetId);
    _updates.add(null);
    if (asset.taskId == null) await _releaseIfUnused(asset.uri);
  });

  Future<void> _releaseIfUnused(String uri) async {
    if (!uri.startsWith('content://') || (_openDocuments[uri] ?? 0) > 0) return;
    final rows = await _index.readAll();
    if (rows.any((row) => row['uri'] == uri)) return;
    try {
      await _documents.releaseGrant(uri);
    } on Exception {
      // The record is already cleared; failure to release never removes the file.
    }
  }

  Future<LibraryCleanup> cleanTemporaryCache() async {
    final tasks = <String, List<Asset>>{};
    for (final asset in (await _index.readAll()).map(Asset.fromJson)) {
      final taskId = asset.taskId;
      if (taskId != null) (tasks[taskId] ??= []).add(asset);
    }
    var removed = 0;
    var retained = 0;
    for (final group in tasks.values) {
      if (group.any(
        (asset) => asset.external || asset.pinned || !asset.available,
      )) {
        continue;
      }
      final asset = group.first;
      try {
        // Re-fetch and check native activity, lease and pin state in the owning engine.
        final current = await get(asset.id);
        if (current != null &&
            !current.external &&
            !current.pinned &&
            current.available &&
            await _downloads.removeCache(current)) {
          await forget(current.id);
          removed++;
        } else {
          retained++;
        }
      } on Exception {
        retained++;
      }
    }
    return LibraryCleanup(removed: removed, retained: retained);
  }

  Future<PlaybackSource> prepare(Asset asset) async {
    final latest = Asset.fromJson(await _requireRow(asset.id));
    if (latest.taskId != null) {
      if (!latest.available || latest.external) {
        throw const LibraryFailure('下载媒体不可用，请在下载管理中校验');
      }
      return _downloads.prepare(latest);
    }
    return _serial(() async {
      final current = await get(latest.id);
      if (current == null || !current.available) {
        throw const LibraryFailure('本地文件不可用，请重新定位或授权');
      }
      final uri = current.uri;
      _openDocuments.update(uri, (count) => count + 1, ifAbsent: () => 1);
      var released = false;
      return PlaybackSource(
        uri: uri,
        title: current.title,
        assetId: current.id,
        episodeKey: current.episodeKey,
        durationMs: current.durationMs,
        save: () => setPinned(current.id, true),
        reopen: () => prepare(current),
        release: () => _serial(() async {
          if (released) return;
          released = true;
          final count = _openDocuments[uri] ?? 0;
          if (count <= 1) {
            _openDocuments.remove(uri);
            await _releaseIfUnused(uri);
          } else {
            _openDocuments[uri] = count - 1;
          }
        }),
      );
    });
  }
}

class _EnhancedIndex implements LibraryIndex {
  static const table = 'Asset';
  EnhancedStore get _store => EnhancedStore.instance;
  @override
  Future<List<Map<String, dynamic>>> readAll() => _store.all(table);
  @override
  Future<Map<String, dynamic>?> read(String id) => _store.get(table, id);
  @override
  Future<void> put(String id, Map<String, dynamic> row) =>
      _store.put(table, id, row);
  @override
  Future<void> remove(String id) => _store.remove(table, id);
  @override
  Future<void> update(
    String id,
    Map<String, dynamic> Function(Map<String, dynamic> row) transform,
  ) => _store.transaction((tx) async {
    final row = await tx.get(table, id);
    if (row == null) throw const LibraryFailure('媒体已从本地库移除');
    await tx.put(table, id, transform(row));
  });
}

class _TorrentDownloads implements LibraryDownloads {
  @override
  Stream<void> get assetUpdates => TorrentEngine.instance.assetUpdates;

  @override
  Future<PlaybackSource> prepare(Asset asset) =>
      TorrentEngine.instance.prepareAsset(asset);
  @override
  Future<bool> removeCache(Asset asset) =>
      TorrentEngine.instance.removeCachedAsset(asset);
  @override
  Future<void> setPinned(Asset asset, bool pinned) =>
      TorrentEngine.instance.setAssetPinned(asset, pinned);
}

class _PlatformDocuments implements LibraryDocuments {
  static const _channel = MethodChannel('com.predidit.kazumi/enhanced/library');
  final _session = List.generate(
    16,
    (_) => Random.secure().nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  int _request = 0;
  static const _extensions = [
    'mp4',
    'mkv',
    'webm',
    'avi',
    'mov',
    'ts',
    'm2ts',
    'mpeg',
    'mpg',
    'm4v',
    'flv',
    'wmv',
    'ogv',
  ];
  @override
  bool get canImport =>
      Platform.isAndroid ||
      Platform.isWindows ||
      Platform.isLinux ||
      Platform.isMacOS;

  @override
  Future<LibraryDocument?> pick() async {
    if (!canImport) throw const LibraryFailure('此平台不支持持久化文件导入');
    if (Platform.isAndroid) {
      final map = await _call<Map<Object?, Object?>>('pick');
      return map == null ? null : LibraryDocument.fromWire(map);
    }
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: _extensions,
    );
    if (result == null) return null;
    final file = result.files.single;
    final path = file.path;
    if (path == null) throw const LibraryFailure('无法读取所选文件');
    final info = await probe(
      Uri.file(path, windows: Platform.isWindows).toString(),
      hash: false,
    );
    if (info == null) throw const LibraryFailure('无法读取所选文件');
    return info;
  }

  static bool _content(String uri) =>
      Platform.isAndroid && Uri.tryParse(uri)?.scheme == 'content';

  @override
  Future<List<LibraryDocument?>> statuses(List<String> uris) async {
    final contentUris = uris.where(_content).toList();
    List<LibraryDocument?> results = const [];
    if (contentUris.isNotEmpty) {
      final values = await _call<List<Object?>>('status', {
        'uris': contentUris,
      });
      if (values == null || values.length != contentUris.length) {
        throw const LibraryFailure('无法检查 Android 文件授权');
      }
      results = values
          .map((value) => value is Map ? LibraryDocument.fromWire(value) : null)
          .toList();
    }
    var index = 0;
    return Future.wait(
      uris.map(
        (uri) async =>
            _content(uri) ? results[index++] : _fileInfo(uri, hash: false),
      ),
    );
  }

  @override
  Future<LibraryDocument?> probe(String uri, {required bool hash}) async {
    if (_content(uri)) {
      final map = await _call<Map<Object?, Object?>>('probe', {
        'uri': uri,
        'hash': hash,
      });
      return map == null ? null : LibraryDocument.fromWire(map);
    }
    return _fileInfo(uri, hash: hash);
  }

  Future<LibraryDocument?> _fileInfo(String value, {required bool hash}) async {
    try {
      final uri = Uri.tryParse(value);
      if (uri == null ||
          uri.scheme != 'file' ||
          uri.host.isNotEmpty ||
          uri.path.isEmpty)
        return null;
      final file = File.fromUri(uri);
      final stat = await file.stat();
      if (stat.type != FileSystemEntityType.file || stat.size <= 0) return null;
      final digest = hash
          ? (await sha256.bind(file.openRead()).single).toString()
          : null;
      if (hash) {
        final current = await file.stat();
        if (current.type != FileSystemEntityType.file ||
            current.size != stat.size ||
            current.modified != stat.modified)
          throw const LibraryFailure('媒体在校验时被修改');
      }
      return LibraryDocument(
        uri: value,
        title: uri.pathSegments.last,
        sizeBytes: stat.size,
        modifiedMs: stat.modified.millisecondsSinceEpoch,
        sha256: digest,
      );
    } on FileSystemException {
      return null;
    } on UnsupportedError {
      return null;
    }
  }

  @override
  Future<void> releaseGrant(String uri) async {
    if (_content(uri)) await _call<void>('releaseGrant', {'uri': uri});
  }

  Future<T?> _call<T>(
    String method, [
    Map<String, Object?> arguments = const {},
  ]) async {
    try {
      final request = '${++_request}';
      final reply = await _channel.invokeMapMethod<Object?, Object?>(method, {
        'version': 1,
        'sessionId': _session,
        'requestId': request,
        ...arguments,
      });
      if (reply == null ||
          reply['version'] != 1 ||
          reply['sessionId'] != _session ||
          reply['requestId'] != request) {
        throw const LibraryFailure('文件选择会话已变更，请重试');
      }
      return reply['data'] as T?;
    } on MissingPluginException {
      throw const LibraryFailure('此版本未接入 Android 文件授权');
    } on PlatformException catch (error) {
      throw LibraryFailure(switch (error.code) {
        'library-grant' => '读取授权已失效，或文件来源不支持持久授权，请重新定位',
        'library-unavailable' => '原文件不可用，请重新定位',
        'library-input' => '请选择可读取的视频文件',
        'library-busy' => '已有文件选择操作在进行',
        'library-timeout' => '文件提供方响应超时，请重试或重新定位',
        'library-version' => 'Android 文件授权接口版本不兼容',
        _ => '文件读取或校验失败',
      });
    }
  }
}
