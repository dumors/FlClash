import 'dart:convert';

import 'package:fl_clash/models/models.dart';
import 'package:test/test.dart';

String _config({
  String proto = 'tcp',
  String remote = '203.0.113.10 443',
  bool ca = true,
  bool certKey = false,
  bool tlsAuth = false,
  bool tlsCryptV2 = false,
}) {
  return [
    'client',
    'dev tun',
    'proto $proto',
    'remote $remote',
    'cipher AES-256-GCM',
    'data-ciphers AES-256-GCM:AES-128-GCM',
    'auth SHA256',
    'comp-lzo adaptive',
    'ping 10',
    'ping-restart 60',
    if (tlsAuth) 'key-direction 1',
    if (ca) '<ca>\nCA-PEM\n</ca>',
    if (certKey) '<cert>\nCERT-PEM\n</cert>',
    if (certKey) '<key>\nKEY-PEM\n</key>',
    if (tlsAuth) '<tls-auth>\nTLS-PEM\n</tls-auth>',
    if (tlsCryptV2) '<tls-crypt-v2>\nV2-PEM\n</tls-crypt-v2>',
  ].join('\n');
}

String _row({
  String host = 'home-host',
  String ip = '203.0.113.10',
  int score = 1000,
  int ping = 10,
  String country = 'JP',
  int sessions = 5,
  int speed = 1000000,
  String operator = 'home user',
  String? config,
}) {
  final encoded = base64.encode(utf8.encode(config ?? _config()));
  return '$host,$ip,$score,$ping,$speed,Country,$country,$sessions,100,10,1000,2days,$operator,msg,$encoded';
}

void main() {
  group('homeExitDefinitions', () {
    test('parses a volunteer into an openvpn slot definition', () {
      final definitions = homeExitDefinitions(
        '*vpngate\n#HostName,IP,Score\n${_row(config: _config(certKey: true, tlsAuth: true))}\n',
      );

      expect(definitions, hasLength(1));
      final definition = definitions.single;
      expect(definition['name'], '家宽 1');
      expect(definition['type'], 'openvpn');
      expect(definition['server'], '203.0.113.10');
      expect(definition['port'], 443);
      expect(definition['proto'], 'tcp');
      expect(definition['username'], 'vpn');
      expect(definition['ca'], 'CA-PEM');
      expect(definition['cert'], 'CERT-PEM');
      expect(definition['key'], 'KEY-PEM');
      expect(definition['tls-auth'], 'TLS-PEM');
      expect(definition['key-direction'], '1');
      expect(definition['cipher'], 'AES-256-GCM');
      expect(definition['data-ciphers'], ['AES-256-GCM', 'AES-128-GCM']);
      expect(definition['auth'], 'SHA256');
      expect(definition['comp-lzo'], 'adaptive');
      expect(definition['ping'], 10);
      expect(definition['ping-restart'], 60);
      expect(definition['handshake-timeout'], 30);
    });

    test('tls-crypt-v2 passes through alone, dropping tls-auth', () {
      final definition = homeExitDefinitions(
        _row(config: _config(tlsAuth: true, tlsCryptV2: true)),
      ).single;

      expect(definition['tls-crypt-v2'], 'V2-PEM');
      expect(definition, isNot(contains('tls-auth')));
      expect(definition, isNot(contains('tls-crypt')));
      expect(definition, isNot(contains('key-direction')));
    });

    test('rejects udp, academic, unsupported, busy and ca-less rows', () {
      final csv = [
        _row(
          ip: '203.0.113.1',
          config: _config(proto: 'udp'),
        ),
        _row(ip: '203.0.113.2', operator: 'Example University'),
        _row(ip: '203.0.113.3', country: 'HK'),
        _row(ip: '203.0.113.4', sessions: 41),
        _row(ip: '203.0.113.5', config: _config(ca: false)),
        _row(ip: '203.0.113.6', operator: 'cloud hosting'),
      ].join('\n');

      expect(homeExitDefinitions(csv), isEmpty);
    });

    test('round-robins countries and keeps one exit per /24', () {
      String row(String ip, int score, [String country = 'JP']) => _row(
        ip: ip,
        score: score,
        country: country,
        config: _config(remote: '$ip 443'),
      );
      final csv = [
        row('203.0.113.1', 900),
        row('203.0.113.2', 800),
        row('198.51.100.1', 700, 'US'),
        row('192.0.2.1', 600),
      ].join('\n');

      final definitions = homeExitDefinitions(csv);

      // Nearby JP earns two slots before US; the /24 twin of the
      // first JP exit never joins.
      expect(
        [for (final definition in definitions) definition['server']],
        ['203.0.113.1', '192.0.2.1', '198.51.100.1'],
      );
      expect(
        [for (final definition in definitions) definition['name']],
        ['家宽 1', '家宽 2', '家宽 3'],
      );
    });

    test('score ranks first, port breaks score ties within a country', () {
      final csv = [
        _row(
          ip: '203.0.113.1',
          score: 900,
          config: _config(remote: '203.0.113.1 1194'),
        ),
        _row(
          ip: '192.0.2.1',
          score: 100,
          config: _config(remote: '192.0.2.1 443'),
        ),
        _row(
          ip: '198.51.100.1',
          score: 500,
          config: _config(remote: '198.51.100.1 992'),
        ),
      ].join('\n');

      expect(
        [for (final d in homeExitDefinitions(csv)) d['port']],
        [1194, 992, 443],
      );
    });

    test('speed breaks score ties within a country', () {
      final csv = [
        _row(
          ip: '203.0.113.1',
          score: 500,
          speed: 100,
          config: _config(remote: '203.0.113.1 443'),
        ),
        _row(
          ip: '192.0.2.1',
          score: 500,
          speed: 900,
          config: _config(remote: '192.0.2.1 443'),
        ),
      ].join('\n');

      expect(homeExitDefinitions(csv).first['server'], '192.0.2.1');
    });

    test('public-vpn hosts are excluded and score ranks the rest', () {
      final csv = [
        _row(
          host: 'public-vpn-1',
          ip: '203.0.113.1',
          score: 900,
          config: _config(remote: '203.0.113.1 443'),
        ),
        _row(
          ip: '192.0.2.1',
          score: 500,
          ping: 80,
          config: _config(remote: '192.0.2.1 443'),
        ),
        _row(
          ip: '198.51.100.1',
          score: 500,
          ping: 20,
          config: _config(remote: '198.51.100.1 443'),
        ),
      ].join('\n');

      expect(
        [for (final d in homeExitDefinitions(csv)) d['server']],
        ['198.51.100.1', '192.0.2.1'],
      );
    });

    test('strict volunteers rank before relaxed higher scored ones', () {
      final csv = [
        _row(
          ip: '203.0.113.1',
          score: 900,
          sessions: 18,
          config: _config(remote: '203.0.113.1 443'),
        ),
        _row(
          ip: '192.0.2.1',
          score: 500,
          sessions: 3,
          config: _config(remote: '192.0.2.1 443'),
        ),
      ].join('\n');

      expect(homeExitDefinitions(csv).first['server'], '192.0.2.1');
    });

    test('caps the slots', () {
      final csv = [
        for (var index = 0; index < 30; index++)
          _row(ip: '203.0.$index.1', score: 1000 - index),
      ].join('\n');

      expect(homeExitDefinitions(csv), hasLength(homeExitProxyCount));
    });
  });

  group('refreshedHomeExitProxies', () {
    test('reuses slot ids and keeps unfilled slots out', () {
      final existing = [
        CustomProxy.fromDefinition({'name': '家宽 1', 'type': 'openvpn'}, id: 11),
        CustomProxy.fromDefinition({'name': '家宽 2', 'type': 'openvpn'}, id: 12),
      ];

      final refreshed = refreshedHomeExitProxies(existing, [
        {'name': '家宽 1', 'type': 'openvpn', 'server': '203.0.113.9'},
        {'name': '家宽 3', 'type': 'openvpn', 'server': '203.0.113.8'},
      ]);

      expect(refreshed.map((proxy) => proxy.id), [11, 12]);
      expect(refreshed.first.definition['server'], '203.0.113.9');
      expect(refreshed.map((proxy) => proxy.name), ['家宽 1', '家宽 2']);
    });
  });

  test('loaded and high-ping volunteers fill only after strict ones', () {
    final csv = [
      _row(
        ip: '203.0.113.1',
        sessions: 21,
        config: _config(remote: '203.0.113.1 443'),
      ),
      _row(
        ip: '192.0.2.1',
        ping: 200,
        config: _config(remote: '192.0.2.1 443'),
      ),
      _row(
        ip: '198.51.100.1',
        config: _config(remote: '198.51.100.1 443'),
      ),
    ].join('\n');
    // Strict volunteer first; relaxed ones still fill slots so the
    // group does not shrink to a handful when the pool is thin.
    expect(
      [for (final d in homeExitDefinitions(csv)) d['server']],
      ['198.51.100.1', '192.0.2.1', '203.0.113.1'],
    );
  });

  test('alive slots keep their proven volunteer on refresh', () {
    final existing = [
      CustomProxy.fromDefinition({
        'name': '家宽 1',
        'type': 'openvpn',
        'server': '203.0.113.1',
      }, id: 11),
      CustomProxy.fromDefinition({
        'name': '家宽 2',
        'type': 'openvpn',
        'server': '192.0.2.1',
      }, id: 12),
    ];
    final refreshed = refreshedHomeExitProxies(
      existing,
      [
        {'name': '家宽 1', 'type': 'openvpn', 'server': '203.0.113.1'},
        {'name': '家宽 2', 'type': 'openvpn', 'server': '198.51.100.1'},
      ],
      aliveNames: {'家宽 1'},
    );
    expect(refreshed.map((proxy) => proxy.id), [11, 12]);
    expect(refreshed[0].definition['server'], '203.0.113.1');
    expect(refreshed[1].definition['server'], '198.51.100.1');
  });

  test('slot names are recognized', () {
    expect(isHomeExitProxyName('家宽 1'), isTrue);
    expect(isHomeExitProxyName('家宽 10'), isTrue);
    expect(isHomeExitProxyName('家宽出口'), isFalse);
    expect(homeExitProxyNames(3), ['家宽 1', '家宽 2', '家宽 3']);
  });
}
