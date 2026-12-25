import 'dart:convert';
import 'dart:io';

// Offline PATH/URL-free inventory of the exact Flutter pub resolution.
Future<void> main(List<String> args) async {
  final strict = args.contains('--strict');
  final paths = args.where((arg) => arg != '--strict').toList();
  if (paths.length > 1 || paths.any((arg) => arg.startsWith('-'))) {
    stderr.writeln(
      'Usage: dart tool/licenses/inventory.dart [--strict] [output.json]',
    );
    exitCode = 64;
    return;
  }
  try {
    final lock = File('pubspec.lock');
    final packageConfig = File('.dart_tool/package_config.json');
    if (!lock.existsSync() || !packageConfig.existsSync()) {
      throw const FormatException(
        'Run from the project root after flutter pub get.',
      );
    }
    final locked = _readLock(await lock.readAsLines());
    final configuration =
        jsonDecode(await packageConfig.readAsString()) as Map<String, dynamic>;
    final local = {
      for (final row in configuration['packages'] as List)
        row['name'] as String: row['rootUri'] as String,
    };
    final inventory = <Map<String, Object?>>[];
    for (final name in locked.keys.toList()..sort()) {
      final metadata = locked[name]!;
      final root = local[name];
      final files = <String>[];
      String? issue;
      if (root == null) {
        issue = 'package is missing from package_config.json';
      } else {
        final uri = packageConfig.absolute.uri.resolve(root);
        if (uri.scheme != 'file') {
          issue = 'package root is not a local file URI';
        } else {
          final directory = Directory.fromUri(uri);
          if (!directory.existsSync()) {
            issue = 'resolved package directory is missing';
          } else {
            final actualVersion = await _localVersion(directory);
            if (metadata['source'] != 'sdk' &&
                actualVersion != metadata['version']) {
              issue = 'local package version does not match pubspec.lock';
            }
            final entries = await directory.list(followLinks: false).toList();
            for (final entry in entries) {
              if (entry is! File) continue;
              final basename = entry.uri.pathSegments.last;
              if (_noticeName.hasMatch(basename)) files.add(basename);
            }
            files.sort();
            if (files.isEmpty)
              issue ??= 'no root license or notice file; review upstream';
          }
        }
      }
      inventory.add({
        'name': name,
        ...metadata,
        'localNoticeFiles': files,
        if (issue != null) 'issue': issue,
      });
    }
    final missing = inventory.where((row) => row.containsKey("issue")).length;
    final payload = const JsonEncoder.withIndent("  ").convert({
      'schema': 1,
      'packageCount': inventory.length,
      'reviewCount': missing,
      'packages': inventory,
    });
    if (paths.isEmpty) {
      stdout.writeln(payload);
    } else {
      final output = File(paths.single);
      await output.parent.create(recursive: true);
      await output.writeAsString('$payload\n', flush: true);
      stdout.writeln(
        '${inventory.length} locked packages; $missing need review.',
      );
    }
    if (strict && missing > 0) exitCode = 2;
  } catch (_) {
    stderr.writeln(
      'Could not read Flutter package resolution or write the inventory.',
    );
    exitCode = 1;
  }
}

final _noticeName = RegExp(
  r"^(?:LICEN[CS]E(?:S)?|COPYING|NOTICE(?:S)?|COPYRIGHT|PATENTS|UNLICENSE)(?:[-._].*)?$",
  caseSensitive: false,
);

Future<String?> _localVersion(Directory package) async {
  final pubspec = File.fromUri(package.uri.resolve('pubspec.yaml'));
  if (!pubspec.existsSync()) return null;
  for (final line in await pubspec.readAsLines()) {
    if (line.startsWith("version:"))
      return _scalar(line.substring("version:".length));
  }
  return null;
}

// Read only pub-generated lockfile fields; never echo description paths or URLs.
Map<String, Map<String, String>> _readLock(List<String> lines) {
  final packages = <String, Map<String, String>>{};
  final entry = RegExp(r"^  ([a-z0-9_]+):$");
  final fields = RegExp(r"^    (version|source|dependency):\s*(.*?)\s*$");
  final revision = RegExp(r"^      resolved-ref:\s*(.*?)\s*$");
  Map<String, String>? current;
  var inPackages = false;
  for (final line in lines) {
    if (line == "packages:") {
      inPackages = true;
      continue;
    }
    if (!inPackages || line.isEmpty || line.startsWith("#")) continue;
    if (!line.startsWith(" ")) break;
    final m = entry.firstMatch(line);
    if (m != null) {
      current = packages[m[1]!] = {};
      continue;
    }
    if (current == null) continue;
    final field = fields.firstMatch(line);
    if (field != null) current[field[1]!] = _scalar(field[2]!);
    final ref = revision.firstMatch(line);
    if (ref != null) {
      final value = _scalar(ref[1]!);
      if (RegExp(r"^[0-9a-f]{40,64}$").hasMatch(value))
        current["revision"] = value;
    }
  }
  if (packages.isEmpty ||
      packages.values.any(
        (row) => !row.containsKey("version") || !row.containsKey("source"),
      )) {
    throw const FormatException('Unexpected pubspec.lock format');
  }
  return packages;
}

String _scalar(String raw) {
  final value = raw.split(" #").first.trim();
  if (value.length >= 2 &&
      ((value.startsWith('"') && value.endsWith('"')) ||
          (value.startsWith("'") && value.endsWith("'")))) {
    return value.substring(1, value.length - 1);
  }
  return value;
}
