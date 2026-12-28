import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'clash_config.dart';

/// Cloudflare WARP as the carrier under the home exits: WireGuard to
/// Cloudflare, then OpenVPN to the volunteer, so the front transport
/// no longer depends on a subscription node dialing arbitrary TCP.
const warpCarrierGroupName = 'WARP 前置';
const warpCarrierProxyPrefix = 'WARP ';
const warpCarrierProxyCount = 12;

const _fallbackServerPublicKey = 'bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo=';

const _registrationVersions = [
  'v0a4471',
  'v0a2158',
  'v0a1922',
  'v0i1909051800',
];

/// WARP endpoints, ports staggered so one blocked port leaves others.
const warpEndpoints = <(String, int)>[
  ('162.159.192.1', 2408),
  ('162.159.193.1', 2408),
  ('162.159.195.1', 500),
  ('188.114.96.1', 2408),
  ('188.114.97.1', 1701),
  ('188.114.98.1', 4500),
  ('188.114.99.1', 2408),
  ('8.6.112.1', 2408),
  ('162.159.192.2', 500),
  ('162.159.193.2', 1701),
  ('188.114.96.2', 4500),
  ('188.114.97.2', 2408),
];

bool isWarpCarrierProxyName(String name) =>
    RegExp('^$warpCarrierProxyPrefix\\d+\$').hasMatch(name);

List<String> warpCarrierProxyNames(int count) => [
  for (var index = 1; index <= count; index++) '$warpCarrierProxyPrefix$index',
];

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
  final config = decoded['config'];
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
    deviceId: decoded['id'] is String
        ? decoded['id'] as String
        : fallback?.deviceId ?? '',
    token: decoded['token'] is String
        ? decoded['token'] as String
        : fallback?.token ?? '',
    registeredAt: registeredAt,
  );
}

/// Slot-named WireGuard definitions for [device], one per endpoint.
List<Map<String, dynamic>> warpCarrierDefinitions(WarpDevice device) {
  final names = warpCarrierProxyNames(warpCarrierProxyCount);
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
            'allowed-ips': ['0.0.0.0/0'],
            'persistent-keepalive': 25,
          },
        ],
        'amnezia-wg-option': _amneziaOption(device, endpoint),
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
  return [
    for (final definition in definitions)
      if (byName[definition['name']] case final slot?)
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
