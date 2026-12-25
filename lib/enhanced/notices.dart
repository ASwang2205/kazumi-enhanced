import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Load notices only when the user opens Flutter’s license browser.
void registerEnhancedNotices() {
  LicenseRegistry.addLicense(() async* {
    const entries = {
      'Kazumi Enhanced / Kazumi': 'LICENSE',
      'Anime4K': 'assets/shaders/LICENSE',
      'libtorrent4j': 'docs/enhanced/licenses/libtorrent4j-MIT.txt',
      'libtorrent': 'docs/enhanced/licenses/libtorrent-BSD-3-Clause.txt',
      'Boost': 'docs/enhanced/licenses/Boost-BSL-1.0.txt',
      'OpenSSL': 'docs/enhanced/licenses/OpenSSL-Apache-2.0.txt',
      'libdatachannel': 'docs/enhanced/licenses/libdatachannel-MPL-2.0.txt',
      'libjuice': 'docs/enhanced/licenses/libjuice-MPL-2.0.txt',
      'libSRTP': 'docs/enhanced/licenses/libSRTP-BSD-3-Clause.txt',
      'nlohmann/json': 'docs/enhanced/licenses/nlohmann-json-MIT.txt',
      'plog': 'docs/enhanced/licenses/plog-MIT.txt',
      'usrsctp': 'docs/enhanced/licenses/usrsctp-BSD-3-Clause.txt',
      'Flutter SDK': 'docs/enhanced/licenses/flutter-BSD-3-Clause.txt',
    };
    for (final entry in entries.entries) {
      yield LicenseEntryWithLineBreaks([
        entry.key,
      ], await rootBundle.loadString(entry.value));
    }
    yield const LicenseEntryWithLineBreaks(
      ['Kazumi Enhanced · source notices'],
      'Kazumi Enhanced: independent GPL-3.0 fork, modified 2026-12-25.\n'
      'Source: https://github.com/ASwang2205/kazumi-enhanced\n'
      'Kazumi: https://github.com/Predidit/Kazumi/tree/2378aa6104338b9a68ff518732d08178467eb6ca\n'
      'libtorrent4j: https://github.com/aldenml/libtorrent4j/tree/v2.1.0-39\n'
      'MPL source: https://github.com/paullouisageneau/libdatachannel/tree/a4d3211da33bc1114ae50d2dd12f4186b67aaba4\n'
      'https://github.com/paullouisageneau/libjuice/tree/5948a4162d37bc213d6051b67ee2876ccc5a99a6',
    );
  });
}
