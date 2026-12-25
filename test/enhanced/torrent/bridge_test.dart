import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/enhanced/torrent/torrent_engine.dart';
import 'package:sqflite_common/sqlite_api.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;

const _method = MethodChannel('com.example.kazumi/enhanced/torrent/methods');
const _episode = EpisodeKey(seriesId: '42', episodeIndex: '00');

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  ffi.sqfliteFfiInit();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late EnhancedStore db;
  late TorrentEngine engine;
  late List<String> calls;
  late Object? Function(String name, Map<dynamic, dynamic> args) reply;
  late bool stale;
  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    db = EnhancedStore(
      factory: ffi.databaseFactoryFfi,
      path: inMemoryDatabasePath,
    );
    engine = TorrentEngine.forTesting(db);
    calls = [];
    stale = false;
    String? session;
    final seen = <String>{};
    messenger.setMockMethodCallHandler(_method, (call) async {
      calls.add(call.method);
      final data = call.arguments as Map<dynamic, dynamic>;
      expect(data['version'], 1);
      session ??= data['sessionId'] as String;
      expect(data['sessionId'], session);
      expect(seen.add(data['requestId'] as String), isTrue);
      return {
        'version': 1,
        'sessionId': stale ? 'previous' : session,
        'requestId': data['requestId'],
        'data': reply(call.method, data),
      };
    });
  });
  tearDown(() async {
    messenger.setMockMethodCallHandler(_method, null);
    debugDefaultTargetPlatformOverride = null;
    await db.close();
  });
  test(
    'metered network blocks metadata before starting the foreground service',
    () async {
      reply = (_, _) => throw PlatformException(code: 'METERED_NETWORK');
      await expectLater(
        engine.preview('magnet:?xt=placeholder'),
        throwsA(
          isA<TorrentFailure>().having(
            (e) => e.code,
            'code',
            'METERED_NETWORK',
          ),
        ),
      );
      expect(calls, ['checkMetadataNetwork']);
    },
  );
  test(
    'invalid selections never start a service; reject responses to an old session',
    () async {
      reply = (_, _) => null;
      for (final files in [
        <int>{},
        {-1},
        {0, 1},
      ]) {
        await expectLater(
          engine.create(previewId: 't', files: files, episodeKey: _episode),
          throwsA(isA<TorrentFailure>()),
        );
      }
      expect(calls, isEmpty);
      stale = true;
      await expectLater(
        engine.refresh(),
        throwsA(
          isA<TorrentFailure>().having(
            (e) => e.code,
            'code',
            'UNSUPPORTED_VERSION',
          ),
        ),
      );
      expect(engine.state.value.ready, isFalse);
    },
  );
  test(
    'preserves episode 00, selects the requested file and requires confirmation',
    () async {
      reply = (name, args) {
        if (name == 'inspect')
          return {
            'name': 'batch',
            'files': [
              {'index': 7, 'name': 'video.mkv', 'length': 4294967302},
            ],
          };
        if (name == 'select') {
          expect(args['files'], [7]);
          return {
            'id': 't',
            'record': {'episode': args['episode']},
            'state': 'checking',
            'total': 4294967302,
            'downloaded': 4294967302,
          };
        }
        return null;
      };
      final meta = await engine.inspect(Uint8List(1));
      expect(meta.files.single.length, 4294967302);
      expect(calls, ['inspect']);
      final view = await engine.create(
        previewId: 't',
        files: {7},
        episodeKey: _episode,
      );
      expect(calls, ['inspect', 'beginTransfers', 'select']);
      expect(view.episodeKey, _episode);
      expect(view.complete, isFalse);
    },
  );
  test(
    'rejects a non-loopback lease and releases a valid lease exactly once',
    () async {
      var uri = 'http://example.invalid:8080/placeholder';
      reply = (name, args) => name == 'prepare'
          ? {
              'leaseId': 'current',
              'uri': uri,
              'fileIndex': 7,
              'title': 'clip',
              'complete': false,
            }
          : null;
      await expectLater(
        engine.prepare('t', fileIndex: 7),
        throwsA(isA<TorrentFailure>()),
      );
      uri = 'http://127.0.0.1:12345/placeholder';
      final playable = await engine.prepare('t', fileIndex: 7);
      await playable.release!();
      await playable.release!();
      expect(calls, ['prepare', 'release', 'prepare', 'release']);
    },
  );
  test(
    'cache cleanup requires unpinned verified siblings and forgets the whole task',
    () async {
      const first = Asset(
        id: 'bt:t:7',
        taskId: 't',
        title: 'clip',
        uri: 'file:///clip.mkv',
        external: false,
      );
      final second = first.copyWith(id: 'bt:t:8');
      await db.put('Asset', first.id, first.toJson());
      await db.put('Asset', second.id, second.copyWith(pinned: true).toJson());
      expect(await engine.removeCachedAsset(first), isFalse);
      await db.put(
        'Asset',
        second.id,
        second.copyWith(available: false).toJson(),
      );
      expect(await engine.removeCachedAsset(first), isFalse);
      expect(calls, isEmpty);
      await db.put('Asset', second.id, second.toJson());
      reply = (name, args) {
        expect(name, 'remove');
        expect(args['cacheOnly'], isTrue);
        expect(args['fileIndex'], 7);
        return true;
      };
      expect(await engine.removeCachedAsset(first), isTrue);
      expect(await db.all('Asset'), isEmpty);
      expect(await engine.removeCachedAsset(first), isFalse);
      expect(calls, ['remove']);
    },
  );
  test(
    'verified snapshots preserve manual binding and protect pinned or external assets',
    () async {
      const manual = EpisodeKey(
        seriesId: '42',
        episodeIndex: '12.5',
        episodeType: 'SP',
      );
      const id = 'bt:t:7';
      final asset = Asset(
        id: id,
        taskId: 't',
        title: 'clip',
        uri: 'file:///private/video.mkv',
        external: false,
        episodeKey: manual,
      );
      await db.put('Asset', id, {...asset.toJson(), 'manualBinding': true});
      final verified = <Map<String, Object?>>[
        {
          'taskId': 't',
          'fileIndex': 7,
          'title': 'video.mkv',
          'length': 123,
          'uri': asset.uri,
          'pinned': true,
          'record': {'episode': jsonEncode(_episode.toJson())},
        },
      ];
      reply = (name, args) => name == 'assets' ? verified : null;
      final notification = engine.assetUpdates.first;
      await engine.refreshAssets();
      await notification.timeout(const Duration(seconds: 2));
      final indexed = Asset.fromJson((await db.get('Asset', id))!);
      expect(indexed.episodeKey, manual);
      expect(indexed.pinned, isTrue);
      expect(await engine.removeCachedAsset(asset), isFalse);
      expect(
        await engine.removeCachedAsset(asset.copyWith(external: true)),
        isFalse,
      );
      await expectLater(engine.delete('t'), throwsA(isA<TorrentFailure>()));
      expect(calls, ['assets']);
      verified.clear();
      await engine.refreshAssets();
      final missing = Asset.fromJson((await db.get('Asset', id))!);
      expect(missing.available, isFalse);
      expect(missing.pinned, isTrue);
      expect(missing.episodeKey, manual);
    },
  );
}
