import 'package:flutter/material.dart';

const _labels = ['换资源', '媒体库', 'BT 任务', '适配器'];

/// Lazily mounts each pane, then keeps it alive across tab switches.
class EnhancedTabs extends StatefulWidget {
  const EnhancedTabs({
    super.key,
    required this.initialTab,
    required this.paneBuilder,
    this.onChanged,
  });

  final int initialTab;
  final Widget Function(int tab, ValueChanged<int> openTab) paneBuilder;
  final ValueChanged<int>? onChanged;

  @override
  State<EnhancedTabs> createState() => _EnhancedTabsState();
}

class _EnhancedTabsState extends State<EnhancedTabs>
    with SingleTickerProviderStateMixin {
  late int _tab = widget.initialTab.clamp(0, _labels.length - 1);
  late final _visited = <int>{_tab};
  late final _tabs = TabController(
    length: _labels.length,
    vsync: this,
    initialIndex: _tab,
  );

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  void _openTab(int index) {
    if (index == _tab || index < 0 || index >= _labels.length) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _visited.add(index);
      _tab = index;
      if (_tabs.index != index) _tabs.animateTo(index);
    });
    widget.onChanged?.call(index);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final width = constraints.maxWidth;
      final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
      final scroll = width < 380 * textScale;
      return Column(
        children: [
          TabBar(
            controller: _tabs,
            isScrollable: scroll,
            tabAlignment: scroll ? TabAlignment.start : TabAlignment.fill,
            tabs: [for (final label in _labels) Tab(text: label)],
            onTap: _openTab,
          ),
          Expanded(
            child: IndexedStack(
              index: _tab,
              children: [
                for (var i = 0; i < _labels.length; i++)
                  if (_visited.contains(i))
                    TickerMode(
                      enabled: _tab == i,
                      child: ExcludeFocus(
                        excluding: _tab != i,
                        child: widget.paneBuilder(i, _openTab),
                      ),
                    )
                  else
                    const SizedBox.shrink(),
              ],
            ),
          ),
        ],
      );
    },
  );
}
