import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/enhanced/library/local_library.dart';

class _Index implements LibraryIndex {
  final rows = <String, Map<String, dynamic>>{};
  @override
  Future<List<Map<String, dynamic>>> readAll() async => rows.values.toList();
  @override
  Future<Map<String, dynamic>?> read(String id) async => rows[id];
  @override
  Future<void> put(String id, Map<String, dynamic> row) async => rows[id] = row;
  @override
  Future<void> remove(String id) async => rows.remove(id);
  @override
  Future<void> update(
    String id,
    Map<String, dynamic> Function(Map<String, dynamic> row) transform,
  ) async => rows[id] = transform(rows[id]!);
}

class _Documents implements LibraryDocuments {
  final documents = <String, LibraryDocument>{};
  final releases = <String>[];
  String? next;
  @override
  bool get canImport => true;
  @override
  Future<LibraryDocument?> pick() async => documents[next];
  @override
  Future<LibraryDocument?> probe(String uri, {required bool hash}) async =>
      documents[uri];
  @override
  Future<List<LibraryDocument?>> statuses(List<String> uris) async =>
      uris.map((uri) => documents[uri]).toList();
  @override
  Future<void> releaseGrant(String uri) async => releases.add(uri);
}

class _Downloads implements LibraryDownloads {
  final updates = StreamController<void>.broadcast();
  @override
  Stream<void> get assetUpdates => updates.stream;
  final removals = <String>[];
  final protected = <String>{};
  @override
  Future<PlaybackSource> prepare(Asset asset) async =>
      PlaybackSource(uri: asset.uri, title: asset.title, assetId: asset.id);
  @override
  Future<bool> removeCache(Asset asset) async {
    removals.add(asset.id);
    return !protected.contains(asset.id);
  }

  @override
  Future<void> setPinned(Asset asset, bool pinned) async {}
}

void main() {
  late _Index index;
  late _Documents documents;
  late _Downloads downloads;
  late LocalLibrary library;
  const first = LibraryDocument(
    uri: 'content://test/document/first',
    title: 'test.mp4',
    sizeBytes: 1024,
    modifiedMs: 100,
    sha256: 'first-checksum',
  );
  const second = LibraryDocument(
    uri: 'content://test/document/second',
    title: 'other.mp4',
    sizeBytes: 2048,
    modifiedMs: 200,
  );

  setUp(() {
    index = _Index();
    documents = _Documents();
    downloads = _Downloads();
    addTearDown(downloads.updates.close);
    library = LocalLibrary(
      index: index,
      documents: documents,
      downloads: downloads,
    );
    documents.documents[first.uri] = first;
    documents.documents[second.uri] = second;
    documents.next = first.uri;
  });

  test(
    'committed background downloads refresh active library observers',
    () async {
      expect(downloads.updates.hasListener, isFalse);
      final refreshed = library.updates.first.then((_) => library.list());
      expect(downloads.updates.hasListener, isTrue);
      const completed = Asset(
        id: 'bt:download:0',
        title: 'video.mp4',
        uri: 'file:///unused',
        taskId: 'download',
        external: false,
      );
      // Bridge writes outside LocalLibrary and only then announces the change.
      await index.put(completed.id, completed.toJson());
      downloads.updates.add(null);
      expect((await refreshed).single.id, completed.id);
      expect(downloads.updates.hasListener, isFalse);
    },
  );

  test(
    'revoked grant is unavailable; new URI preserves id and user binding',
    () async {
      final imported = (await library.importFile())!;
      const key = EpisodeKey(
        seriesId: '1234',
        episodeIndex: '00',
        episodeType: 'special',
      );
      await library.bind(imported.id, key);
      await library.setPinned(imported.id, true);
      documents.documents.remove(first.uri);
      expect((await library.list()).single.available, isFalse);
      await expectLater(
        library.prepare(imported),
        throwsA(isA<LibraryFailure>()),
      );
      documents.next = second.uri;
      final updated = (await library.relocate(imported.id))!;
      expect(updated.id, imported.id);
      expect(updated.episodeKey, key);
      expect(updated.pinned, isTrue);
      expect(updated.sha256, isNull);
      expect(documents.releases, [first.uri]);
      final source = await library.prepare(imported);
      expect(source.uri, second.uri);
      expect(source.episodeKey, key);
      expect(source.assetId, updated.id);
      await source.release!();
    },
  );

  test(
    'grant survives shared-library references and active playback',
    () async {
      final imported = (await library.importFile())!;
      await library.save(imported.copyWith(id: 'second-reference'));
      final playing = await library.prepare(imported);
      await library.forget(imported.id);
      await library.forget('second-reference');
      expect(documents.releases, isEmpty);
      await playing.release!();
      await playing.release!();
      expect(documents.releases, [first.uri]);
    },
  );

  test(
    'cleanup never hands external, pinned or stale rows to download deletion',
    () async {
      final sandbox = await Directory.systemTemp.createTemp(
        'kazumi-library-test-',
      );
      addTearDown(() => sandbox.delete(recursive: true));
      final external = File.fromUri(sandbox.uri.resolve('external.mp4'));
      await external.writeAsBytes([1, 2]);
      documents.documents[external.uri.toString()] = LibraryDocument(
        uri: external.uri.toString(),
      );
      await library.save(
        Asset(id: 'external', title: 'external', uri: external.uri.toString()),
      );
      const cache = Asset(
        id: 'cache',
        title: 'cache',
        uri: 'file:///never-used',
        taskId: 'cache-task',
        external: false,
      );
      await library.save(cache);
      await library.save(
        cache.copyWith(id: 'pinned', taskId: 'pinned-task', pinned: true),
      );
      await library.save(cache.copyWith(id: 'busy', taskId: 'busy-task'));
      await library.save(
        cache.copyWith(id: 'stale', taskId: 'stale-task', available: false),
      );
      await library.save(
        cache.copyWith(
          id: 'forged-external',
          taskId: 'forged-task',
          external: true,
        ),
      );
      downloads.protected.add('busy');
      final result = await library.cleanTemporaryCache();
      expect(downloads.removals, unorderedEquals(['cache', 'busy']));
      expect(result.removed, 1);
      expect(result.retained, 1);
      expect(await library.get('pinned'), isNotNull);
      expect(await library.get('busy'), isNotNull);
      expect(await library.get('cache'), isNull);
      await library.forget('external');
      expect(await external.readAsBytes(), [1, 2]);
    },
  );

  test('a pinned sibling precludes task-level cleanup', () async {
    const cache = Asset(
      id: 'entry',
      title: 'file',
      uri: 'file:///unused',
      taskId: 'shared-task',
      external: false,
    );
    await library.save(cache);
    await library.save(cache.copyWith(id: 'sibling', pinned: true));
    await library.cleanTemporaryCache();
    expect(downloads.removals, isEmpty);
  });

  test(
    'replacement invalidates cached fingerprint before media matching',
    () async {
      final saved = (await library.importFile())!;
      expect((await library.get(saved.id))!.sha256, first.sha256);
      documents.documents[first.uri] = LibraryDocument(
        uri: first.uri,
        sizeBytes: first.sizeBytes,
        modifiedMs: 101,
      );
      expect((await library.get(saved.id))!.sha256, isNull);
    },
  );

  test('download writeback preserves a user-confirmed unlink', () async {
    const key = EpisodeKey(seriesId: '1234', episodeIndex: '12.5');
    const asset = Asset(
      id: 'owned',
      title: 'download',
      uri: 'file:///unused',
      taskId: 'task',
      episodeKey: key,
      external: false,
    );
    await library.save(asset);
    await library.bind(asset.id, null);
    await library.save(asset);
    expect((await library.get(asset.id))!.episodeKey, isNull);
  });
}
