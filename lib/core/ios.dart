import 'dart:async';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/plugins/ios_vpn.dart';
import 'package:flutter/foundation.dart' show kDebugMode;

import 'api/channels/ios_channel.dart';
import 'api/core_api.dart';
import 'api/core_client.dart';
import 'api/frame_channel.dart';
import 'api/rpc_core_api.dart';
import 'backend.dart';
import 'desktop/model.dart';
import 'error_message.dart';

class CoreIos extends CoreBackend {
  static CoreIos? _instance;

  final IosVpn _vpn;
  final IosFrameChannel _channel;
  final CoreClient _client;

  @override
  final CoreApi api;

  final StreamController<String> _crashController =
      StreamController<String>.broadcast();
  final StreamController<void> _transportLostController =
      StreamController<void>.broadcast();
  late final StreamSubscription<ChannelEvent> _eventsSub;
  Future<CoreLifecycleResult>? _closeOperation;
  Future<void> _lastOperation = Future<void>.value();
  int _lifecycleRevision = 0;

  bool get _closed => _closeOperation != null;

  bool get isConnected => _channel.isConnected;

  bool get isRunningInExtension => _channel.isExtensionConnected;

  bool get isLocalConnected => _channel.isLocalConnected;

  @override
  bool get isInProcess => !isRunningInExtension;

  /// Fires when an active PacketTunnel Unix socket drops unexpectedly (e.g.
  /// after iOS background suspension or extension teardown) so [IosManager]
  /// can reconcile without leaving the app stuck in a disconnected state.
  Stream<void> get transportLost => _transportLostController.stream;

  CoreIos._(this._vpn, this._channel, this._client, this.api) {
    _eventsSub = _channel.events.listen((event) {
      if (event is ChannelDisconnected &&
          !_channel.lastDisconnectWasIntentional &&
          !_closed) {
        if (_channel.lastDisconnectWasLocal) {
          commonPrint.log(
            'iOS local Core session lost (gen ${event.generation}): ${event.error}',
            logLevel: LogLevel.warning,
          );
          _crashController.add(
            coreSessionLostMessage(event.error, currentAppLocalizations),
          );
        } else {
          commonPrint.log(
            'iOS PacketTunnel IPC session dropped (gen ${event.generation}): ${event.error}',
            logLevel: LogLevel.warning,
          );
          if (!_transportLostController.isClosed) {
            _transportLostController.add(null);
          }
        }
      }
    });
  }

  factory CoreIos() {
    if (_instance case final existing?) return existing;
    final channel = IosFrameChannel();
    final client = CoreClient(channel, debug: kDebugMode);
    return _instance = CoreIos._(
      iosVpn!,
      channel,
      client,
      RpcCoreApi(client),
    );
  }

  @override
  Stream<String> get crashes => _crashController.stream;

  @override
  int get lifecycleRevision => _lifecycleRevision;

  Future<CoreLifecycleResult> _enqueue(
    Future<CoreLifecycleResult> Function(int revision) transition,
  ) {
    final revision = ++_lifecycleRevision;
    final result = _lastOperation.then((_) => transition(revision));
    _lastOperation = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  Future<CoreLifecycleResult> _requestRun(
    Future<CoreLifecycleResult> Function(int revision) transition,
  ) => _closed
      ? Future.error(StateError('iOS Core lifecycle is closed'))
      : _enqueue(transition);

  @override
  Future<CoreLifecycleResult> start() => _requestRun(_start);

  Future<CoreLifecycleResult> _start(int revision) async {
    if (_closed) {
      return CoreLifecycleResult(
        revision: revision,
        outcome: CoreLifecycleOutcome.superseded,
      );
    }
    if (_channel.generation != null) {
      return CoreLifecycleResult(
        revision: revision,
        outcome: CoreLifecycleOutcome.coalesced,
      );
    }

    final status = await _vpn.getStatus();
    final session = status.session ?? await _vpn.readSessionFile();
    if (status.connected && session != null && session.isValid) {
      try {
        await _connectExtensionWithRetry(
          socketPath: session.socketPath,
          token: session.token,
        );
        return CoreLifecycleResult(
          revision: revision,
          outcome: CoreLifecycleOutcome.applied,
        );
      } catch (error) {
        commonPrint.log(
          'iOS failed attaching to running PacketTunnel, falling back to local Core: $error',
          logLevel: LogLevel.warning,
        );
      }
    }

    _channel.connectLocal();
    return CoreLifecycleResult(
      revision: revision,
      outcome: CoreLifecycleOutcome.applied,
    );
  }

  Future<void> attachToExtension({
    required String socketPath,
    required String token,
  }) async {
    await _requestRun((revision) async {
      if (_closed) {
        return CoreLifecycleResult(
          revision: revision,
          outcome: CoreLifecycleOutcome.superseded,
        );
      }
      if (_channel.isAttachedToExtension(socketPath, token)) {
        return CoreLifecycleResult(
          revision: revision,
          outcome: CoreLifecycleOutcome.coalesced,
        );
      }
      await _connectExtensionWithRetry(socketPath: socketPath, token: token);
      return CoreLifecycleResult(
        revision: revision,
        outcome: CoreLifecycleOutcome.applied,
      );
    });
  }

  Future<void> _connectExtensionWithRetry({
    required String socketPath,
    required String token,
  }) async {
    Object? lastError;
    for (var attempt = 0; attempt < 12; attempt++) {
      if (_closed) {
        throw StateError('iOS Core lifecycle is closed');
      }
      try {
        await _channel.connectExtension(
          socketPath: socketPath,
          token: token,
          timeout: const Duration(seconds: 4),
        );
        return;
      } catch (error) {
        lastError = error;
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
    throw lastError ?? StateError('Unable to connect to PacketTunnel IPC');
  }

  Future<void> attachToLocal() async {
    await _requestRun((revision) async {
      if (_closed) {
        return CoreLifecycleResult(
          revision: revision,
          outcome: CoreLifecycleOutcome.superseded,
        );
      }
      if (_channel.isLocalConnected) {
        return CoreLifecycleResult(
          revision: revision,
          outcome: CoreLifecycleOutcome.coalesced,
        );
      }
      _channel.connectLocal();
      return CoreLifecycleResult(
        revision: revision,
        outcome: CoreLifecycleOutcome.applied,
      );
    });
  }

  @override
  Future<CoreLifecycleResult> restart() => _requestRun((revision) async {
    _channel.disconnect();
    try {
      final status = await _vpn.getStatus();
      if (status.connected) {
        await _vpn.stopVpn();
      }
    } catch (_) {}
    _channel.connectLocal();
    return CoreLifecycleResult(
      revision: revision,
      outcome: CoreLifecycleOutcome.applied,
    );
  });

  @override
  Future<CoreLifecycleResult> close() {
    return _closeOperation ??= _close();
  }

  Future<CoreLifecycleResult> _close() async {
    try {
      return await _enqueue((revision) async {
        _channel.disconnect();
        return CoreLifecycleResult(
          revision: revision,
          outcome: CoreLifecycleOutcome.applied,
        );
      });
    } finally {
      await _eventsSub.cancel();
      await _client.close();
      await _channel.close();
      await _transportLostController.close();
      await _crashController.close();
    }
  }
}

CoreIos? get coreIos => system.isIOS ? CoreIos() : null;
