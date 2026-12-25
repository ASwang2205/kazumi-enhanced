import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:path/path.dart' as path_util;
import 'package:sqflite_common/sqlite_api.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;

void main() {
  ffi.sqfliteFfiInit();
  late Directory directory;
  late String filename;
  late EnhancedStore store;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp("kazumi-storage-test-");
    filename = path_util.join(directory.path, "enhanced.sqlite");
    store = EnhancedStore(factory: ffi.databaseFactoryFfi, path: filename);
  });
  tearDown(() async {
    await store.close();
    await directory.delete(recursive: true);
  });

  test(
    'rolls back an interrupted transaction and retains last commit after reopen',
    () async {
      await store.put("AppSetting", "confirmed", {"value": 1});
      await expectLater(
        store.transaction((tx) async {
          await tx.put("AppSetting", "confirmed", {"value": 2});
          await tx.put("PlaybackHistory", "test", {"positionMs": 5});
          throw StateError("interrupted transaction");
        }),
        throwsStateError,
      );
      await store.close();
      expect(await store.get("AppSetting", "confirmed"), {"value": 1});
      expect(await store.get("PlaybackHistory", "test"), isNull);
    },
  );

  test('migrates v1 and preserves special labels and raw records', () async {
    final db = await ffi.databaseFactoryFfi.openDatabase(
      filename,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, _) async {
          await db.execute(
            "CREATE TABLE Episode (id TEXT NOT NULL PRIMARY KEY, payload TEXT NOT NULL)",
          );
          await db.insert("Episode", {
            "id": "existing",
            "payload": '{"episodeIndex":"00"}',
          });
        },
      ),
    );
    await db.close();
    expect(await store.get("Episode", "existing"), {"episodeIndex": "00"});
    final canonical = EpisodeKey(seriesId: "42", episodeIndex: "0");
    const resolver = EpisodeResolver();
    expect(
      await resolver.mappedEpisode("test", "item", "00", store: store),
      isNull,
    );
    await resolver.confirmMapping(
      EpisodeMapping(
        sourceId: "test",
        sourceItemId: "item",
        sourceLabel: "00",
        episodeKey: canonical,
      ),
      store: store,
    );
    expect(
      await resolver.mappedEpisode("test", "item", "00", store: store),
      canonical,
    );
    expect(
      await resolver.mappedEpisode("test", "item", "0", store: store),
      isNull,
    );
  });

  test('recovers a corrupt DB from a verified alternate backup', () async {
    await store.put("AppSetting", "preference", {"value": "verified"});
    await store.backup();
    await store.close();
    await File("$filename.backup.json").writeAsString("truncated backup");
    await File(
      filename,
    ).writeAsString("corrupt staged sqlite data", flush: true);
    expect(await store.get("AppSetting", "preference"), {"value": "verified"});
    expect(
      await directory.list().any((entry) => entry.path.contains(".corrupt-")),
      isTrue,
    );
  });

  test('preserves corrupt bytes if no backup exists', () async {
    const original = "unrecoverable private data";
    await File(filename).writeAsString(original);
    await expectLater(
      store.all("AppSetting"),
      throwsA(isA<EnhancedStoreException>()),
    );
    expect(await File(filename).readAsString(), original);
  });

  test('does not overwrite a database from a future app version', () async {
    final factory = ffi.databaseFactoryFfi;
    final db = await factory.openDatabase(
      filename,
      options: OpenDatabaseOptions(
        version: 999,
        onCreate: (db, _) => db.execute("CREATE TABLE future (id TEXT)"),
      ),
    );
    await db.close();
    await expectLater(
      store.all("AppSetting"),
      throwsA(isA<EnhancedStoreException>()),
    );
    final read = await factory.openDatabase(
      filename,
      options: OpenDatabaseOptions(readOnly: true),
    );
    try {
      expect(await read.getVersion(), 999);
    } finally {
      await read.close();
    }
  });
}
