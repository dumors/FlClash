import 'dart:convert';
import 'dart:io';

import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/host/app_host.dart';
import 'package:fl_clash/host/state_queries.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/core.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:fl_clash/state.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/app_paths.dart';
import '../helpers/core_mocks.dart';
import '../helpers/host.dart';
import '../helpers/preferences.dart';

String _homeCsv() {
  String row(String ip, String country, int score) {
    final config = base64.encode(
      utf8.encode('client\nproto tcp\nremote $ip 443\n<ca>\nCA-PEM\n</ca>\n'),
    );
    return 'host,$ip,$score,10,1000,Country,$country,5,100,10,1000,2days,home,msg,$config';
  }

  return [
    row('203.0.113.1', 'JP', 900),
    row('198.51.100.1', 'SG', 850),
    row('192.0.2.1', 'US', 800),
  ].join('\n');
}

Future<({int status, String body})> _warpHttp(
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

/// No core runs here, so delay probes would never settle; the
/// regression under test is persistence, not probing.
class _NoProbes extends ProxiesAction {
  @override
  void build() {}

  @override
  Future<void> delayTest(List<Proxy> proxies, [String? testUrl]) async {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory home;
  late TestState store;
  late ProviderContainer container;
  late List<Profile> subscriptions;

  setUp(() async {
    loadAppLocalizations(const Locale('zh'));
    home = Directory.systemTemp.createTempSync('flclash-merged-');
    addTearDown(() => home.deleteSync(recursive: true));
    await useAppPaths(home);
    await mockPreferences();
    store = await useTestHost();
    subscriptions = [
      for (final label in ['CFNext', 'edgetunnel', 'edgetunnel(1)'])
        Profile.normal(label: label, url: 'https://example.com/$label'),
    ];
    await store.putProfiles(subscriptions);
    for (final subscription in subscriptions) {
      final file = await subscription.file;
      await file.parent.create(recursive: true);
      await file.writeAsString('''
proxies:
  - {name: 'JP 电信优选[cf.example.com]', type: vless, server: cf.example.com, port: 443, uuid: x}
  - {name: 'SG 电信优选[cdn.example.com]', type: vless, server: cdn.example.com, port: 443, uuid: x}
''');
    }
    final mocks = coreMocks();
    container = ProviderContainer(
      overrides: [
        coreHandlerProvider.overrideWithValue(mocks.controller),
        proxiesActionProvider.overrideWith(_NoProbes.new),
      ],
    );
    addTearDown(container.dispose);
    globalState.container = container;
    container
      ..listen(profilesProvider, (_, _) {})
      ..listen(customProxiesProvider, (_, _) {});
    await pumpEventQueue();
  });

  Future<int> merge() async {
    final id = await container
        .read(profilesActionProvider.notifier)
        .createMergedProfile(
          label: '合并订阅',
          subscriptionIds: [for (final s in subscriptions) s.id],
          homeExit: true,
          homeExitFetch: (_) async => _homeCsv(),
          warpHttp: _warpHttp,
        );
    expect(id, isNotNull);
    return id!;
  }

  Future<void> expectWholeProfile(int id) async {
    final groups = await host.client.proxyGroups(id);
    final names = {for (final group in groups) group.name};
    expect(
      names,
      containsAll([
        currentAppLocalizations.nodeSelect,
        currentAppLocalizations.autoSelect,
        'YouTube',
        'AI',
        'Streaming',
        'WARP 前置',
        '家宽出口',
        'CFNext',
        'edgetunnel',
        'edgetunnel(1)',
      ]),
    );
    final proxies = await host.client.customProxies();
    final proxyNames = {for (final proxy in proxies) proxy.name};
    final known = {...names, ...proxyNames, 'DIRECT', 'REJECT'};
    for (final group in groups) {
      expect(
        (group.proxies ?? const []).isNotEmpty ||
            (group.use ?? const []).isNotEmpty,
        isTrue,
        reason: '${group.name} is empty',
      );
      for (final member in group.proxies ?? const <String>[]) {
        expect(known, contains(member), reason: '${group.name} -> $member');
      }
    }
    final carrier = groups.firstWhere((group) => group.name == 'WARP 前置');
    expect(carrier.proxies, contains('免费 WARP 1'));
    final profile = container.read(profilesProvider).getProfile(id)!;
    final ownIds = profile.overrides.profileProxies.toSet();
    for (final proxy in proxies) {
      if (isHomeExitProxyName(proxy.name) ||
          isWarpCarrierProxyName(proxy.name) ||
          isWarpRegionProxyName(proxy.name)) {
        expect(ownIds, contains(proxy.id), reason: proxy.name);
      }
    }
    final rules = await host.client.profileRules(id);
    expect(rules, isNotEmpty);
    for (final rule in rules) {
      if (rule.ruleTarget case final target?) {
        expect(known, contains(target), reason: 'rule -> $target');
      }
    }
    final dialers = await host.client.dialers(id);
    expect(dialers.values.toSet(), contains('WARP 前置'));
  }

  test('merge persists every group, proxy and rule, then applies', () async {
    final id = await merge();
    expect(container.read(currentProfileIdProvider), id);
    await expectWholeProfile(id);
  });

  test('region apply rewrites in place and keeps the whole profile', timeout: const Timeout(Duration(minutes: 3)), () async {
    final id = await merge();
    final applied = await container
        .read(profilesActionProvider.notifier)
        .applyWarpExitRegion(
          'JP',
          homeExitFetch: (_) async => _homeCsv(),
          warpHttp: _warpHttp,
        );
    expect(applied, isTrue);
    await expectWholeProfile(id);
    final groups = await host.client.proxyGroups(id);
    expect(groups.map((group) => group.name), contains('WARP·日本'));
    expect(groups.map((group) => group.name), contains('WARP·新加坡'));
  });

  test('delete then re-merge lands whole again', () async {
    final first = await merge();
    await container.read(profilesActionProvider.notifier).deleteProfile(first);
    await pumpEventQueue();
    final second = await merge();
    expect(second, isNot(first));
    expect(container.read(currentProfileIdProvider), second);
    await expectWholeProfile(second);
  });

  test('a one-group broken merged profile migrates whole', timeout: const Timeout(Duration(minutes: 3)), () async {
    final broken = Profile.custom(label: '合并订阅').copyWith(
      overrides: ProfileOverrides(
        proxyProviders: {
          for (final s in subscriptions)
            s.realLabel: const ProxyProviderOptions(),
        },
      ),
    );
    await store.putProfiles([broken]);
    await store.putGroups(broken.id, [
      ProxyGroup(
        id: snowflake.id,
        name: currentAppLocalizations.nodeSelect,
        type: GroupType.Selector,
        proxies: [currentAppLocalizations.autoSelect],
      ),
    ]);
    container.read(currentProfileIdProvider.notifier).value = broken.id;
    await pumpEventQueue();
    // The regeneration migrateDomainRegionRoutes drives, with
    // fixtures standing in for its live fetches.
    final applied = await container
        .read(profilesActionProvider.notifier)
        .applyWarpExitRegion(
          null,
          homeExitFetch: (_) async => _homeCsv(),
          warpHttp: _warpHttp,
        );
    expect(applied, isTrue);
    await expectWholeProfile(broken.id);
  });
}
