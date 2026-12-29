import 'dart:math';
import 'dart:typed_data';

import 'package:fl_clash/common/recipe.dart';
import 'package:fl_clash/core/api/channels/ios_ipc_client.dart';
import 'package:fl_clash/core/desktop/ipc_auth.dart';
import 'package:fl_clash/core/service_probe.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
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

  group('Direct IP parsers', () {
    test('parses ipip.net mainland China and Hong Kong responses', () {
      final cn = parseIpipNetJson({
        'ret': 'ok',
        'data': {
          'ip': '114.114.114.114',
          'location': ['中国', '江苏', '南京', '', '电信'],
        },
      });
      expect(cn.ip, '114.114.114.114');
      expect(cn.countryCode, 'CN');

      final hk = parseIpipNetJson({
        'ret': 'ok',
        'data': {
          'ip': '1.2.3.4',
          'location': ['中国', '香港', '', '', ''],
        },
      });
      expect(hk.ip, '1.2.3.4');
      expect(hk.countryCode, 'HK');
    });

    test('parses realip.cc responses with and without iso_code', () {
      final full = parseRealIpJson({
        'ip': '223.5.5.5',
        'iso_code': 'CN',
      });
      expect(full.ip, '223.5.5.5');
      expect(full.countryCode, 'CN');

      final bare = parseRealIpJson({'ip': '223.6.6.6'});
      expect(bare.ip, '223.6.6.6');
      expect(bare.countryCode, '');
    });
  });

  group('iOS recipe defaults', () {
    test('disables redir and tproxy transparent ports on iOS', () {
      expect(transparentPortsOf('ios'), (redir: false, tproxy: false));
    });

    test('clears desktop interface-name and routing-mark on iOS', () {
      final patch = recipePatchOf(
        const PatchInputs(
          patchConfig: PatchClashConfig(
            interfaceNameMode: InterfaceNameMode.custom,
            interfaceName: 'en0',
            routingMark: 6666,
          ),
          bypassPrivateRoute: true,
          appendSystemDns: false,
          os: 'ios',
          defaultUA: 'FlClash-Test',
        ),
      );
      final byPath = {
        for (final entry in patch) entry.path.join('/'): entry.value,
      };
      expect(byPath['interface-name'], '');
      expect(byPath['routing-mark'], 0);
    });
  });
}
