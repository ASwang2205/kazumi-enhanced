import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/enhanced/torrent/torrent.dart';

const methods = MethodChannel('com.example.kazumi/enhanced/torrent/methods');
const events = MethodChannel('com.example.kazumi/enhanced/torrent/events');

void main() {
  testWidgets(
    'magnet preview: no silent selection, explicit episode binding, and cancellation',
    (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await tester.binding.setSurfaceSize(const Size(360, 740));
      addTearDown(() async {
        messenger.setMockMethodCallHandler(methods, null);
        messenger.setMockMethodCallHandler(events, null);
        debugDefaultTargetPlatformOverride = null;
        await tester.binding.setSurfaceSize(null);
      });
      final calls = <String>[];
      Map<dynamic, dynamic>? selection;
      messenger.setMockMethodCallHandler(events, (_) async => null);
      messenger.setMockMethodCallHandler(methods, (call) async {
        calls.add(call.method);
        final args = call.arguments as Map<dynamic, dynamic>;
        if (call.method == 'select') selection = args;
        final data = switch (call.method) {
          'state' => {
            'settings': {'enabled': true},
          },
          'assets' => [],
          'preview' => {
            'id': 'preview',
            'state': 'selecting',
            'metadata': {
              'name': 'season',
              'files': [
                {'index': 0, 'length': 200, 'name': 'large.mkv'},
                {'index': 3, 'length': 80, 'name': 'small.mkv'},
              ],
            },
          },
          'select' => {'id': 'preview', 'state': 'queued'},
          _ => null,
        };
        return {
          'sessionId': args['sessionId'],
          'requestId': args['requestId'],
          'version': 1,
          'data': data,
        };
      });
      const key = EpisodeKey(seriesId: '42', episodeIndex: '00');
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: TorrentPane(seriesId: '42', episodeKey: key),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(calls, isNot(contains('beginTransfers')));
      final bind = find.textContaining('导入时绑定当前集');
      expect(
        tester.widget<CheckboxListTile>(find.byType(CheckboxListTile)).value,
        isFalse,
      );
      await tester.tap(bind);
      await tester.pumpAndSettle();
      // The task page deliberately animates progress until the sheet closes.
      Future<void> showSheet() async {
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 450));
        await tester.pump(const Duration(milliseconds: 450));
      }

      Future<void> open() async {
        await tester.tap(find.text('导入磁力'));
        await showSheet();
        await tester.enterText(
          find.byType(TextField),
          'magnet:?xt=placeholder',
        );
        await tester.tap(find.text('获取元数据'));
        await showSheet();
        expect(find.text('选择此集的文件'), findsOneWidget);
        expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, '创建下载'))
              .onPressed,
          isNull,
        );
        expect(selection, isNull);
      }

      await open();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(calls.last, 'cancelPreview');
      await open();
      await tester.tap(find.text('small.mkv'));
      await showSheet();
      await tester.tap(find.text('创建下载'));
      await tester.pumpAndSettle();
      expect(selection?['files'], [3]);
      expect(jsonDecode(selection!['episode'] as String), key.toJson());
      expect(calls.where((s) => s == 'select'), hasLength(1));
      expect(tester.takeException(), isNull);
    },
  );
}
