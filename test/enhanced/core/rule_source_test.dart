import 'dart:convert';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/enhanced/core.dart';
import 'package:kazumi/modules/roads/road_module.dart';
import 'package:kazumi/modules/search/plugin_search_module.dart';
import 'package:kazumi/plugins/plugins.dart';
import 'package:kazumi/plugins/plugins_controller.dart';
import 'package:kazumi/services/plugin/rule_engine_models.dart'
    show RuleCancelToken;

class _FixtureRule extends Plugin {
  _FixtureRule()
    : super(
        api: "1",
        type: "anime",
        name: "fixture",
        version: "1.0",
        muliSources: false,
        useWebview: false,
        useNativePlayer: false,
        usePost: false,
        useLegacyParser: false,
        adBlocker: false,
        userAgent: "",
        baseUrl: "https://fixture.invalid",
        searchURL: "",
        searchList: "",
        searchName: "",
        searchResult: "",
        chapterRoads: "",
        chapterResult: "",
        referer: "",
      );
  var requests = 0;
  @override
  Future<PluginSearchResponse> queryBangumi(
    String keyword, {
    bool shouldRethrow = false,
    RuleCancelToken? cancelToken,
  }) async {
    return PluginSearchResponse(
      pluginName: name,
      data: [SearchItem(name: "Ｆixture", src: "/item?credential=hidden")],
    );
  }

  @override
  Future<List<Road>> queryChapterRoads(
    String source, {
    RuleCancelToken? cancelToken,
  }) async {
    expect(cancelToken, isNotNull);
    requests++;
    return [
      Road(name: "Local", data: ["/media"], identifier: ["00", "SP"]),
    ];
  }
}

void main() {
  test(
    'legacy rule result exposes opaque ID and reuses roads safely',
    () async {
      final source = RuleSourceAdapter(_FixtureRule());
      final candidate = (await source.search("fixture")).items.single;
      expect(candidate.resourceLocator, isNull);
      expect(candidate.candidateId, isNot(contains("credential")));
      expect(candidate.normalizedTitle, "fixture");
      expect(candidate.episodeKey, isNull);
      final details = await source.getDetails(candidate.candidateId);
      expect(details.episodeLabels, ["00", "SP"]);
      final roads = await source.loadRoads(candidate.candidateId);
      roads.single.identifier.clear();
      expect(
        (await source.loadRoads(candidate.candidateId)).single.identifier,
        ["00", "SP"],
      );
      expect((source.plugin as _FixtureRule).requests, 1);
      final resolved = await source.resolve(candidate.candidateId);
      expect(resolved.rulePluginName, "fixture");
      expect(resolved.kind, SourceKind.rule);
      expect(resolved.locator, "/item?credential=hidden");
    },
  );

  test(
    'rollback restores a previous rule and a failed write restores all state',
    () async {
      var failWrite = false;
      String? saved;
      final controller = PluginsController(
        pluginJsonWriter: (json) async {
          if (failWrite) throw StateError("write error");
          saved = json;
        },
        errorReporter: (message, error, stack) {},
      );
      final first = _FixtureRule();
      final next = Plugin.fromJson(first.toJson())..version = "2.0";
      await controller.updatePlugin(first);
      await controller.updatePlugin(next);
      await controller.setPluginEnabled("fixture", false);
      expect(enabledRuleSources(controller), isEmpty);
      expect(controller.previousPluginVersion("fixture"), "1.0");
      failWrite = true;
      await expectLater(controller.rollbackPlugin("fixture"), throwsStateError);
      expect(controller.pluginList.single.version, "2.0");
      expect(controller.isPluginEnabled("fixture"), isFalse);
      expect(controller.previousPluginVersion("fixture"), "1.0");
      failWrite = false;
      expect(await controller.rollbackPlugin("fixture"), isTrue);
      expect(controller.pluginList.single.version, "1.0");
      expect(controller.isPluginEnabled("fixture"), isFalse);
      final snapshot = (jsonDecode(saved!) as List).single as Map;
      expect(snapshot["_kazumiEnhancedEnabled"], isFalse);
      expect(snapshot["_kazumiEnhancedPreviousRule"]["version"], "2.0");
    },
  );
}
