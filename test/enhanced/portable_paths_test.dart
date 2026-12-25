import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:kazumi/services/platform/msix_path_provider.dart';

void main() {
  test(
    'portable storage uses a stable root distinct from Flutter assets and cache',
    () async {
      final root = await Directory.systemTemp.createTemp('kazumi portable ');
      addTearDown(() => root.delete(recursive: true));
      final provider = EnhancedPortablePaths(
        p.join(root.path, 'kazumi_enhanced.exe'),
      );
      final support = await provider.getApplicationSupportPath();
      final cache = await provider.getApplicationCachePath();
      expect(support, p.join(root.path, 'user-data', 'support'));
      expect(cache, p.join(root.path, 'user-data', 'cache'));
      final file = File(p.join(support, 'hive', 'favorites.hive'));
      await file.create(recursive: true, exclusive: true);
      await file.writeAsString('saved');
      final handle = await file.open(mode: FileMode.append);
      await handle.lock();
      await handle.unlock();
      await handle.close();
      expect(await file.readAsString(), 'saved');
      expect(await provider.getApplicationSupportPath(), support);
    },
  );
}
