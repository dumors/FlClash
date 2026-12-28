import 'dart:convert';

import 'clash_config.dart';

/// A VPNGate volunteer's home broadband as an OpenVPN exit, dialed
/// through auto-select so sites see the volunteer, not a datacenter.
const homeExitGroupName = '家宽出口';
const homeExitProxyPrefix = '家宽 ';

const homeExitProxyCount = 15;

/// VPNGate's list, official first; the first source that answers wins.
const homeExitSources = [
  'https://www.vpngate.net/api/iphone/',
  'https://zjh012600.github.io/laobing-homeip/vpngate.csv',
  'https://cdn.jsdelivr.net/gh/zjh012600/laobing-homeip@main/mirror/vpngate.csv',
  'https://ghfast.top/https://raw.githubusercontent.com/zjh012600/laobing-homeip/main/mirror/vpngate.csv',
  'https://raw.githubusercontent.com/zjh012600/laobing-homeip/main/mirror/vpngate.csv',
];

/// Nearest first: fallback takes the first live slot.
const _countryRank = [
  'JP',
  'KR',
  'TW',
  'SG',
  'US',
  'AU',
  'CA',
  'GB',
  'DE',
  'NL',
  'FR',
];

final _notHome = RegExp(
  r'academic|university|datacenter|data center|hosting|cloud',
  caseSensitive: false,
);

int _portRank(int port) => switch (port) {
  443 => 0,
  992 => 1,
  _ => 2,
};

bool isHomeExitProxyName(String name) =>
    RegExp('^$homeExitProxyPrefix\\d+\$').hasMatch(name);

List<String> homeExitProxyNames(int count) => [
  for (var index = 1; index <= count; index++) '$homeExitProxyPrefix$index',
];

class _Volunteer {
  const _Volunteer({
    required this.ip,
    required this.country,
    required this.score,
    required this.ping,
    required this.speed,
    required this.publicVpn,
    required this.sessions,
    required this.definition,
  });

  final String ip;
  final String country;
  final int score;
  final int ping;
  final int speed;
  // VPNGate's own public-vpn hosts are datacenter exits, not homes.
  final bool publicVpn;
  final int sessions;
  final Map<String, dynamic> definition;

  String get subnet => ip.split('.').take(3).join('.');

  int get port => definition['port'] as int;
}

/// VPNGate CSV as slot-named OpenVPN definitions, best first: countries
/// round-robin, TCP only (the front transport is a proxy dial), one /24
/// each. Empty when nothing usable is in the list.
List<Map<String, dynamic>> homeExitDefinitions(String csv) {
  final volunteers = <_Volunteer>[];
  for (final line in csv.split('\n')) {
    final volunteer = _volunteerOf(line.trim());
    if (volunteer != null) {
      volunteers.add(volunteer);
    }
  }
  volunteers.sort((a, b) {
    final byPort = _portRank(a.port).compareTo(_portRank(b.port));
    if (byPort != 0) {
      return byPort;
    }
    if (a.publicVpn != b.publicVpn) {
      return a.publicVpn ? 1 : -1;
    }
    // A loaded volunteer handshakes slowly or not at all through a
    // second hop, whatever its score says.
    final bySessions = a.sessions.compareTo(b.sessions);
    if (bySessions != 0) {
      return bySessions;
    }
    final byScore = b.score.compareTo(a.score);
    if (byScore != 0) {
      return byScore;
    }
    final bySpeed = b.speed.compareTo(a.speed);
    return bySpeed != 0 ? bySpeed : a.ping.compareTo(b.ping);
  });
  final byCountry = <String, List<_Volunteer>>{
    for (final country in _countryRank)
      country: [
        for (final volunteer in volunteers)
          if (volunteer.country == country) volunteer,
      ],
  };
  final picked = <_Volunteer>[];
  final subnets = <String>{};
  final rounds = byCountry.values.fold(
    0,
    (longest, candidates) =>
        candidates.length > longest ? candidates.length : longest,
  );
  for (
    var round = 0;
    round < rounds && picked.length < homeExitProxyCount;
    round++
  ) {
    for (final country in _countryRank) {
      final candidates = byCountry[country]!;
      if (round >= candidates.length) {
        continue;
      }
      final volunteer = candidates[round];
      if (!subnets.add(volunteer.subnet)) {
        continue;
      }
      picked.add(volunteer);
      if (picked.length >= homeExitProxyCount) {
        break;
      }
    }
  }
  final names = homeExitProxyNames(picked.length);
  return [
    for (final (index, volunteer) in picked.indexed)
      {...volunteer.definition, 'name': names[index]},
  ];
}

_Volunteer? _volunteerOf(String line) {
  if (line.isEmpty || line.startsWith('*') || line.startsWith('#')) {
    return null;
  }
  // The operator and message fields may hold commas; the config is the
  // last field and the first twelve never move.
  final fields = line.split(',');
  if (fields.length < 15) {
    return null;
  }
  final country = fields[6].trim().toUpperCase();
  if (!_countryRank.contains(country)) {
    return null;
  }
  final operator = fields.sublist(12, fields.length - 1).join(',');
  if (_notHome.hasMatch(operator)) {
    return null;
  }
  final sessions = int.tryParse(fields[7].trim()) ?? 0;
  if (sessions > 40) {
    return null;
  }
  final String config;
  try {
    config = utf8.decode(base64.decode(fields.last.trim()));
  } on FormatException {
    return null;
  }
  final definition = _openVpnDefinition(config);
  if (definition == null) {
    return null;
  }
  return _Volunteer(
    ip: fields[1].trim(),
    country: country,
    score: int.tryParse(fields[2].trim()) ?? 0,
    ping: int.tryParse(fields[3].trim()) ?? 1 << 30,
    speed: int.tryParse(fields[4].trim()) ?? 0,
    publicVpn: fields[0].trim().toLowerCase().startsWith('public-vpn'),
    sessions: sessions,
    definition: definition,
  );
}

Map<String, dynamic>? _openVpnDefinition(String config) {
  final blocks = <String, String>{};
  final directives = <String, List<String>>{};
  String? block;
  final blockText = StringBuffer();
  for (final raw in config.split('\n')) {
    final line = raw.trim();
    if (block != null) {
      if (line == '</$block>') {
        blocks[block] = blockText.toString().trim();
        block = null;
        blockText.clear();
      } else {
        blockText.writeln(line);
      }
      continue;
    }
    if (line.isEmpty || line.startsWith('#') || line.startsWith(';')) {
      continue;
    }
    final open = RegExp(r'^<([\w-]+)>$').firstMatch(line);
    if (open != null) {
      block = open.group(1);
      continue;
    }
    final parts = line.split(RegExp(r'\s+'));
    directives[parts.first.toLowerCase()] = parts.sublist(1);
  }
  String? value(String key) => directives[key]?.firstOrNull;
  final proto = value('proto')?.toLowerCase() ?? '';
  if (!proto.startsWith('tcp')) {
    return null;
  }
  final remote = directives['remote'];
  final ca = blocks['ca'];
  if (remote == null || remote.length < 2 || ca == null || ca.isEmpty) {
    return null;
  }
  final port = int.tryParse(remote[1]);
  if (port == null || port <= 0) {
    return null;
  }
  final cert = blocks['cert'];
  final key = blocks['key'];
  final tlsAuth = blocks['tls-auth'];
  final tlsCrypt = blocks['tls-crypt'];
  final tlsCryptV2 = blocks['tls-crypt-v2'];
  return {
    'type': 'openvpn',
    'server': remote[0],
    'port': port,
    'proto': 'tcp',
    'udp': true,
    'username': 'vpn',
    'password': 'vpn',
    'ca': ca,
    if (cert != null && key != null) ...{'cert': cert, 'key': key},
    'tls-auth': ?(tlsCryptV2 == null ? tlsAuth : null),
    'tls-crypt': ?(tlsCryptV2 == null && tlsAuth == null ? tlsCrypt : null),
    'tls-crypt-v2': ?tlsCryptV2,
    'key-direction': ?(tlsCryptV2 == null ? value('key-direction') : null),
    'cipher': ?value('cipher'),
    'data-ciphers': ?value('data-ciphers')?.split(':'),
    'auth': ?value('auth'),
    'comp-lzo': ?value('comp-lzo'),
    'ping': ?int.tryParse(value('ping') ?? ''),
    'ping-restart': ?int.tryParse(value('ping-restart') ?? ''),
    'handshake-timeout': 30,
    'mtu': 1200,
  };
}

/// Slots with definitions replaced in place, ids and order kept; a slot
/// the new list no longer fills is left out rather than dangling.
List<CustomProxy> refreshedHomeExitProxies(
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
