import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';

import 'clash_config.dart';
import 'home_exit.dart';
import 'warp_carrier.dart';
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
  List<String> homeProxyNames,
  String? homeGroupName,
  String autoSelectGroupName,
  String? aiRegionGroupName,
  String? frontGroupName,
  String? carrierGroupName,
  String? warpRegionGroupName,
  Map<String, String> regionGroupNames,
});

const aiRegionGroupName = 'AI 地区优选';
const frontGroupName = '前置通道';

/// Sticky playback cadence: a probe round probes every member and a
/// fresh winner moves live streams, so rounds are hourly or slower
/// and only a clearly faster member (tolerance) replaces the locked
/// one. Not lazy: delays must appear on cold start without a manual
/// tap. Failure still moves at once via max-failed-times.
const mergedSmartInterval = 3600;
const mergedSmartTolerance = 200;
const mergedServiceInterval = 3600;
const mergedHomeInterval = 900;
const mergedHomeTolerance = 200;
const mergedFrontInterval = 1800;
const mergedFrontTolerance = 200;
const mergedWarpInterval = 1800;
const mergedWarpTolerance = 300;

/// The AI fallback health-checks ChatGPT itself: a generic 204 only
/// proves the exit reaches Google, and region WARP groups parked
/// there while ChatGPT refused the exit.
const mergedAiHealthUrl = 'https://chatgpt.com/';

/// True when a stored merged profile still carries a faster probe
/// cadence than the sticky one, so it regenerates once on sight
/// instead of keeping the old intervals until a manual re-merge.
bool mergedProfileNeedsStickyGroups(List<ProxyGroup> groups) {
  bool named(ProxyGroup group, String base) =>
      group.name == base || group.name.startsWith('$base(');
  bool stale(ProxyGroup group, int interval, int tolerance) =>
      (group.interval ?? 0) < interval ||
      group.lazy == true ||
      (group.tolerance ?? 0) < tolerance;
  return groups.any(
    (group) => switch (group.type) {
      GroupType.Smart => stale(
        group,
        mergedSmartInterval,
        mergedSmartTolerance,
      ),
      GroupType.Fallback =>
        (named(group, 'YouTube') ||
                named(group, 'Streaming') ||
                named(group, 'AI')) &&
            ((group.interval ?? 0) < mergedServiceInterval ||
                group.lazy == true),
      GroupType.URLTest =>
        (named(group, homeExitGroupName) &&
                stale(group, mergedHomeInterval, mergedHomeTolerance)) ||
            (named(group, frontGroupName) &&
                stale(group, mergedFrontInterval, mergedFrontTolerance)) ||
            ((named(group, warpCarrierGroupName) ||
                    named(group, warpExitGroupName)) &&
                stale(group, mergedWarpInterval, mergedWarpTolerance)),
      _ => false,
    },
  );
}

bool mergedProfileNeedsAiExit(List<ProxyGroup> groups) {
  return groups.any(
    (group) =>
        (group.name == 'AI' || group.name.startsWith('AI(')) &&
        group.url != mergedAiHealthUrl,
  );
}

/// A front group over fewer plain nodes than this is one unverified
/// node away from empty, so the dialer stays on auto-select instead.
const frontGroupMinPlainNodes = 3;

/// One region node alone leaves the AI group no alternative when it dies.
const aiRegionGroupMinNodes = 2;

const _junkFilter = r'(?i)剩余|到期|过期|重置|官网|订阅|流量|traffic|expire|reset|official';

/// Cloudflare-fronted nodes exit through WARP whatever region the name claims.
const _cfClassWords = r'edgetunnel|cfnext|优选|warp|cloudflare|cf\.';
const cfClassFilter = '(?i)$_cfClassWords';

final _junkPattern = RegExp(_junkFilter.substring(4), caseSensitive: false);
final _cfClassPattern = RegExp(_cfClassWords, caseSensitive: false);

bool isCfClassProxyName(String name) => _cfClassPattern.hasMatch(name);

/// Regions the AI services accept; they refuse by region, not address
/// type, so the AI group picks from nodes naming these alone.
const _aiRegionWords =
    '🇯🇵|🇺🇸|🇸🇬|🇰🇷|🇹🇼|🇦🇺|🇨🇦|🇬🇧|🇩🇪|🇳🇱|🇫🇷'
    '|日本|东京|大阪|美国|洛杉矶|圣何塞|纽约|芝加哥|达拉斯|西雅图'
    '|新加坡|韩国|首尔|台湾|台北|澳大利亚|澳洲|悉尼|加拿大|多伦多|温哥华'
    '|英国|伦敦|德国|法兰克福|荷兰|阿姆斯特丹|法国|巴黎'
    '|japan|tokyo|osaka|united states|america|los angeles|san jose'
    '|new york|chicago|dallas|seattle|singapore|korea|seoul|taiwan|taipei'
    '|australia|sydney|canada|toronto|vancouver|united kingdom|london'
    '|germany|frankfurt|netherlands|amsterdam|france|paris|usa';
const _aiRegionCodes = r'\b(?:JP|US|SG|KR|TW|AU|CA|GB|UK|DE|NL|FR)\b';
const _aiExcludedWords = '🇭🇰|🇨🇳|🇷🇺|香港|中国|大陆|俄罗斯|hong ?kong|china|russia';
const _aiExcludedCodes = r'\b(?:HK|CN|RU)\b';

const aiRegionFilter = '(?i)$_aiRegionWords|(?-i:$_aiRegionCodes)';
const aiRegionExcludeFilter =
    '$_junkFilter|$cfClassFilter|(?i)$_aiExcludedWords|(?-i:$_aiExcludedCodes)';

final _aiRegionWordPattern = RegExp(_aiRegionWords, caseSensitive: false);
final _aiRegionCodePattern = RegExp(_aiRegionCodes);
final _aiExcludedWordPattern = RegExp(_aiExcludedWords, caseSensitive: false);
final _aiExcludedCodePattern = RegExp(_aiExcludedCodes);

bool isAiRegionProxyName(String name) {
  if (isCfClassProxyName(name) ||
      _aiExcludedWordPattern.hasMatch(name) ||
      _aiExcludedCodePattern.hasMatch(name)) {
    return false;
  }
  return _aiRegionWordPattern.hasMatch(name) ||
      _aiRegionCodePattern.hasMatch(name);
}

/// Nodes that would actually survive each group's filters, counted with
/// the same predicates the filters encode: a group is only created when
/// enough of these exist, never as an empty shell.
typedef MergedProxyScan = ({int aiRegionNodes, int plainNodes});

/// [label] is the subscription label the merged profile prefixes onto
/// every node name; the core filters run on the prefixed name, so the
/// scan must too, or a label like CFNext excludes its own nodes after
/// the scan counted them.
MergedProxyScan scanMergedProxyNames(String content, {String label = ''}) {
  const none = (aiRegionNodes: 0, plainNodes: 0);
  final Object? parsed;
  try {
    parsed = loadPlainYaml(content);
  } catch (_) {
    return none;
  }
  if (parsed is! Map) {
    return none;
  }
  final proxies = parsed['proxies'];
  if (proxies is! List) {
    return none;
  }
  var aiRegionNodes = 0;
  var plainNodes = 0;
  for (final proxy in proxies) {
    if (proxy is! Map || proxy['name'] is! String) {
      continue;
    }
    final name = label.isEmpty
        ? proxy['name'] as String
        : '[$label] ${proxy['name']}';
    if (_junkPattern.hasMatch(name) || isCfClassProxyName(name)) {
      continue;
    }
    plainNodes++;
    if (isAiRegionProxyName(name)) {
      aiRegionNodes++;
    }
  }
  return (aiRegionNodes: aiRegionNodes, plainNodes: plainNodes);
}

/// Copilot alone refuses datacenter exits, so it alone takes home exits.
const _copilotRules = [
  'DOMAIN-SUFFIX,copilot.microsoft.com',
  'DOMAIN-SUFFIX,sydney.bing.com',
];

const _geminiRules = ['DOMAIN,gemini.google.com', 'DOMAIN,aistudio.google.com'];

/// Play downloads stall on direct or a home exit; they take the fast
/// auto-select group explicitly, ahead of the CN direct rules.
const _googlePlayRules = [
  'DOMAIN,play.googleapis.com',
  'DOMAIN,android.clients.google.com',
  'DOMAIN,play.google.com',
  'DOMAIN,play-fe.googleapis.com',
  'DOMAIN-SUFFIX,ggpht.com',
  'DOMAIN,dl.google.com',
  'DOMAIN-SUFFIX,googleusercontent.com',
  'DOMAIN,services.googleapis.com',
];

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
    'DOMAIN-SUFFIX,livekit.cloud',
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

/// Null when fewer than two distinct subscriptions are given. A subscription
/// label is its provider name, so two subscriptions sharing one cannot both
/// join; the first wins and the rest are left out.
MergedProfileTemplate? buildMergedProfileTemplate({
  required List<Profile> subscriptions,
  required String autoSelectName,
  required String nodeSelectName,
  List<String> homeProxyNames = const [],
  List<String> warpCarrierNames = const [],
  List<String> warpRegionNames = const [],
  String? warpExitRegion,
  Map<String, List<String>> warpRegionNamesByRegion = const {},
  Map<String, String> domainRegionRoutes = const {},
  Map<String, List<String>> homeNamesByRegion = const {},
  int aiRegionNodeCount = 0,
  int plainNodeCount = 0,
}) {
  final memberLabels = _memberLabels(subscriptions);
  if (memberLabels.length < 2) {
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
  final homeGroup = homeProxyNames.isEmpty ? null : freeName(homeExitGroupName);
  final aiRegionGroup = aiRegionNodeCount >= aiRegionGroupMinNodes
      ? freeName(aiRegionGroupName)
      : null;
  // Cloudflare-class alone would only duplicate auto-select, and a
  // handful of plain nodes is not a front transport worth trusting.
  final frontGroup =
      homeProxyNames.isNotEmpty && plainNodeCount >= frontGroupMinPlainNodes
      ? freeName(frontGroupName)
      : null;
  final carrierGroup = homeProxyNames.isNotEmpty && warpCarrierNames.isNotEmpty
      ? freeName(warpCarrierGroupName)
      : null;
  final warpExitGroup = warpCarrierNames.isEmpty
      ? null
      : freeName(warpExitGroupName);
  final regionNamesByRegion = <String, List<String>>{
    ...warpRegionNamesByRegion,
    if (warpExitRegion != null && warpRegionNames.isNotEmpty)
      warpExitRegion: warpRegionNames,
  };
  final regionGroups = <String, String>{
    for (final entry in regionNamesByRegion.entries)
      // A region with only same-country home slots (no WARP carrier
      // registered) still gets its group; dropping it would silently
      // drop the domain rules pointing at it.
      if (entry.value.isNotEmpty ||
          (homeNamesByRegion[entry.key] ?? const []).isNotEmpty)
        entry.key: freeName(warpRegionGroupName(entry.key)),
  };
  final regionGroup = warpExitRegion == null
      ? null
      : regionGroups[warpExitRegion];
  final groups = <ProxyGroup>[
    ProxyGroup(
      id: snowflake.id,
      name: nodeSelect,
      type: GroupType.Selector,
      proxies: [autoSelect, ?homeGroup, 'DIRECT', 'REJECT', ...groupNames],
      defaultSelected: autoSelect,
    ),
    _smartGroup(autoSelect, memberLabels),
    if (frontGroup != null) _frontGroup(frontGroup, memberLabels),
    if (carrierGroup != null)
      ProxyGroup(
        id: snowflake.id,
        name: carrierGroup,
        type: GroupType.URLTest,
        // Auto-select first and in the race: a slow WARP loses to the
        // proven subscription front instead of blocking home exits.
        proxies: [autoSelect, ...warpCarrierNames],
        url: defaultTestUrl,
        // Sticky: probing every carrier often and switching on small
        // wins breaks live streams; only failure or a clearly faster
        // sustained carrier replaces the locked endpoint.
        interval: mergedWarpInterval,
        tolerance: mergedWarpTolerance,
        lazy: false,
        // A cold auto-select probe (DNS, dial, TLS) can pass 5s and be
        // marked dead, handing the race to a slow WARP by default.
        timeout: 10000,
      ),
    if (warpExitGroup != null)
      ProxyGroup(
        id: snowflake.id,
        name: warpExitGroup,
        type: GroupType.URLTest,
        // H3 only: an H2 slot answers probes at H3-like latency but
        // carries IP packets as TCP capsules, so inner TCP over TCP
        // stalls video while looking alive. WireGuard slots were
        // dead on the user's network. H2/WG stay in the carrier
        // group for home dialing, not in the streaming exit.
        proxies:
            [
              for (final name in warpCarrierNames)
                if (name.contains(' H3 ')) name,
            ].isEmpty
            ? warpCarrierNames
            : [
                for (final name in warpCarrierNames)
                  if (name.contains(' H3 ')) name,
              ],
        url: defaultTestUrl,
        interval: mergedWarpInterval,
        tolerance: mergedWarpTolerance,
        lazy: false,
        timeout: 10000,
      ),
    if (aiRegionGroup != null)
      _smartGroup(
        aiRegionGroup,
        memberLabels,
        filter: aiRegionFilter,
        exclude: aiRegionExcludeFilter,
      ),
    if (homeGroup != null)
      ProxyGroup(
        id: snowflake.id,
        name: homeGroup,
        // Race by latency: first-alive fallback parked on an 8s slot
        // while a sub-second volunteer sat unused.
        type: GroupType.URLTest,
        proxies: homeProxyNames,
        url: defaultTestUrl,
        interval: mergedHomeInterval,
        tolerance: mergedHomeTolerance,
        lazy: false,
        // One failed dial retests the group instead of parking
        // Copilot on a dead slot until the next round.
        maxFailedTimes: 1,
        timeout: 30000,
      ),
    for (final entry in regionGroups.entries)
      ProxyGroup(
        id: snowflake.id,
        name: entry.value,
        // Selector, not fallback: a fallback health check only proves
        // a carrier is alive, not that its exit is in this country,
        // so a WARP node landing elsewhere would park here forever
        // and never yield to home. The app verifies each member's
        // exit country after applying and picks a verified one:
        // region WARP first for speed, same-country home when no
        // WARP exit verifies.
        type: GroupType.Selector,
        proxies: [
          ...regionNamesByRegion[entry.key]!,
          ...?homeNamesByRegion[entry.key],
        ],
        defaultSelected:
            regionNamesByRegion[entry.key]!.firstOrNull ??
            homeNamesByRegion[entry.key]!.first,
      ),
    for (final name in _serviceGroups.keys)
      ProxyGroup(
        id: snowflake.id,
        name: serviceNames[name]!,
        // Fallback, not selector: a selector parked on a failed
        // Smart group stays failed while a subscription group is
        // alive at 132ms. Fallback revokes a dead pin and moves to
        // the first alive member; manual picks still work.
        type: GroupType.Fallback,
        url: name == 'AI' ? mergedAiHealthUrl : defaultTestUrl,
        expectedStatus: name == 'AI' ? '200' : null,
        interval: mergedServiceInterval,
        timeout: 10000,
        lazy: false,
        maxFailedTimes: 1,
        proxies: name == 'AI'
            ? [
                // ChatGPT refuses Cloudflare/WARP exits as a
                // disallowed ISP, so residential home leads when no
                // real region node exists; unverified region WARP
                // groups answered generic probes and parked AI on
                // an exit ChatGPT would not take.
                ?aiRegionGroup,
                ?homeGroup,
                autoSelect,
                ?warpExitGroup,
                ...regionGroups.values,
                ?carrierGroup,
                nodeSelect,
                ...groupNames,
              ]
            : [
                // Auto-select first: forcing WARP first regressed
                // YouTube below the subscription path the user had
                // yesterday (304KB/s, buffering). WARP exit is the
                // fallback when auto-select dies, and stays manually
                // selectable.
                autoSelect,
                ?warpExitGroup,
                ...groupNames,
                ...regionGroups.values,
                ?carrierGroup,
                ?homeGroup,
                nodeSelect,
              ],
        defaultSelected: name == 'AI'
            ? aiRegionGroup ?? homeGroup ?? autoSelect
            : autoSelect,
      ),
    for (final (index, label) in memberLabels.indexed)
      ProxyGroup(
        id: snowflake.id,
        name: groupNames[index],
        type: GroupType.Selector,
        use: [label],
      ),
  ];
  final rules = _mergedRules(
    autoSelect: autoSelect,
    nodeSelect: nodeSelect,
    serviceNames: serviceNames,
    homeGroup: homeGroup,
    geminiHome: homeGroup != null && aiRegionGroup == null,
    regionGroup: regionGroup,
    domainRegionRoutes: domainRegionRoutes,
    regionGroups: regionGroups,
  );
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
      // The core's GLOBAL lists DIRECT first; global mode must not
      // silently exit through the user's own connection.
      'GLOBAL': nodeSelect,
      nodeSelect: autoSelect,
      for (final entry in serviceNames.entries)
        entry.value: entry.key == 'AI'
            ? aiRegionGroup ?? homeGroup ?? autoSelect
            : autoSelect,
      for (final entry in regionGroups.entries)
        entry.value:
            regionNamesByRegion[entry.key]!.firstOrNull ??
            homeNamesByRegion[entry.key]!.first,
    },
    memberLabels: memberLabels,
    homeProxyNames: homeProxyNames,
    homeGroupName: homeGroup,
    autoSelectGroupName: autoSelect,
    aiRegionGroupName: aiRegionGroup,
    frontGroupName: frontGroup,
    carrierGroupName: carrierGroup,
    warpRegionGroupName: regionGroup,
    regionGroupNames: regionGroups,
  );
}

ProxyGroup _frontGroup(String name, List<String> memberLabels) {
  return ProxyGroup(
    id: snowflake.id,
    name: name,
    type: GroupType.URLTest,
    use: memberLabels,
    url: defaultTestUrl,
    interval: mergedFrontInterval,
    tolerance: mergedFrontTolerance,
    lazy: false,
    timeout: 10000,
    excludeFilter: '$_junkFilter|$cfClassFilter',
  );
}

ProxyGroup _smartGroup(
  String name,
  List<String> memberLabels, {
  String? filter,
  String? exclude,
}) {
  return ProxyGroup(
    id: snowflake.id,
    name: name,
    // Smart picks per site; the bandwidth probe avoids fast-but-thin nodes.
    type: GroupType.Smart,
    use: memberLabels,
    url: defaultTestUrl,
    // A round probes every subscription node and downloads through
    // the winner; that visibly stalls playback and fresh scores move
    // sites mid-stream, so it runs hourly at most (see sticky consts).
    interval: mergedSmartInterval,
    tolerance: mergedSmartTolerance,
    lazy: false,
    bandwidthUrl: 'https://cachefly.cachefly.net/10mb.test',
    bandwidthCandidates: 1,
    filter: filter,
    excludeFilter: exclude ?? _junkFilter,
  );
}

List<Rule> _mergedRules({
  required String autoSelect,
  required String nodeSelect,
  required Map<String, String> serviceNames,
  required String? homeGroup,
  required bool geminiHome,
  String? regionGroup,
  Map<String, String> domainRegionRoutes = const {},
  Map<String, String> regionGroups = const {},
}) {
  return [
    for (final raw in [
      'GEOSITE,private,DIRECT',
      'GEOIP,LAN,DIRECT,no-resolve',
      // Service domains precede the CN direct rules: an anycast address
      // geolocated to CN would otherwise send AI traffic direct.
      for (final domain in _copilotRules)
        '$domain,${homeGroup ?? serviceNames['AI']}',
      // Region-locked domains take their country's exit ahead of
      // every generic rule, whatever the selector is set to.
      for (final entry in expandedDomainRegionRoutes(
        domainRegionRoutes,
      ).entries)
        if (regionGroups[entry.value] != null)
          'DOMAIN-SUFFIX,${entry.key},${regionGroups[entry.value]}',
      for (final domain in _geminiRules)
        '$domain,${regionGroup ?? (geminiHome ? homeGroup : serviceNames['AI'])}',
      for (final entry in _serviceGroups.entries)
        for (final domain in entry.value) '$domain,${serviceNames[entry.key]}',
      for (final domain in _googlePlayRules) '$domain,$autoSelect',
      'GEOSITE,cn,DIRECT',
      'GEOIP,CN,DIRECT,no-resolve',
      'MATCH,$nodeSelect',
    ])
      Rule.parse(raw),
  ];
}

List<String> _memberLabels(List<Profile> subscriptions) {
  final labels = <String>[];
  for (final subscription in subscriptions) {
    if (subscription.type == ProfileType.custom) {
      continue;
    }
    final label = subscription.realLabel;
    if (!labels.contains(label)) {
      labels.add(label);
    }
  }
  return labels;
}
