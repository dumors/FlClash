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
    final free = uniqueLabelFor(
      name,
      fallback: name,
      taken: taken.contains,
    );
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
      type: GroupType.URLTest,
      use: memberLabels,
      url: defaultTestUrl,
      interval: 300,
      tolerance: 50,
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
      'GEOIP,LAN,DIRECT,no-resolve',
      'GEOIP,CN,DIRECT,no-resolve',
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
    selectedMap: {nodeSelect: autoSelect},
    memberLabels: memberLabels,
  );
}
