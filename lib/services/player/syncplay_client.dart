// https://syncplay.pl/about/protocol/

import 'dart:async';
import 'dart:convert';
import 'dart:io';

const double _pingMovingAverageWeight = 0.85;
const Duration _tlsHandshakeTimeout = Duration(seconds: 10);
const Duration _socketWriteTimeout = Duration(seconds: 10);

class SyncplayException implements Exception {
  final String message;
  SyncplayException(this.message);

  @override
  String toString() => message;
}

class SyncplayConnectionException extends SyncplayException {
  SyncplayConnectionException(super.message);
}

class SyncplayProtocolException extends SyncplayException {
  SyncplayProtocolException(super.message);
}

abstract class SyncplayMessage {
  Map<String, dynamic> toJson();
}

class HelloMessage extends SyncplayMessage {
  final String username;
  final String version;
  final String room;

  HelloMessage({
    required this.username,
    required this.version,
    required this.room,
  });

  @override
  Map<String, dynamic> toJson() => {
    'Hello': {
      'username': username,
      'room': {'name': room},
      'version': version,
      'features': {
        'sharedPlaylists': false,
        'chat': true,
        'featureList': true,
        'readiness': true,
        'managedRooms': false,
      },
    },
  };
}

class StateMessage extends SyncplayMessage {
  final double position;
  final bool paused;
  final bool? doSeek;
  final String? setBy;
  final bool includePlaystate;

  // Syncplay control message.
  final int? clientAck;
  final int? serverAck;

  // latency calculation
  double clientLatencyCalculation;
  double? latencyCalculation;
  final double clientRtt;

  StateMessage({
    required this.position,
    required this.paused,
    this.setBy,
    this.doSeek,
    this.includePlaystate = true,
    this.clientAck,
    this.serverAck,
    required this.clientLatencyCalculation,
    this.latencyCalculation,
    this.clientRtt = 0.0,
  });

  @override
  Map<String, dynamic> toJson() => {
    'State': {
      if (clientAck != null || serverAck != null)
        'ignoringOnTheFly': {
          if (clientAck != null) 'client': clientAck,
          if (serverAck != null) 'server': serverAck,
        },
      'ping': {
        'clientRtt': clientRtt,
        'clientLatencyCalculation': clientLatencyCalculation,
        if (latencyCalculation != null)
          'latencyCalculation': latencyCalculation,
      },
      if (includePlaystate)
        'playstate': {
          'position': position,
          'paused': paused,
          if (setBy != null) 'setBy': setBy,
          if (doSeek != null) 'doSeek': doSeek,
        },
    },
  };
}

class SetMessage extends SyncplayMessage {
  final double? duration;
  final String? fileName;
  final int? size;
  final bool? setReady;
  final bool manuallyInitiated;

  SetMessage({
    this.duration,
    this.fileName,
    this.size,
    this.setReady,
    this.manuallyInitiated = false,
  });

  @override
  Map<String, dynamic> toJson() => {
    'Set': {
      if (fileName != null)
        'file': {'duration': duration, 'name': fileName, 'size': size},
      if (setReady != null)
        'ready': {'isReady': setReady, 'manuallyInitiated': manuallyInitiated},
    },
  };
}

class ChatMessage extends SyncplayMessage {
  final String message;

  ChatMessage({required this.message});

  @override
  Map<String, dynamic> toJson() => {'Chat': message};
}

class _TLSMessage extends SyncplayMessage {
  final String message;

  _TLSMessage({required this.message});

  @override
  Map<String, dynamic> toJson() => {
    'TLS': {'startTLS': message},
  };
}

class _ListMessage extends SyncplayMessage {
  @override
  Map<String, dynamic> toJson() => {'List': null};
}

/// Single-use connection to a Syncplay server: [connect] may be called once,
/// and [disconnect] permanently closes the client. Callers create a new
/// instance for every connection attempt.
class SyncplayClient {
  final String _host;
  final int _port;
  bool _connectCalled = false;
  bool _closed = false;
  bool _isTLS = false;
  RawSocket? _socket;
  // Retained across STARTTLS so a stalled RawSecureSocket can be force-closed.
  RawSocket? _transportSocket;
  StreamSubscription<RawSocketEvent>? _socketSubscription;
  Completer<void>? _tlsHandshakeCompleter;
  final List<int> _pendingWrites = [];
  Completer<void>? _pendingWriteCompleter;
  Timer? _pendingWriteTimer;
  String? _username;
  String? _currentRoom;
  String? _currentFileName;
  int _eventSequence = 0;
  bool _readiness = true;
  double _currentPositon = 0.0;
  bool _isPaused = true;
  StreamController<Map<String, dynamic>>? _generalMessageController =
      StreamController.broadcast(sync: true);
  StreamController<Map<String, dynamic>>? _roomMessageController =
      StreamController.broadcast(sync: true);
  StreamController<Map<String, dynamic>>? _chatMessageController =
      StreamController.broadcast(sync: true);
  StreamController<Map<String, dynamic>>? _flieChangedMessageController =
      StreamController.broadcast(sync: true);
  StreamController<Map<String, dynamic>>? _positionChangedMessageController =
      StreamController.broadcast(sync: true);
  double? _lastLatencyCalculation;

  // Network status
  double _clientRtt = 0.0;
  double _serverRtt = 0.0;
  double _avrRtt = 0.0;
  double _fd = 0.0;

  // IgnoringOnTheFly
  int _clientIgnoringOnTheFly = 0;
  int _serverIgnoringOnTheFly = 0;

  bool get isConnected =>
      !_closed && _socket != null && (_tlsHandshakeCompleter == null || _isTLS);
  String? get username => _username;
  String? get currentFileName => _currentFileName;

  /// The browser-independent player can respond to this existing heartbeat only
  /// when its logical media is approved and already following the room state.
  double? Function({required bool paused, required double position})?
  heartbeatPosition;

  Stream<Map<String, dynamic>> get onGeneralMessage {
    _generalMessageController ??= StreamController.broadcast(sync: true);
    return _generalMessageController!.stream;
  }

  Stream<Map<String, dynamic>> get onRoomMessage {
    _roomMessageController ??= StreamController.broadcast(sync: true);
    return _roomMessageController!.stream;
  }

  Stream<Map<String, dynamic>> get onChatMessage {
    _chatMessageController ??= StreamController.broadcast(sync: true);
    return _chatMessageController!.stream;
  }

  Stream<Map<String, dynamic>> get onFileChangedMessage {
    _flieChangedMessageController ??= StreamController.broadcast(sync: true);
    return _flieChangedMessageController!.stream;
  }

  Stream<Map<String, dynamic>> get onPositionChangedMessage {
    _positionChangedMessageController ??= StreamController.broadcast(
      sync: true,
    );
    return _positionChangedMessageController!.stream;
  }

  SyncplayClient({required String host, required int port})
    : _host = host,
      _port = port;

  /// Opens the connection using the TLS policy selected by the caller.
  Future<void> connect({required bool enableTLS}) async {
    if (_closed) {
      throw StateError('SyncplayClient cannot connect after disconnect');
    }
    if (_connectCalled) {
      throw StateError('SyncplayClient.connect may only be called once');
    }
    _connectCalled = true;
    try {
      final socket = await RawSocket.connect(
        _host,
        _port,
        timeout: const Duration(seconds: 10),
      );
      if (_closed) {
        await _forceCloseSocket(socket);
        throw SyncplayConnectionException('SyncPlay: connection closed');
      }
      _socket = socket;
      _transportSocket = socket;
      _setupSocketHandlers(socket);
      if (enableTLS) {
        final handshakeCompleter = Completer<void>();
        _tlsHandshakeCompleter = handshakeCompleter;
        try {
          await Future.wait<void>([
            _requestTLS(),
            handshakeCompleter.future,
          ], eagerError: true).timeout(_tlsHandshakeTimeout);
          if (_socket == null || !_isTLS) {
            throw SyncplayConnectionException(
              'SyncPlay: TLS connection closed during upgrade',
            );
          }
        } on TimeoutException {
          throw SyncplayConnectionException(
            'SyncPlay: TLS connection upgrade timed out',
          );
        } finally {
          _tlsHandshakeCompleter = null;
        }
      }
    } catch (error, stackTrace) {
      if (!_closed) {
        await _closeSockets(pendingWriteError: error, stackTrace: stackTrace);
      }
      if (error is SyncplayException) {
        Error.throwWithStackTrace(error, stackTrace);
      }
      if (error is SocketException) {
        Error.throwWithStackTrace(
          SyncplayConnectionException(
            'SyncPlay: connection failed: ${error.message}',
          ),
          stackTrace,
        );
      }
      Error.throwWithStackTrace(
        SyncplayConnectionException('SyncPlay: connection failed: $error'),
        stackTrace,
      );
    }
  }

  Future<void> _requestTLS() async {
    if (_socket == null) {
      throw SyncplayConnectionException(
        'SyncPlay: cannot request TLS before connecting',
      );
    }
    await _sendMessage(_TLSMessage(message: 'send'));
  }

  Future<void> joinRoom(String room, String username) async {
    await _sendMessage(
      HelloMessage(username: username, version: '1.7.0', room: room),
    );
  }

  Future<void> sendChatMessage(String message) async {
    if (_currentRoom == null || _username == null) {
      _generalMessageController?.addError(
        SyncplayProtocolException(
          'SyncPlay: send chat message failed, not in a room',
        ),
      );
      return;
    }
    await _sendMessage(ChatMessage(message: message));
  }

  Future<void> setSyncPlayPlaying(
    String bangumiName,
    double duration,
    int size,
  ) async {
    if (_currentRoom == null || _username == null) {
      _generalMessageController?.addError(
        SyncplayProtocolException(
          'SyncPlay: set playing bangumi failed, not in a room',
        ),
      );
      return;
    }
    await _sendMessage(
      SetMessage(duration: duration, fileName: bangumiName, size: size),
    );
  }

  Future<void> requestRoomList() => _sendMessage(_ListMessage());

  Future<void> sendReady(bool ready, {bool manuallyInitiated = false}) async {
    if (_currentRoom == null || _username == null || !_readiness) return;
    await _sendMessage(
      SetMessage(setReady: ready, manuallyInitiated: manuallyInitiated),
    );
  }

  Future<void> sendSyncPlaySyncRequest({bool? doSeek}) {
    return _sendState(
      position: _currentPositon,
      paused: _isPaused,
      doSeek: doSeek,
      stateChange: true,
    );
  }

  Future<void> disconnect() async {
    if (_closed) {
      return;
    }
    _closed = true;
    final exception = SyncplayConnectionException(
      'SyncPlay: connection closed',
    );
    _completeTLSHandshakeError(exception);
    await _closeSockets(pendingWriteError: exception);
    await _generalMessageController?.close();
    _generalMessageController = null;
    await _roomMessageController?.close();
    _roomMessageController = null;
    await _chatMessageController?.close();
    _chatMessageController = null;
    await _flieChangedMessageController?.close();
    _flieChangedMessageController = null;
    await _positionChangedMessageController?.close();
    _positionChangedMessageController = null;
    _currentRoom = null;
    _username = null;
    _currentFileName = null;
    _currentPositon = 0.0;
    _isPaused = true;
    _lastLatencyCalculation = null;
    _clientIgnoringOnTheFly = 0;
    _serverIgnoringOnTheFly = 0;
    _clientRtt = 0.0;
    _serverRtt = 0.0;
    _avrRtt = 0.0;
    _fd = 0.0;
  }

  void setPosition(double position) {
    _currentPositon = position;
  }

  void setPaused(bool paused) {
    _isPaused = paused;
  }

  Future<void> _closeSockets({
    Object? pendingWriteError,
    StackTrace? stackTrace,
  }) async {
    final socket = _socket;
    final transportSocket = _transportSocket;
    final subscription = _socketSubscription;
    _socket = null;
    _transportSocket = null;
    _socketSubscription = null;
    _isTLS = false;
    _failPendingWrites(
      pendingWriteError ??
          SyncplayConnectionException('SyncPlay: connection closed'),
      stackTrace,
    );
    try {
      await subscription?.cancel();
    } catch (_) {}

    // RawSecureSocket.close() can wait for buffered TLS writes indefinitely.
    // Closing its retained transport is the force-close path in that case.
    if (transportSocket != null) {
      await _forceCloseSocket(transportSocket);
    }
    if (socket != null &&
        !identical(socket, transportSocket) &&
        socket is! RawSecureSocket) {
      await _forceCloseSocket(socket);
    }
  }

  Future<void> _forceCloseSocket(RawSocket socket) async {
    try {
      socket.shutdown(SocketDirection.both);
    } catch (_) {}
    try {
      await socket.close();
    } catch (_) {}
  }

  void _setupSocketHandlers(RawSocket socket) {
    const maxFrame = 512 * 1024;
    final frame = <int>[];
    _socketSubscription = socket.listen(
      (event) {
        if (!identical(socket, _socket)) return;
        if (event == RawSocketEvent.write) {
          _flushPendingWrites(socket);
          return;
        }
        if (event == RawSocketEvent.readClosed ||
            event == RawSocketEvent.closed) {
          _handleSocketClosed(socket);
          return;
        }
        if (event != RawSocketEvent.read) return;
        while (identical(socket, _socket)) {
          final List<int>? bytes;
          try {
            // Only read a reported positive byte count. A second unbounded
            // read after draining a Windows RawSocket can fail under flutter_tester.
            final available = socket.available();
            if (available <= 0) return;
            bytes = socket.read(available);
          } on SocketException catch (error, stackTrace) {
            _handleSocketError(socket, error, stackTrace);
            return;
          }
          if (bytes == null || bytes.isEmpty) return;
          for (final byte in bytes) {
            if (byte != 10) {
              frame.add(byte);
              if (frame.length > maxFrame) {
                _failCurrentSocket(
                  socket,
                  SyncplayConnectionException('SyncPlay: frame too large'),
                );
                return;
              }
              continue;
            }
            if (frame.isEmpty) continue;
            try {
              _handleMessage(json.decode(utf8.decode(frame)), socket);
            } catch (_) {
              _generalMessageController?.addError(
                SyncplayProtocolException('SyncPlay: invalid message'),
              );
            } finally {
              frame.clear();
            }
            if (!identical(socket, _socket)) return;
          }
        }
      },
      onError: (error, stackTrace) =>
          _handleSocketError(socket, error, stackTrace),
      onDone: () => _handleSocketClosed(socket),
    );
    socket.readEventsEnabled = true;
    _flushPendingWrites(socket);
  }

  void _handleSocketError(
    RawSocket socket,
    Object error,
    StackTrace stackTrace,
  ) {
    _failCurrentSocket(
      socket,
      SyncplayConnectionException('SyncPlay: socket error: $error'),
      stackTrace,
    );
  }

  void _handleSocketClosed(RawSocket socket) {
    _failCurrentSocket(
      socket,
      SyncplayConnectionException('SyncPlay: connection closed'),
    );
  }

  void _failCurrentSocket(
    RawSocket socket,
    SyncplayConnectionException exception, [
    StackTrace? stackTrace,
  ]) {
    if (!identical(socket, _socket)) {
      return;
    }
    final handshakePending = !(_tlsHandshakeCompleter?.isCompleted ?? true);
    final closeFuture = _closeSockets(
      pendingWriteError: exception,
      stackTrace: stackTrace,
    );
    _completeTLSHandshakeError(exception, stackTrace);
    if (!handshakePending) {
      _generalMessageController?.addError(exception, stackTrace);
    }
    unawaited(closeFuture);
  }

  void _handleMessage(dynamic data, RawSocket sourceSocket) {
    if (data is! Map<String, dynamic>) return;
    final tls = data['TLS'];
    if (tls != null) {
      if (tls is Map && tls['startTLS'] == 'true') {
        unawaited(_upgradeToTLS(sourceSocket));
      } else {
        _completeTLSHandshakeError(
          SyncplayConnectionException('SyncPlay: server rejected TLS upgrade'),
        );
      }
      return;
    }
    if (data['Error'] != null) {
      _failCurrentSocket(
        sourceSocket,
        SyncplayConnectionException('SyncPlay: server rejected the session'),
      );
      return;
    }
    final hello = data['Hello'];
    if (hello is Map && _currentRoom == null) {
      final room = hello['room'];
      if (hello['username'] is! String ||
          room is! Map ||
          room['name'] is! String)
        return;
      _username = hello['username'] as String;
      _currentRoom = room['name'] as String;
      final features = hello['features'];
      _readiness = features is! Map || features['readiness'] != false;
      _generalMessageController?.add({
        'username': _username,
        'room': _currentRoom,
      });
      _runInBackground(requestRoomList());
      return;
    }
    // Stock servers may send initial playlist and user events before Hello.
    // List after Hello obtains the authoritative room/member snapshot.
    if (_currentRoom == null) return;
    final sequence = ++_eventSequence;
    final state = data['State'];
    if (state is Map) {
      final ping = state['ping'];
      if (ping is Map) {
        final timestamp = ping['latencyCalculation'];
        _lastLatencyCalculation = timestamp is num && timestamp.isFinite
            ? timestamp.toDouble()
            : null;
        final senderRtt = ping['serverRtt'];
        _serverRtt = senderRtt is num && senderRtt.isFinite
            ? senderRtt.toDouble()
            : 0.0;
        final echoed = ping['clientLatencyCalculation'];
        _updateClientRttAndFd(
          echoed is num && echoed.isFinite ? echoed.toDouble() : null,
          _serverRtt,
        );
      }
      final ignore = state['ignoringOnTheFly'];
      if (ignore is Map) {
        if (ignore['server'] is int) {
          _serverIgnoringOnTheFly = ignore['server'] as int;
          _clientIgnoringOnTheFly = 0;
        } else if (ignore['client'] == _clientIgnoringOnTheFly) {
          _clientIgnoringOnTheFly = 0;
        }
      }
      final playstate = state['playstate'];
      double? heartbeat;
      bool? heartbeatPaused;
      if (_clientIgnoringOnTheFly == 0 && playstate is Map) {
        final position = playstate['position'];
        final paused = playstate['paused'];
        if (position is num &&
            position.isFinite &&
            position >= 0 &&
            position < 1e9 &&
            paused is bool) {
          final calculated = position.toDouble() + (paused ? 0.0 : _fd);
          heartbeat = heartbeatPosition?.call(
            paused: paused,
            position: calculated,
          );
          heartbeatPaused = paused;
          _positionChangedMessageController?.add({
            'calculatedPositon': calculated,
            'position': position.toDouble(),
            'paused': paused,
            'doSeek': playstate['doSeek'] == true,
            'setBy': playstate['setBy'],
            'clientRtt': _clientRtt,
            'serverRtt': _serverRtt,
            'avrRtt': _avrRtt,
            'fd': _fd,
            'sequence': sequence,
          });
        }
      }
      // A stock server treats even an unflagged pause change as authoritative.
      // Until approved and following, reply with ping/acks only, never local playback.
      _runInBackground(
        _sendState(
          position: heartbeat,
          paused: heartbeatPaused,
          includePlaystate: heartbeat != null && _clientIgnoringOnTheFly == 0,
        ),
      );
      return;
    }
    final listed = data['List'];
    if (listed is Map) {
      final members = listed[_currentRoom];
      _roomMessageController?.add({
        'type': 'snapshot',
        'sequence': sequence,
        'members': members is Map
            ? Map<String, dynamic>.from(members)
            : <String, dynamic>{},
      });
      return;
    }
    final settings = data['Set'];
    if (settings is Map) {
      final ready = settings['ready'];
      if (ready is Map && ready['username'] is String) {
        _roomMessageController?.add({
          'type': 'ready',
          'username': ready['username'],
          'ready': ready['isReady'],
          'sequence': sequence,
        });
      }
      final users = settings['user'];
      if (users is Map) {
        for (final entry in users.entries) {
          final details = entry.value;
          if (entry.key is! String || details is! Map) continue;
          final room = details['room'];
          if (room is! Map || room['name'] != _currentRoom) continue;
          final name = entry.key as String;
          final event = details['event'];
          if (event is Map &&
              (event['joined'] == true || event['left'] == true)) {
            _roomMessageController?.add({
              'type': event['left'] == true ? 'left' : 'joined',
              'username': name,
              'sequence': sequence,
            });
          }
          final file = details['file'];
          if (file is Map && file['name'] is String) {
            if (name == _username) _currentFileName = file['name'] as String;
            _flieChangedMessageController?.add({
              'name': file['name'],
              'setBy': name,
              'sequence': sequence,
              'joined': event is Map && event['joined'] == true,
            });
          }
        }
      }
      return;
    }
    final chat = data['Chat'];
    if (chat is Map &&
        chat['message'] is String &&
        chat['username'] is String) {
      _chatMessageController?.add({
        'message': chat['message'],
        'username': chat['username'],
      });
    }
  }

  Future<void> _upgradeToTLS(RawSocket plainSocket) async {
    if (!identical(plainSocket, _socket)) {
      return;
    }
    final subscription = _socketSubscription;
    if (subscription == null) {
      _completeTLSHandshakeError(
        SyncplayConnectionException(
          'SyncPlay: TLS connection upgrade lost its socket subscription',
        ),
      );
      return;
    }
    _socketSubscription = null;
    _socket = null;
    try {
      final secureSocket = await RawSecureSocket.secure(
        plainSocket,
        subscription: subscription,
        host: _host,
      );
      if (!identical(_transportSocket, plainSocket)) {
        await _forceCloseSocket(secureSocket);
        return;
      }
      _socket = secureSocket;
      _isTLS = true;
      _setupSocketHandlers(secureSocket);
      final handshakeCompleter = _tlsHandshakeCompleter;
      if (handshakeCompleter != null && !handshakeCompleter.isCompleted) {
        handshakeCompleter.complete();
      }
    } catch (error, stackTrace) {
      await _forceCloseSocket(plainSocket);
      if (!identical(_transportSocket, plainSocket)) {
        return;
      }
      _transportSocket = null;
      final exception = SyncplayConnectionException(
        'SyncPlay: TLS connection upgrade failed: $error',
      );
      _completeTLSHandshakeError(exception, stackTrace);
    }
  }

  void _completeTLSHandshakeError(Object error, [StackTrace? stackTrace]) {
    final handshakeCompleter = _tlsHandshakeCompleter;
    if (handshakeCompleter == null || handshakeCompleter.isCompleted) {
      return;
    }
    handshakeCompleter.completeError(error, stackTrace ?? StackTrace.current);
  }

  Future<void> _sendMessage(SyncplayMessage message) async {
    final socket = _socket;
    if (_closed || socket == null) {
      throw SyncplayConnectionException('SyncPlay: not connected to server');
    }
    final jsonStr = jsonEncode(message.toJson());
    _pendingWrites.addAll(utf8.encode('$jsonStr\r\n'));
    var completer = _pendingWriteCompleter;
    if (completer == null) {
      completer = Completer<void>();
      _pendingWriteCompleter = completer;
      _restartPendingWriteTimer(socket, completer);
    }
    _flushPendingWrites(socket);
    await completer.future;
  }

  void _flushPendingWrites(RawSocket socket) {
    if (!identical(socket, _socket)) {
      return;
    }
    final completer = _pendingWriteCompleter;
    if (completer == null) {
      socket.writeEventsEnabled = false;
      return;
    }
    var madeProgress = false;
    try {
      while (_pendingWrites.isNotEmpty) {
        final written = socket.write(_pendingWrites);
        if (written <= 0) {
          if (madeProgress) {
            _restartPendingWriteTimer(socket, completer);
          }
          socket.writeEventsEnabled = true;
          return;
        }
        _pendingWrites.removeRange(0, written);
        madeProgress = true;
      }
      socket.writeEventsEnabled = false;
      _completePendingWrites();
    } catch (error, stackTrace) {
      final exception = SyncplayConnectionException(
        'SyncPlay: socket write failed: $error',
      );
      _failCurrentSocket(socket, exception, stackTrace);
    }
  }

  void _restartPendingWriteTimer(RawSocket socket, Completer<void> completer) {
    _pendingWriteTimer?.cancel();
    _pendingWriteTimer = Timer(_socketWriteTimeout, () {
      if (!identical(socket, _socket) ||
          !identical(completer, _pendingWriteCompleter) ||
          _pendingWrites.isEmpty) {
        return;
      }
      _failCurrentSocket(
        socket,
        SyncplayConnectionException('SyncPlay: socket write timed out'),
        StackTrace.current,
      );
    });
  }

  void _completePendingWrites() {
    final completer = _pendingWriteCompleter;
    _clearPendingWriteState();
    if (completer != null && !completer.isCompleted) {
      completer.complete();
    }
  }

  void _failPendingWrites(Object error, [StackTrace? stackTrace]) {
    _pendingWrites.clear();
    final completer = _pendingWriteCompleter;
    _clearPendingWriteState();
    if (completer != null && !completer.isCompleted) {
      completer.completeError(error, stackTrace ?? StackTrace.current);
    }
  }

  void _clearPendingWriteState() {
    _pendingWriteTimer?.cancel();
    _pendingWriteTimer = null;
    _pendingWriteCompleter = null;
  }

  Future<void> _sendState({
    double? position,
    bool? paused,
    bool? doSeek,
    bool stateChange = false,
    bool includePlaystate = true,
  }) {
    int? clientArck;
    int? serverAck;
    if (stateChange) {
      _clientIgnoringOnTheFly = _clientIgnoringOnTheFly + 1;
    }
    if (_serverIgnoringOnTheFly > 0) {
      serverAck = _serverIgnoringOnTheFly;
      _serverIgnoringOnTheFly = 0;
    }
    if (_clientIgnoringOnTheFly > 0) {
      clientArck = _clientIgnoringOnTheFly;
    }
    return _sendMessage(
      StateMessage(
        position: position ?? _currentPositon,
        paused: paused ?? _isPaused,
        latencyCalculation: _lastLatencyCalculation,
        clientLatencyCalculation:
            DateTime.now().millisecondsSinceEpoch / 1000.0,
        clientRtt: _clientRtt,
        setBy: _username,
        clientAck: clientArck,
        serverAck: serverAck,
        doSeek: doSeek,
        includePlaystate: includePlaystate,
      ),
    );
  }

  void _runInBackground(Future<void> future) {
    unawaited(
      future.catchError((Object error, StackTrace stackTrace) {
        if (error is! SyncplayConnectionException) {
          Error.throwWithStackTrace(error, stackTrace);
        }
      }),
    );
  }

  void _updateClientRttAndFd(double? timestamp, double senderRtt) {
    if (timestamp == null) return;

    // Calculate RTT: current time minus the passed timestamp
    double newClientRtt =
        DateTime.now().millisecondsSinceEpoch / 1000.0 - timestamp;

    // If the new RTT is less than 0, it means the server is not responding
    if (newClientRtt < 0 || newClientRtt > 30 || senderRtt < 0) return;
    _clientRtt = newClientRtt;

    // If it's the first time calculating, initialize the average RTT
    if (_avrRtt == 0) {
      _avrRtt = _clientRtt;
    }

    // Use moving average to update RTT, smooth the delay data
    _avrRtt =
        _avrRtt * _pingMovingAverageWeight +
        _clientRtt * (1 - _pingMovingAverageWeight);

    // Calculate the forward delay based on the sender's RTT
    if (senderRtt < _clientRtt) {
      _fd = _avrRtt / 2 + (_clientRtt - senderRtt);
    } else {
      _fd = _avrRtt / 2;
    }
  }
}
