import 'dart:convert';

import 'package:fl_clash/models/models.dart';
import 'package:test/test.dart';

List<int> _hex(String text) => [
  for (var index = 0; index < text.length; index += 2)
    int.parse(text.substring(index, index + 2), radix: 16),
];

String _hexOf(List<int> bytes) =>
    bytes.map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();

Map<String, dynamic> _registration({bool warpEnabled = true}) => {
  'id': 'device-1',
  'token': 'token-1',
  'warp_enabled': warpEnabled,
  'config': {
    'client_id': base64.encode([1, 2, 3, 4]),
    'peers': [
      {'public_key': 'server-public-key'},
    ],
    'interface': {
      'addresses': {'v4': '172.16.0.2', 'v6': '2606:4700:110::2'},
    },
  },
};

void main() {
  group('x25519', () {
    test('matches the RFC 7748 vectors', () {
      final alicePrivate = _hex(
        '77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a',
      );
      expect(
        _hexOf(x25519PublicKey(alicePrivate)),
        '8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a',
      );
      final bobPublic = _hex(
        'de9edb7d7b7dc1b4d35b61c2ece435373f8343c85b78674dadfc7e146f882b4f',
      );
      expect(
        _hexOf(x25519(alicePrivate, bobPublic)),
        '4a5d9d5ba4ce2de1728e3bf480350f25e07e21c947d19e3376f09b3c1e161742',
      );
    });
  });

  group('registerWarpDevice', () {
    test('parses the registration and derives reserved bytes', () async {
      final calls = <String>[];
      final device = await registerWarpDevice(
        (method, url, headers, body) async {
          calls.add('$method $url');
          expect(headers['CF-Client-Version'], 'a-6.35-4471');
          final sent = json.decode(body!) as Map<String, dynamic>;
          expect(sent['key_type'], 'curve25519');
          expect(sent['warp_enabled'], isTrue);
          return (status: 200, body: json.encode(_registration()));
        },
        privateKeyBytes: List.filled(32, 7),
        serialNumber: '0123456789abcdef',
      );

      expect(calls, ['POST https://api.cloudflareclient.com/v0a4471/reg']);
      expect(device.reserved, [1, 2, 3]);
      expect(device.ipv4, '172.16.0.2');
      expect(device.serverPublicKey, 'server-public-key');
      expect(device.deviceId, 'device-1');
    });

    test('patches warp_enabled on when registration leaves it off', () async {
      final calls = <String>[];
      final device = await registerWarpDevice((
        method,
        url,
        headers,
        body,
      ) async {
        calls.add(method);
        if (method == 'PATCH') {
          expect(headers['Authorization'], 'Bearer token-1');
          return (status: 200, body: json.encode(_registration()));
        }
        return (
          status: 200,
          body: json.encode(_registration(warpEnabled: false)),
        );
      }, privateKeyBytes: List.filled(32, 7));

      expect(calls, ['POST', 'PATCH']);
      expect(device.ipv4, '172.16.0.2');
    });

    test('walks version paths past a rate limit', () async {
      final urls = <String>[];
      final device = await registerWarpDevice((
        method,
        url,
        headers,
        body,
      ) async {
        urls.add(url);
        if (urls.length == 1) {
          return (status: 429, body: 'error code: 1015');
        }
        return (status: 200, body: json.encode(_registration()));
      }, privateKeyBytes: List.filled(32, 7));

      expect(urls, [
        'https://api.cloudflareclient.com/v0a4471/reg',
        'https://api.cloudflareclient.com/v0a2158/reg',
      ]);
      expect(device.deviceId, 'device-1');
    });

    test('throws when every version path fails', () async {
      await expectLater(
        registerWarpDevice(
          (method, url, headers, body) async => (status: 500, body: 'nope'),
          privateKeyBytes: List.filled(32, 7),
        ),
        throwsA(isA<WarpRegistrationException>()),
      );
    });
  });

  group('warpCarrierDefinitions', () {
    final device = WarpDevice(
      privateKey: base64.encode(List.filled(32, 7)),
      reserved: const [1, 2, 3],
      ipv4: '172.16.0.2',
      ipv6: '2606:4700:110::2',
      serverPublicKey: 'server-public-key',
      deviceId: 'device-1',
      token: 'token-1',
      registeredAt: DateTime(2026),
    );

    test('builds twelve staggered wireguard slots', () {
      final definitions = warpCarrierDefinitions(device);

      expect(definitions, hasLength(warpCarrierProxyCount));
      expect(definitions.first['name'], '免费 WARP 1');
      expect(definitions.first['type'], 'wireguard');
      expect(definitions.first['ip'], '172.16.0.2');
      expect(definitions.first['mtu'], 1280);
      final peer =
          (definitions.first['peers'] as List).single as Map<String, dynamic>;
      expect(peer['server'], '162.159.192.1');
      expect(peer['port'], 2408);
      expect(peer['reserved'], [1, 2, 3]);
      expect(peer['allowed-ips'], ['0.0.0.0/0', '::/0']);
      expect(peer['persistent-keepalive'], 25);
      final ports = {
        for (final definition in definitions)
          ((definition['peers'] as List).single
              as Map<String, dynamic>)['port'],
      };
      expect(ports.length, greaterThan(1));
      expect(
        definitions
            .take(6)
            .every(
              (definition) => !definition.containsKey('amnezia-wg-option'),
            ),
        isTrue,
      );
      final amnezia =
          definitions[6]['amnezia-wg-option'] as Map<String, dynamic>;
      expect(amnezia['jc'], inInclusiveRange(4, 6));
      expect(amnezia['jmin'], inInclusiveRange(10, 50));
      expect(amnezia['s1'], 0);
      expect(amnezia['h1'], '1');
    });

    test('device record round-trips through json', () {
      final restored = WarpDevice.fromJson(device.toJson());
      expect(restored?.privateKey, device.privateKey);
      expect(restored?.reserved, [1, 2, 3]);
      expect(restored?.registeredAt, device.registeredAt);
      expect(WarpDevice.fromJson('junk'), isNull);
    });
  });

  group('masque carrier', () {
    test('p256 scalar one yields the generator point', () {
      final scalar = List<int>.filled(32, 0)..[31] = 1;
      final keyPair = p256KeyPair(scalar);
      final spki = base64.decode(keyPair.spki);
      expect(spki, hasLength(91));
      expect(
        _hexOf(spki.sublist(26)),
        '046b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296'
        '4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5',
      );
      final sec1 = base64.decode(keyPair.sec1);
      expect(sec1, hasLength(121));
      expect(sec1.sublist(7, 39), scalar);
      expect(sec1.sublist(56), spki.sublist(26));
    });

    test('registers via throwaway wireguard then masque patch', () async {
      final calls = <(String, String, String?)>[];
      Future<WarpHttpResponse> http(
        String method,
        String url,
        Map<String, String> headers,
        String? body,
      ) async {
        calls.add((method, url, body));
        if (method == 'POST') {
          return (status: 200, body: json.encode(_registration()));
        }
        final patch = json.decode(body!) as Map<String, dynamic>;
        expect(patch['key_type'], 'secp256r1');
        expect(patch['tunnel_type'], 'masque');
        expect(base64.decode(patch['key'] as String), hasLength(91));
        expect(headers['Authorization'], 'Bearer token-1');
        return (
          status: 200,
          body: json.encode({
            'id': 'device-1',
            'token': 'token-2',
            'config': {
              'peers': [
                {
                  'public_key':
                      '-----BEGIN PUBLIC KEY-----\nedge-key\n-----END PUBLIC KEY-----',
                },
              ],
              'interface': {
                'addresses': {'v4': '172.16.0.2', 'v6': '2606:4700:110::2'},
              },
            },
          }),
        );
      }

      final device = await registerMasqueDevice(
        http,
        privateKeyBytes: List<int>.filled(32, 7),
      );

      expect(calls.map((call) => call.$1), ['POST', 'PATCH']);
      expect(calls.last.$2, contains('/reg/device-1'));
      expect(device.serverPublicKey, 'edge-key');
      expect(device.ipv4, '172.16.0.2');
      expect(base64.decode(device.privateKey), hasLength(121));
      final restored = WarpMasqueDevice.fromJson(device.toJson());
      expect(restored?.privateKey, device.privateKey);
    });

    test('builds h3 then h2 slots', () {
      final device = WarpMasqueDevice(
        privateKey: 'sec1',
        serverPublicKey: 'edge',
        ipv4: '172.16.0.2',
        ipv6: '2606:4700:110::2',
        deviceId: 'd',
        token: 't',
        registeredAt: DateTime(2026),
      );
      final definitions = warpMasqueDefinitions(device);

      expect(definitions, hasLength(28));
      expect(definitions.first['name'], '免费 WARP H3 1');
      expect(definitions.first['type'], 'masque');
      expect(definitions.first.containsKey('network'), isFalse);
      expect(definitions.first['server'], '162.159.198.1');
      expect(definitions.first['port'], 443);
      expect(definitions.first.containsKey('sni'), isFalse);
      expect(definitions[1]['sni'], 'www.apple.com');
      expect(definitions.first['ip'], '172.16.0.2/32');
      expect(definitions.first['ipv6'], '2606:4700:110::2/128');
      expect(
        definitions
            .where((definition) => !definition.containsKey('network'))
            .every(
              (definition) =>
                  definition['server'] == '162.159.198.1' ||
                  definition['server'] == '162.159.198.2',
            ),
        isTrue,
      );
      expect(definitions[14]['name'], '免费 WARP H2 1');
      expect(definitions[14]['network'], 'h2');
      expect(definitions[14]['server'], '162.159.198.2');
      expect(definitions[14]['port'], 443);
      expect(
        definitions.every(
          (definition) => isWarpCarrierProxyName(definition['name'] as String),
        ),
        isTrue,
      );
    });
  });

  group('carrier naming', () {
    test('team slots are named apart from free slots', () {
      final device = WarpMasqueDevice(
        privateKey: 'sec1',
        serverPublicKey: 'edge',
        ipv4: '172.16.0.2',
        ipv6: '',
        deviceId: 'd',
        token: 't',
        registeredAt: DateTime(2026),
      );
      final team = warpTeamMasqueDefinitions(device);
      expect(team.first['name'], '团队 WARP H3 1');
      expect(
        team.every(
          (definition) => isWarpCarrierProxyName(definition['name'] as String),
        ),
        isTrue,
      );
      expect(isWarpCarrierProxyName('WARP H3 1'), isTrue);
    });

    test('legacy slots migrate to the new name keeping id and order', () {
      final legacy = CustomProxy.fromDefinition({
        'name': 'WARP H3 1',
        'type': 'masque',
      }, id: 42).copyWith(order: 'a0');
      final refreshed = refreshedWarpCarrierProxies(
        [legacy],
        [
          {'name': '团队 WARP H3 1', 'type': 'masque', 'server': 'x'},
        ],
      );
      expect(refreshed.single.id, 42);
      expect(refreshed.single.order, 'a0');
      expect(refreshed.single.name, '团队 WARP H3 1');
    });
  });

  group('zero trust team', () {
    const jwt = 'eyJhbGciOiJSUzI1NiJ9.eyJlbWFpbCI6ImFAYi5jIn0.signature-part';

    test('parses pasted enrollment url and bare jwt', () {
      final url = parseWarpTeamEnrollment(
        'com.cloudflare.warp://dumors.cloudflareaccess.com/auth?token=$jwt',
      );
      expect(url?.team, 'dumors');
      expect(url?.token, jwt);
      final bare = parseWarpTeamEnrollment('  $jwt  ');
      expect(bare?.team, isNull);
      expect(bare?.token, jwt);
      final onclick = parseWarpTeamEnrollment(
        "window.location = 'com.cloudflare.warp://dumors"
        ".cloudflareaccess.com/auth?token=$jwt';",
      );
      expect(onclick?.team, 'dumors');
      expect(onclick?.token, jwt);
      expect(parseWarpTeamEnrollment('hello'), isNull);
    });

    test('registers team masque with jwt assertion header', () async {
      final calls = <(String, String, Map<String, String>)>[];
      Future<WarpHttpResponse> http(
        String method,
        String url,
        Map<String, String> headers,
        String? body,
      ) async {
        calls.add((method, url, headers));
        final payload = json.decode(body!) as Map<String, dynamic>;
        expect(payload['type'], 'linux');
        expect(payload['key_type'], 'secp256r1');
        expect(payload['tunnel_type'], 'masque');
        expect(payload['multi_user_enabled'], isTrue);
        expect(payload.containsKey('physical_device_id'), isTrue);
        expect(payload['physical_device_id'], isNull);
        return (status: 200, body: json.encode({'result': _registration()}));
      }

      final device = await registerTeamMasqueDevice(
        http,
        jwt: jwt,
        team: 'dumors',
        privateKeyBytes: List<int>.filled(32, 7),
      );

      expect(calls, hasLength(1));
      expect(calls.single.$1, 'POST');
      expect(calls.single.$2, 'https://api.devices.cloudflare.com/v0/reg');
      expect(calls.single.$3['Cf-Access-Jwt-Assertion'], jwt);
      expect(device.ipv4, '172.16.0.2');
      final definitions = warpTeamMasqueDefinitions(device);
      expect(definitions, hasLength(16));
      expect(definitions.first['server'], '162.159.197.1');
      expect(definitions.first['sni'], 'zt-masque.cloudflareclient.com');
    });

    test('server error detail reaches the message', () async {
      Future<WarpHttpResponse> http(
        String method,
        String url,
        Map<String, String> headers,
        String? body,
      ) async => (status: 400, body: '{"errors":[{"message":"bad key"}]}');

      await expectLater(
        registerTeamWarpDevice(http, jwt: jwt, team: 'dumors'),
        throwsA(
          isA<WarpRegistrationException>().having(
            (e) => e.message,
            'message',
            contains('400'),
          ),
        ),
      );
    });

    test('parses official client registration storage', () {
      final json = parseOfficialWarpRegistration(
        '{"registration_id":"dev-1","api_token":"tok-1"}',
      );
      expect(json?.deviceId, 'dev-1');
      expect(json?.apiToken, 'tok-1');
      final xml = parseOfficialWarpRegistration(
        '<correlation_id>dev-2</correlation_id>'
        '<warp_token>tok-2</warp_token>',
      );
      expect(xml?.deviceId, 'dev-2');
      expect(parseOfficialWarpRegistration('{}'), isNull);
    });

    test('expired token is named as such', () async {
      Future<WarpHttpResponse> http(
        String method,
        String url,
        Map<String, String> headers,
        String? body,
      ) async => (status: 401, body: 'unauthorized');

      await expectLater(
        registerTeamWarpDevice(http, jwt: jwt, team: 'dumors'),
        throwsA(isA<WarpTeamTokenExpiredException>()),
      );
    });
  });
}
