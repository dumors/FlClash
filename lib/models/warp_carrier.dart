import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'clash_config.dart';

/// Cloudflare WARP as the carrier under the home exits: WireGuard to
/// Cloudflare, then OpenVPN to the volunteer, so the front transport
/// no longer depends on a subscription node dialing arbitrary TCP.
const warpCarrierGroupName = 'WARP 前置';
const warpExitGroupName = 'WARP 出口';
const warpCarrierProxyPrefix = 'WARP ';
const teamWarpCarrierProxyPrefix = '团队 WARP ';
const freeWarpCarrierProxyPrefix = '免费 WARP ';
const warpCarrierProxyCount = 36;

const _fallbackServerPublicKey = 'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=';

const _registrationVersions = [
  'v0a4471',
  'v0a2158',
  'v0a1922',
  'v0i1909051800',
];

/// WARP endpoints across Cloudflare's anycast nets, last octets and
/// ports staggered so one blocked or slow endpoint leaves others;
/// the carrier race picks whichever this ISP treats best.
const warpEndpoints = <(String, int)>[
  ('162.159.192.1', 2408),
  ('162.159.193.1', 2408),
  ('162.159.192.2', 2408),
  ('162.159.193.2', 2408),
  ('162.159.192.3', 2408),
  ('162.159.193.3', 2408),
  ('162.159.193.1', 500),
  ('162.159.195.1', 1701),
  ('188.114.96.1', 4500),
  ('188.114.97.1', 4443),
  ('188.114.98.1', 8443),
  ('188.114.99.1', 8095),
  ('162.159.192.2', 500),
  ('162.159.193.2', 1701),
  ('162.159.195.2', 4500),
  ('188.114.96.2', 4443),
  ('188.114.97.2', 8443),
  ('188.114.98.2', 8095),
  ('188.114.99.2', 2408),
  ('162.159.192.3', 1701),
  ('162.159.193.3', 4500),
  ('162.159.195.3', 4443),
  ('188.114.96.3', 8443),
  ('188.114.97.3', 8095),
  ('188.114.98.3', 2408),
  ('188.114.99.3', 500),
  ('162.159.192.5', 4500),
  ('162.159.193.5', 4443),
  ('162.159.195.5', 8443),
  ('188.114.96.5', 8095),
  ('188.114.97.5', 2408),
  ('188.114.98.5', 500),
  ('188.114.99.5', 1701),
  ('162.159.192.8', 4443),
  ('162.159.193.8', 8443),
  ('188.114.96.8', 2408),
];

bool isWarpCarrierProxyName(String name) => RegExp(
  '^(?:$warpCarrierProxyPrefix|$teamWarpCarrierProxyPrefix'
  '|$freeWarpCarrierProxyPrefix)(H[23] )?\\d+\$',
).hasMatch(name);

List<String> warpCarrierProxyNames(
  int count, {
  String prefix = freeWarpCarrierProxyPrefix,
}) => [for (var index = 1; index <= count; index++) '$prefix$index'];

/// A registered WARP device, cached across merges.
class WarpDevice {
  const WarpDevice({
    required this.privateKey,
    required this.reserved,
    required this.ipv4,
    required this.ipv6,
    required this.serverPublicKey,
    required this.deviceId,
    required this.token,
    required this.registeredAt,
  });

  final String privateKey;
  final List<int> reserved;
  final String ipv4;
  final String ipv6;
  final String serverPublicKey;
  final String deviceId;
  final String token;
  final DateTime registeredAt;

  bool get isStale =>
      DateTime.now().difference(registeredAt) > const Duration(days: 30);

  Map<String, dynamic> toJson() => {
    'privateKey': privateKey,
    'reserved': reserved,
    'ipv4': ipv4,
    'ipv6': ipv6,
    'serverPublicKey': serverPublicKey,
    'deviceId': deviceId,
    'token': token,
    'registeredAt': registeredAt.toIso8601String(),
  };

  static WarpDevice? fromJson(Object? json) {
    if (json is! Map) {
      return null;
    }
    final privateKey = json['privateKey'];
    final ipv4 = json['ipv4'];
    final registeredAt = DateTime.tryParse('${json['registeredAt']}');
    if (privateKey is! String || ipv4 is! String || registeredAt == null) {
      return null;
    }
    final reserved = json['reserved'];
    return WarpDevice(
      privateKey: privateKey,
      reserved: [
        if (reserved is List)
          for (final value in reserved)
            if (value is num) value.toInt(),
      ],
      ipv4: ipv4,
      ipv6: json['ipv6'] is String ? json['ipv6'] as String : '',
      serverPublicKey: json['serverPublicKey'] is String
          ? json['serverPublicKey'] as String
          : _fallbackServerPublicKey,
      deviceId: json['deviceId'] is String ? json['deviceId'] as String : '',
      token: json['token'] is String ? json['token'] as String : '',
      registeredAt: registeredAt,
    );
  }
}

typedef WarpHttpResponse = ({int status, String body});
typedef WarpHttp =
    Future<WarpHttpResponse> Function(
      String method,
      String url,
      Map<String, String> headers,
      String? body,
    );

class WarpRegistrationException implements Exception {
  const WarpRegistrationException(this.message);

  final String message;

  @override
  String toString() => message;
}

bool _isRateLimited(WarpHttpResponse response) =>
    response.status == 429 || response.body.contains('error code: 1015');

/// Registers a fresh device with Cloudflare's official client API,
/// walking version paths when one is rate limited.
Future<WarpDevice> registerWarpDevice(
  WarpHttp http, {
  List<int>? privateKeyBytes,
  DateTime? now,
  String? serialNumber,
}) async {
  final random = Random.secure();
  final privateKey =
      privateKeyBytes ?? List<int>.generate(32, (_) => random.nextInt(256));
  final publicKey = x25519PublicKey(privateKey);
  final registeredAt = now ?? DateTime.now();
  final serial =
      serialNumber ??
      [
        for (var index = 0; index < 16; index++)
          random.nextInt(16).toRadixString(16),
      ].join();
  Object? lastError;
  for (final version in _registrationVersions) {
    final base = 'https://api.cloudflareclient.com/$version';
    try {
      var response = await http(
        'POST',
        '$base/reg',
        const {
          'CF-Client-Version': 'a-6.35-4471',
          'User-Agent': 'WARP for Android',
          'Content-Type': 'application/json',
        },
        json.encode({
          'key': base64.encode(publicKey),
          'install_id': '',
          'fcm_token': '',
          'tos': registeredAt.toUtc().toIso8601String(),
          'model': 'PC',
          'serial_number': serial,
          'key_type': 'curve25519',
          'tunnel_type': 'wireguard',
          'locale': 'en_US',
          'warp_enabled': true,
        }),
      );
      if (_isRateLimited(response)) {
        lastError = WarpRegistrationException('rate limited on $version');
        continue;
      }
      var device = _deviceFromRegistration(
        response,
        privateKey: base64.encode(privateKey),
        registeredAt: registeredAt,
      );
      if (device == null) {
        lastError = WarpRegistrationException(
          'registration $version answered ${response.status}',
        );
        continue;
      }
      final decoded = json.decode(response.body);
      final warpEnabled = decoded is Map && decoded['warp_enabled'] == true;
      if (!warpEnabled && device.deviceId.isNotEmpty) {
        response = await http('PATCH', '$base/reg/${device.deviceId}', {
          'CF-Client-Version': 'a-6.35-4471',
          'User-Agent': 'WARP for Android',
          'Content-Type': 'application/json',
          'Authorization': 'Bearer ${device.token}',
        }, json.encode({'warp_enabled': true}));
        device =
            _deviceFromRegistration(
              response,
              privateKey: base64.encode(privateKey),
              registeredAt: registeredAt,
              fallback: device,
            ) ??
            device;
      }
      return device;
    } catch (e) {
      lastError = e;
    }
  }
  throw WarpRegistrationException('WARP registration failed: $lastError');
}

WarpDevice? _deviceFromRegistration(
  WarpHttpResponse response, {
  required String privateKey,
  required DateTime registeredAt,
  WarpDevice? fallback,
}) {
  if (response.status < 200 || response.status >= 300) {
    return null;
  }
  final Object? decoded;
  try {
    decoded = json.decode(response.body);
  } on FormatException {
    return null;
  }
  if (decoded is! Map) {
    return null;
  }
  final root = decoded['result'] is Map ? decoded['result'] as Map : decoded;
  final config = root['config'];
  if (config is! Map) {
    return fallback;
  }
  final addresses = (config['interface'] as Map?)?['addresses'];
  final ipv4 = addresses is Map ? addresses['v4'] : null;
  if (ipv4 is! String || ipv4.isEmpty) {
    return fallback;
  }
  final peers = config['peers'];
  final peerKey = peers is List && peers.isNotEmpty && peers.first is Map
      ? (peers.first as Map)['public_key']
      : null;
  var reserved = fallback?.reserved ?? const <int>[];
  final clientId = config['client_id'];
  if (clientId is String && clientId.isNotEmpty) {
    try {
      final bytes = base64.decode(clientId);
      if (bytes.length >= 3) {
        reserved = bytes.sublist(0, 3);
      }
    } on FormatException {
      // A malformed client id leaves the reserved bytes at zero.
    }
  }
  if (reserved.length != 3) {
    reserved = const [0, 0, 0];
  }
  return WarpDevice(
    privateKey: privateKey,
    reserved: reserved,
    ipv4: ipv4,
    ipv6: addresses is Map && addresses['v6'] is String
        ? addresses['v6'] as String
        : fallback?.ipv6 ?? '',
    serverPublicKey: peerKey is String && peerKey.isNotEmpty
        ? peerKey
        : fallback?.serverPublicKey ?? _fallbackServerPublicKey,
    deviceId: root['id'] is String
        ? root['id'] as String
        : fallback?.deviceId ?? '',
    token: root['token'] is String
        ? root['token'] as String
        : fallback?.token ?? '',
    registeredAt: registeredAt,
  );
}

/// Slot-named WireGuard definitions for [device], one per endpoint.
/// The first six are the official client's own endpoints, plain;
/// the rest carry Amnezia junk for networks that filter WireGuard.
List<Map<String, dynamic>> warpCarrierDefinitions(
  WarpDevice device, {
  String prefix = freeWarpCarrierProxyPrefix,
}) {
  final names = warpCarrierProxyNames(warpCarrierProxyCount, prefix: prefix);
  return [
    for (final (index, endpoint) in warpEndpoints.indexed)
      {
        'name': names[index],
        'type': 'wireguard',
        'private-key': device.privateKey,
        'ip': device.ipv4,
        if (device.ipv6.isNotEmpty) 'ipv6': device.ipv6,
        'mtu': 1280,
        'udp': true,
        'remote-dns-resolve': true,
        'dns': ['1.1.1.1', '8.8.8.8'],
        'peers': [
          {
            'server': endpoint.$1,
            'port': endpoint.$2,
            'public-key': device.serverPublicKey,
            'reserved': device.reserved,
            'allowed-ips': ['0.0.0.0/0', if (device.ipv6.isNotEmpty) '::/0'],
            'persistent-keepalive': 25,
          },
        ],
        if (index >= 6) 'amnezia-wg-option': _amneziaOption(device, endpoint),
      },
  ];
}

/// Junk parameters derived from the device and endpoint, so each slot
/// handshakes a little differently and stays stable across merges.
Map<String, dynamic> _amneziaOption(WarpDevice device, (String, int) endpoint) {
  var seed = 0x811c9dc5;
  for (final unit
      in '${device.privateKey}${endpoint.$1}:${endpoint.$2}'.codeUnits) {
    seed = ((seed ^ unit) * 0x01000193) & 0xffffffff;
  }
  final jmin = 10 + seed % 41;
  return {
    'jc': 4 + seed % 3,
    'jmin': jmin,
    'jmax': jmin + 50,
    's1': 0,
    's2': 0,
    'h1': '1',
    'h2': '2',
    'h3': '3',
    'h4': '4',
    'i1':
        '<b 0x${seed.toRadixString(16).padLeft(8, '0')}'
        '010000010000000000000377777703636f6d0000010001>',
  };
}

/// Slots with definitions replaced in place, ids and order kept.
List<CustomProxy> refreshedWarpCarrierProxies(
  List<CustomProxy> existing,
  List<Map<String, dynamic>> definitions,
) {
  final byName = {for (final proxy in existing) proxy.name: proxy};
  CustomProxy? slotFor(String name) {
    if (byName[name] case final slot?) {
      return slot;
    }
    // Slots saved before the team/free rename keep their id and order
    // under the new name instead of lingering as orphans.
    for (final prefix in [
      teamWarpCarrierProxyPrefix,
      freeWarpCarrierProxyPrefix,
    ]) {
      if (name.startsWith(prefix)) {
        return byName['$warpCarrierProxyPrefix${name.substring(prefix.length)}'];
      }
    }
    return null;
  }

  return [
    for (final definition in definitions)
      if (slotFor(definition['name'] as String) case final slot?)
        slot.copyWith(definition: definition)
      else
        CustomProxy.fromDefinition(definition),
  ];
}

/// RFC 7748 X25519 public key for a 32-byte private key.
List<int> x25519PublicKey(List<int> privateKey) =>
    x25519(privateKey, _basePoint);

final _basePoint = Uint8List(32)..[0] = 9;

/// RFC 7748 X25519: scalar multiplication on Curve25519.
List<int> x25519(List<int> scalar, List<int> uCoordinate) {
  final p = (BigInt.one << 255) - BigInt.from(19);
  final k = Uint8List.fromList(scalar);
  k[0] &= 248;
  k[31] &= 127;
  k[31] |= 64;
  final x1 =
      _decodeLittleEndian(uCoordinate) & ((BigInt.one << 255) - BigInt.one);
  var x2 = BigInt.one;
  var z2 = BigInt.zero;
  var x3 = x1;
  var z3 = BigInt.one;
  var swap = 0;
  final a24 = BigInt.from(121665);
  for (var t = 254; t >= 0; t--) {
    final bit = (k[t >> 3] >> (t & 7)) & 1;
    swap ^= bit;
    if (swap == 1) {
      (x2, x3) = (x3, x2);
      (z2, z3) = (z3, z2);
    }
    swap = bit;
    final a = (x2 + z2) % p;
    final aa = a * a % p;
    final b = (x2 - z2) % p;
    final bb = b * b % p;
    final e = (aa - bb) % p;
    final c = (x3 + z3) % p;
    final d = (x3 - z3) % p;
    final da = d * a % p;
    final cb = c * b % p;
    x3 = (da + cb) * (da + cb) % p;
    z3 = x1 * ((da - cb) * (da - cb) % p) % p;
    x2 = aa * bb % p;
    z2 = e * (aa + a24 * e % p) % p;
  }
  if (swap == 1) {
    (x2, x3) = (x3, x2);
    (z2, z3) = (z3, z2);
  }
  final result = x2 * z2.modPow(p - BigInt.two, p) % p;
  return _encodeLittleEndian(result);
}

BigInt _decodeLittleEndian(List<int> bytes) {
  var value = BigInt.zero;
  for (var index = bytes.length - 1; index >= 0; index--) {
    value = (value << 8) | BigInt.from(bytes[index]);
  }
  return value;
}

List<int> _encodeLittleEndian(BigInt value) {
  final bytes = Uint8List(32);
  var rest = value;
  for (var index = 0; index < 32; index++) {
    bytes[index] = (rest & BigInt.from(0xff)).toInt();
    rest >>= 8;
  }
  return bytes;
}

const _masqueEdgePublicKey =
    'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQgAEIaU7MToJm9NKp8YfGxR6r+/h4mcG7SxI8tsW8OR1A5tv/zCzVbCRRh2t87/kxnP6lAy0lkr7qYwu+ox+k3dr6w==';

/// MASQUE endpoints as the official client reaches them: H3 (QUIC)
/// answers only on 162.159.198.1/.2, across the fallback ports;
/// H2 (TCP) answers across the whole 162.159.198.0/24, so its
/// slots spread over last octets. The carrier race picks whichever
/// endpoint and port this ISP treats best.
const warpMasqueH3Endpoints = <(String, int)>[
  ('162.159.198.1', 443),
  ('162.159.198.2', 443),
  ('162.159.198.1', 500),
  ('162.159.198.2', 1701),
  ('162.159.198.1', 4500),
  ('162.159.198.2', 4443),
  ('162.159.198.1', 8443),
  ('162.159.198.2', 8095),
  ('162.159.198.1', 1701),
  ('162.159.198.2', 500),
  ('162.159.198.1', 4443),
  ('162.159.198.2', 4500),
  ('162.159.198.1', 8095),
  ('162.159.198.2', 8443),
];
const warpMasqueH2Endpoints = <(String, int)>[
  ('162.159.198.2', 443),
  ('162.159.198.3', 443),
  ('162.159.198.5', 443),
  ('162.159.198.8', 443),
  ('162.159.198.13', 443),
  ('162.159.198.21', 443),
  ('162.159.198.34', 443),
  ('162.159.198.55', 443),
  ('162.159.198.89', 443),
  ('162.159.198.144', 443),
  ('162.159.198.200', 443),
  ('162.159.198.254', 443),
  ('162.159.198.2', 8443),
  ('162.159.198.3', 8095),
];

/// A registered WARP MASQUE device, cached across merges.
class WarpMasqueDevice {
  const WarpMasqueDevice({
    required this.privateKey,
    required this.serverPublicKey,
    required this.ipv4,
    required this.ipv6,
    required this.deviceId,
    required this.token,
    required this.registeredAt,
  });

  final String privateKey;
  final String serverPublicKey;
  final String ipv4;
  final String ipv6;
  final String deviceId;
  final String token;
  final DateTime registeredAt;

  bool get isStale =>
      DateTime.now().difference(registeredAt) > const Duration(days: 30);

  Map<String, dynamic> toJson() => {
    'privateKey': privateKey,
    'serverPublicKey': serverPublicKey,
    'ipv4': ipv4,
    'ipv6': ipv6,
    'deviceId': deviceId,
    'token': token,
    'registeredAt': registeredAt.toIso8601String(),
  };

  static WarpMasqueDevice? fromJson(Object? json) {
    if (json is! Map) {
      return null;
    }
    final privateKey = json['privateKey'];
    final ipv4 = json['ipv4'];
    final registeredAt = DateTime.tryParse('${json['registeredAt']}');
    if (privateKey is! String || ipv4 is! String || registeredAt == null) {
      return null;
    }
    return WarpMasqueDevice(
      privateKey: privateKey,
      serverPublicKey: json['serverPublicKey'] is String
          ? json['serverPublicKey'] as String
          : _masqueEdgePublicKey,
      ipv4: ipv4,
      ipv6: json['ipv6'] is String ? json['ipv6'] as String : '',
      deviceId: json['deviceId'] is String ? json['deviceId'] as String : '',
      token: json['token'] is String ? json['token'] as String : '',
      registeredAt: registeredAt,
    );
  }
}

/// Registers a MASQUE device: a throwaway WireGuard registration,
/// then a PATCH converting it to secp256r1/masque, as the official
/// client does when it switches tunnel type.
Future<WarpMasqueDevice> registerMasqueDevice(
  WarpHttp http, {
  List<int>? privateKeyBytes,
  DateTime? now,
}) async {
  final registeredAt = now ?? DateTime.now();
  final throwaway = await registerWarpDevice(http, now: registeredAt);
  final random = Random.secure();
  var scalar =
      privateKeyBytes ?? List<int>.generate(32, (_) => random.nextInt(256));
  while (_p256Scalar(scalar) == BigInt.zero) {
    scalar = List<int>.generate(32, (_) => random.nextInt(256));
  }
  final keyPair = p256KeyPair(scalar);
  Object? lastError;
  for (final version in _registrationVersions) {
    try {
      final response = await http(
        'PATCH',
        'https://api.cloudflareclient.com/$version/reg/${throwaway.deviceId}',
        {
          'CF-Client-Version': 'a-6.35-4471',
          'User-Agent': 'WARP for Android',
          'Content-Type': 'application/json',
          'Authorization': 'Bearer ${throwaway.token}',
        },
        json.encode({
          'key': keyPair.spki,
          'key_type': 'secp256r1',
          'tunnel_type': 'masque',
        }),
      );
      if (_isRateLimited(response)) {
        lastError = WarpRegistrationException('rate limited on $version');
        continue;
      }
      final device = _masqueFromRegistration(
        response,
        privateKey: keyPair.sec1,
        registeredAt: registeredAt,
      );
      if (device != null) {
        return device;
      }
      lastError = WarpRegistrationException(
        'masque conversion $version answered ${response.status}',
      );
    } catch (e) {
      lastError = e;
    }
  }
  throw WarpRegistrationException('MASQUE registration failed: $lastError');
}

WarpMasqueDevice? _masqueFromRegistration(
  WarpHttpResponse response, {
  required String privateKey,
  required DateTime registeredAt,
}) {
  if (response.status < 200 || response.status >= 300) {
    return null;
  }
  final Object? decoded;
  try {
    decoded = json.decode(response.body);
  } on FormatException {
    return null;
  }
  if (decoded is! Map) {
    return null;
  }
  final root = decoded['result'] is Map ? decoded['result'] as Map : decoded;
  final config = root['config'];
  if (config is! Map) {
    return null;
  }
  final addresses = (config['interface'] as Map?)?['addresses'];
  final ipv4 = addresses is Map ? addresses['v4'] : null;
  if (ipv4 is! String || ipv4.isEmpty) {
    return null;
  }
  final peers = config['peers'];
  final peerKey = peers is List && peers.isNotEmpty && peers.first is Map
      ? (peers.first as Map)['public_key']
      : null;
  return WarpMasqueDevice(
    privateKey: privateKey,
    serverPublicKey: peerKey is String && peerKey.isNotEmpty
        ? peerKey
              .replaceAll(RegExp(r'-----[^-]+-----'), '')
              .replaceAll(RegExp(r'\s+'), '')
        : _masqueEdgePublicKey,
    ipv4: ipv4,
    ipv6: addresses is Map && addresses['v6'] is String
        ? addresses['v6'] as String
        : '',
    deviceId: root['id'] is String ? root['id'] as String : '',
    token: root['token'] is String ? root['token'] as String : '',
    registeredAt: registeredAt,
  );
}

/// Slot-named MASQUE definitions for [device], H3 slots then H2,
/// matching the official client's default and its TCP fallback.
/// Half the slots carry a plain SNI: the stock MASQUE name is
/// visible in the ClientHello and some networks throttle it.
List<Map<String, dynamic>> warpMasqueDefinitions(
  WarpMasqueDevice device, {
  String prefix = freeWarpCarrierProxyPrefix,
}) {
  Map<String, dynamic> node(
    String name,
    (String, int) endpoint,
    String? network,
    bool plainSni,
  ) => {
    'name': name,
    'type': 'masque',
    'server': endpoint.$1,
    'port': endpoint.$2,
    'network': ?network,
    if (plainSni) 'sni': 'www.apple.com',
    'uri': 'https://cloudflareaccess.com',
    'private-key': device.privateKey,
    'public-key': device.serverPublicKey,
    'ip': device.ipv4.contains('/') ? device.ipv4 : '${device.ipv4}/32',
    if (device.ipv6.isNotEmpty)
      'ipv6': device.ipv6.contains('/') ? device.ipv6 : '${device.ipv6}/128',
    'congestion-controller': 'bbr',
    'bbr-profile': 'aggressive',
    'cwnd': 64,
    'ip-stack': {'congestion-controller': 'bbr'},
    'handshake-timeout': 5,
    'mtu': 1280,
    'udp': true,
    'remote-dns-resolve': true,
    'dns': ['1.1.1.1', '8.8.8.8'],
  };
  return [
    for (final (index, endpoint) in warpMasqueH3Endpoints.indexed)
      node('${prefix}H3 ${index + 1}', endpoint, null, index.isOdd),
    for (final (index, endpoint) in warpMasqueH2Endpoints.indexed)
      node('${prefix}H2 ${index + 1}', endpoint, 'h2', index.isOdd),
  ];
}

final _p256P = BigInt.parse(
  'ffffffff00000001000000000000000000000000ffffffffffffffffffffffff',
  radix: 16,
);
final _p256A = _p256P - BigInt.from(3);
final _p256Gx = BigInt.parse(
  '6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296',
  radix: 16,
);
final _p256Gy = BigInt.parse(
  '4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5',
  radix: 16,
);
final _p256N = BigInt.parse(
  'ffffffff00000000ffffffffffffffffbce6faada7179e84f3b9cac2fc632551',
  radix: 16,
);

BigInt _p256Scalar(List<int> bytes) {
  var value = BigInt.zero;
  for (final byte in bytes) {
    value = (value << 8) | BigInt.from(byte);
  }
  return value % _p256N;
}

/// P-256 keypair encodings for a 32-byte scalar: SEC1 private key
/// and SPKI public key, both base64, as Cloudflare expects them.
({String sec1, String spki}) p256KeyPair(List<int> scalarBytes) {
  final scalar = _p256Scalar(scalarBytes);
  final (x, y) = _p256Multiply(scalar);
  final point = [4, ..._bigEndian32(x), ..._bigEndian32(y)];
  final seed = _bigEndian32(scalar);
  final sec1 = [
    0x30,
    0x77,
    0x02,
    0x01,
    0x01,
    0x04,
    0x20,
    ...seed,
    0xa0,
    0x0a,
    0x06,
    0x08,
    0x2a,
    0x86,
    0x48,
    0xce,
    0x3d,
    0x03,
    0x01,
    0x07,
    0xa1,
    0x44,
    0x03,
    0x42,
    0x00,
    ...point,
  ];
  final spki = [
    0x30,
    0x59,
    0x30,
    0x13,
    0x06,
    0x07,
    0x2a,
    0x86,
    0x48,
    0xce,
    0x3d,
    0x02,
    0x01,
    0x06,
    0x08,
    0x2a,
    0x86,
    0x48,
    0xce,
    0x3d,
    0x03,
    0x01,
    0x07,
    0x03,
    0x42,
    0x00,
    ...point,
  ];
  return (sec1: base64.encode(sec1), spki: base64.encode(spki));
}

List<int> _bigEndian32(BigInt value) {
  final bytes = Uint8List(32);
  var rest = value;
  for (var index = 31; index >= 0; index--) {
    bytes[index] = (rest & BigInt.from(0xff)).toInt();
    rest >>= 8;
  }
  return bytes;
}

(BigInt, BigInt) _p256Multiply(BigInt scalar) {
  (BigInt, BigInt)? result;
  var addend = (_p256Gx, _p256Gy);
  var bits = scalar;
  while (bits > BigInt.zero) {
    if (bits.isOdd) {
      result = result == null ? addend : _p256Add(result, addend);
    }
    addend = _p256Add(addend, addend);
    bits >>= 1;
  }
  return result!;
}

(BigInt, BigInt) _p256Add((BigInt, BigInt) p, (BigInt, BigInt) q) {
  final slope = p == q
      ? (BigInt.from(3) * p.$1 * p.$1 + _p256A) *
            (BigInt.two * p.$2).modInverse(_p256P) %
            _p256P
      : (q.$2 - p.$2) * (q.$1 - p.$1).modInverse(_p256P) % _p256P;
  final x = (slope * slope - p.$1 - q.$1) % _p256P;
  final y = (slope * (p.$1 - x) - p.$2) % _p256P;
  return (x, y);
}

/// A pasted Zero Trust enrollment: the team name when the full
/// com.cloudflare.warp:// URL was pasted, and the token itself.
typedef WarpTeamEnrollment = ({String? team, String token});

/// Extracts the enrollment token from a pasted success-page URL
/// (the team auth URL with its token)
/// or a bare JWT. Null when neither shape is present.
WarpTeamEnrollment? parseWarpTeamEnrollment(String input) {
  final jwt = RegExp(
    r'eyJ[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+\.[a-zA-Z0-9_-]+',
  ).firstMatch(input);
  if (jwt == null) {
    return null;
  }
  final team = RegExp(
    r'com\.cloudflare\.warp://([a-zA-Z0-9-]+)\.cloudflareaccess\.com/',
  ).firstMatch(input);
  return (team: team?.group(1), token: jwt.group(0)!);
}

/// The enrollment token expired before registration used it; the
/// success page mints one that lives about a minute.
class WarpTeamTokenExpiredException extends WarpRegistrationException {
  const WarpTeamTokenExpiredException()
    : super('Zero Trust enrollment token expired');
}

Future<WarpHttpResponse> _teamRegister(
  WarpHttp http, {
  required String jwt,
  required String publicKey,
  required String keyType,
  required String tunnelType,
  required DateTime registeredAt,
}) async {
  final response = await http(
    'POST',
    'https://api.devices.cloudflare.com/v0/reg',
    {
      'CF-Client-Version': 'linux-2026.7.1377.0',
      'User-Agent': 'WARP for Linux',
      'Content-Type': 'application/json',
      'Cf-Access-Jwt-Assertion': jwt,
    },
    json.encode({
      'type': 'linux',
      'key': publicKey,
      'key_type': keyType,
      'tunnel_type': tunnelType,
      'tos': registeredAt.toUtc().toIso8601String(),
      'multi_user_enabled': true,
      'physical_device_id': null,
      'hardware_id': null,
    }),
  );
  if (response.status == 401 || response.status == 403) {
    throw const WarpTeamTokenExpiredException();
  }
  return response;
}

String _errorDetail(WarpHttpResponse response) {
  final body = response.body.trim();
  final detail = body.length > 200 ? body.substring(0, 200) : body;
  return 'answered ${response.status}${detail.isEmpty ? '' : ': $detail'}';
}

/// Registers a WireGuard device into a Zero Trust team with the
/// enrollment JWT from the team's /warp success page.
Future<WarpDevice> registerTeamWarpDevice(
  WarpHttp http, {
  required String jwt,
  required String team,
  List<int>? privateKeyBytes,
  DateTime? now,
}) async {
  final random = Random.secure();
  final privateKey =
      privateKeyBytes ?? List<int>.generate(32, (_) => random.nextInt(256));
  final registeredAt = now ?? DateTime.now();
  final response = await _teamRegister(
    http,
    jwt: jwt,
    publicKey: base64.encode(x25519PublicKey(privateKey)),
    keyType: 'curve25519',
    tunnelType: 'wireguard',
    registeredAt: registeredAt,
  );
  final device = _deviceFromRegistration(
    response,
    privateKey: base64.encode(privateKey),
    registeredAt: registeredAt,
  );
  if (device == null) {
    throw WarpRegistrationException(
      'team registration ${_errorDetail(response)}',
    );
  }
  return device;
}

/// Registers a MASQUE device into a Zero Trust team directly,
/// as the official client does with its default tunnel type.
Future<WarpMasqueDevice> registerTeamMasqueDevice(
  WarpHttp http, {
  required String jwt,
  required String team,
  List<int>? privateKeyBytes,
  DateTime? now,
}) async {
  final registeredAt = now ?? DateTime.now();
  final random = Random.secure();
  var scalar =
      privateKeyBytes ?? List<int>.generate(32, (_) => random.nextInt(256));
  while (_p256Scalar(scalar) == BigInt.zero) {
    scalar = List<int>.generate(32, (_) => random.nextInt(256));
  }
  final keyPair = p256KeyPair(scalar);
  final response = await _teamRegister(
    http,
    jwt: jwt,
    publicKey: keyPair.spki,
    keyType: 'secp256r1',
    tunnelType: 'masque',
    registeredAt: registeredAt,
  );
  final device = _masqueFromRegistration(
    response,
    privateKey: keyPair.sec1,
    registeredAt: registeredAt,
  );
  if (device == null) {
    throw WarpRegistrationException(
      'team MASQUE registration ${_errorDetail(response)}',
    );
  }
  return device;
}

/// An official-client registration: device id plus API token.
typedef OfficialWarpRegistration = ({String deviceId, String apiToken});

/// Extracts registration id and API token from official client
/// storage: reg.json (registration_id/api_token) or Teams XML
/// (correlation_id/warp_token). Null when neither is present.
OfficialWarpRegistration? parseOfficialWarpRegistration(String content) {
  String? field(List<String> names) {
    for (final name in names) {
      final json = RegExp('"$name"\\s*:\\s*"([^"]+)"').firstMatch(content);
      if (json != null) {
        return json.group(1);
      }
      final xml = RegExp('<$name>([^<]+)</$name>').firstMatch(content);
      if (xml != null) {
        return xml.group(1)?.trim();
      }
    }
    return null;
  }

  final deviceId = field(['registration_id', 'correlation_id', 'device_id']);
  final apiToken = field(['api_token', 'warp_token', 'access_token']);
  if (deviceId == null ||
      deviceId.isEmpty ||
      apiToken == null ||
      apiToken.isEmpty) {
    return null;
  }
  return (deviceId: deviceId, apiToken: apiToken);
}

/// Enrolls our own MASQUE key against an existing registration,
/// as usque enroll does. This rekeys that registration: the
/// official client sharing it will need to sign in again.
Future<WarpMasqueDevice> enrollMasqueWithRegistration(
  WarpHttp http, {
  required OfficialWarpRegistration registration,
  List<int>? privateKeyBytes,
  DateTime? now,
}) async {
  final registeredAt = now ?? DateTime.now();
  final random = Random.secure();
  var scalar =
      privateKeyBytes ?? List<int>.generate(32, (_) => random.nextInt(256));
  while (_p256Scalar(scalar) == BigInt.zero) {
    scalar = List<int>.generate(32, (_) => random.nextInt(256));
  }
  final keyPair = p256KeyPair(scalar);
  Object? lastError;
  for (final version in _registrationVersions) {
    try {
      final response = await http(
        'PATCH',
        'https://api.cloudflareclient.com/$version/reg/'
            '${registration.deviceId}',
        {
          'CF-Client-Version': 'a-6.35-4471',
          'User-Agent': 'WARP for Android',
          'Content-Type': 'application/json',
          'Authorization': 'Bearer ${registration.apiToken}',
        },
        json.encode({
          'key': keyPair.spki,
          'key_type': 'secp256r1',
          'tunnel_type': 'masque',
        }),
      );
      if (_isRateLimited(response)) {
        lastError = WarpRegistrationException('rate limited on $version');
        continue;
      }
      final device = _masqueFromRegistration(
        response,
        privateKey: keyPair.sec1,
        registeredAt: registeredAt,
      );
      if (device != null) {
        return device;
      }
      lastError = WarpRegistrationException(
        'official registration enroll ${_errorDetail(response)}',
      );
    } catch (e) {
      lastError = e;
    }
  }
  throw WarpRegistrationException('official import failed: $lastError');
}

/// Zero Trust MASQUE ingress: 162.159.197.0/24, H3 on .1/.2.
const warpTeamMasqueH3Endpoints = <(String, int)>[
  ('162.159.197.1', 443),
  ('162.159.197.2', 443),
  ('162.159.197.1', 500),
  ('162.159.197.2', 1701),
  ('162.159.197.1', 4500),
  ('162.159.197.2', 4443),
  ('162.159.197.1', 8443),
  ('162.159.197.2', 8095),
];
const warpTeamMasqueH2Endpoints = <(String, int)>[
  ('162.159.197.2', 443),
  ('162.159.197.3', 443),
  ('162.159.197.5', 443),
  ('162.159.197.8', 443),
  ('162.159.197.13', 443),
  ('162.159.197.21', 443),
  ('162.159.197.34', 443),
  ('162.159.197.55', 443),
];

/// Team MASQUE slots, SNI zt-masque as the official client uses.
List<Map<String, dynamic>> warpTeamMasqueDefinitions(WarpMasqueDevice device) {
  Map<String, dynamic> node(
    String name,
    (String, int) endpoint,
    String? network,
  ) => {
    'name': name,
    'type': 'masque',
    'server': endpoint.$1,
    'port': endpoint.$2,
    'network': ?network,
    'sni': 'zt-masque.cloudflareclient.com',
    'uri': 'https://cloudflareaccess.com',
    'private-key': device.privateKey,
    'public-key': device.serverPublicKey,
    'ip': device.ipv4.contains('/') ? device.ipv4 : '${device.ipv4}/32',
    if (device.ipv6.isNotEmpty)
      'ipv6': device.ipv6.contains('/') ? device.ipv6 : '${device.ipv6}/128',
    'congestion-controller': 'bbr',
    'bbr-profile': 'aggressive',
    'cwnd': 64,
    'ip-stack': {'congestion-controller': 'bbr'},
    'handshake-timeout': 5,
    'mtu': 1280,
    'udp': true,
    'remote-dns-resolve': true,
    'dns': ['1.1.1.1', '8.8.8.8'],
  };
  return [
    for (final (index, endpoint) in warpTeamMasqueH3Endpoints.indexed)
      node('${teamWarpCarrierProxyPrefix}H3 ${index + 1}', endpoint, null),
    for (final (index, endpoint) in warpTeamMasqueH2Endpoints.indexed)
      node('${teamWarpCarrierProxyPrefix}H2 ${index + 1}', endpoint, 'h2'),
  ];
}

/// Exit countries the merge page can target. The label is what node
/// names carry; a region node only exists when a volunteer in that
/// country dials its handshake, and the service probe verifies the
/// exit country afterwards, so the label is never a guess.
const warpExitRegions = <String, String>{
  'JP': '日本',
  'US': '美国',
  'SG': '新加坡',
  'TW': '台湾',
  'KR': '韩国',
};

String warpRegionGroupName(String country) =>
    'WARP·${warpExitRegions[country] ?? country}';

bool isWarpRegionProxyName(String name) =>
    RegExp(r'^WARP·\S+ \d+$').hasMatch(name);

/// MASQUE clones for one exit region, dialed through a volunteer in
/// that country so Cloudflare assigns the exit there. H3 first: the
/// session the core keeps reusing is the one that lands in region.
List<Map<String, dynamic>> warpRegionDefinitions(
  List<Map<String, dynamic>> carrierDefinitions,
  String country,
) {
  final masque = [
    for (final definition in carrierDefinitions)
      if (definition['type'] == 'masque' && definition['network'] != 'h2')
        definition,
  ];
  // Team first, then free: team-only clones all die together when
  // the team registration or its ingress fails.
  final team = [
    for (final d in masque)
      if ((d['name'] as String).startsWith(teamWarpCarrierProxyPrefix)) d,
  ];
  final free = [
    for (final d in masque)
      if (!(d['name'] as String).startsWith(teamWarpCarrierProxyPrefix)) d,
  ];
  final mixed = <Map<String, dynamic>>[];
  for (var i = 0; i < 4; i++) {
    if (i < team.length) mixed.add(team[i]);
    if (i < free.length) mixed.add(free[i]);
  }
  return [
    for (final (index, definition) in mixed.take(6).indexed)
      {...definition, 'name': '${warpRegionGroupName(country)} ${index + 1}'},
  ];
}

/// Services locked to one country: the domain routes to that region's
/// WARP group automatically, whatever the selector says.
const builtinDomainRegionRoutes = <String, String>{
  'mewatch.sg': 'SG',
  'abema.tv': 'JP',
  'tver.jp': 'JP',
  'wavve.com': 'KR',
  'tving.com': 'KR',
  'hulu.com': 'US',
  'peacocktv.com': 'US',
  'paramountplus.com': 'US',
};

/// Playback/API hosts a locked service actually checks the exit on:
/// mewatch's page is mewatch.sg but geo-check and manifest run on
/// Kaltura OTT and Akamai, so routing only the page domain leaves
/// playback on whatever exit the generic rules pick.
const domainRegionRelatedDomains = <String, List<String>>{
  'mewatch.sg': [
    'mediacorp.sg',
    'mediacorp.com',
    'ott.kaltura.com',
    'cdnapisec.kaltura.com',
    'k-toggle.akamaized.net',
  ],
  'abema.tv': ['abema.io', 'ameba.jp'],
  'tver.jp': ['tverapi.jp'],
  'wavve.com': ['wavve.tv'],
  'tving.com': ['tving.tv'],
};

/// Routes plus each domain's playback hosts, same region.
Map<String, String> expandedDomainRegionRoutes(Map<String, String> routes) => {
  for (final entry in routes.entries) ...{
    entry.key: entry.value,
    for (final related in domainRegionRelatedDomains[entry.key] ?? const [])
      related: entry.value,
  },
};

/// The editable default list shown before the user saves their own.
String get defaultDomainRegionRoutesText => [
  for (final entry in builtinDomainRegionRoutes.entries)
    '${entry.key}=${entry.value}',
].join('\n');

/// Stored list wins whole: built-ins are defaults to edit, not rules
/// forced back in after the user deletes them.
Map<String, String> effectiveDomainRegionRoutes(String? stored) =>
    stored == null
    ? builtinDomainRegionRoutes
    : parseDomainRegionRoutes(stored);

/// User lines of `domain=SG`; unknown regions and malformed lines drop.
Map<String, String> parseDomainRegionRoutes(String text) {
  final routes = <String, String>{};
  for (final line in text.split(RegExp(r'[\n,;]'))) {
    final parts = line.trim().split('=');
    if (parts.length != 2) {
      continue;
    }
    final domain = parts[0].trim().toLowerCase();
    final region = parts[1].trim().toUpperCase();
    if (domain.contains('.') && warpExitRegions.containsKey(region)) {
      routes[domain] = region;
    }
  }
  return routes;
}

/// Cloudflare egress ranges: a WARP exit is in country yet still a
/// datacenter address, which region-locked streaming refuses.
const _cloudflareV4 = <(int, int)>[
  (0x6715F400, 22),
  (0x6716C800, 22),
  (0x671F0400, 22),
  (0x68100000, 12),
  (0x6CA2C000, 18),
  (0x83004800, 22),
  (0x8D654000, 18),
  (0xA29E0000, 15),
  (0xAC400000, 13),
  (0xADF53000, 20),
  (0xBC726000, 20),
  (0xBE5DF000, 20),
  (0xC5EAF000, 22),
  (0xC6298000, 17),
  (0xA29F0000, 16),
];

bool isCloudflareExitIp(String ip) {
  final parts = ip.split('.').map(int.tryParse).toList();
  if (parts.length != 4 || parts.any((part) => part == null)) {
    return false;
  }
  final bits = parts.fold(0, (value, part) => (value << 8) | part!);
  return _cloudflareV4.any((range) {
    final mask = (0xFFFFFFFF << (32 - range.$2)) & 0xFFFFFFFF;
    return bits & mask == range.$1 & mask;
  });
}

typedef RegionExitCandidate = ({
  String name,
  String? country,
  String? ip,
  bool home,
});

/// WARP first: a verified in-country WARP exit plays locked
/// services (the official Cloudflare client proves it), so home
/// is only for when no WARP exit verifies in country — the dead
/// carrier case that left domain traffic on a subscription node.
RegionExitCandidate? pickRegionExit(
  List<RegionExitCandidate> candidates,
  String region, {
  required bool residential,
}) {
  bool verified(RegionExitCandidate c) =>
      c.country?.toUpperCase() == region && c.ip != null;
  final order = <bool Function(RegionExitCandidate)>[
    (c) => !c.home && verified(c),
    (c) => c.home && verified(c),
    (c) => c.home,
    (_) => true,
  ];
  for (final test in order) {
    for (final candidate in candidates) {
      if (test(candidate)) {
        return candidate;
      }
    }
  }
  return null;
}

String regionExitType(RegionExitCandidate candidate) {
  if (candidate.ip == null) {
    return '出口未验证';
  }
  if (candidate.home) {
    return '家宽住宅';
  }
  return isCloudflareExitIp(candidate.ip!) ? 'WARP 机房' : 'WARP';
}
