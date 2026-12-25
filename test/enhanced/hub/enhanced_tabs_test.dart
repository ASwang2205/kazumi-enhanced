import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/enhanced/hub/enhanced_tabs.dart';

void main() {
  testWidgets(
    'small screen tabs are usable and lazy, including pane navigation',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(300, 450));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final mounted = <int>{};
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(useMaterial3: true),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(1.35)),
            child: child!,
          ),
          home: Scaffold(
            body: EnhancedTabs(
              initialTab: 0,
              paneBuilder: (index, openTab) {
                mounted.add(index);
                return Column(
                  children: [
                    Text('pane $index'),
                    if (index == 0)
                      TextButton(
                        onPressed: () => openTab(2),
                        child: const Text('导入种子'),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      );
      expect(mounted, {0});
      expect(find.text('pane 0'), findsOneWidget);
      expect(tester.widget<TabBar>(find.byType(TabBar)).isScrollable, isTrue);
      await tester.tap(find.text('导入种子'));
      await tester.pumpAndSettle();
      expect(find.text('pane 2'), findsOneWidget);
      expect(mounted, {0, 2});
      expect(tester.widget<TabBar>(find.byType(TabBar)).controller!.index, 2);
      await tester.ensureVisible(find.text('媒体库'));
      await tester.tap(find.text('媒体库'));
      await tester.pumpAndSettle();
      expect(find.text('pane 1'), findsOneWidget);
      expect(mounted, {0, 1, 2});
      expect(tester.takeException(), isNull);
    },
  );
}
