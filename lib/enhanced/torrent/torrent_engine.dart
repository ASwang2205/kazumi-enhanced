import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:kazumi/enhanced/core.dart';

class TorrentFailure implements Exception {
  const TorrentFailure(this.code);
  final String code;

  String get message => switch (code) {
    'BT_DISABLED' => '请先启用 BT 功能。',
    'OFFLINE' => '没有可用网络。连接网络后可重试。',
    'FOREGROUND_REQUIRED' || 'BACKGROUND_RESTRICTED' => '系统未允许后台传输。请在下载页恢复任务。',
    'METERED_NETWORK' => '当前网络按流量计费，BT 已暂停。',
    'DAILY_LIMIT' => '已达到今日 BT 数据用量上限。',
    'NO_SPACE' || 'STORAGE_FULL' || 'DISK_FULL' => '可用存储空间不足，请释放空间后重试。',
    'STORAGE_FAILED' => '无法读写下载数据或索引。',
    'ENGINE_UNAVAILABLE' || 'UNSUPPORTED' => '当前设备未提供 BT 引擎。',
    'PREVIEW_EXPIRED' || 'METADATA_TIMEOUT' => '没有及时收到种子元数据，请稍后重试或使用种子文件。',
    'INVALID_METAINFO' || 'INVALID_OR_DUPLICATE_TORRENT' => '种子无效、不兼容或任务已存在。',
    'INVALID_MAGNET' => '无效的磁力链接。',
    'SOURCE_REQUIRED' => '在线种子只能使用已启用适配器的受限连接下载。',
    'FILE_NOT_SELECTED' => '请明确选择一个文件。',
    'RESUME_REQUIRED' => '请先恢复任务后再边下边播。',
    'NOT_VERIFIED' => '文件尚未通过完整性校验。',
    'UPSTREAM_TIMEOUT' || 'NO_PEERS' => '等待已校验的数据块超时，可重试或更换资源。',
    'UPSTREAM_UNAVAILABLE' => '当前无法读取已校验的数据块。',
    'IN_USE' => '文件正在播放，结束播放后再操作。',
    'PINNED' => '这是固定保存的下载，需要再次确认删除。',
    'TASK_NOT_FOUND' => '这项下载任务已不存在。',
    'TOO_MANY_TASKS' || 'TOO_MANY_PLAYBACKS' => '任务或播放会话已达到上限，请先关闭部分任务。',
    'TRANSFER_TIMEOUT' => '操作没有及时完成，请刷新任务列表。',
    _ => 'BT 操作失败，请检查设置后重试。',
  };
  @override
  String toString() => message;
}

Map<String, dynamic> _map(Object? value) =>
    value is Map ? Map<String, dynamic>.from(value) : const {};
List<dynamic> _list(Object? value) => value is List ? value : const [];

class TorrentSettings {
  const TorrentSettings({
    this.enabled = false,
    this.allowMetered = false,
    this.upload = false,
    this.seeding = false,
    this.prefetch = false,
    this.uploadKiB = 64,
    this.downloadKiB = 10240,
    this.maxActive = 2,
    this.dailyMiB = 0,
  });
  final bool enabled, allowMetered, upload, seeding, prefetch;
  final int uploadKiB, downloadKiB, maxActive, dailyMiB;

  factory TorrentSettings.fromWire(Map<String, dynamic> map) => TorrentSettings(
    enabled: map['enabled'] == true,
    allowMetered: map['allowMetered'] == true,
    upload: map['upload'] == true,
    seeding: map['seeding'] == true,
    prefetch: map['prefetch'] == true,
    uploadKiB: map['uploadKiB'] as int? ?? 64,
    downloadKiB: map['downloadKiB'] as int? ?? 10240,
    maxActive: map['maxActive'] as int? ?? 2,
    dailyMiB: map['dailyMiB'] as int? ?? 0,
  );

  Map<String, Object> toWire() => {
    'enabled': enabled,
    'allowMetered': allowMetered,
    'upload': upload,
    'seeding': seeding,
    'prefetch': prefetch,
    'uploadKiB': uploadKiB,
    'downloadKiB': downloadKiB,
    'maxActive': maxActive,
    'dailyMiB': dailyMiB,
  };
}

class TorrentFileEntry {
  const TorrentFileEntry({
    required this.index,
    required this.name,
    required this.length,
  });
  final int index, length;
  final String name;
  bool get playable =>
      RegExp(
        r'\.(mp4|m4v|mkv|webm|mov|avi|ts|m2ts|mpeg|mpg|ogv|flv|wmv|rmvb|3gp|mp3|flac|ogg|wav|m4a|opus|aac)$',
        caseSensitive: false,
      ).hasMatch(name) &&
      length > 0;
  factory TorrentFileEntry.fromWire(Map<String, dynamic> data) =>
      TorrentFileEntry(
        index: data['index'] as int,
        name: data['name'] as String,
        length: data['length'] as int,
      );
}

class TorrentMetadataView {
  const TorrentMetadataView({required this.name, required this.files});
  final String name;
  final List<TorrentFileEntry> files;
  factory TorrentMetadataView.fromWire(Map<String, dynamic> data) =>
      TorrentMetadataView(
        name: data['name'] as String? ?? '未知种子',
        files: List.unmodifiable(
          _list(
            data['files'],
          ).map((item) => TorrentFileEntry.fromWire(_map(item))),
        ),
      );
}

EpisodeKey? _recordEpisode(Map<String, dynamic> record) {
  final stored = record['episode'];
  if (stored is! String || stored.isEmpty) return null;
  try {
    return EpisodeKey.fromJson(_map(jsonDecode(stored)));
  } catch (_) {
    return null;
  }
}

class TorrentTaskView {
  const TorrentTaskView({
    required this.id,
    required this.state,
    this.metadata,
    this.seriesId,
    this.episodeKey,
    this.error,
    this.createdAt = 0,
    this.downloaded = 0,
    this.total = 0,
    this.uploaded = 0,
    this.downRate = 0,
    this.upRate = 0,
    this.pinned = false,
    this.inUse = false,
  });
  final String id, state;
  final String? seriesId, error;
  final EpisodeKey? episodeKey;
  final TorrentMetadataView? metadata;
  final int createdAt, downloaded, total, uploaded, downRate, upRate;
  final bool pinned, inUse;
  bool get complete => state == 'complete';
  double? get progress =>
      total > 0 ? (downloaded / total).clamp(0.0, 1.0) : null;
  List<TorrentFileEntry> get files => metadata?.files ?? const [];
  factory TorrentTaskView.fromWire(Map<String, dynamic> data) {
    final record = _map(data['record']);
    return TorrentTaskView(
      id: data['id'] as String,
      state: data['state'] as String,
      metadata: data['metadata'] == null
          ? null
          : TorrentMetadataView.fromWire(_map(data['metadata'])),
      seriesId: record['seriesId'] as String?,
      episodeKey: _recordEpisode(record),
      error: data['error'] as String?,
      createdAt: record['createdAt'] as int? ?? 0,
      downloaded: data['downloaded'] as int? ?? 0,
      total: data['total'] as int? ?? 0,
      uploaded: data['uploaded'] as int? ?? 0,
      downRate: data['downRate'] as int? ?? 0,
      upRate: data['upRate'] as int? ?? 0,
      pinned: data['pinned'] == true,
      inUse: data['inUse'] == true,
    );
  }
}

class TorrentState {
  const TorrentState({
    this.settings = const TorrentSettings(),
    this.tasks = const [],
    this.status,
    this.engineError,
    this.dailyBytes = 0,
    this.ready = false,
  });
  final TorrentSettings settings;
  final List<TorrentTaskView> tasks;
  final String? status, engineError;
  final int dailyBytes;
  final bool ready;
  factory TorrentState.fromWire(Map<String, dynamic> data) => TorrentState(
    settings: TorrentSettings.fromWire(_map(data['settings'])),
    status: data['status'] as String?,
    engineError: data['engineError'] as String?,
    dailyBytes: data['dailyBytes'] as int? ?? 0,
    ready: true,
    tasks: List.unmodifiable(
      _list(data['tasks']).map((item) => TorrentTaskView.fromWire(_map(item))),
    ),
  );
}

class TorrentEngine {
  TorrentEngine._() : _assetStore = EnhancedStore.instance;

  @visibleForTesting
  TorrentEngine.forTesting(EnhancedStore store) : _assetStore = store;
  static final instance = TorrentEngine._();
  static const _version = 1;
  static const _prefix = 'com.example.kazumi/enhanced/torrent';
  static const _methods = MethodChannel('$_prefix/methods');
  static const _events = EventChannel('$_prefix/events');
  final _state = ValueNotifier<TorrentState>(const TorrentState());
  final _readErrors = <String, String>{};
  final EnhancedStore _assetStore;
  final _assetChanges = StreamController<void>.broadcast();
  Stream<void> get assetUpdates => _assetChanges.stream;
  static final _random = Random.secure();
  static String _newId() => List.generate(
    16,
    (_) => _random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
  final _session = _newId();
  StreamSubscription<dynamic>? _subscription;
  int _eventSeq = 0;
  String? _assetFingerprint;
  Future<void> _assetQueue = Future<void>.value();

  static bool get supported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
  ValueListenable<TorrentState> get state => _state;
  String? readError(String taskId) => _readErrors[taskId];

  Future<Object?> _call(
    String method, [
    Map<String, Object?> arguments = const {},
    String? requestId,
  ]) async {
    if (!supported) throw const TorrentFailure('UNSUPPORTED');
    final request = requestId ?? _newId();
    try {
      final raw = await _methods
          .invokeMethod<Object?>(method, {
            ...arguments,
            'version': _version,
            'requestId': request,
            'sessionId': _session,
          })
          .timeout(const Duration(seconds: 30));
      final value = _map(raw);
      if (value['version'] != _version ||
          value['requestId'] != request ||
          value['sessionId'] != _session) {
        throw const TorrentFailure('UNSUPPORTED_VERSION');
      }
      return value['data'];
    } on PlatformException catch (error) {
      throw TorrentFailure(error.code);
    } on MissingPluginException {
      throw const TorrentFailure('ENGINE_UNAVAILABLE');
    } on TimeoutException {
      if (method == 'preview')
        unawaited(
          _call('cancelRequest', {
            'targetRequestId': request,
          }).then<void>((_) {}, onError: (Object _, StackTrace __) {}),
        );
      throw const TorrentFailure('TRANSFER_TIMEOUT');
    }
  }

  Future<void> initialize() async {
    if (!supported) return;
    _subscription ??= _events
        .receiveBroadcastStream({'version': _version, 'sessionId': _session})
        .listen(_onEvent, onError: (Object _) {});
    try {
      await refresh();
    } catch (_) {
      /* Original playback is independent of BT. */
    }
  }

  void _onEvent(Object? raw) {
    try {
      final value = _map(raw);
      final sequence = value['seq'];
      if (value['version'] != _version ||
          value['sessionId'] != _session ||
          sequence is! int ||
          sequence <= _eventSeq)
        return;
      _eventSeq = sequence;
      final data = _map(value['data']);
      if (value['type'] == 'snapshot') {
        _publish(TorrentState.fromWire(data));
      } else if (value['type'] == 'readFailure' &&
          data['id'] is String &&
          data['code'] is String) {
        _readErrors[data['id'] as String] = data['code'] as String;
      }
    } catch (_) {
      /* Ignore an invalid snapshot. */
    }
  }

  void _publish(TorrentState next) {
    _state.value = next;
    if (next.engineError != null) return;
    final fingerprint = next.tasks
        .map((task) => '${task.id}:${task.state}:${task.pinned}')
        .join(';');
    if (_assetFingerprint != fingerprint) {
      _assetFingerprint = fingerprint;
      unawaited(
        refreshAssets().catchError((Object _) {
          _assetFingerprint = null;
        }),
      );
    }
  }

  Future<void> refresh() async {
    final prior = _eventSeq;
    final next = TorrentState.fromWire(_map(await _call('state')));
    if (_eventSeq == prior) _publish(next);
  }

  Future<void> setSettings(TorrentSettings settings) async {
    await _call('settings', settings.toWire());
    await refresh();
  }

  Future<void> requestNotifications() async {
    await _call('requestNotifications');
  }

  Future<void> beginTransfers() async {
    await _call('beginTransfers');
  }

  /// Check Android network policy before any remote torrent metadata request.
  Future<void> checkMetadataNetwork() async {
    await _call('checkMetadataNetwork');
  }

  Future<TorrentMetadataView> inspect(Uint8List bytes) async =>
      TorrentMetadataView.fromWire(
        _map(await _call('inspect', {'bytes': bytes})),
      );

  Future<TorrentTaskView> preview(String magnet) async {
    await checkMetadataNetwork();
    await beginTransfers();
    return TorrentTaskView.fromWire(
      _map(await _call('preview', {'magnet': magnet})),
    );
  }

  Future<TorrentTaskView> previewState(String id) async =>
      TorrentTaskView.fromWire(_map(await _call('previewState', {'id': id})));

  Future<void> cancelPreview(String id) async {
    await _call('cancelPreview', {'id': id});
  }

  Future<TorrentTaskView> create({
    Uint8List? bytes,
    String? previewId,
    required Set<int> files,
    String? seriesId,
    EpisodeKey? episodeKey,
  }) async {
    if ((bytes == null) == (previewId == null) ||
        files.isEmpty ||
        files.length > 128 ||
        files.any((index) => index < 0 || index > 1000000) ||
        (episodeKey != null && files.length != 1) ||
        (episodeKey != null &&
            seriesId != null &&
            episodeKey.seriesId != seriesId)) {
      throw const TorrentFailure('FILE_NOT_SELECTED');
    }
    await beginTransfers();
    final result = await _call(previewId != null ? 'select' : 'create', {
      if (previewId != null) 'id': previewId,
      if (bytes != null) 'bytes': bytes,
      'files': files.toList(),
      'seriesId': seriesId ?? episodeKey?.seriesId ?? '',
      if (episodeKey != null) 'episode': jsonEncode(episodeKey.toJson()),
    });
    return TorrentTaskView.fromWire(_map(result));
  }

  Future<void> pause(String id) => _change('pause', id);
  Future<void> verify(String id) => _change('verify', id);
  Future<void> resume(String id) async {
    await beginTransfers();
    await _change('resume', id);
  }

  Future<void> save(String id) async {
    final task = _state.value.tasks.where((task) => task.id == id).firstOrNull;
    if (task != null && !task.complete && _state.value.settings.enabled)
      await beginTransfers();
    await _change('pin', id, {'pinned': true});
    await refreshAssets();
  }

  Future<void> _change(
    String command,
    String id, [
    Map<String, Object?> more = const {},
  ]) async {
    await _call(command, {'id': id, ...more});
    await refresh();
  }

  Future<void> delete(String id, {bool confirmedPinned = false}) async {
    await _serializeAssets(() async {
      final rows = await _assetStore.all('Asset');
      if (!confirmedPinned &&
          rows.any((row) => row['taskId'] == id && row['pinned'] == true)) {
        throw const TorrentFailure('PINNED');
      }
      await _call('remove', {'id': id, 'confirmedPinned': confirmedPinned});
      await _forgetTaskAssets(id);
      _readErrors.remove(id);
      _assetChanges.add(null);
    });
    await refresh();
  }

  static String assetId(String taskId, int index) => 'bt:$taskId:$index';

  (String, int) _assetIdentity(Asset asset) {
    final id = asset.taskId;
    final fields = asset.id.split(':');
    final index = fields.length == 3 ? int.tryParse(fields[2]) : null;
    if (asset.external ||
        id == null ||
        index == null ||
        index < 0 ||
        assetId(id, index) != asset.id) {
      throw const TorrentFailure('FILE_NOT_SELECTED');
    }
    return (id, index);
  }

  Future<bool> removeCachedAsset(Asset asset) => _serializeAssets(() async {
    if (asset.pinned || !supported) return false;
    try {
      final (id, index) = _assetIdentity(asset);
      final rows = await _assetStore.all('Asset');
      final siblings = rows.where((row) => row['taskId'] == id).toList();
      if (!siblings.any((row) => row['id'] == asset.id) ||
          siblings.any(
            (row) =>
                row['pinned'] == true ||
                row['external'] != false ||
                row['available'] != true,
          )) {
        return false;
      }
      final removed =
          await _call('remove', {
            'id': id,
            'cacheOnly': true,
            'fileIndex': index,
          }) ==
          true;
      if (removed) {
        await _forgetTaskAssets(id);
        _assetChanges.add(null);
      }
      return removed;
    } on TorrentFailure {
      return false;
    }
  });

  Future<void> _forgetTaskAssets(String id) =>
      _assetStore.transaction((tx) async {
        for (final row in (await tx.all(
          'Asset',
        )).where((row) => row['taskId'] == id)) {
          await tx.remove('Asset', row['id'] as String);
        }
      });

  Future<void> setAssetPinned(Asset asset, bool pinned) async {
    final (id, _) = _assetIdentity(asset);
    await _serializeAssets(() async {
      await _call('pin', {'id': id, 'pinned': pinned});
      await _assetStore.transaction((tx) async {
        for (final row in (await tx.all(
          'Asset',
        )).where((row) => row['taskId'] == id)) {
          await tx.put('Asset', row['id'] as String, {
            ...row,
            'pinned': pinned,
          });
        }
      });
      _assetChanges.add(null);
    });
    await refresh();
  }

  Future<PlaybackSource> prepareAsset(Asset asset) {
    final (id, index) = _assetIdentity(asset);
    return _prepare(id, index, libraryAsset: asset);
  }

  Future<PlaybackSource> prepare(String taskId, {int? fileIndex}) =>
      _prepare(taskId, fileIndex);

  Future<PlaybackSource> _prepare(
    String taskId,
    int? fileIndex, {
    Asset? libraryAsset,
  }) async {
    final result = _map(
      await _call('prepare', {
        'id': taskId,
        if (fileIndex != null) 'fileIndex': fileIndex,
        if (libraryAsset != null) 'completeOnly': true,
      }),
    );
    final lease = result['leaseId'] as String;
    final index = result['fileIndex'] as int;
    final uri = result['uri'] as String;
    final complete = result['complete'] == true;
    final parsed = Uri.tryParse(uri);
    var released = false;
    Future<void> release() async {
      if (released) return;
      released = true;
      try {
        await _call('release', {'leaseId': lease});
      } catch (_) {
        /* Freed when the native client detaches. */
      }
    }

    if (parsed == null ||
        (fileIndex != null && index != fileIndex) ||
        (libraryAsset != null && !complete) ||
        parsed.userInfo.isNotEmpty ||
        parsed.hasFragment ||
        (complete
            ? parsed.scheme != 'file' ||
                  parsed.host.isNotEmpty ||
                  !parsed.hasAbsolutePath
            : parsed.scheme != 'http' ||
                  parsed.host != '127.0.0.1' ||
                  !parsed.hasPort)) {
      await release();
      throw const TorrentFailure('TRANSFER_FAILED');
    }
    _readErrors.remove(taskId);
    final indexed = libraryAsset ?? await _readAsset(assetId(taskId, index));
    return PlaybackSource(
      uri: uri,
      title: indexed?.title ?? result['title'] as String,
      episodeKey: indexed != null
          ? indexed.episodeKey
          : _recordEpisode(_map(result['record'])),
      assetId: assetId(taskId, index),
      taskId: taskId,
      durationMs: indexed?.durationMs,
      release: release,
      save: () => save(taskId),
      reopen: () => _prepare(taskId, index, libraryAsset: libraryAsset),
    );
  }

  Future<Asset?> _readAsset(String id) async {
    try {
      final row = await _assetStore.get('Asset', id);
      return row == null ? null : Asset.fromJson(row);
    } catch (_) {
      return null;
    }
  }

  Future<T> _serializeAssets<T>(Future<T> Function() action) {
    final request = _assetQueue.then((_) => action());
    _assetQueue = request.then<void>(
      (_) {},
      onError: (Object _, StackTrace __) {},
    );
    return request;
  }

  /// Native engine is the only authority for verified completion, never file length.
  Future<void> refreshAssets() async {
    if (!supported) return;
    await _serializeAssets(() async {
      final rawAssets = _list(await _call('assets'));
      if (await _writeVerifiedAssets(rawAssets)) _assetChanges.add(null);
    });
  }

  Future<bool> _writeVerifiedAssets(List<dynamic> rawAssets) =>
      _assetStore.transaction((tx) async {
        var changed = false;
        final previous = {
          for (final row in await tx.all('Asset')) row['id'] as String: row,
        };
        final available = <String>{};
        for (final raw in rawAssets) {
          final data = _map(raw);
          final file = TorrentFileEntry(
            index: data['fileIndex'] as int,
            name: data['title'] as String,
            length: data['length'] as int,
          );
          if (!file.playable) continue;
          final taskId = data['taskId'] as String;
          final id = assetId(taskId, file.index);
          final old = previous[id];
          final oldAsset = old == null ? null : Asset.fromJson(old);
          available.add(id);
          final asset = Asset(
            id: id,
            title: file.name,
            uri: data['uri'] as String,
            sizeBytes: file.length,
            taskId: taskId,
            external: false,
            pinned: data['pinned'] == true,
            episodeKey: old?['manualBinding'] == true
                ? oldAsset?.episodeKey
                : _recordEpisode(_map(data['record'])),
            durationMs: oldAsset?.durationMs,
            sha256: oldAsset?.sha256,
            mediaFingerprint: oldAsset?.mediaFingerprint,
            width: oldAsset?.width,
            height: oldAsset?.height,
            tracks: oldAsset?.tracks ?? const [],
            availableRanges: [
              [0, file.length],
            ],
          );
          final next = {...?old, ...asset.toJson()};
          if (old == null || jsonEncode(old) != jsonEncode(next)) {
            await tx.put('Asset', id, next);
            changed = true;
          }
        }
        for (final entry in previous.entries) {
          final row = entry.value;
          if (row['taskId'] != null &&
              entry.key.startsWith('bt:') &&
              !available.contains(entry.key) &&
              row['available'] != false) {
            await tx.put('Asset', entry.key, {
              ...row,
              'available': false,
              'availableRanges': const [],
            });
            changed = true;
          }
        }
        return changed;
      });
}
