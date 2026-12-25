import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/services/logging/logger.dart';
import 'package:logger/logger.dart';

void main() {
  test('diagnostics suppress private fields, error values and stack frames', () {
    final printer = KazumiLogPrinter();
    for (final field in [
      'magnet:?xt=urn:btih:private-test',
      'content://test.provider/video/private-test',
      'http://127.0.0.1:6366/private-test',
      'file%3A%2f%2fprivate-test',
      '/storage/emulated/0/my series/private-test',
      r'C:\Library\private-test',
      'Authorization: Bearer private-test',
      'title: private-test',
      'private-test.mkv',
    ]) {
      final lines = printer.log(LogEvent(Level.fatal, {'message': field},
          error: Exception(field), stackTrace: StackTrace.fromString(field)));
      expect(lines.join(' '), isNot(contains('private-test')));
    }
    expect(printer.log(LogEvent(Level.error, 'Decoder unavailable')).single,
        contains('Decoder unavailable'));
  });
}
