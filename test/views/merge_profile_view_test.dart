import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/action.dart';
import 'package:fl_clash/providers/app.dart';
import 'package:fl_clash/providers/database.dart';
import 'package:fl_clash/state.dart';
import 'package:fl_clash/views/profiles/merge.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:prism_ui/prism_ui.dart';

import '../helpers/host_scaffold.dart';
import '../helpers/test_app.dart';
import '../helpers/test_profiles.dart';

class _RecordingProfilesAction extends ProfilesAction {
  final merges = <({String label, List<int> subscriptionIds, bool homeExit})>[];

  @override
  Future<int?> createMergedProfile({
    required String label,
    required List<int> subscriptionIds,
    bool homeExit = false,
    String? warpExitRegion,
    Future<String> Function(String url)? homeExitFetch,
    WarpHttp? warpHttp,
    void Function()? onCarrierDegraded,
  }) async {
    merges.add((
      label: label,
      subscriptionIds: subscriptionIds,
      homeExit: homeExit,
    ));
    return 42;
  }
}

void main() {
  testWidgets('confirm needs two subscriptions and creates the merge', (
    tester,
  ) async {
    const size = Size(1400, 1000);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final panel = Profile.normal(
      label: 'PANEL',
      url: 'https://example.com/panel',
    );
    final muse = Profile.normal(label: 'muse', url: 'https://example.com/m');
    final action = _RecordingProfilesAction();
    final container = ProviderContainer(
      overrides: [
        profilesProvider.overrideWith(
          () => TestProfiles([panel, muse, Profile.custom(label: 'custom')]),
        ),
        profilesActionProvider.overrideWith(() => action),
      ],
    );
    addTearDown(container.dispose);
    globalState.container = container;
    container.read(viewSizeProvider.notifier).update((_) => size);

    int? result;
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: TestApp(
          child: HostScaffold(
            body: Builder(
              builder: (context) => FilledButton(
                onPressed: () async {
                  result = await BaseNavigator.push<int>(
                    context,
                    const MergeSubscriptionsView(),
                  );
                },
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();

    final l10n = currentAppLocalizations;
    expect(find.text('PANEL'), findsOne);
    expect(find.text('muse'), findsOne);
    expect(find.text('custom'), findsNothing);
    expect(find.byTooltip(l10n.confirm), findsNothing);

    await tester.tap(find.text('PANEL'));
    await tester.pumpAndSettle();
    expect(find.byTooltip(l10n.confirm), findsNothing);

    await tester.tap(find.text('muse'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip(l10n.confirm));
    await tester.pumpAndSettle();

    expect(action.merges, hasLength(1));
    expect(action.merges.single.subscriptionIds, [panel.id, muse.id]);
    expect(action.merges.single.label, l10n.mergeSubscriptions);
    expect(action.merges.single.homeExit, isTrue);
    expect(result, 42);
    expect(tester.takeException(), null);
  });
}
