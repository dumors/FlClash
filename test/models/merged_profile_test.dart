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
      expect(groups['自动选择']!.bandwidthCandidates, 3);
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
        '节点选择': '自动选择',
        'YouTube': '自动选择',
        'AI': '自动选择',
        'Streaming': '自动选择',
      });
      expect(groups['YouTube']!.proxies, ['自动选择', '节点选择', 'PANEL', 'muse']);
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
        hasAiRegionNodes: true,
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
      expect(groups['家宽出口']!.type, GroupType.Fallback);
      expect(groups['家宽出口']!.proxies, ['家宽 1', '家宽 2']);
      expect(groups['家宽出口']!.interval, 600);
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
    });

    test('without region nodes AI defaults to auto-select', () {
      final template = buildMergedProfileTemplate(
        subscriptions: [_subscription('PANEL'), _subscription('muse')],
        autoSelectName: '自动选择',
        nodeSelectName: '节点选择',
        homeProxyNames: ['家宽 1'],
      )!;

      final names = [for (final group in template.groups) group.name];
      expect(names, isNot(contains('AI 地区优选')));
      expect(template.aiRegionGroupName, isNull);
      expect(template.selectedMap['AI'], '自动选择');
      expect(
        template.rules.where((rule) => rule.ruleTarget == '家宽出口'),
        hasLength(2),
      );
    });

    test('without home exits copilot falls to the AI group', () {
      final template = buildMergedProfileTemplate(
        subscriptions: [_subscription('PANEL'), _subscription('muse')],
        autoSelectName: '自动选择',
        nodeSelectName: '节点选择',
        hasAiRegionNodes: true,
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
      expect(template.selectedMap.values.toSet(), {auto.name});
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

    test('reads node names out of a subscription config', () {
      expect(
        hasAiRegionProxyNames(
          'proxies:\n  - {name: 香港01, type: ss}\n  - {name: 日本01, type: ss}\n',
        ),
        isTrue,
      );
      expect(
        hasAiRegionProxyNames('proxies:\n  - {name: 香港01, type: ss}\n'),
        isFalse,
      );
      expect(hasAiRegionProxyNames('not: [valid'), isFalse);
    });
  });
}
