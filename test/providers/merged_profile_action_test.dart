import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/config.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';

import '../helpers/database.dart';
import '../helpers/test_profiles.dart';

void main() {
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
    expect(rules, hasLength(28));
  });
}
