import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as path_util;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart' as sqflite;
import 'package:sqflite_common/sqlite_api.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart' as ffi;

const _allTables = {
  'Episode',
  'EpisodeMapping',
  'Release',
  'SourceConfig',
  'TorrentSource',
  'TorrentAdapterPackage',
  'TorrentAdapterTest',
  'Asset',
  'TorrentTask',
  'PlaybackHistory',
  'WatchSession',
  'AppSetting',
};

/// SQLite records use a durable key plus JSON payload; each domain owns its payload schema.
class EnhancedRecords {
  EnhancedRecords._(this._db);
  final DatabaseExecutor _db;
  String _table(String name) {
    if (!_allTables.contains(name)) throw ArgumentError('未知的增强组件数据表');
    return name;
  }

  Future<void> put(String table, String id, Map<String, dynamic> data) async {
    if (id.isEmpty) throw ArgumentError('数据记录未提供标识');
    await _db.insert(_table(table), {
      'id': id,
      'payload': jsonEncode(data),
      'updated_at': DateTime.now().millisecondsSinceEpoch,
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<void> remove(String table, String id) async {
    await _db.delete(_table(table), where: 'id = ?', whereArgs: [id]);
  }

  Future<Map<String, dynamic>?> get(String table, String id) async {
    final rows = await _db.query(
      _table(table),
      columns: ['payload'],
      where: 'id = ?',
      whereArgs: [id],
      limit: 1,
    );
    return rows.isEmpty ? null : _decode(rows.first['payload']);
  }

  Future<List<Map<String, dynamic>>> all(String table) async {
    final rows = await _db.query(
      _table(table),
      columns: ['payload'],
      orderBy: 'id',
    );
    return [for (final row in rows) _decode(row['payload'])];
  }

  Map<String, dynamic> _decode(Object? payload) =>
      jsonDecode(payload as String) as Map<String, dynamic>;
}

class EnhancedStoreException implements Exception {
  const EnhancedStoreException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Private, durable application-support storage, never part of media cache cleanup.
class EnhancedStore {
  EnhancedStore({
    DatabaseFactory? factory,
    String? path,
    this.backupInterval = const Duration(minutes: 1),
  }) : _factory = factory,
       _path = path;
  static final instance = EnhancedStore();
  static const schemaVersion = 2;
  final DatabaseFactory? _factory;
  final String? _path;
  final Duration backupInterval;
  Future<Database>? _opening;
  Database? _database;
  String? _databasePath;
  DateTime? _lastBackup;
  Future<void>? _backupRunning;

  Future<Database> _open() {
    final active = _opening;
    if (active != null) return active;
    return _opening = _initialize().onError((error, stackTrace) {
      _opening = null;
      if (error is EnhancedStoreException) throw error;
      throw const EnhancedStoreException('无法打开增强组件数据库；原始数据已保留');
    });
  }

  Future<Database> _initialize() async {
    final factory = _factory ?? _selectFactory();
    final filename =
        _path ??
        path_util.join(
          (await getApplicationSupportDirectory()).path,
          'enhanced',
          'enhanced.sqlite',
        );
    _databasePath = filename;
    if (filename == inMemoryDatabasePath) {
      return _database = await _openDatabase(factory, filename);
    }
    await File(filename).parent.create(recursive: true);
    if (!await File(filename).exists() &&
        (await File('$filename.backup.json').exists() ||
            await File('$filename.backup-prev.json').exists())) {
      // A process can stop after quarantining the old DB but before publishing
      // the reconstructed file. Do not create an empty database in that gap.
      return _database = await _recover(factory, filename);
    }
    try {
      final db = await _openDatabase(factory, filename);
      _database = db;
      return db;
    } on _CorruptStore {
      return _database = await _recover(factory, filename);
    } on DatabaseException catch (error) {
      // SQLite-owned classifications only. Do not rotate files for permissions,
      // disk full, transient I/O, lock contention, or newer schema errors.
      final msg = error.toString().toLowerCase();
      if (!msg.contains('file is not a database') &&
          !msg.contains('database disk image is malformed') &&
          !msg.contains('sqlite_corrupt') &&
          !msg.contains('sqlite_notadb'))
        rethrow;
      return _database = await _recover(factory, filename);
    }
  }

  DatabaseFactory _selectFactory() {
    if (Platform.isWindows || Platform.isLinux) {
      ffi.sqfliteFfiInit();
      return ffi.databaseFactoryFfi;
    }
    return sqflite.databaseFactory;
  }

  Future<Database> _openDatabase(
    DatabaseFactory factory,
    String filename,
  ) async {
    final db = await factory.openDatabase(
      filename,
      options: OpenDatabaseOptions(
        version: schemaVersion,
        singleInstance: false,
        onCreate: (db, version) async {
          for (final table in _allTables) {
            await db.execute(
              'CREATE TABLE "$table" (id TEXT NOT NULL PRIMARY KEY, payload TEXT NOT NULL, updated_at INTEGER NOT NULL DEFAULT 0)',
            );
          }
        },
        onUpgrade: (db, oldVersion, newVersion) async {
          // sqflite executes onUpgrade and the version write in one transaction.
          if (oldVersion < 2) {
            for (final table in _allTables) {
              await db.execute(
                'CREATE TABLE IF NOT EXISTS "$table" (id TEXT NOT NULL PRIMARY KEY, payload TEXT NOT NULL)',
              );
              await db.execute(
                'ALTER TABLE "$table" ADD COLUMN updated_at INTEGER NOT NULL DEFAULT 0',
              );
            }
          }
        },
        onDowngrade: (db, from, to) async {
          throw const EnhancedStoreException('增强组件数据库来自较新版本，请升级应用，原始数据未更改');
        },
      ),
    );
    try {
      final check = await db.rawQuery('PRAGMA quick_check');
      if (check.length != 1 || check.single.values.single != 'ok')
        throw const _CorruptStore();
      return db;
    } catch (_) {
      await db.close();
      rethrow;
    }
  }

  Future<void> put(String table, String id, Map<String, dynamic> data) =>
      transaction((tx) => tx.put(table, id, data));
  Future<void> remove(String table, String id) =>
      transaction((tx) => tx.remove(table, id));
  Future<Map<String, dynamic>?> get(String table, String id) async =>
      EnhancedRecords._(await _open()).get(table, id);
  Future<List<Map<String, dynamic>>> all(String table) async =>
      EnhancedRecords._(await _open()).all(table);
  Future<T> transaction<T>(
    Future<T> Function(EnhancedRecords records) body,
  ) async {
    final db = await _open();
    final result = await db.transaction(
      (transaction) => body(EnhancedRecords._(transaction)),
    );
    final filename = _databasePath;
    final last = _lastBackup;
    if (filename != null &&
        filename != inMemoryDatabasePath &&
        (last == null || DateTime.now().difference(last) >= backupInterval)) {
      try {
        await _takeBackup(db, filename);
      } catch (_) {
        // DB transaction has already been committed. Explicit backup() surfaces failure.
      }
    }
    return result;
  }

  Future<void> backup() async {
    final db = await _open();
    final filename = _databasePath!;
    if (filename == inMemoryDatabasePath) return;
    try {
      await _takeBackup(db, filename);
    } catch (_) {
      throw const EnhancedStoreException('增强组件数据备份失败，数据库未更改');
    }
  }

  Future<void> _takeBackup(Database db, String filename) {
    final active = _backupRunning;
    if (active != null) return active;
    return _backupRunning = _writeBackup(
      db,
      filename,
    ).whenComplete(() => _backupRunning = null);
  }

  Future<void> _writeBackup(Database db, String filename) async {
    final rows = await db.transaction(
      (tx) async => {
        for (final table in _allTables)
          table: await tx.query(
            table,
            columns: ['id', 'payload'],
            orderBy: 'id',
          ),
      },
    );
    final primary = File('$filename.backup.json');
    final previous = File('$filename.backup-prev.json');
    final staging = File('$filename.backup.tmp');
    await staging.writeAsString(
      jsonEncode({'schema': schemaVersion, 'tables': rows}),
      flush: true,
    );
    if (await primary.exists()) await primary.rename(previous.path);
    await staging.rename(primary.path);
    _lastBackup = DateTime.now();
  }

  Future<Database> _recover(DatabaseFactory factory, String filename) async {
    final tables = await _readBackup(filename);
    if (tables == null) {
      throw const EnhancedStoreException('增强组件数据库损坏且无有效备份；原始数据已保留');
    }
    // Rebuild in a separate SQLite database; only move the active files once
    // the transaction has fully validated and inserted all records.
    final staging =
        '$filename.restore-${DateTime.now().microsecondsSinceEpoch}';
    final recovered = await _openDatabase(factory, staging);
    try {
      await recovered.transaction((tx) async {
        final records = EnhancedRecords._(tx);
        for (final entry in tables.entries) {
          for (final row in entry.value.entries) {
            await records.put(entry.key, row.key, row.value);
          }
        }
      });
    } finally {
      await recovered.close();
    }
    final quarantine =
        '$filename.corrupt-${DateTime.now().microsecondsSinceEpoch}';
    final moved = <String>[];
    try {
      for (final suffix in ['', '-wal', '-shm', '-journal']) {
        final file = File('$filename$suffix');
        if (await file.exists()) {
          await file.rename('$quarantine$suffix');
          moved.add(suffix);
        }
      }
      await File(staging).rename(filename);
    } catch (_) {
      for (final suffix in moved.reversed) {
        if (!await File('$filename$suffix').exists())
          await File('$quarantine$suffix').rename('$filename$suffix');
      }
      rethrow;
    }
    return _openDatabase(factory, filename);
  }

  Future<Map<String, Map<String, Map<String, dynamic>>>?> _readBackup(
    String filename,
  ) async {
    for (final suffix in ['.backup.json', '.backup-prev.json']) {
      try {
        final decoded =
            jsonDecode(await File('$filename$suffix').readAsString())
                as Map<String, dynamic>;
        final version = decoded['schema'];
        if (version is! int || version < 1 || version > schemaVersion) continue;
        final input = decoded['tables'] as Map<String, dynamic>;
        if (input.isEmpty) continue;
        if (version == schemaVersion &&
            !input.keys.toSet().containsAll(_allTables))
          continue;
        final tables = <String, Map<String, Map<String, dynamic>>>{};
        for (final entry in input.entries) {
          if (!_allTables.contains(entry.key))
            throw const FormatException('backup table');
          final entries = <String, Map<String, dynamic>>{};
          for (final row in entry.value as List) {
            final id = row['id'] as String;
            if (id.isEmpty || entries.containsKey(id)) throw const FormatException('backup ID');
            entries[id] = jsonDecode(row['payload'] as String) as Map<String, dynamic>;
          }
          tables[entry.key] = entries;
        }
        return tables;
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  Future<void> close() async {
    final opening = _opening;
    if (opening == null) return;
    await opening;
    await _backupRunning;
    await _database?.close();
    _database = null;
    _opening = null;
    _lastBackup = null;
  }
}

class _CorruptStore implements Exception {
  const _CorruptStore();
}
