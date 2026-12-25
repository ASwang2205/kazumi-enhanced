import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/pages/player/controller/player_syncplay_controller.dart';
import 'package:kazumi/services/player/syncplay_client.dart';

class _DrainingClient implements SyncplayClient {
  final gate = Completer<void>();
  int disconnects = 0;
  @override
  Future<void> disconnect() {
    disconnects++;
    return gate.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test(
    'the join gate stays locked until an earlier exit has drained',
    () async {
      final client = _DrainingClient();
      var snapshots = 0;
      final controller = PlayerSyncPlayController(
        bangumiId: () => 1,
        currentEpisode: () => 1,
        currentRoad: () => 0,
        playing: () => false,
        currentPosition: () => Duration.zero,
        playerPosition: () => Duration.zero,
        duration: () => Duration.zero,
        readRoomPlayer: () => null,
        refreshRoomPlayback: ({bool seeked = false}) {},
      );
      controller.onEnterWatch = () => snapshots++;
      controller.syncplayController = client;
      final first = controller.exitRoom();
      final second = controller.exitRoom();
      expect(controller.isLeaving, isTrue);
      await controller.createRoom(
        'next',
        'local',
        (episode, {currentRoad = 0, offset = 0}) async {},
      );
      expect(snapshots, 0);
      expect(client.disconnects, 1);
      client.gate.complete();
      await Future.wait([first, second]);
      expect(controller.isLeaving, isFalse);
      await controller.dispose();
    },
  );
}
