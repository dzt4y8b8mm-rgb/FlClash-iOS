import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/core/api/channels/ffi_channel.dart';
import 'package:fl_clash/core/api/channels/ios_ipc_client.dart';
import 'package:fl_clash/core/api/errors.dart';
import 'package:fl_clash/core/api/frame_channel.dart';
import 'package:fl_clash/enum/enum.dart';

/// Binds `Concord.framework` inside the iOS host app for in-process operation
/// whenever the PacketTunnel extension is not active.
final class IosConcordLibrary implements ConcordLibrary {
  final int Function(Pointer<Void>) _start;
  final int Function(Pointer<Void>) _initialize;
  final int Function(int) _open;
  final int Function(int, Pointer<Uint8>, int) _send;
  final void Function(int) _close;

  IosConcordLibrary._(
    this._start,
    this._initialize,
    this._open,
    this._send,
    this._close,
  );

  factory IosConcordLibrary.open() {
    DynamicLibrary library;
    try {
      library = DynamicLibrary.open('Concord.framework/Concord');
    } catch (_) {
      library = DynamicLibrary.process();
    }
    return IosConcordLibrary._(
      library.lookupFunction<
        Int32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('concord_start', isLeaf: true),
      library.lookupFunction<
        Int32 Function(Pointer<Void>),
        int Function(Pointer<Void>)
      >('concord_init_dart_api', isLeaf: true),
      library.lookupFunction<Uint64 Function(Int64), int Function(int)>(
        'concord_open',
        isLeaf: true,
      ),
      library.lookupFunction<
        Int32 Function(Uint64, Pointer<Uint8>, UintPtr),
        int Function(int, Pointer<Uint8>, int)
      >('concord_send', isLeaf: true),
      library.lookupFunction<Void Function(Uint64), void Function(int)>(
        'concord_close',
        isLeaf: true,
      ),
    );
  }

  @override
  bool initialize() {
    if (_start(nullptr) != 0) {
      return false;
    }
    return _initialize(NativeApi.initializeApiDLData) == 0;
  }

  @override
  int open(SendPort port) => _open(port.nativePort);

  @override
  bool send(int session, Uint8List frame) {
    final buffer = calloc<Uint8>(frame.length);
    try {
      buffer.asTypedList(frame.length).setAll(0, frame);
      return _send(session, buffer, frame.length) != 0;
    } finally {
      calloc.free(buffer);
    }
  }

  @override
  void close(int session) => _close(session);

  @override
  int get vmPostCObjectAddress => NativeApi.postCObject.address;

  @override
  bool vmAcceptsNativePost(SendPort port) => postNullFromNative(port);
}

enum _IosChannelMode { disconnected, local, extension }

/// Dual-transport frame channel for iOS:
/// - In-process `Concord.framework` via FFI when VPN is disconnected.
/// - Authenticated Unix socket (`concord-ipc/1` Initiator) to `PacketTunnel`
///   when VPN is active.
final class IosFrameChannel implements SessionFrameChannel {
  final FfiFrameChannel _local;
  final StreamController<Uint8List> _frames =
      StreamController<Uint8List>.broadcast();
  final StreamController<ChannelEvent> _events =
      StreamController<ChannelEvent>.broadcast();

  StreamSubscription<Uint8List>? _localFramesSub;
  StreamSubscription<ChannelEvent>? _localEventsSub;
  StreamSubscription<Uint8List>? _extFramesSub;

  IosUnixSocketConnection? _extConnection;
  String? _extSocketPath;
  String? _extToken;
  _IosChannelMode _mode = _IosChannelMode.disconnected;
  int _generation = 0;
  bool _connected = false;
  bool _intentionalDisconnect = false;
  bool _lastDisconnectWasLocal = false;
  bool _closed = false;

  IosFrameChannel({ConcordLibrary Function()? localLibrary})
    : _local = FfiFrameChannel(
        library: localLibrary ?? IosConcordLibrary.open,
      ) {
    _localFramesSub = _local.frames.listen((frame) {
      if (_mode == _IosChannelMode.local && !_frames.isClosed) {
        _frames.add(frame);
      }
    });
    _localEventsSub = _local.events.listen((event) {
      if (_mode != _IosChannelMode.local) return;
      switch (event) {
        case ChannelConnected():
          break;
        case ChannelDisconnected(:final error):
          if (_connected) {
            _lastDisconnectWasLocal = true;
            _connected = false;
            _mode = _IosChannelMode.disconnected;
            _events.add(ChannelDisconnected(_generation, error: error));
          }
      }
    });
  }

  bool get isConnected => _connected;

  bool get isExtensionConnected =>
      _connected && _mode == _IosChannelMode.extension;

  bool isAttachedToExtension(String socketPath, String token) =>
      isExtensionConnected &&
      _extSocketPath == socketPath &&
      _extToken == token &&
      _extConnection != null &&
      !_extConnection!.isClosed;

  bool get isLocalConnected => _connected && _mode == _IosChannelMode.local;

  bool get lastDisconnectWasIntentional => _intentionalDisconnect;

  bool get lastDisconnectWasLocal => _lastDisconnectWasLocal;

  @override
  Stream<Uint8List> get frames => _frames.stream;

  @override
  Stream<ChannelEvent> get events => _events.stream;

  @override
  int? get generation => _connected ? _generation : null;

  @override
  void connect() {
    connectLocal();
  }

  void connectLocal() {
    if (_closed) {
      throw StateError('iOS frame channel is closed');
    }
    if (_connected && _mode == _IosChannelMode.local) {
      return;
    }
    _teardownActive(intentional: true);
    _intentionalDisconnect = false;
    _mode = _IosChannelMode.local;
    _local.connect();
    _connected = true;
    _generation++;
    commonPrint.log('iOS Core channel connected (local FFI, gen $_generation)');
    _events.add(ChannelConnected(_generation));
  }

  Future<void> connectExtension({
    required String socketPath,
    required String token,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    if (_closed) {
      throw StateError('iOS frame channel is closed');
    }
    if (isAttachedToExtension(socketPath, token)) {
      return;
    }
    final conn = await IosUnixSocketConnection.connect(
      socketPath: socketPath,
      token: token,
      timeout: timeout,
    );
    if (_closed) {
      await conn.close();
      throw StateError('iOS frame channel is closed');
    }
    _teardownActive(intentional: true);
    _intentionalDisconnect = false;
    _extConnection = conn;
    _extSocketPath = socketPath;
    _extToken = token;
    _mode = _IosChannelMode.extension;
    _connected = true;
    final gen = ++_generation;

    _extFramesSub = conn.frames.listen((frame) {
      if (_mode == _IosChannelMode.extension &&
          identical(_extConnection, conn) &&
          !_frames.isClosed) {
        _frames.add(frame);
      }
    });

    unawaited(
      conn.closed.then((error) {
        if (!identical(_extConnection, conn)) return;
        _extConnection = null;
        _extSocketPath = null;
        _extToken = null;
        final sub = _extFramesSub;
        _extFramesSub = null;
        unawaited(sub?.cancel());
        if (_connected && _mode == _IosChannelMode.extension) {
          _lastDisconnectWasLocal = false;
          _connected = false;
          _mode = _IosChannelMode.disconnected;
          if (!_events.isClosed) {
            _events.add(
              ChannelDisconnected(
                gen,
                error: error ??
                    const CoreMethodException(
                      code: 'transport_disconnected',
                      message: 'PacketTunnel IPC disconnected',
                    ),
              ),
            );
          }
        }
      }),
    );

    commonPrint.log(
      'iOS Core channel connected (PacketTunnel IPC, gen $gen)',
      logLevel: LogLevel.info,
    );
    _events.add(ChannelConnected(gen));
  }

  void _teardownActive({required bool intentional, Object? error}) {
    final wasConnected = _connected;
    final prevGen = _generation;
    final prevMode = _mode;

    _intentionalDisconnect = intentional;
    _lastDisconnectWasLocal = prevMode == _IosChannelMode.local;
    _connected = false;
    _mode = _IosChannelMode.disconnected;

    if (prevMode == _IosChannelMode.local) {
      _local.disconnect(error);
    } else if (prevMode == _IosChannelMode.extension) {
      final conn = _extConnection;
      _extConnection = null;
      _extSocketPath = null;
      _extToken = null;
      final sub = _extFramesSub;
      _extFramesSub = null;
      unawaited(sub?.cancel());
      if (conn != null) {
        unawaited(conn.close());
      }
    }

    if (wasConnected && !_events.isClosed) {
      _events.add(ChannelDisconnected(prevGen, error: error));
    }
  }

  @override
  void disconnect([Object? error]) {
    _teardownActive(intentional: error == null, error: error);
  }

  @override
  Future<int> waitUntilConnected(Duration timeout) {
    final live = generation;
    if (live != null) {
      return Future.value(live);
    }
    return events
        .firstWhere((event) => event is ChannelConnected)
        .then((event) => (event as ChannelConnected).generation)
        .timeout(timeout);
  }

  @override
  void send(List<int> frame) {
    if (!_connected) {
      throw StateError('iOS Core session is closed');
    }
    switch (_mode) {
      case _IosChannelMode.local:
        _local.send(frame);
      case _IosChannelMode.extension:
        final conn = _extConnection;
        if (conn == null || conn.isClosed) {
          throw StateError('PacketTunnel IPC session is closed');
        }
        conn.send(frame);
      case _IosChannelMode.disconnected:
        throw StateError('iOS Core session is disconnected');
    }
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _teardownActive(intentional: true);
    await _localFramesSub?.cancel();
    await _localEventsSub?.cancel();
    await _local.close();
    await _frames.close();
    await _events.close();
  }
}
