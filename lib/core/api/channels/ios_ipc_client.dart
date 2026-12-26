import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:fl_clash/core/desktop/ipc_auth.dart';

const _nonceLength = 16;
const _proofLength = 32;
const _responderReplyLength = _nonceLength + _proofLength;
const _label = 'concord-ipc/1';
const _initiatorRole = 1;
const _responderRole = 2;
const _maxFrameBytes = 1 << 30;

/// Encodes one raw message as a 4-byte little-endian length prefix followed by
/// the payload, matching `concord_ipc::FramedWriter`.
Uint8List encodeIpcFrame(List<int> payload) {
  final out = Uint8List(4 + payload.length);
  ByteData.sublistView(out).setUint32(0, payload.length, Endian.little);
  out.setRange(4, out.length, payload);
  return out;
}

/// Incremental decoder for 4-byte little-endian length-prefixed IPC frames.
final class IpcFrameDecoder {
  final BytesBuilder _buffer = BytesBuilder(copy: false);
  final int maxFrameBytes;

  IpcFrameDecoder({this.maxFrameBytes = _maxFrameBytes});

  List<Uint8List> add(List<int> chunk) {
    if (chunk.isEmpty) return const [];
    _buffer.add(chunk);
    var data = _buffer.takeBytes();
    var offset = 0;
    final frames = <Uint8List>[];

    while (data.length - offset >= 4) {
      final length = ByteData.sublistView(
        data,
        offset,
        offset + 4,
      ).getUint32(0, Endian.little);
      if (length > maxFrameBytes) {
        throw FormatException('IPC frame length $length exceeds limit');
      }
      if (data.length - offset - 4 < length) {
        break;
      }
      frames.add(Uint8List.fromList(data.sublist(offset + 4, offset + 4 + length)));
      offset += 4 + length;
    }

    if (offset < data.length) {
      _buffer.add(Uint8List.sublistView(data, offset));
    }
    return frames;
  }
}

/// The dialing (Initiator) half of `concord-ipc/1`, used by the iOS host app
/// when connecting to `concord_listen` inside the PacketTunnel extension.
final class IpcInitiatorHandshake {
  final List<int> _key;
  final Random _random;
  Uint8List? _initiatorNonce;
  bool _complete = false;

  IpcInitiatorHandshake(String token, {Random? random})
    : _key = utf8.encode(token),
      _random = random ?? Random.secure();

  bool get isComplete => _complete;

  /// First frame sent by the initiator: 16 random bytes.
  Uint8List start() {
    if (_initiatorNonce != null) {
      throw const IpcAuthException('handshake already started');
    }
    final nonce = Uint8List.fromList(
      List<int>.generate(_nonceLength, (_) => _random.nextInt(256)),
    );
    _initiatorNonce = nonce;
    return nonce;
  }

  /// Processes the responder's 48-byte `responder_nonce || responder_proof`
  /// frame and returns the initiator's 32-byte proof frame.
  Uint8List complete(List<int> responderFrame) {
    if (_complete) {
      throw const IpcAuthException('handshake already complete');
    }
    final initiatorNonce = _initiatorNonce;
    if (initiatorNonce == null) {
      throw const IpcAuthException('handshake has not started');
    }
    if (responderFrame.length != _responderReplyLength) {
      throw const IpcAuthException('the peer sent a malformed handshake reply');
    }
    final responderNonce = responderFrame.sublist(0, _nonceLength);
    final peerProof = responderFrame.sublist(_nonceLength);
    final expected = _proof(_responderRole, initiatorNonce, responderNonce);
    if (!_constantTimeEquals(expected, peerProof)) {
      throw const IpcAuthException('the peer does not know the session token');
    }
    _complete = true;
    return Uint8List.fromList(
      _proof(_initiatorRole, initiatorNonce, responderNonce),
    );
  }

  List<int> _proof(int role, List<int> initiator, List<int> responder) {
    final data = BytesBuilder(copy: false)
      ..add(utf8.encode(_label))
      ..addByte(role)
      ..add(initiator)
      ..add(responder);
    return Hmac(sha256, _key).convert(data.takeBytes()).bytes;
  }
}

bool _constantTimeEquals(List<int> expected, List<int> actual) {
  var difference = expected.length ^ actual.length;
  for (var index = 0; index < expected.length; index++) {
    final other = index < actual.length ? actual[index] : 0;
    difference |= expected[index] ^ other;
  }
  return difference == 0;
}

/// Authenticated Unix domain socket client talking to Concord's `concord_listen`.
final class IosUnixSocketConnection {
  final Socket _socket;
  final StreamController<Uint8List> _frames =
      StreamController<Uint8List>.broadcast();
  final Completer<Object?> _closed = Completer<Object?>();
  late final StreamSubscription<Uint8List> _subscription;
  final IpcFrameDecoder _decoder = IpcFrameDecoder();
  bool _isClosed = false;

  IosUnixSocketConnection._(this._socket);

  Stream<Uint8List> get frames => _frames.stream;

  Future<Object?> get closed => _closed.future;

  bool get isClosed => _isClosed;

  static Future<IosUnixSocketConnection> connect({
    required String socketPath,
    required String token,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final socket = await Socket.connect(
      InternetAddress(socketPath, type: InternetAddressType.unix),
      0,
      timeout: timeout,
    );
    final connection = IosUnixSocketConnection._(socket);
    try {
      await connection._handshake(token, timeout);
      return connection;
    } catch (_) {
      await connection.close();
      rethrow;
    }
  }

  Future<void> _handshake(String token, Duration timeout) async {
    final handshake = IpcInitiatorHandshake(token);
    final ready = Completer<void>();

    _subscription = _socket.listen(
      (chunk) {
        try {
          final incoming = _decoder.add(chunk);
          for (final frame in incoming) {
            if (!handshake.isComplete) {
              final proof = handshake.complete(frame);
              _socket.add(encodeIpcFrame(proof));
              if (!ready.isCompleted) {
                ready.complete();
              }
            } else if (!_frames.isClosed) {
              _frames.add(frame);
            }
          }
        } catch (error) {
          if (!ready.isCompleted) {
            ready.completeError(error);
          }
          _finish(error);
        }
      },
      onError: (Object error) {
        if (!ready.isCompleted) {
          ready.completeError(error);
        }
        _finish(error);
      },
      onDone: () {
        final error = handshake.isComplete
            ? null
            : const IpcAuthException('the peer closed before handshake ended');
        if (!ready.isCompleted) {
          ready.completeError(error!);
        }
        _finish(error);
      },
      cancelOnError: true,
    );

    _socket.add(encodeIpcFrame(handshake.start()));
    await ready.future.timeout(timeout);
  }

  void send(List<int> frame) {
    if (_isClosed) {
      throw StateError('iOS IPC socket is closed');
    }
    _socket.add(encodeIpcFrame(frame));
  }

  void _finish(Object? error) {
    if (_isClosed) return;
    _isClosed = true;
    if (!_closed.isCompleted) {
      _closed.complete(error);
    }
    unawaited(_frames.close());
  }

  Future<void> close() async {
    if (!_isClosed) {
      _isClosed = true;
      if (!_closed.isCompleted) {
        _closed.complete(null);
      }
    }
    try {
      await _subscription.cancel();
    } catch (_) {}
    try {
      _socket.destroy();
    } catch (_) {}
    if (!_frames.isClosed) {
      await _frames.close();
    }
  }
}
