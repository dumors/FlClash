import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:test/test.dart';

Profile _subscription(String label) =>
    Profile.normal(label: label, url: 'https://example.com/$label');

void main() {
  group('buildMergedProfileTemplate', () {
    test('builds auto-select over every subscription', () {
      final template = buildMergedProfileTemplate(
        subscriptions: [_subscription('PANEL'), _subscription('muse')],
        autoSelectName: '自动选择',
        nodeSelectName: '节点选择',
      )!;

      expect(template.memberLabels, ['PANEL', 'muse']);
      final groups = {for (final group in template.groups) group.name: group};
      expect(groups.keys, [
        '节点选择',
        '自动选择',
        'YouTube',
        'AI',
        'Streaming',
        'PANEL',
        'muse',
      ]);
      expect(groups['自动选择']!.type, GroupType.Smart);
      expect(groups['自动选择']!.bandwidthUrl, isNotEmpty);
      expect(groups['自动选择']!.bandwidthCandidates, 1);
      expect(groups['自动选择']!.interval, mergedSmartInterval);
      expect(groups['自动选择']!.tolerance, mergedSmartTolerance);
      expect(groups['自动选择']!.lazy, isFalse);
      expect(groups['YouTube']!.interval, mergedServiceInterval);
      expect(groups['YouTube']!.lazy, isFalse);
      expect(groups['YouTube']!.maxFailedTimes, 1);
      expect(groups['Streaming']!.interval, mergedServiceInterval);
      expect(groups['自动选择']!.use, ['PANEL', 'muse']);
      expect(groups['节点选择']!.type, GroupType.Selector);
      expect(groups['节点选择']!.proxies, [
        '自动选择',
        'DIRECT',
        'REJECT',
        'PANEL',
        'muse',
      ]);
      expect(groups['节点选择']!.defaultSelected, '自动选择');
      expect(groups['PANEL']!.use, ['PANEL']);
      expect(template.selectedMap, {
        'GLOBAL': '节点选择',
        '节点选择': '自动选择',
        'YouTube': '自动选择',
        'AI': '自动选择',
        'Streaming': '自动选择',
      });
      // Fallback: a dead Smart pin is revoked for the first alive
      // subscription group instead of staying failed.
      expect(groups['YouTube']!.type, GroupType.Fallback);
      expect(groups['YouTube']!.proxies, ['自动选择', 'PANEL', 'muse', '节点选择']);
    });

    test('prefixes nodes per subscription and routes MATCH to node select', () {
      final template = buildMergedProfileTemplate(
        subscriptions: [_subscription('PANEL'), _subscription('muse')],
        autoSelectName: '自动选择',
        nodeSelectName: '节点选择',
      )!;

      final providers = template.overrides.proxyProviders;
      expect(providers['PANEL']!.proxyOverride.additionalPrefix, '[PANEL] ');
      expect(providers['muse']!.proxyOverride.additionalPrefix, '[muse] ');
      expect(template.rules.last.ruleAction, RuleAction.MATCH);
      expect(template.rules.last.ruleTarget, '节点选择');
      expect(template.rules.map((rule) => rule.ruleTarget), contains('DIRECT'));
      final targets = template.rules.map((rule) => rule.ruleTarget).toSet();
      expect(targets, containsAll(['YouTube', 'AI', 'Streaming']));
    });

    test('needs two distinct subscriptions', () {
      expect(
        buildMergedProfileTemplate(
          subscriptions: [_subscription('PANEL')],
          autoSelectName: '自动选择',
          nodeSelectName: '节点选择',
        ),
        isNull,
      );
      expect(
        buildMergedProfileTemplate(
          subscriptions: [
            _subscription('PANEL'),
            _subscription('PANEL'),
            Profile.custom(label: 'custom'),
          ],
          autoSelectName: '自动选择',
          nodeSelectName: '节点选择',
        ),
        isNull,
      );
    });

    test('copilot takes the home exits, other AI the region group', () {
      final template = buildMergedProfileTemplate(
        subscriptions: [_subscription('PANEL'), _subscription('muse')],
        autoSelectName: '自动选择',
        nodeSelectName: '节点选择',
        homeProxyNames: ['家宽 1', '家宽 2'],
        aiRegionNodeCount: 2,
      )!;

      final groups = {for (final group in template.groups) group.name: group};
      expect(groups.keys, [
        '节点选择',
        '自动选择',
        'AI 地区优选',
        '家宽出口',
        'YouTube',
        'AI',
        'Streaming',
        'PANEL',
        'muse',
      ]);
      expect(groups['家宽出口']!.type, GroupType.URLTest);
      expect(groups['家宽出口']!.proxies, ['家宽 1', '家宽 2']);
      expect(groups['家宽出口']!.interval, mergedHomeInterval);
      expect(groups['家宽出口']!.tolerance, mergedHomeTolerance);
      expect(groups['家宽出口']!.lazy, isFalse);
      expect(groups['家宽出口']!.timeout, 30000);
      expect(groups['AI 地区优选']!.type, GroupType.Smart);
      expect(groups['AI 地区优选']!.use, ['PANEL', 'muse']);
      expect(groups['AI 地区优选']!.filter, aiRegionFilter);
      expect(groups['AI']!.proxies, [
        'AI 地区优选',
        '家宽出口',
        '自动选择',
        '节点选择',
        'PANEL',
        'muse',
      ]);
      expect(groups['AI']!.defaultSelected, 'AI 地区优选');
      expect(template.selectedMap['AI'], 'AI 地区优选');
      expect(groups['节点选择']!.proxies, [
        '自动选择',
        '家宽出口',
        'DIRECT',
        'REJECT',
        'PANEL',
        'muse',
      ]);
      expect(groups['节点选择']!.defaultSelected, '自动选择');
      expect(template.homeGroupName, '家宽出口');
      expect(template.aiRegionGroupName, 'AI 地区优选');
      expect(template.autoSelectGroupName, '自动选择');

      final copilot = template.rules.indexWhere(
        (rule) => rule.content == 'copilot.microsoft.com',
      );
      final gemini = template.rules.indexWhere(
        (rule) => rule.content == 'gemini.google.com',
      );
      expect(copilot, isNonNegative);
      expect(template.rules[copilot].ruleTarget, '家宽出口');
      expect(
        template.rules.where((rule) => rule.ruleTarget == '家宽出口'),
        hasLength(2),
      );
      expect(copilot, lessThan(gemini));
      expect(template.rules[gemini].ruleTarget, 'AI');
      final claude = template.rules.indexWhere(
        (rule) => rule.content == 'claude.ai',
      );
      final cnDirect = template.rules.indexWhere(
        (rule) => rule.content == 'CN' && rule.ruleTarget == 'DIRECT',
      );
      expect(claude, isNonNegative);
      expect(cnDirect, isNonNegative);
      expect(claude, lessThan(cnDirect));
      final play = template.rules.indexWhere(
        (rule) => rule.content == 'play.googleapis.com',
      );
      expect(play, isNonNegative);
      expect(template.rules[play].ruleTarget, '自动选择');
      expect(play, lessThan(cnDirect));
    });

    test('warp exit region routes gemini, copilot stays home', () {
      final template = buildMergedProfileTemplate(
        subscriptions: [_subscription('CFNext'), _subscription('edgetunnel')],
        autoSelectName: '自动选择',
        nodeSelectName: '节点选择',
        homeProxyNames: ['家宽 1', '家宽 2'],
        warpCarrierNames: ['团队 WARP H3 1', '团队 WARP H2 1', '团队 WARP 1'],
        warpRegionNames: ['WARP·日本 1', 'WARP·日本 2'],
        warpExitRegion: 'JP',
        homeNamesByRegion: {
          'JP': ['家宽 1'],
        },
      )!;
      final groups = {for (final group in template.groups) group.name: group};
      // Same-country home only: a generic home group could exit in
      // any country and defeat the region lock it backs up.
      expect(groups['WARP·日本']!.proxies, ['WARP·日本 1', 'WARP·日本 2', '家宽 1']);
      expect(groups['WARP·日本']!.type, GroupType.Selector);
      expect(groups['YouTube']!.proxies, contains('WARP·日本'));
      expect(groups['AI']!.proxies, contains('WARP·日本'));
      final gemini = template.rules.firstWhere(
        (rule) => rule.content == 'gemini.google.com',
      );
      final copilot = template.rules.firstWhere(
        (rule) => rule.content == 'copilot.microsoft.com',
      );
      expect(gemini.ruleTarget, 'WARP·日本');
      expect(copilot.ruleTarget, '家宽出口');
      expect(template.warpRegionGroupName, 'WARP·日本');
    });

    test('locked domains route to their region group on auto', () {
      final template = buildMergedProfileTemplate(
        subscriptions: [_subscription('CFNext'), _subscription('edgetunnel')],
        autoSelectName: '自动选择',
        nodeSelectName: '节点选择',
        homeProxyNames: ['家宽 1'],
        warpCarrierNames: ['团队 WARP H3 1', '团队 WARP H2 1', '团队 WARP 1'],
        warpRegionNamesByRegion: {
          'SG': ['WARP·新加坡 1'],
        },
        domainRegionRoutes: builtinDomainRegionRoutes,
      )!;
      final groups = {for (final group in template.groups) group.name: group};
      expect(groups.keys, contains('WARP·新加坡'));
      final mewatch = template.rules.indexWhere(
        (rule) => rule.content == 'mewatch.sg',
      );
      expect(mewatch, isNonNegative);
      expect(template.rules[mewatch].ruleTarget, 'WARP·新加坡');
      final cnDirect = template.rules.indexWhere(
        (rule) => rule.content == 'CN' && rule.ruleTarget == 'DIRECT',
      );
      expect(mewatch, lessThan(cnDirect));
      expect(parseDomainRegionRoutes('example.com=SG\nbad\nx.com=ZZ'), {
        'example.com': 'SG',
      });
      // Built-ins seed the editable list; a saved list replaces them
      // whole, so deleting mewatch.sg stays deleted.
      expect(effectiveDomainRegionRoutes(null)['mewatch.sg'], 'SG');
      expect(effectiveDomainRegionRoutes('example.com=JP'), {
        'example.com': 'JP',
      });
      expect(effectiveDomainRegionRoutes(''), isEmpty);
      // Playback hosts follow the page domain to Singapore.
      final expanded = expandedDomainRegionRoutes({'mewatch.sg': 'SG'});
      expect(expanded['ott.kaltura.com'], 'SG');
      expect(expanded['cdnapisec.kaltura.com'], 'SG');
      expect(expanded['k-toggle.akamaized.net'], 'SG');
      expect(expanded['mediacorp.com'], 'SG');
    });

    test('locked domain prefers verified in-country WARP, home fallback', () {
      const warpSg = (
        name: 'WARP·新加坡 1',
        country: 'SG',
        ip: '104.28.163.28',
        home: false,
      );
      const homeSg = (
        name: '家宽 7',
        country: 'SG',
        ip: '118.200.1.2',
        home: true,
      );
      const homeJp = (
        name: '家宽 2',
        country: 'JP',
        ip: '60.120.1.2',
        home: true,
      );
      expect(isCloudflareExitIp('104.28.163.28'), isTrue);
      expect(isCloudflareExitIp('118.200.1.2'), isFalse);
      // mewatch plays through the official WARP client, so a
      // verified Singapore WARP wins; home is the fallback.
      expect(
        pickRegionExit([warpSg, homeJp, homeSg], 'SG', residential: true)?.name,
        'WARP·新加坡 1',
      );
      expect(
        pickRegionExit([homeJp, homeSg], 'SG', residential: true)?.name,
        '家宽 7',
      );
      // No verified home: WARP stays as fallback, not nothing.
      expect(
        pickRegionExit([warpSg, homeJp], 'SG', residential: true)?.name,
        'WARP·新加坡 1',
      );
      // Gemini-style region pick: WARP first for speed.
      expect(
        pickRegionExit([homeSg, warpSg], 'SG', residential: false)?.name,
        'WARP·新加坡 1',
      );
      expect(regionExitType(warpSg), 'WARP 机房');
      expect(regionExitType(homeSg), '家宽住宅');
    });

    test('without plain region nodes gemini takes the home exits too', () {
      final template = buildMergedProfileTemplate(
        subscriptions: [_subscription('PANEL'), _subscription('muse')],
        autoSelectName: '自动选择',
        nodeSelectName: '节点选择',
        homeProxyNames: ['家宽 1'],
      )!;

      final names = [for (final group in template.groups) group.name];
      expect(names, isNot(contains('AI 地区优选')));
      expect(template.aiRegionGroupName, isNull);
      expect(template.selectedMap['AI'], '家宽出口');
      expect(
        template.rules.where((rule) => rule.ruleTarget == '家宽出口'),
        hasLength(4),
      );
      final gemini = template.rules.indexWhere(
        (rule) => rule.content == 'gemini.google.com',
      );
      expect(template.rules[gemini].ruleTarget, '家宽出口');
      final chatgpt = template.rules.indexWhere(
        (rule) => rule.content == 'chatgpt.com',
      );
      expect(template.rules[chatgpt].ruleTarget, 'AI');
    });

    test('front group needs three plain nodes, else dialer stays auto', () {
      MergedProfileTemplate templateFor(int plainNodeCount) =>
          buildMergedProfileTemplate(
            subscriptions: [_subscription('PANEL'), _subscription('muse')],
            autoSelectName: '自动选择',
            nodeSelectName: '节点选择',
            homeProxyNames: ['家宽 1'],
            plainNodeCount: plainNodeCount,
          )!;

      final plain = templateFor(3);
      expect(plain.frontGroupName, '前置通道');
      final front = plain.groups.firstWhere((group) => group.name == '前置通道');
      expect(front.type, GroupType.URLTest);
      expect(front.use, ['PANEL', 'muse']);
      expect(front.excludeFilter, contains('edgetunnel'));
      expect(front.lazy, isFalse);
      expect(front.interval, mergedFrontInterval);
      expect(front.tolerance, mergedFrontTolerance);

      for (final count in [0, 1, 2]) {
        final template = templateFor(count);
        expect(template.frontGroupName, isNull, reason: '$count');
        expect(
          template.groups.map((group) => group.name),
          isNot(contains('前置通道')),
          reason: '$count',
        );
      }

      final noHome = buildMergedProfileTemplate(
        subscriptions: [_subscription('PANEL'), _subscription('muse')],
        autoSelectName: '自动选择',
        nodeSelectName: '节点选择',
        plainNodeCount: 3,
      )!;
      expect(noHome.frontGroupName, isNull);
    });

    test('one region node alone does not build the AI region group', () {
      final template = buildMergedProfileTemplate(
        subscriptions: [_subscription('PANEL'), _subscription('muse')],
        autoSelectName: '自动选择',
        nodeSelectName: '节点选择',
        homeProxyNames: ['家宽 1'],
        aiRegionNodeCount: 1,
      )!;

      expect(template.aiRegionGroupName, isNull);
      expect(template.selectedMap['AI'], '家宽出口');
      final gemini = template.rules.indexWhere(
        (rule) => rule.content == 'gemini.google.com',
      );
      expect(template.rules[gemini].ruleTarget, '家宽出口');
    });

    test('warp carrier group races auto-select by latency', () {
      final template = buildMergedProfileTemplate(
        subscriptions: [_subscription('PANEL'), _subscription('muse')],
        autoSelectName: '自动选择',
        nodeSelectName: '节点选择',
        homeProxyNames: ['家宽 1'],
        warpCarrierNames: ['WARP 1', 'WARP 2'],
        plainNodeCount: 3,
      )!;

      expect(template.carrierGroupName, 'WARP 前置');
      final carrier = template.groups.firstWhere(
        (group) => group.name == 'WARP 前置',
      );
      expect(carrier.type, GroupType.URLTest);
      expect(carrier.proxies, ['自动选择', 'WARP 1', 'WARP 2']);
      expect(carrier.interval, mergedWarpInterval);
      expect(carrier.tolerance, mergedWarpTolerance);
      expect(carrier.timeout, 10000);
      expect(carrier.lazy, isFalse);

      final noHome = buildMergedProfileTemplate(
        subscriptions: [_subscription('PANEL'), _subscription('muse')],
        autoSelectName: '自动选择',
        nodeSelectName: '节点选择',
        warpCarrierNames: ['WARP 1'],
      )!;
      expect(noHome.carrierGroupName, isNull);
    });

    test('without home exits copilot falls to the AI group', () {
      final template = buildMergedProfileTemplate(
        subscriptions: [_subscription('PANEL'), _subscription('muse')],
        autoSelectName: '自动选择',
        nodeSelectName: '节点选择',
        aiRegionNodeCount: 2,
      )!;

      expect(template.homeGroupName, isNull);
      expect(
        template.rules.where((rule) => rule.ruleTarget == '家宽出口'),
        isEmpty,
      );
      expect(template.selectedMap['AI'], 'AI 地区优选');
    });

    test('uniquifies group names a subscription already takes', () {
      final template = buildMergedProfileTemplate(
        subscriptions: [_subscription('自动选择'), _subscription('DIRECT')],
        autoSelectName: '自动选择',
        nodeSelectName: '节点选择',
      )!;

      final names = [for (final group in template.groups) group.name];
      expect(names.toSet().length, names.length);
      expect(names, isNot(contains('DIRECT')));
      final auto = template.groups.firstWhere(
        (group) => group.type == GroupType.Smart,
      );
      expect(auto.use, ['自动选择', 'DIRECT']);
      expect(template.selectedMap.values.toSet(), {auto.name, '节点选择'});
    });
  });

  group('isAiRegionProxyName', () {
    test('matches flags, Chinese, English and codes', () {
      for (final name in [
        '[muse] 🇯🇵 日本01',
        '[PANEL] Tokyo-02',
        '美国 洛杉矶',
        'SG-01',
        '[x] JP-03',
        'Singapore 1',
        '🇺🇸US-West',
        '台北01',
        'Frankfurt DE',
      ]) {
        expect(isAiRegionProxyName(name), isTrue, reason: name);
      }
    });

    test('excludes unsupported regions even beside a supported token', () {
      for (final name in [
        '🇭🇰 香港01',
        'HK-01',
        '香港 JP 中转',
        '中国大陆',
        'Russia Moscow',
        '剩余流量 100G',
        'node-01',
      ]) {
        expect(isAiRegionProxyName(name), isFalse, reason: name);
      }
    });

    test('cloudflare-class names are not region nodes', () {
      for (final name in [
        '[edgetunnel(1)] JP 电信优选[cf.example.xyz]',
        '[muse] JP 电信优选[jellyfin.example.cc]',
        '[CFNext(1)] JP 电信优选[cf.example.moe]',
        'JP WARP 01',
        'Tokyo cloudflare',
      ]) {
        expect(isAiRegionProxyName(name), isFalse, reason: name);
        expect(isCfClassProxyName(name), isTrue, reason: name);
      }
      expect(isCfClassProxyName('[muse] JP-01'), isFalse);
      expect(isCfClassProxyName('Frankfurt-01'), isFalse);
    });

    test('scan counts only nodes surviving each group filter', () {
      final plain = scanMergedProxyNames(
        'proxies:\n  - {name: 香港01, type: ss}\n  - {name: 日本01, type: ss}\n',
      );
      expect(plain.aiRegionNodes, 1);
      expect(plain.plainNodes, 2);

      final allCf = scanMergedProxyNames(
        'proxies:\n'
        '  - {name: "[edgetunnel] JP 电信优选[cf.example.moe]", type: vless}\n'
        '  - {name: "[muse] JP 电信优选[jellyfin.example.cc]", type: vless}\n',
      );
      expect(allCf.aiRegionNodes, 0);
      expect(allCf.plainNodes, 0);

      expect(scanMergedProxyNames('not: [valid').plainNodes, 0);
      expect(
        scanMergedProxyNames(
          'proxies:\n  - {name: 剩余流量 100G, type: ss}\n',
        ).plainNodes,
        0,
      );
    });

    test('scan applies the subscription prefix the core filters see', () {
      const content =
          'proxies:\n'
          '  - {name: "JP Tokyo 01", type: ss}\n'
          '  - {name: "US Los Angeles 01", type: ss}\n';
      final raw = scanMergedProxyNames(content);
      expect(raw.aiRegionNodes, 2);
      // A CFNext label prefixes every node into the CF-class exclude
      // filter, so the region group would be an empty shell.
      final prefixed = scanMergedProxyNames(content, label: 'CFNext');
      expect(prefixed.aiRegionNodes, 0);
      expect(prefixed.plainNodes, 0);
    });

    test('service selectors offer the carrier and home exits', () {
      final template = buildMergedProfileTemplate(
        subscriptions: [_subscription('CFNext'), _subscription('edgetunnel')],
        autoSelectName: '自动选择',
        nodeSelectName: '节点选择',
        homeProxyNames: ['家宽 1'],
        warpCarrierNames: ['团队 WARP H3 1', '团队 WARP H2 1', '团队 WARP 1'],
      )!;
      final groups = {for (final group in template.groups) group.name: group};
      for (final service in ['YouTube', 'Streaming', 'AI']) {
        expect(
          groups[service]!.proxies,
          containsAll(['WARP 前置', '家宽出口']),
          reason: service,
        );
      }
      // Auto-select first again: forcing WARP first made YouTube
      // slower than the subscription path. WARP exit is fallback.
      expect(groups['YouTube']!.proxies!.first, '自动选择');
      expect(groups['YouTube']!.proxies![1], 'WARP 出口');
      expect(groups['Streaming']!.proxies!.first, '自动选择');
      // H3 only in the streaming exit; H2 capsules stall video.
      expect(groups['WARP 出口']!.proxies, ['团队 WARP H3 1']);
      expect(template.selectedMap['YouTube'], '自动选择');
      expect(groups.keys, isNot(contains('AI 地区优选')));
      // ChatGPT refuses WARP exits, so home leads AI and the group
      // health-checks ChatGPT itself, not a generic 204.
      expect(groups['AI']!.proxies!.first, '家宽出口');
      expect(groups['AI']!.url, mergedAiHealthUrl);
      expect(groups['AI']!.expectedStatus, '200');
      expect(template.selectedMap['AI'], '家宽出口');
      expect(template.selectedMap['GLOBAL'], '节点选择');
    });

    test('all-cf subscriptions with stray plain nodes build no shell groups', () {
      final scan = scanMergedProxyNames(
        'proxies:\n'
        '  - {name: "[edgetunnel(!)] JP 电信优选[cf.877774.xyz 282ms]", type: vless}\n'
        '  - {name: "[CFNext(1)] JP 电信优选[cdn.204910.best 136ms]", type: vless}\n'
        '  - {name: "[muse] JP 电信优选[jellyfin.roddy.eu.cc 160ms]", type: vless}\n'
        '  - {name: "剩余流量：100GB", type: vless}\n'
        '  - {name: "US Los Angeles 01", type: vless}\n',
      );
      expect(scan.plainNodes, 1);
      expect(scan.aiRegionNodes, 1);

      final template = buildMergedProfileTemplate(
        subscriptions: [_subscription('PANEL'), _subscription('muse')],
        autoSelectName: '自动选择',
        nodeSelectName: '节点选择',
        homeProxyNames: ['家宽 1'],
        aiRegionNodeCount: scan.aiRegionNodes,
        plainNodeCount: scan.plainNodes,
      )!;
      final names = [for (final group in template.groups) group.name];
      expect(names, isNot(contains('前置通道')));
      expect(names, isNot(contains('AI 地区优选')));
      expect(template.frontGroupName, isNull);
      expect(template.selectedMap['AI'], '家宽出口');
      for (final content in ['copilot.microsoft.com', 'gemini.google.com']) {
        final rule = template.rules.firstWhere(
          (rule) => rule.content == content,
        );
        expect(rule.ruleTarget, '家宽出口', reason: content);
      }
    });
  });

  group('mergedProfileNeedsStickyGroups', () {
    ProxyGroup group(
      String name,
      GroupType type, {
      int? interval,
      int? tolerance,
      bool? lazy,
    }) => ProxyGroup(
      id: 1,
      name: name,
      type: type,
      interval: interval,
      tolerance: tolerance,
      lazy: lazy,
    );

    test('flags the pre-sticky cadence, accepts the sticky one', () {
      expect(
        mergedProfileNeedsStickyGroups([
          group(
            '自动选择',
            GroupType.Smart,
            interval: 1800,
            tolerance: 50,
            lazy: true,
          ),
        ]),
        isTrue,
      );
      expect(
        mergedProfileNeedsStickyGroups([
          group('YouTube', GroupType.Fallback, interval: 1800, lazy: true),
        ]),
        isTrue,
      );
      expect(
        mergedProfileNeedsStickyGroups([
          group(
            '家宽出口',
            GroupType.URLTest,
            interval: 300,
            tolerance: 100,
            lazy: true,
          ),
        ]),
        isTrue,
      );
      expect(
        mergedProfileNeedsStickyGroups([
          group(
            '自动选择',
            GroupType.Smart,
            interval: mergedSmartInterval,
            tolerance: mergedSmartTolerance,
            lazy: false,
          ),
          group(
            'YouTube',
            GroupType.Fallback,
            interval: mergedServiceInterval,
            lazy: false,
          ),
          group(
            'WARP 出口',
            GroupType.URLTest,
            interval: mergedWarpInterval,
            tolerance: mergedWarpTolerance,
            lazy: false,
          ),
          group('节点选择', GroupType.Selector),
        ]),
        isFalse,
      );
    });
  });
}
