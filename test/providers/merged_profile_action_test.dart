import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/app_paths.dart';
import '../drift/test_database.dart';
import '../helpers/preferences.dart';
import '../helpers/test_profiles.dart';

String _homeCsv() {
  String row(String ip, String country, int score) {
    final config = base64.encode(
      utf8.encode('client\nproto tcp\nremote $ip 443\n<ca>\nCA-PEM\n</ca>\n'),
    );
    return 'host,$ip,$score,10,1000,Country,$country,5,100,10,1000,2days,home,msg,$config';
  }

  return [
    row('203.0.113.1', 'JP', 900),
    row('198.51.100.1', 'US', 800),
  ].join('\n');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await useAppPaths(await Directory.systemTemp.createTemp());
  });

  test('merged profile groups and rules persist with the profile', () async {
    final testDatabase = useTestDatabase();
    final panel = Profile.normal(
      label: 'PANEL',
      url: 'https://example.com/panel',
    );
    final muse = Profile.normal(label: 'muse', url: 'https://example.com/m');
    final container = ProviderContainer(
      overrides: [
        currentProfileIdProvider.overrideWithBuild((_, _) => panel.id),
        profilesProvider.overrideWith(() => TestProfiles([panel, muse])),
      ],
    );
    addTearDown(container.dispose);

    final id = await container
        .read(profilesActionProvider.notifier)
        .createMergedProfile(
          label: 'Merged',
          subscriptionIds: [panel.id, muse.id],
        );

    expect(id, isNotNull);
    // The group and rule writes are optimistic; let them land.
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final groups = await testDatabase.proxyGroupsDao.query(id!).get();
    expect(groups.map((group) => group.name), containsAll(['PANEL', 'muse']));
    expect(groups, hasLength(7));
    final rules = await testDatabase.rulesDao.queryProfileRules(id).get();
    expect(rules, hasLength(38));
  });

  test('home exit slots dial through auto-select', () async {
    final testDatabase = useTestDatabase();
    await mockPreferences();
    final panel = Profile.normal(
      label: 'PANEL',
      url: 'https://example.com/panel',
    );
    final muse = Profile.normal(label: 'muse', url: 'https://example.com/m');
    final container = ProviderContainer(
      overrides: [
        currentProfileIdProvider.overrideWithBuild((_, _) => panel.id),
        profilesProvider.overrideWith(() => TestProfiles([panel, muse])),
      ],
    );
    addTearDown(container.dispose);
    final action = container.read(profilesActionProvider.notifier);

    var degraded = false;
    final id = await action.createMergedProfile(
      label: 'Merged',
      subscriptionIds: [panel.id, muse.id],
      homeExit: true,
      homeExitFetch: (_) async => _homeCsv(),
      warpHttp: (method, url, headers, body) async =>
          (status: 500, body: 'nope'),
      onCarrierDegraded: () => degraded = true,
    );
    expect(degraded, isTrue);

    expect(id, isNotNull);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final proxies = await testDatabase.customProxiesDao.query().get();
    expect(proxies.map((proxy) => proxy.name), ['家宽 1', '家宽 2']);
    expect(proxies.first.definition['type'], 'openvpn');
    final dialers = await testDatabase.proxyDialersDao.query(id!).get();
    expect(
      {for (final dialer in dialers) dialer.proxyId: dialer.target},
      {
        for (final proxy in proxies)
          proxy.id: currentAppLocalizations.autoSelect,
      },
    );
    final groups = await testDatabase.proxyGroupsDao.query(id).get();
    expect(groups.map((group) => group.name), contains('家宽出口'));
    final rules = await testDatabase.rulesDao.queryProfileRules(id).get();
    // Copilot and, with no plain region node on file, Gemini too.
    expect(rules.where((rule) => rule.ruleTarget == '家宽出口'), hasLength(4));
    expect(await preferences.getHomeExitFetchedAt(), isNotNull);

    // A fresh list is not fetched again on the auto-update sweep.
    await action.refreshHomeExit();
    final after = await testDatabase.customProxiesDao.query().get();
    expect(
      after.map((proxy) => proxy.definition['server']),
      proxies.map((proxy) => proxy.definition['server']),
    );
  });

  test('warp carrier slots carry the home exits when registered', () async {
    final testDatabase = useTestDatabase();
    await mockPreferences();
    final panel = Profile.normal(
      label: 'PANEL',
      url: 'https://example.com/panel',
    );
    final muse = Profile.normal(label: 'muse', url: 'https://example.com/m');
    final container = ProviderContainer(
      overrides: [
        currentProfileIdProvider.overrideWithBuild((_, _) => panel.id),
        profilesProvider.overrideWith(() => TestProfiles([panel, muse])),
      ],
    );
    addTearDown(container.dispose);

    final id = await container
        .read(profilesActionProvider.notifier)
        .createMergedProfile(
          label: 'Merged',
          subscriptionIds: [panel.id, muse.id],
          homeExit: true,
          homeExitFetch: (_) async => _homeCsv(),
          warpHttp: (method, url, headers, body) async => (
            status: 200,
            body: json.encode({
              'id': 'device-1',
              'token': 'token-1',
              'warp_enabled': true,
              'config': {
                'client_id': base64.encode([1, 2, 3]),
                'peers': [
                  {'public_key': 'server-public-key'},
                ],
                'interface': {
                  'addresses': {'v4': '172.16.0.2', 'v6': ''},
                },
              },
            }),
          ),
        );

    expect(id, isNotNull);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final proxies = await testDatabase.customProxiesDao.query().get();
    expect(
      proxies.where((proxy) => isWarpCarrierProxyName(proxy.name)),
      hasLength(warpCarrierProxyCount + 28),
    );
    final dialers = await testDatabase.proxyDialersDao.query(id!).get();
    expect(
      dialers.map((dialer) => dialer.target).toSet(),
      containsAll(['WARP 前置', '家宽 1', '家宽 2']),
    );
    final groups = await testDatabase.proxyGroupsDao.query(id).get();
    final carrier = groups.firstWhere((group) => group.name == 'WARP 前置');
    expect(carrier.proxies!.first, currentAppLocalizations.autoSelect);
    expect(await preferences.getWarpDevice(), isNotNull);
    expect(await preferences.getWarpMasqueDevice(), isNotNull);
  });

  test('merge over CF-labelled subscriptions becomes current', () async {
    final testDatabase = useTestDatabase();
    await mockPreferences();
    final subscriptions = [
      for (final label in ['CFNext', 'edgetunnel', 'edgetunnel(1)'])
        Profile.normal(label: label, url: 'https://example.com/$label'),
    ];
    for (final subscription in subscriptions) {
      final file = await subscription.file;
      await file.parent.create(recursive: true);
      await file.writeAsString('''
proxies:
  - {name: 'JP 电信优选[cf.example.com]', type: vless, server: cf.example.com, port: 443, uuid: x}
  - {name: 'SG 电信优选[cdn.example.com]', type: vless, server: cdn.example.com, port: 443, uuid: x}
''');
    }
    final container = ProviderContainer(
      overrides: [
        currentProfileIdProvider.overrideWithBuild(
          (_, _) => subscriptions.first.id,
        ),
        profilesProvider.overrideWith(() => TestProfiles(subscriptions)),
      ],
    );
    addTearDown(container.dispose);

    final id = await container
        .read(profilesActionProvider.notifier)
        .createMergedProfile(
          label: 'Merged',
          subscriptionIds: [for (final s in subscriptions) s.id],
          homeExit: true,
          homeExitFetch: (_) async => _homeCsv(),
          warpHttp: (method, url, headers, body) async => (
            status: 200,
            body: json.encode({
              'id': 'device-1',
              'token': 'token-1',
              'warp_enabled': true,
              'config': {
                'client_id': base64.encode([1, 2, 3]),
                'peers': [
                  {'public_key': 'server-public-key'},
                ],
                'interface': {
                  'addresses': {'v4': '172.16.0.2', 'v6': ''},
                },
              },
            }),
          ),
        );

    expect(id, isNotNull);
    // No settling delay: the merge itself waits for its writes and
    // switches to the new profile, so what applies is what was merged.
    expect(container.read(currentProfileIdProvider), id);
    final groups = await testDatabase.proxyGroupsDao.query(id!).get();
    final byName = {for (final group in groups) group.name: group};
    for (final service in ['YouTube', 'Streaming', 'AI']) {
      expect(
        byName[service]!.proxies,
        containsAll(['WARP 前置', '家宽出口']),
        reason: service,
      );
    }
    expect(byName.keys, isNot(contains('AI 地区优选')));
    expect(byName.keys, isNot(contains('前置通道')));
    final profile = container.read(profilesProvider).getProfile(id);
    expect(profile!.selectedMap['GLOBAL'], currentAppLocalizations.nodeSelect);
  });

  test('exit region changes on the merged profile in place', () async {
    final testDatabase = useTestDatabase();
    await mockPreferences();
    final panel = Profile.normal(
      label: 'PANEL',
      url: 'https://example.com/panel',
    );
    final muse = Profile.normal(label: 'muse', url: 'https://example.com/m');
    final container = ProviderContainer(
      overrides: [
        currentProfileIdProvider.overrideWithBuild((_, _) => panel.id),
        profilesProvider.overrideWith(() => TestProfiles([panel, muse])),
      ],
    );
    addTearDown(container.dispose);
    final action = container.read(profilesActionProvider.notifier);
    Future<({int status, String body})> warpHttp(
      String method,
      String url,
      Map<String, String> headers,
      String? body,
    ) async => (
      status: 200,
      body: json.encode({
        'id': 'device-1',
        'token': 'token-1',
        'warp_enabled': true,
        'config': {
          'client_id': base64.encode([1, 2, 3]),
          'peers': [
            {'public_key': 'server-public-key'},
          ],
          'interface': {
            'addresses': {'v4': '172.16.0.2', 'v6': ''},
          },
        },
      }),
    );
    final id = await action.createMergedProfile(
      label: 'Merged',
      subscriptionIds: [panel.id, muse.id],
      homeExit: true,
      homeExitFetch: (_) async => _homeCsv(),
      warpHttp: warpHttp,
    );
    expect(id, isNotNull);
    final mergedProfile = container.read(profilesProvider).getProfile(id!);
    await action.updateProfile(
      mergedProfile!.copyWith(selectedMap: {'YouTube': 'WARP 前置'}),
    );

    final applied = await action.applyWarpExitRegion(
      'JP',
      homeExitFetch: (_) async => _homeCsv(),
      warpHttp: warpHttp,
    );

    expect(applied, isTrue);
    expect(await preferences.getWarpExitRegion(), 'JP');
    final groups = await testDatabase.proxyGroupsDao.query(id).get();
    final byName = {for (final group in groups) group.name: group};
    expect(byName.keys, contains('WARP·日本'));
    expect(byName['YouTube']!.proxies, contains('WARP·日本'));
    final rules = await testDatabase.rulesDao.queryProfileRules(id).get();
    expect(rules.where((rule) => rule.ruleTarget == 'WARP·日本'), hasLength(7));
    // mewatch playback runs on Kaltura/Akamai hosts, not mewatch.sg,
    // and the SG group exists even with no Singapore volunteer.
    expect(byName.keys, contains('WARP·新加坡'));
    expect(byName['WARP·新加坡']!.type, GroupType.Selector);
    final sgRules = rules
        .where((rule) => rule.ruleTarget == 'WARP·新加坡')
        .map((rule) => rule.content)
        .toSet();
    expect(
      sgRules,
      containsAll(['mewatch.sg', 'ott.kaltura.com', 'k-toggle.akamaized.net']),
    );
    final profile = container.read(profilesProvider).getProfile(id);
    expect(profile!.selectedMap['YouTube'], 'WARP 前置');

    // The debounced apply has no core to land on here and falls back;
    // put the merged profile back before changing region again.
    container.read(currentProfileIdProvider.notifier).value = id;
    final backToAuto = await action.applyWarpExitRegion(
      null,
      homeExitFetch: (_) async => _homeCsv(),
      warpHttp: warpHttp,
    );
    expect(backToAuto, isTrue);
    final afterRules = await testDatabase.rulesDao.queryProfileRules(id).get();
    expect(
      afterRules.where(
        (rule) =>
            rule.content == 'gemini.google.com' && rule.ruleTarget == 'WARP·日本',
      ),
      isEmpty,
    );
    // Built-in locked domains keep their region group on auto.
    final after = await testDatabase.proxyGroupsDao.query(id).get();
    expect(after.map((group) => group.name), contains('WARP·日本'));
  });

  test('a failed home-exit fetch creates nothing', () async {
    final testDatabase = useTestDatabase();
    await mockPreferences();
    final panel = Profile.normal(
      label: 'PANEL',
      url: 'https://example.com/panel',
    );
    final muse = Profile.normal(label: 'muse', url: 'https://example.com/m');
    final container = ProviderContainer(
      overrides: [
        currentProfileIdProvider.overrideWithBuild((_, _) => panel.id),
        profilesProvider.overrideWith(() => TestProfiles([panel, muse])),
      ],
    );
    addTearDown(container.dispose);

    await expectLater(
      container
          .read(profilesActionProvider.notifier)
          .createMergedProfile(
            label: 'Merged',
            subscriptionIds: [panel.id, muse.id],
            homeExit: true,
            homeExitFetch: (_) async => throw Exception('offline'),
          ),
      throwsA(isA<MessageException>()),
    );
    expect(await testDatabase.customProxiesDao.query().get(), isEmpty);
  });
}
