import 'package:kazumi/enhanced/core.dart';

final _canonicalEpisode = RegExp(r'^[1-9][0-9]{0,8}$');
final _labelledEpisode = RegExp(r'^第 *([1-9][0-9]{0,8}) *[集话話]$');

String? exactRuleEpisodeNumber(String label) {
  final value = label.trim();
  if (_canonicalEpisode.hasMatch(value)) return value;
  return _labelledEpisode.firstMatch(value)?.group(1);
}

/// Match only a unique, unambiguous, seasonless main episode label.
int? exactRuleEpisodeIndex(EpisodeKey key, List<String> labels) {
  if (key.seasonIndex != null ||
      key.episodeType != 'main' ||
      !_canonicalEpisode.hasMatch(key.episodeIndex)) {
    return null;
  }
  int? found;
  for (var i = 0; i < labels.length; i++) {
    if (exactRuleEpisodeNumber(labels[i]) != key.episodeIndex) continue;
    if (found != null) return null;
    found = i;
  }
  return found;
}

/// Return a 1-based local list index, not an inferred order or file number.
int? uniqueNextAsset(EpisodeKey? current, List<EpisodeKey?> entries) {
  if (current == null ||
      current.episodeType != 'main' ||
      !_canonicalEpisode.hasMatch(current.episodeIndex))
    return null;
  final next = (int.parse(current.episodeIndex) + 1).toString();
  int? match;
  for (final (index, key) in entries.indexed) {
    if (key == null ||
        key.seriesId != current.seriesId ||
        key.episodeType != 'main' ||
        key.seasonIndex != current.seasonIndex ||
        key.episodeIndex != next)
      continue;
    if (match != null || key.editionHint != current.editionHint) return null;
    match = index + 1;
  }
  return match;
}
