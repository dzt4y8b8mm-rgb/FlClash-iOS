import 'dart:math';
import 'dart:typed_data';

import 'package:fl_clash/core/api/channels/ios_ipc_client.dart';
import 'package:fl_clash/core/desktop/ipc_auth.dart';
import 'package:test/test.dart';

void main() {
  const token = '0123456789abcdef0123456789abcdef';

  group('IpcInitiatorHandshake', () {
    test('completes mutual authentication with IpcHandshake responder', () {
      final initiator = IpcInitiatorHandshake(token, random: Random(1));
      final responder = IpcHandshake(token, random: Random(2));

      final hello = initiator.start();
      expect(hello.length, 16);
      expect(initiator.isComplete, isFalse);

      final reply = responder.receive(hello);
      expect(reply, isNotNull);
      expect(reply!.length, 48);
      expect(responder.isComplete, isFalse);

      final proof = initiator.complete(reply);
      expect(proof.length, 32);
      expect(initiator.isComplete, isTrue);

      final done = responder.receive(proof);
      expect(done, isNull);
      expect(responder.isComplete, isTrue);
    });

    test('rejects mismatched responder token', () {
      final initiator = IpcInitiatorHandshake(token, random: Random(1));
      final responder = IpcHandshake(
        'fedcba9876543210fedcba9876543210',
        random: Random(2),
      );

      final hello = initiator.start();
      final reply = responder.receive(hello)!;

      expect(() => initiator.complete(reply), throwsA(isA<IpcAuthException>()));
      expect(initiator.isComplete, isFalse);
    });
  });

  group('IpcFrameDecoder', () {
    test('decodes split and coalesced length-prefixed frames', () {
      final decoder = IpcFrameDecoder();
      final f1 = encodeIpcFrame([1, 2, 3]);
      final f2 = encodeIpcFrame([9, 8, 7, 6, 5]);
      final combined = Uint8List.fromList([...f1, ...f2]);

      expect(decoder.add(combined.sublist(0, 2)), isEmpty);
      expect(decoder.add(combined.sublist(2, 5)), isEmpty);

      final firstBatch = decoder.add(combined.sublist(5, 10));
      expect(firstBatch, hasLength(1));
      expect(firstBatch.first, [1, 2, 3]);

      final secondBatch = decoder.add(combined.sublist(10));
      expect(secondBatch, hasLength(1));
      expect(secondBatch.first, [9, 8, 7, 6, 5]);
    });
  });
}
