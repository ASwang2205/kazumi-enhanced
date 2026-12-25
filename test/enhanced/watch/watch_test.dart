import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kazumi/enhanced/core/models.dart';
import 'package:kazumi/enhanced/watch/native_room_clock.dart';
import 'package:kazumi/enhanced/watch/watch_coordinator.dart';
import 'package:kazumi/services/player/syncplay_client.dart';

const mainEpisode = EpisodeKey(seriesId: '123', episodeIndex: '0');
const sp = EpisodeKey(seriesId: '123', episodeIndex: '0', episodeType: 'SP');
const other = EpisodeKey(seriesId: '789', episodeIndex: '0');

void main() {
  test('logical names preserve 00, episode zero, season, SP and work', () {
    const keys = [
      mainEpisode,
      EpisodeKey(seriesId: '123', episodeIndex: '00'),
      EpisodeKey(seriesId: '123', episodeIndex: '0', seasonIndex: 0),
      EpisodeKey(seriesId: '123', episodeIndex: '0', seasonIndex: 1),
      sp,
      other,
    ];
    final names = keys.map(WatchEpisodeName.encode).toList();
    expect(names.first, '123[0]');
    expect(names.toSet(), hasLength(keys.length));
    for (var i = 0; i < keys.length; i++) {
      expect(WatchEpisodeName.decode(names[i]), keys[i]);
    }
    expect(WatchEpisodeName.decode('x123[0]'), isNull);
    expect(WatchEpisodeName.decode('123[0]\n'), isNull);
    expect(WatchEpisodeName.decode('content://private/123[0]'), isNull);
    expect(
      WatchEpisodeName.encode(
        const EpisodeKey(seriesId: 'magnet:?xt=x', episodeIndex: '0'),
      ),
      isNull,
    );
  });

  test(
    'late join requires local confirmation and reconnect discards stale state',
    () async {
      final calls = <Object>[];
      final watch = WatchCoordinator(
        onChanged: () {},
        currentEpisode: () => mainEpisode,
        isPlayable: () => true,
        findAssets: (_) async => [],
        openAsset: (_, _) async => false,
        applyClock: (clock, offset, initial, owns) async {
          expect(owns(), isTrue);
          calls.add([clock.positionMs + offset, clock.paused, initial]);
        },
        setReady: (ready, manual) async {
          calls.add(ready);
        },
        announce: (key, {required moveClock}) async {
          calls.add([WatchEpisodeName.encode(key), moveClock]);
        },
      );
      final first = watch.beginConnection();
      await watch.loadSnapshot(
        first,
        const WatchClock(
          positionMs: 6000,
          paused: true,
          seek: true,
          sequence: 4,
        ),
        episode: mainEpisode,
        members: {'host': true},
        roomHasOthers: true,
      );
      expect(watch.phase, WatchPhase.needsConfirmation);
      expect(calls, [false]);
      await watch.confirm(offsetMs: 2000);
      expect(watch.phase, WatchPhase.ready);
      expect(calls, [
        false,
        [8000, true, true],
        ['123[0]', false],
        true,
      ]);
      watch.interrupt(first);
      watch.holdLocalPause();
      final second = watch.beginConnection();
      watch.receiveClock(
        first,
        const WatchClock(
          positionMs: 33000,
          paused: false,
          seek: true,
          sequence: 1000,
        ),
      );
      await watch.loadSnapshot(
        second,
        const WatchClock(
          positionMs: 12000,
          paused: false,
          seek: false,
          sequence: 3,
        ),
        episode: mainEpisode,
        members: {'host': true},
        roomHasOthers: true,
      );
      await Future<void>.delayed(Duration.zero);
      expect(watch.localPause, isTrue);
      expect(
        calls.whereType<List>().where((x) => x.first is int),
        hasLength(1),
      );
      watch.receiveClock(
        second,
        const WatchClock(
          positionMs: 45000,
          paused: false,
          seek: true,
          sequence: 2,
        ),
      );
      await watch.resumeFollowing();
      expect(calls.whereType<List>().where((x) => x.first is int).last, [
        14000,
        false,
        true,
      ]);
    },
  );

  test(
    'wrong episodes and stale asset results cannot trigger playback or readiness',
    () async {
      final firstResult = Completer<List<Asset>>();
      final unready = <bool>[];
      final watch = WatchCoordinator(
        onChanged: () {},
        currentEpisode: () => mainEpisode,
        isPlayable: () => true,
        findAssets: (key) async =>
            WatchEpisodeName.same(key, sp) ? await firstResult.future : [],
        openAsset: (_, _) async => throw StateError('unexpected open'),
        applyClock: (_, _, _, _) async => throw StateError('unexpected seek'),
        setReady: (ready, _) async {
          unready.add(ready);
        },
        announce: (_, {required moveClock}) async =>
            throw StateError('unexpected announce'),
      );
      final epoch = watch.beginConnection();
      final slow = watch.loadSnapshot(
        epoch,
        const WatchClock(
          positionMs: 9,
          paused: false,
          seek: false,
          sequence: 1,
        ),
        episode: sp,
        members: {'host': true},
        roomHasOthers: true,
      );
      await Future<void>.delayed(Duration.zero);
      await watch.receiveEpisode(epoch, 5, other);
      firstResult.complete([
        const Asset(
          id: 'sp',
          title: 'Local SP',
          uri: 'file:///private/sp',
          episodeKey: sp,
        ),
      ]);
      await slow;
      expect(watch.target, other);
      expect(watch.phase, WatchPhase.missing);
      expect(watch.candidates, isEmpty);
      expect(unready, [false, false]);
    },
  );

  test('newer paused clock supersedes an in-flight initial seek', () async {
    final seekStarted = Completer<void>();
    final releaseSeek = Completer<void>();
    final applied = <String>[];
    final readiness = <bool>[];
    final watch = WatchCoordinator(
      onChanged: () {},
      currentEpisode: () => mainEpisode,
      isPlayable: () => true,
      findAssets: (_) async => [],
      openAsset: (_, _) async => false,
      applyClock: (clock, _, initial, isCurrent) async {
        if (initial || clock.seek) applied.add('seek ${clock.positionMs}');
        if (clock.sequence == 4) {
          seekStarted.complete();
          await releaseSeek.future;
        }
        if (isCurrent() && !clock.paused) applied.add('play');
      },
      setReady: (ready, _) async {
        readiness.add(ready);
      },
      announce: (_, {required moveClock}) async {},
    );
    final epoch = watch.beginConnection();
    await watch.loadSnapshot(
      epoch,
      const WatchClock(
        positionMs: 5000,
        paused: false,
        seek: false,
        sequence: 4,
      ),
      episode: mainEpisode,
      members: {'host': true},
      roomHasOthers: true,
    );
    final confirmation = watch.confirm(offsetMs: 0);
    await seekStarted.future;
    watch.receiveClock(
      epoch,
      const WatchClock(
        positionMs: 9000,
        paused: true,
        seek: false,
        sequence: 5,
      ),
    );
    expect(watch.phase, WatchPhase.preparing);
    releaseSeek.complete();
    await confirmation;
    expect(applied, ['seek 5000', 'seek 9000']);
    expect(readiness, [false, true]);
    expect(watch.phase, WatchPhase.ready);
  });

  test(
    'same logic episode requires new confirmation on local version switch',
    () async {
      var media = Object();
      final applied = <int>[];
      final watch = WatchCoordinator(
        onChanged: () {},
        currentEpisode: () => mainEpisode,
        isPlayable: () => true,
        mediaIdentity: () => media,
        findAssets: (_) async => [],
        openAsset: (_, _) async => false,
        applyClock: (state, _, _, _) async {
          applied.add(state.positionMs);
        },
        setReady: (_, _) async {},
        announce: (_, {required moveClock}) async {},
      );
      final epoch = watch.beginConnection();
      await watch.loadSnapshot(
        epoch,
        const WatchClock(
          positionMs: 5000,
          paused: true,
          seek: false,
          sequence: 3,
        ),
        episode: mainEpisode,
        members: {'host': true},
        roomHasOthers: true,
      );
      await watch.confirm(offsetMs: 0);
      expect(applied, [5000]);
      media = Object();
      expect(watch.canDrive, isFalse);
      await watch.mediaChanged();
      expect(watch.phase, WatchPhase.needsConfirmation);
      watch.receiveClock(
        epoch,
        const WatchClock(
          positionMs: 7500,
          paused: true,
          seek: true,
          sequence: 4,
        ),
      );
      expect(applied, [5000]);
      await watch.confirm(offsetMs: -300);
      expect(applied, [5000, 7500]);
    },
  );

  test(
    'leaving drains stale local preparation without declaring readiness',
    () async {
      const asset = Asset(
        id: 'sp',
        title: 'SP',
        uri: 'file:///private/sp',
        episodeKey: sp,
      );
      final opened = Completer<void>();
      final release = Completer<void>();
      final watch = WatchCoordinator(
        onChanged: () {},
        currentEpisode: () => mainEpisode,
        isPlayable: () => true,
        findAssets: (_) async => [asset],
        openAsset: (_, isCurrent) async {
          opened.complete();
          await release.future;
          expect(isCurrent(), isFalse);
          return false;
        },
        applyClock: (_, _, _, _) async => throw StateError('unexpected clock'),
        setReady: (ready, _) async {
          expect(ready, isFalse);
        },
        announce: (_, {required moveClock}) async =>
            throw StateError('unexpected file'),
      );
      final epoch = watch.beginConnection();
      await watch.loadSnapshot(
        epoch,
        const WatchClock(
          positionMs: 9,
          paused: false,
          seek: false,
          sequence: 1,
        ),
        episode: sp,
        members: {'host': true},
        roomHasOthers: true,
      );
      final preparation = watch.confirm(asset: asset, offsetMs: 0);
      await opened.future;
      final leave = watch.close();
      expect(watch.canDrive, isFalse);
      release.complete();
      await leave;
      await preparation;
    },
  );

  test(
    'a failed native seek never starts playback or advertises readiness',
    () async {
      final readiness = <bool>[];
      var played = false;
      var refreshed = false;
      final watch = WatchCoordinator(
        onChanged: () {},
        currentEpisode: () => mainEpisode,
        isPlayable: () => true,
        findAssets: (_) async => [],
        openAsset: (_, _) async => false,
        applyClock: (clock, offset, initial, isCurrent) => applyNativeRoomClock(
          clock: clock,
          offsetMs: offset,
          initial: initial,
          isCurrent: isCurrent,
          duration: () => const Duration(minutes: 12),
          position: () => Duration.zero,
          playing: () => false,
          pause: () async {},
          play: () async {
            played = true;
          },
          seek: (_) async {
            throw StateError('native seek failed');
          },
          refresh: ({bool seeked = false}) {
            refreshed = true;
          },
        ),
        setReady: (ready, _) async {
          readiness.add(ready);
        },
        announce: (_, {required moveClock}) async =>
            throw StateError('unexpected file announcement'),
      );
      final epoch = watch.beginConnection();
      await watch.loadSnapshot(
        epoch,
        const WatchClock(
          positionMs: 5000,
          paused: false,
          seek: true,
          sequence: 1,
        ),
        episode: mainEpisode,
        members: {'host': true},
        roomHasOthers: true,
      );
      await watch.confirm(offsetMs: 0);
      expect(watch.phase, WatchPhase.preparationFailed);
      expect(readiness, [false]);
      expect(played, isFalse);
      expect(refreshed, isFalse);
    },
  );

  test(
    'two real Dart clients exchange only stock Syncplay messages on loopback',
    () async {
      final server = await _LocalSyncplay.start();
      final host = SyncplayClient(host: '127.0.0.1', port: server.port);
      final guest = SyncplayClient(host: '127.0.0.1', port: server.port);
      addTearDown(() async {
        await guest.disconnect();
        await host.disconnect();
        await server.close();
      });
      await _join(host, 'host');
      await host.setSyncPlayPlaying(
        WatchEpisodeName.encode(mainEpisode)!,
        10800,
        220514438,
      );
      host.setPosition(42);
      host.setPaused(true);
      await host.sendSyncPlaySyncRequest(doSeek: true);
      await server.hostPublished.future.timeout(const Duration(seconds: 3));
      guest.setPosition(
        999,
      ); // Private stale local state must stay off the wire.
      guest.setPaused(false);
      final guestList = guest.onRoomMessage.firstWhere(
        (m) => m['type'] == 'snapshot',
      );
      final state = guest.onPositionChangedMessage.first;
      await _join(guest, 'guest');
      final members =
          (await guestList.timeout(const Duration(seconds: 3)))['members']
              as Map;
      expect(((members['host'] as Map)['file'] as Map)['name'], '123[0]');
      expect(
        (await state.timeout(const Duration(seconds: 3)))['position'],
        42.0,
      );
      await guest.sendReady(true, manuallyInitiated: true);
      final chat = host.onChatMessage.first;
      await guest.sendChatMessage('你好 {客人}');
      expect(
        (await chat.timeout(const Duration(seconds: 3)))['message'],
        '你好 {客人}',
      );
      final seek = guest.onPositionChangedMessage.firstWhere(
        (m) => m['position'] == 67.5,
      );
      host.setPaused(false);
      host.setPosition(67.5);
      await host.sendSyncPlaySyncRequest(doSeek: true);
      expect(
        (await seek.timeout(const Duration(seconds: 3)))['doSeek'],
        isTrue,
      );
      final actual = server.received['guest']!;
      expect(
        actual.map((msg) => msg.keys.single),
        everyElement(isIn(['Hello', 'List', 'Set', 'State', 'Chat'])),
      );
      expect(
        actual.where((msg) => msg.containsKey('State')).length,
        greaterThan(0),
      );
      expect(
        actual
            .where((msg) => msg.containsKey('State'))
            .every((msg) => !(msg['State'] as Map).containsKey('playstate')),
        isTrue,
      );
      expect(jsonEncode(actual), isNot(contains('999')));
      expect(jsonEncode(server.received['host']), isNot(contains('file:///')));
    },
  );
}

Future<void> _join(SyncplayClient client, String username) async {
  final hello = client.onGeneralMessage.first;
  await client.connect(enableTLS: false);
  await client.joinRoom('test-room', username);
  await hello.timeout(const Duration(seconds: 3));
}

class _LocalSyncplay {
  _LocalSyncplay(this._server) {
    _server.listen(_addSocket);
  }
  final ServerSocket _server;
  final sockets = <Socket>[];
  final lookup = <Socket, String>{};
  final files = <String, Map<String, dynamic>>{};
  final readiness = <String, bool>{};
  final received = <String, List<Map<String, dynamic>>>{};
  final hostPublished = Completer<void>();
  double position = 0;
  bool paused = true;
  int get port => _server.port;

  static Future<_LocalSyncplay> start() async =>
      _LocalSyncplay(await ServerSocket.bind(InternetAddress.loopbackIPv4, 0));

  void _addSocket(Socket socket) {
    sockets.add(socket);
    socket
        .cast<List<int>>()
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            final message = jsonDecode(line) as Map<String, dynamic>;
            final hello = message['Hello'];
            if (hello is Map) {
              final name = hello['username'] as String;
              lookup[socket] = name;
              received[name] = [message];
              _send(socket, {
                'Hello': {
                  'username': name,
                  'room': {'name': 'test-room'},
                  'features': {'readiness': true},
                },
              });
              return;
            }
            final username = lookup[socket]!;
            received[username]!.add(message);
            if (message.containsKey('List')) {
              _send(socket, {
                'List': {
                  'test-room': {
                    for (final name in lookup.values)
                      name: {
                        'file': files[name] ?? {},
                        'isReady': readiness[name],
                      },
                  },
                },
              });
              _state(socket, username: files.keys.firstOrNull);
            }
            final set = message['Set'];
            if (set is Map && set['file'] is Map<String, dynamic>)
              files[username] = set['file'] as Map<String, dynamic>;
            if (set is Map && set['ready'] is Map)
              readiness[username] = set['ready']['isReady'] as bool;
            final state = message['State'];
            if (state is Map && state['playstate'] is Map) {
              position = (state['playstate']['position'] as num).toDouble();
              paused = state['playstate']['paused'] as bool;
              for (final peer in lookup.keys) {
                _state(
                  peer,
                  username: username,
                  seek: state['playstate']['doSeek'] == true,
                  ack: peer == socket
                      ? (state['ignoringOnTheFly']?['client'] as int?)
                      : null,
                );
              }
              if (username == 'host' && !hostPublished.isCompleted)
                hostPublished.complete();
            }
            if (message['Chat'] is String) {
              for (final peer in lookup.keys) {
                _send(peer, {
                  'Chat': {'username': username, 'message': message['Chat']},
                });
              }
            }
          },
          onError: (Object _) {},
          onDone: () {
            lookup.remove(socket);
          },
        );
  }

  void _state(Socket socket, {String? username, bool seek = false, int? ack}) {
    _send(socket, {
      'State': {
        'ping': {'latencyCalculation': 1.0},
        if (ack != null) 'ignoringOnTheFly': {'client': ack},
        'playstate': {
          'position': position,
          'paused': paused,
          'setBy': username,
          'doSeek': seek,
        },
      },
    });
  }

  void _send(Socket socket, Map<String, dynamic> message) {
    final frame = utf8.encode('${jsonEncode(message)}\r\n');
    // Send without assuming arbitrary socket reads align with JSON or UTF-8.
    final split = frame.length ~/ 2;
    socket.add(frame.sublist(0, split));
    socket.add(frame.sublist(split));
  }

  Future<void> close() async {
    for (final socket in sockets) {
      socket.destroy();
    }
    await _server.close();
  }
}
