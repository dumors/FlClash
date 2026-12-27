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
}
