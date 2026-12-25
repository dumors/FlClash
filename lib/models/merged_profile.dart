import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';

import 'clash_config.dart';
import 'profile.dart';

/// What a merged profile is created with: one auto-select group over every
/// subscription, one select group per subscription, and a node-select group
/// naming them all, so unified rules point at a single place.
typedef MergedProfileTemplate = ({
  List<ProxyGroup> groups,
  List<Rule> rules,
  ProfileOverrides overrides,
  Map<String, String> selectedMap,
  List<String> memberLabels,
});

/// Null when fewer than two distinct subscriptions are given. A subscription
/// label is its provider name, so two subscriptions sharing one cannot both
/// join; the first wins and the rest are left out.
// Per-service selectors default to the smart auto-select, which remembers
// the best node per site; pinning one to a subscription overrides that
// service alone, e.g. where a region blocks it.
const _serviceGroups = <String, List<String>>{
  'YouTube': [
    'DOMAIN-SUFFIX,youtube.com',
    'DOMAIN-SUFFIX,googlevideo.com',
    'DOMAIN-SUFFIX,ytimg.com',
    'DOMAIN-SUFFIX,youtube-nocookie.com',
    'DOMAIN-SUFFIX,youtu.be',
  ],
  'AI': [
    'DOMAIN-SUFFIX,openai.com',
    'DOMAIN-SUFFIX,chatgpt.com',
    'DOMAIN-SUFFIX,oaistatic.com',
    'DOMAIN-SUFFIX,oaiusercontent.com',
    'DOMAIN-SUFFIX,anthropic.com',
    'DOMAIN-SUFFIX,claude.ai',
    'DOMAIN,gemini.google.com',
    'DOMAIN,aistudio.google.com',
  ],
  'Streaming': [
    'DOMAIN-SUFFIX,netflix.com',
    'DOMAIN-SUFFIX,nflxvideo.net',
    'DOMAIN-SUFFIX,nflximg.net',
    'DOMAIN-SUFFIX,disneyplus.com',
    'DOMAIN-SUFFIX,dssott.com',
    'DOMAIN-SUFFIX,primevideo.com',
    'DOMAIN-SUFFIX,spotify.com',
    'DOMAIN-SUFFIX,scdn.co',
    'DOMAIN-SUFFIX,tiktok.com',
    'DOMAIN-SUFFIX,tiktokcdn.com',
  ],
};

MergedProfileTemplate? buildMergedProfileTemplate({
  required List<Profile> subscriptions,
  required String autoSelectName,
  required String nodeSelectName,
}) {
  final members = <Profile>[];
  final memberLabels = <String>[];
  for (final subscription in subscriptions) {
    if (subscription.type == ProfileType.custom) {
      continue;
    }
    final label = subscription.realLabel;
    if (memberLabels.contains(label)) {
      continue;
    }
    members.add(subscription);
    memberLabels.add(label);
  }
  if (members.length < 2) {
    return null;
  }
  final taken = {...memberLabels, 'DIRECT', 'REJECT'};
  String freeName(String name) {
    final free = uniqueLabelFor(name, fallback: name, taken: taken.contains);
    taken.add(free);
    return free;
  }

  final autoSelect = freeName(autoSelectName);
  final nodeSelect = freeName(nodeSelectName);
  // A subscription named like a builtin keeps its provider name in `use`,
  // but its group needs a name of its own.
  final groupNames = [
    for (final label in memberLabels)
      if (label == 'DIRECT' || label == 'REJECT') freeName(label) else label,
  ];
  final serviceNames = {
    for (final name in _serviceGroups.keys) name: freeName(name),
  };
  final groups = <ProxyGroup>[
    ProxyGroup(
      id: snowflake.id,
      name: nodeSelect,
      type: GroupType.Selector,
      proxies: [autoSelect, 'DIRECT', 'REJECT', ...groupNames],
      defaultSelected: autoSelect,
    ),
    ProxyGroup(
      id: snowflake.id,
      name: autoSelect,
      // Smart remembers the best node per site and ejects failing ones,
      // where url-test pins every service to one latency winner.
      type: GroupType.Smart,
      use: memberLabels,
      url: defaultTestUrl,
      // A long half-life and wide tolerance keep a working node instead of
      // chasing every small latency win, which drops live connections.
      interval: 600,
      tolerance: 200,
      excludeFilter: r'(?i)剩余|到期|过期|重置|官网|订阅|流量|traffic|expire|reset|official',
      // Preferred-IP relay nodes and far regions score worse than their
      // latency alone suggests; nearby regions get a head start.
      policyPriority:
          r'优选:0.5;(?i)香港|新加坡|日本|台湾|美国|\bHK\b|\bSG\b|\bJP\b|\bTW\b|\bUS\b:1.5;'
          r'(?i)德国|英国|法国|荷兰|欧洲|\bDE\b|\bUK\b|\bFR\b|\bNL\b|\bEU\b:0.5',
    ),
    for (final name in _serviceGroups.keys)
      ProxyGroup(
        id: snowflake.id,
        name: serviceNames[name]!,
        type: GroupType.Selector,
        proxies: [autoSelect, nodeSelect, ...groupNames],
        defaultSelected: autoSelect,
      ),
    for (final (index, label) in memberLabels.indexed)
      ProxyGroup(
        id: snowflake.id,
        name: groupNames[index],
        type: GroupType.Selector,
        use: [label],
      ),
  ];
  final rules = [
    for (final raw in [
      'GEOSITE,private,DIRECT',
      'GEOSITE,cn,DIRECT',
      'GEOIP,LAN,DIRECT,no-resolve',
      'GEOIP,CN,DIRECT,no-resolve',
      for (final entry in _serviceGroups.entries)
        for (final domain in entry.value) '$domain,${serviceNames[entry.key]}',
      'MATCH,$nodeSelect',
    ])
      Rule.parse(raw),
  ];
  return (
    groups: groups,
    rules: rules,
    overrides: ProfileOverrides(
      proxyProviders: {
        for (final label in memberLabels)
          label: ProxyProviderOptions(
            proxyOverride: ProviderOverride(additionalPrefix: '[$label] '),
          ),
      },
    ),
    selectedMap: {
      nodeSelect: autoSelect,
      for (final name in serviceNames.values) name: autoSelect,
    },
    memberLabels: memberLabels,
  );
}
