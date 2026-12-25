import 'dart:convert';

/// Canonical episode identity. Episode labels remain strings: 00, 0 and 12.5 differ.
class EpisodeKey {
  const EpisodeKey({
    required this.seriesId,
    required this.episodeIndex,
    this.seasonIndex,
    this.episodeType = 'main',
    this.editionHint,
  });
  final String seriesId, episodeIndex, episodeType;
  final int? seasonIndex;
  final String? editionHint;

  String get id => jsonEncode([
    seriesId,
    seasonIndex,
    episodeType,
    episodeIndex,
    editionHint,
  ]);
  bool sameEpisode(EpisodeKey other) =>
      seriesId == other.seriesId &&
      seasonIndex == other.seasonIndex &&
      episodeType == other.episodeType &&
      episodeIndex == other.episodeIndex;
  @override
  bool operator ==(Object other) =>
      other is EpisodeKey &&
      sameEpisode(other) &&
      editionHint == other.editionHint;
  @override
  int get hashCode => Object.hash(
    seriesId,
    seasonIndex,
    episodeType,
    episodeIndex,
    editionHint,
  );

  Map<String, dynamic> toJson() => {
    'seriesId': seriesId,
    'episodeIndex': episodeIndex,
    'seasonIndex': seasonIndex,
    'episodeType': episodeType,
    'editionHint': editionHint,
  };
  factory EpisodeKey.fromJson(Map<String, dynamic> json) => EpisodeKey(
    seriesId: json['seriesId'] as String,
    episodeIndex: json['episodeIndex'] as String,
    seasonIndex: json['seasonIndex'] as int?,
    episodeType: json['episodeType'] as String? ?? 'main',
    editionHint: json['editionHint'] as String?,
  );
}

/// A source-specific episode label may only identify a canonical key after confirmation.
class EpisodeMapping {
  const EpisodeMapping({
    required this.sourceId,
    required this.sourceItemId,
    required this.sourceLabel,
    required this.episodeKey,
    this.confirmed = false,
  });
  final String sourceId, sourceItemId, sourceLabel;
  final EpisodeKey episodeKey;
  final bool confirmed;
  String get id => keyFor(sourceId, sourceItemId, sourceLabel);
  static String keyFor(
    String sourceId,
    String sourceItemId,
    String sourceLabel,
  ) => jsonEncode([sourceId, sourceItemId, sourceLabel]);
  Map<String, dynamic> toJson() => {
    'sourceId': sourceId,
    'sourceItemId': sourceItemId,
    'sourceLabel': sourceLabel,
    'episodeKey': episodeKey.toJson(),
    'confirmed': confirmed,
  };
  factory EpisodeMapping.fromJson(Map<String, dynamic> json) => EpisodeMapping(
    sourceId: json['sourceId'] as String,
    sourceItemId: json['sourceItemId'] as String,
    sourceLabel: json['sourceLabel'] as String,
    confirmed: json['confirmed'] == true,
    episodeKey: EpisodeKey.fromJson(json['episodeKey'] as Map<String, dynamic>),
  );
}

const _unchanged = Object();

class Asset {
  const Asset({
    required this.id,
    required this.title,
    required this.uri,
    this.episodeKey,
    this.sizeBytes,
    this.durationMs,
    this.sha256,
    this.external = true,
    this.pinned = false,
    this.available = true,
    this.taskId,
    this.width,
    this.height,
    this.tracks = const [],
    this.mediaFingerprint,
    this.availableRanges = const [],
  });
  final String id, title, uri;
  final EpisodeKey? episodeKey;
  final int? sizeBytes, durationMs, width, height;
  final String? sha256, taskId, mediaFingerprint;
  final bool external, pinned, available;
  final List<Map<String, dynamic>> tracks;
  final List<List<int>> availableRanges;

  Asset copyWith({
    String? id,
    String? title,
    String? uri,
    Object? episodeKey = _unchanged,
    Object? sizeBytes = _unchanged,
    Object? durationMs = _unchanged,
    Object? sha256 = _unchanged,
    bool? external,
    bool? pinned,
    bool? available,
    Object? taskId = _unchanged,
    Object? width = _unchanged,
    Object? height = _unchanged,
    List<Map<String, dynamic>>? tracks,
    Object? mediaFingerprint = _unchanged,
    List<List<int>>? availableRanges,
  }) => Asset(
    id: id ?? this.id,
    title: title ?? this.title,
    uri: uri ?? this.uri,
    episodeKey: identical(episodeKey, _unchanged)
        ? this.episodeKey
        : episodeKey as EpisodeKey?,
    sizeBytes: identical(sizeBytes, _unchanged)
        ? this.sizeBytes
        : sizeBytes as int?,
    durationMs: identical(durationMs, _unchanged)
        ? this.durationMs
        : durationMs as int?,
    sha256: identical(sha256, _unchanged) ? this.sha256 : sha256 as String?,
    external: external ?? this.external,
    pinned: pinned ?? this.pinned,
    available: available ?? this.available,
    taskId: identical(taskId, _unchanged) ? this.taskId : taskId as String?,
    width: identical(width, _unchanged) ? this.width : width as int?,
    height: identical(height, _unchanged) ? this.height : height as int?,
    tracks: tracks ?? this.tracks,
    mediaFingerprint: identical(mediaFingerprint, _unchanged)
        ? this.mediaFingerprint
        : mediaFingerprint as String?,
    availableRanges: availableRanges ?? this.availableRanges,
  );
  Map<String, dynamic> toJson() => {
    'id': id,
    'title': title,
    'uri': uri,
    'episodeKey': episodeKey?.toJson(),
    'sizeBytes': sizeBytes,
    'durationMs': durationMs,
    'sha256': sha256,
    'external': external,
    'pinned': pinned,
    'available': available,
    'taskId': taskId,
    'width': width,
    'height': height,
    'tracks': tracks,
    'mediaFingerprint': mediaFingerprint,
    'availableRanges': availableRanges,
  };
  factory Asset.fromJson(Map<String, dynamic> json) => Asset(
    id: json['id'] as String,
    title: json['title'] as String,
    uri: json['uri'] as String,
    episodeKey: json['episodeKey'] == null
        ? null
        : EpisodeKey.fromJson(json['episodeKey'] as Map<String, dynamic>),
    sizeBytes: json['sizeBytes'] as int?,
    durationMs: json['durationMs'] as int?,
    sha256: json['sha256'] as String?,
    external: json['external'] as bool? ?? true,
    pinned: json['pinned'] as bool? ?? false,
    available: json['available'] as bool? ?? true,
    taskId: json['taskId'] as String?,
    width: json['width'] as int?,
    height: json['height'] as int?,
    mediaFingerprint: json['mediaFingerprint'] as String?,
    tracks:
        (json['tracks'] as List?)
            ?.map((track) => Map<String, dynamic>.from(track as Map))
            .toList() ??
        const [],
    availableRanges:
        (json['availableRanges'] as List?)
            ?.map((range) => List<int>.from(range as List))
            .toList() ??
        const [],
  );
}

class PlaybackSource {
  const PlaybackSource({
    required this.uri,
    required this.title,
    this.episodeKey,
    this.assetId,
    this.taskId,
    this.release,
    this.save,
    this.reopen,
    this.positionMs = 0,
    this.durationMs,
    this.headers,
    this.isLocal = true,
  });
  final String uri, title;
  final EpisodeKey? episodeKey;
  final String? assetId, taskId;
  final Future<void> Function()? release, save;
  final Future<PlaybackSource> Function()? reopen;
  final int positionMs;
  final int? durationMs;
  final Map<String, String>? headers;
  final bool isLocal;
}
