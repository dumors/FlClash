part of '../action.dart';

@Riverpod(keepAlive: true)
class ProfilesAction extends _$ProfilesAction {
  CoreController get _core => ref.read(coreHandlerProvider);

  /// Per-domain verified exit lines from the last region apply, for
  /// the confirmation dialog: what was picked and where it exits.
  List<String> lastRegionExitSummary = const [];

  /// Spare volunteers from the last fetch, for replacing dead slots
  /// after a real handshake check instead of waiting an hour.
  List<HomeExitSlot> _homeCandidates = const [];

  bool _migrating = false;

  Future<List<CustomProxy>> _allCustomProxies() => host.client.customProxies();

  /// Slot proxies land confirmed, not optimistic: the merged profile
  /// written next names them, and an unconfirmed replace racing that
  /// write is how a group ends up naming a proxy the host never kept.
  Future<void> _replaceSlotProxies(
    List<CustomProxy> saved,
    bool Function(String name) isSlot,
  ) async {
    final all = await _allCustomProxies();
    final savedNames = {for (final proxy in saved) proxy.name};
    final settled = await host.cache.settle(
      HostApi.proxiesReplace(
        rows: [
          // By name, not by slot kind: replacing dead slots alone
          // must not delete the live slots beside them.
          for (final proxy in all)
            if (!savedNames.contains(proxy.name)) customProxyRow(proxy),
          ...saved.map(customProxyRow),
        ],
      ),
    );
    if (settled == false) {
      throw MessageException(currentAppLocalizations.databaseWriteFailedTip);
    }
  }

  /// Every name a group, rule or dialer points at must exist in what
  /// is about to be saved. The host refuses a profile naming a
  /// missing member, and that refusal must surface before anything
  /// claims the merge applied.
  void _validateMergedReferences(
    MergedProfileTemplate template,
    Set<String> proxyNames,
    Map<int, String> dialers,
  ) {
    final groupNames = {for (final group in template.groups) group.name};
    final known = {...groupNames, ...proxyNames, 'DIRECT', 'REJECT'};
    final missing = <String>{
      for (final group in template.groups) ...[
        for (final member in group.proxies ?? const <String>[])
          if (!known.contains(member)) member,
        for (final provider in group.use ?? const <String>[])
          if (!template.memberLabels.contains(provider)) provider,
        if ((group.proxies ?? const []).isEmpty &&
            (group.use ?? const []).isEmpty)
          group.name,
      ],
      for (final rule in template.rules)
        if (rule.ruleTarget case final target? when !known.contains(target))
          target,
      for (final target in dialers.values)
        if (!known.contains(target)) target,
    };
    if (missing.isNotEmpty) {
      throw MessageException('合并配置引用了不存在的节点：${missing.join('、')}');
    }
  }

  /// Groups, rules and the profile's own proxies in one host write.
  /// Writing groups one by one lets the host rebuild the profile
  /// after each, refusing forward references (节点选择 naming
  /// 自动选择 before it exists) and leaving a one-group profile;
  /// custom proxies the profile uses must also be listed in
  /// profile-proxies or the made profile excludes them.
  Future<void> _writeMergedProfile({
    required Profile profile,
    required MergedProfileTemplate template,
    required List<CustomProxy> proxies,
    required Map<int, String> dialers,
    required Map<String, String> selectedMap,
  }) async {
    _validateMergedReferences(template, {
      for (final proxy in proxies) proxy.name,
    }, dialers);
    final profiles = ref.read(profilesProvider.notifier);
    await profiles.save(profile.copyWith(selectedMap: selectedMap));
    final skipped = await profiles.import(
      profile.id,
      overrides: importedOverridesRow(
        template.overrides.copyWith(
          profileProxies: [for (final proxy in proxies) proxy.id],
        ),
        bringsRouting: true,
      ),
      outboundNames: const {},
      ruleSetNames: const {},
      groups: template.groups,
      rules: template.rules,
      subscriptions: const [],
      ruleSets: const [],
      proxies: const [],
    );
    if (skipped.isNotEmpty) {
      throw MessageException('合并配置有引用无法保存：${skipped.join('、')}');
    }
    // The import clears dialers; set them confirmed, in order.
    for (final entry in dialers.entries) {
      final settled = await host.cache.settle(
        HostApi.dialersSet(
          profile: profile.id,
          proxy: entry.key,
          target: entry.value,
        ),
      );
      if (settled == false) {
        throw MessageException(currentAppLocalizations.databaseWriteFailedTip);
      }
    }
    final savedGroups = await host.client.proxyGroups(profile.id);
    if (savedGroups.length != template.groups.length) {
      throw MessageException(
        '合并配置分组没有完整保存（${savedGroups.length}/${template.groups.length}）',
      );
    }
  }

  Future<bool> _reload() => ref
      .read(setupActionProvider.notifier)
      .applyProfile()
      .timeout(const Duration(seconds: 30), onTimeout: () => false)
      .catchError((_) => false);

  Future<Map<String, int>> _probeDelays(List<String> names) async {
    final alive = <String, int>{};
    final deadline = DateTime.now().add(const Duration(seconds: 25));
    for (var i = 0; i < names.length; i += 3) {
      if (!ref.mounted || DateTime.now().isAfter(deadline)) {
        return alive;
      }
      final batch = names.skip(i).take(3).toList();
      await ref
          .read(proxiesActionProvider.notifier)
          .delayTest([
            for (final name in batch) Proxy(name: name, type: 'Selector'),
          ])
          .timeout(const Duration(seconds: 25), onTimeout: () {})
          .catchError((_) {});
      if (!ref.mounted) {
        return alive;
      }
      final delays = ref.read(delayDataSourceProvider)[defaultTestUrl] ?? {};
      for (final name in batch) {
        final value = delays[name] ?? 0;
        if (value > 0) alive[name] = value;
      }
    }
    return alive;
  }

  @override
  void build() {
    final loading = loadingProvider(LoadingTag.profilesRefresh);
    ref.listen(
      updatingKeysProvider.select((keys) => keys.contains(allProfilesKey)),
      (_, isUpdating) {
        final refresh = ref.read(loading.notifier);
        isUpdating ? refresh.start() : unawaited(refresh.stop());
      },
    );
  }

  Future<void> deleteProfile(int id) =>
      ref.read(profilesProvider.notifier).del(id);

  Future<String?> validateConfigWithData(List<int> data) =>
      withStagedFile(data, (file) => _refusalOf(host.client.checkConfig(file)));

  Future<void> renameProfile(int id, String label) =>
      ref.read(profilesProvider.notifier).rename(id, label);

  Future<void> _saveFile(Profile profile, Uint8List bytes) {
    final profiles = ref.read(profilesProvider.notifier);
    return withStagedFile(bytes, (file) async {
      final making = host.client.makeConfig(file, profile.ageSecretKey);
      if (await _refusalOf(making) case final issue?) {
        throw MessageException(issue);
      }
      await profiles.save(
        profile.copyWith(lastUpdateDate: DateTime.now()),
        file: file,
      );
    });
  }

  Future<List<Profile>> providerUsers(Profile profile) async {
    if (profile.type == ProfileType.custom) {
      return const [];
    }
    final users = await ref
        .read(clashProvidersActionProvider.notifier)
        .profilesReferencing(ProviderKind.proxy, profile.realLabel);
    return [
      for (final user in users)
        if (user.id != profile.id) user,
    ];
  }

  Future<List<Profile>> proxyUsers(Set<String> names) async {
    final users = await host.client.proxyUsers(names);
    return [
      for (final profile in ref.read(profilesProvider))
        if (users.contains(profile.id)) profile,
    ];
  }

  /// Completes once the entries and groups show what the host made of it.
  Future<void> saveProxyProvider(
    int profileId, {
    String? from,
    required String name,
    required String source,
    required ProxyProviderOptions options,
  }) => ref
      .read(proxyGroupsProvider(profileId).notifier)
      .confirmed(
        HostApi.proxyProvidersSave(
          profile: profileId,
          from: from,
          name: name,
          source: source,
          options: providerOptionsRow(options),
        ),
      );

  Future<void> deleteProxyProvider(int profileId, String name) => ref
      .read(proxyGroupsProvider(profileId).notifier)
      .confirmed(HostApi.proxyProvidersDelete(profile: profileId, name: name));

  /// Also asked for by a hotkey, whose failures come as a notice.
  Future<void> updateProfiles() async =>
      showUpdateFailures(await host.client.updateSubscriptions());

  void showUpdateFailures(List<UpdateFailure> failures) => dialogs.showFailures(
    _failuresOf(failures, {
      for (final profile in ref.read(profilesProvider))
        profile.updatingKey: profile.realLabel,
    }),
  );

  Future<void> saveProfile(Profile profile) =>
      ref.read(profilesProvider.notifier).save(profile);

  Future<void> saveContent(Profile profile, Uint8List bytes) =>
      _saveFile(profile, bytes);

  /// [ifMissing] leaves a profile alone that has its config by now.
  Future<void> updateProfile(Profile profile, {bool ifMissing = false}) async {
    if (ifMissing && await (await profile.file).exists()) return;
    await _landed(host.client.updateResource(ResourceProfile(id: profile.id)));
  }

  Future<void> addProfileFormFile() async {
    final file = await globalState.safeRun(picker.pickFileBytes);
    if (file == null) return;
    globalState.navigatorKey.currentState?.popUntil((route) => route.isFirst);
    ref.read(currentPageLabelProvider.notifier).toProfiles();
    await globalState.loadingRun(
      tag: LoadingTag.profiles,
      () => _withAgeSecretKey(
        Profile.normal(label: file.name),
        (profile) => _saveFile(profile, file.bytes),
      ),
      title: currentAppLocalizations.addProfile,
    );
  }

  Future<int> addCustomProfile(String label) async {
    final profile = Profile.custom(label: label);
    await saveProfile(profile);
    return profile.id;
  }

  /// A custom profile over [subscriptionIds] with the merged template:
  /// auto-select across every subscription under one set of rules. Null,
  /// nothing created, when fewer than two of the ids are subscriptions.
  /// With [homeExit], a fetch finding no volunteers throws rather than
  /// silently merging without the home exit it claims to have.
  Future<int?> createMergedProfile({
    required String label,
    required List<int> subscriptionIds,
    bool homeExit = false,
    String? warpExitRegion,
    Future<String> Function(String url)? homeExitFetch,
    WarpHttp? warpHttp,
    void Function()? onCarrierDegraded,
  }) async {
    final profiles = ref.read(profilesProvider);
    final appLocalizations = currentAppLocalizations;
    final subscriptions = [
      for (final id in subscriptionIds) ?profiles.getProfile(id),
    ];
    final slots = homeExit
        ? await _fetchHomeExitSlots(homeExitFetch)
        : const <HomeExitSlot>[];
    _homeCandidates = slots;
    final definitions = [
      for (final slot in slots.take(homeExitProxyCount)) slot.definition,
    ];
    final carrierDefinitions = homeExit
        ? await _warpCarrierDefinitions(warpHttp, onCarrierDegraded)
        : const <Map<String, dynamic>>[];
    final region = warpExitRegion ?? await preferences.getWarpExitRegion();
    final plan = await _regionPlan(slots, carrierDefinitions, region);
    final regionDefinitions = [
      for (final definitions in plan.definitionsByRegion.values) ...definitions,
    ];
    final scan = await _scanSubscriptions(subscriptions);
    final template = buildMergedProfileTemplate(
      subscriptions: subscriptions,
      autoSelectName: appLocalizations.autoSelect,
      nodeSelectName: appLocalizations.nodeSelect,
      homeProxyNames: [
        for (final definition in definitions) definition['name'] as String,
      ],
      warpCarrierNames: [
        for (final definition in carrierDefinitions)
          definition['name'] as String,
      ],
      warpRegionNamesByRegion: {
        for (final entry in plan.definitionsByRegion.entries)
          entry.key: [
            for (final definition in entry.value) definition['name'] as String,
          ],
      },
      warpExitRegion: plan.definitionsByRegion.containsKey(region)
          ? region
          : null,
      domainRegionRoutes: plan.routes,
      homeNamesByRegion: plan.homeNamesByRegion,
      aiRegionNodeCount: scan.aiRegionNodes,
      plainNodeCount: scan.plainNodes,
    );
    if (template == null) {
      return null;
    }
    final homeProxies = definitions.isEmpty
        ? const <CustomProxy>[]
        : await _saveHomeExitProxies(definitions);
    final carrierProxies = carrierDefinitions.isEmpty
        ? const <CustomProxy>[]
        : await _saveWarpCarrierProxies(carrierDefinitions);
    final regionProxies = regionDefinitions.isEmpty
        ? const <CustomProxy>[]
        : await _saveSlotProxies(
            regionDefinitions,
            isWarpRegionProxyName,
            refreshedWarpCarrierProxies,
          );
    final profile = Profile.custom(label: label);
    // The writes land before the profile becomes current: applying reads
    // the groups back from the database, and a merge that never becomes
    // current leaves the previous merged profile serving its old groups.
    await _writeMergedProfile(
      profile: profile,
      template: template,
      proxies: [...homeProxies, ...carrierProxies, ...regionProxies],
      dialers: {
        for (final proxy in homeProxies)
          proxy.id:
              template.carrierGroupName ??
              template.frontGroupName ??
              template.autoSelectGroupName,
        for (final proxy in regionProxies)
          if (plan.homeByProxyName[proxy.name] != null)
            proxy.id: plan.homeByProxyName[proxy.name]!,
      },
      selectedMap: template.selectedMap,
    );
    ref.read(currentProfileIdProvider.notifier).value = profile.id;
    return profile.id;
  }

  /// Changes the WARP exit region on the current merged profile in
  /// place: groups and rules regenerate around the same subscriptions,
  /// picks that still name a member survive, and the profile reapplies
  /// without deleting or re-merging. False when the current profile is
  /// not a merged one, leaving the region for the next merge.
  Future<bool> applyWarpExitRegion(
    String? region, {
    Future<String> Function(String url)? homeExitFetch,
    WarpHttp? warpHttp,
  }) async {
    await preferences.saveWarpExitRegion(region);
    final current = ref.read(currentProfileProvider);
    if (current == null || current.type != ProfileType.custom) {
      return false;
    }
    final memberLabels = current.overrides.proxyProviders.keys.toSet();
    final subscriptions = [
      for (final profile in ref.read(profilesProvider))
        if (profile.type != ProfileType.custom &&
            memberLabels.contains(profile.realLabel))
          profile,
    ];
    if (subscriptions.length < 2) {
      return false;
    }
    final slots = await _fetchHomeExitSlots(homeExitFetch);
    _homeCandidates = slots;
    final definitions = [
      for (final slot in slots.take(homeExitProxyCount)) slot.definition,
    ];
    final carrierDefinitions = await _warpCarrierDefinitions(warpHttp, null);
    final plan = await _regionPlan(slots, carrierDefinitions, region);
    final regionDefinitions = [
      for (final definitions in plan.definitionsByRegion.values) ...definitions,
    ];
    final scan = await _scanSubscriptions(subscriptions);
    final appLocalizations = currentAppLocalizations;
    final template = buildMergedProfileTemplate(
      subscriptions: subscriptions,
      autoSelectName: appLocalizations.autoSelect,
      nodeSelectName: appLocalizations.nodeSelect,
      homeProxyNames: [
        for (final definition in definitions) definition['name'] as String,
      ],
      warpCarrierNames: [
        for (final definition in carrierDefinitions)
          definition['name'] as String,
      ],
      warpRegionNamesByRegion: {
        for (final entry in plan.definitionsByRegion.entries)
          entry.key: [
            for (final definition in entry.value) definition['name'] as String,
          ],
      },
      warpExitRegion: plan.definitionsByRegion.containsKey(region)
          ? region
          : null,
      domainRegionRoutes: plan.routes,
      homeNamesByRegion: plan.homeNamesByRegion,
      aiRegionNodeCount: scan.aiRegionNodes,
      plainNodeCount: scan.plainNodes,
    );
    if (template == null) {
      return false;
    }
    final homeProxies = await _saveHomeExitProxies(definitions);
    final carrierProxies = carrierDefinitions.isEmpty
        ? const <CustomProxy>[]
        : await _saveWarpCarrierProxies(carrierDefinitions);
    final regionProxies = regionDefinitions.isEmpty
        ? const <CustomProxy>[]
        : await _saveSlotProxies(
            regionDefinitions,
            isWarpRegionProxyName,
            refreshedWarpCarrierProxies,
          );
    final members = {
      for (final group in template.groups)
        group.name: {...?group.proxies, ...?group.use},
    };
    final selectedMap = {
      ...template.selectedMap,
      for (final entry in current.selectedMap.entries)
        if ((members[entry.key]?.contains(entry.value) ?? false) &&
            // Streaming defaults moved to the WARP exit; an old
            // auto-select pin there is the template default, not a
            // choice worth keeping over it.
            !((entry.key == 'YouTube' || entry.key == 'Streaming') &&
                entry.value == template.autoSelectGroupName) &&
            // An old AI pin on auto-select or a region WARP group
            // exits through Cloudflare addresses geolocated CN,
            // which ChatGPT and Claude refuse; home is the default.
            !(entry.key == 'AI' &&
                template.homeGroupName != null &&
                entry.value != template.homeGroupName &&
                entry.value != template.aiRegionGroupName))
          entry.key: entry.value,
    };
    await _writeMergedProfile(
      profile: current,
      template: template,
      proxies: [...homeProxies, ...carrierProxies, ...regionProxies],
      dialers: {
        for (final proxy in homeProxies)
          proxy.id:
              template.carrierGroupName ??
              template.frontGroupName ??
              template.autoSelectGroupName,
        for (final proxy in regionProxies)
          if (plan.homeByProxyName[proxy.name] != null)
            proxy.id: plan.homeByProxyName[proxy.name]!,
      },
      selectedMap: selectedMap,
    );
    // Domain region rules only run in rule mode; global bypasses them.
    if (ref.read(patchClashConfigProvider).mode == Mode.global) {
      ref.read(commonActionProvider.notifier).changeMode(Mode.rule);
    }
    // Reload the core now, not debounced, so exit verification below
    // probes the groups just written.
    final reloaded = await _reload();
    if (reloaded) {
      final homeSummary = await _verifyAndReplaceHomeSlots();
      lastRegionExitSummary = [
        homeSummary,
        ...await _verifyRegionExits(plan, template.regionGroupNames),
      ];
      await preferences.saveRegionExitSummary(lastRegionExitSummary);
    } else {
      lastRegionExitSummary = const [];
    }
    return true;
  }

  /// Merged profiles built before domain region routing carry no such
  /// rules, and ones written by the broken one-by-one group writes
  /// hold a single group naming members that never landed; either
  /// regenerates once so it works without deleting and re-merging.
  Future<void> migrateDomainRegionRoutes() async {
    if (_migrating) {
      return;
    }
    _migrating = true;
    try {
      await _migrateDomainRegionRoutes();
    } finally {
      _migrating = false;
    }
  }

  Future<void> _migrateDomainRegionRoutes() async {
    final current = ref.read(currentProfileProvider);
    if (current == null ||
        current.type != ProfileType.custom ||
        current.overrides.proxyProviders.length < 2) {
      return;
    }
    final groups = await host.client.proxyGroups(current.id);
    final groupNames = {for (final group in groups) group.name};
    final proxyNames = {
      for (final proxy in await _allCustomProxies()) proxy.name,
    };
    final known = {...groupNames, ...proxyNames, 'DIRECT', 'REJECT'};
    final broken =
        groups.length < 5 ||
        groups.any(
          (group) => (group.proxies ?? const <String>[]).any(
            (member) => !known.contains(member),
          ),
        ) ||
        (current.overrides.profileProxies.isEmpty &&
            groups.any(
              (group) => (group.proxies ?? const <String>[]).any(
                (member) =>
                    isHomeExitProxyName(member) ||
                    isWarpCarrierProxyName(member) ||
                    isWarpRegionProxyName(member),
              ),
            ));
    final routes = effectiveDomainRegionRoutes(
      await preferences.getDomainRegionRoutes(),
    );
    final rules = await host.client.profileRules(current.id);
    final present = {
      for (final rule in rules)
        if (rule.ruleAction == RuleAction.DOMAIN_SUFFIX) rule.content,
    };
    final missingWarpExit =
        proxyNames.any(isWarpCarrierProxyName) &&
        !groupNames.contains(warpExitGroupName);
    // Profiles from the WARP-first round park YouTube on the WARP
    // exit and carry H2 slots there; both regressed streaming
    // below the subscription path, so regenerate once.
    final staleStreaming = groups.any(
      (group) =>
          (group.name == 'YouTube' || group.name == 'Streaming') &&
              (group.proxies?.firstOrNull == warpExitGroupName) ||
          (group.name == warpExitGroupName &&
              (group.proxies ?? const <String>[]).any(
                (member) => member.contains(' H2 '),
              )),
    );
    // A route whose region group was never built (no carrier, no
    // volunteer in that country) writes no rule, so demanding its
    // rule here regenerated, reloaded and re-probed on every visit
    // to the profiles page. Only a built group missing its rule is
    // stale; the route lands when a group exists to carry it.
    final missingRoute = expandedDomainRegionRoutes(routes).entries.any(
      (entry) =>
          groupNames.contains(warpRegionGroupName(entry.value)) &&
          !present.contains(entry.key),
    );
    final staleCadence = mergedProfileNeedsStickyGroups(groups);
    final staleAiExit = mergedProfileNeedsAiExit(groups);
    if (!broken &&
        !missingWarpExit &&
        !staleStreaming &&
        !missingRoute &&
        !staleCadence &&
        !staleAiExit) {
      return;
    }
    commonPrint.log(
      'merged profile regenerating: broken=$broken '
      'missingWarpExit=$missingWarpExit staleStreaming=$staleStreaming '
      'missingRoute=$missingRoute staleCadence=$staleCadence '
      'staleAiExit=$staleAiExit',
    );
    await applyWarpExitRegion(await preferences.getWarpExitRegion());
  }

  /// Region groups the merged profile needs: the selected exit region
  /// plus every region a locked domain routes to, each dialed through
  /// a volunteer in that country when one is in the current list.
  Future<
    ({
      Map<String, String> routes,
      Map<String, List<Map<String, dynamic>>> definitionsByRegion,
      Map<String, String> homeByProxyName,
      Map<String, List<String>> homeNamesByRegion,
    })
  >
  _regionPlan(
    List<HomeExitSlot> slots,
    List<Map<String, dynamic>> carrierDefinitions,
    String? selected,
  ) async {
    final routes = effectiveDomainRegionRoutes(
      await preferences.getDomainRegionRoutes(),
    );
    final wanted = {...routes.values, ?selected};
    final definitionsByRegion = <String, List<Map<String, dynamic>>>{};
    final homeByProxyName = <String, String>{};
    final homeNamesByRegion = <String, List<String>>{};
    for (final region in wanted) {
      final homes = [
        for (final slot in slots.take(homeExitProxyCount))
          if (slot.country == region) slot.definition['name'] as String,
      ];
      homeNamesByRegion[region] = homes;
      final definitions = warpRegionDefinitions(carrierDefinitions, region);
      if (definitions.isEmpty && homes.isEmpty) {
        continue;
      }
      // No volunteer in that country (Singapore is scarce): the WARP
      // clones dial direct and exit verification decides whether
      // any of them actually lands in region.
      definitionsByRegion[region] = definitions;
      if (homes.isNotEmpty) {
        for (final definition in definitions) {
          homeByProxyName[definition['name'] as String] = homes.first;
        }
      }
    }
    return (
      routes: routes,
      definitionsByRegion: definitionsByRegion,
      homeByProxyName: homeByProxyName,
      homeNamesByRegion: homeNamesByRegion,
    );
  }

  /// Real handshake check of every home slot, staggered three at a
  /// time; dead slots are replaced from the spare candidate pool
  /// and rechecked once, instead of hanging failed for an hour.
  /// Returns a one-line alive/fastest summary for the user.
  Future<String> _verifyAndReplaceHomeSlots() async {
    Future<Map<String, int>> probe(List<String> names) => _probeDelays(names);

    final names = homeExitProxyNames(homeExitProxyCount);
    var alive = await probe(names);
    final usedServers = <Object?>{
      for (final proxy in await _allCustomProxies())
        if (isHomeExitProxyName(proxy.name)) proxy.definition['server'],
    };
    final spares = [
      for (final slot in _homeCandidates.skip(homeExitProxyCount))
        if (!usedServers.contains(slot.definition['server'])) slot,
    ];
    final dead = [
      for (final name in names)
        if (!alive.containsKey(name)) name,
    ];
    if (alive.length < 8 && spares.isNotEmpty && dead.isNotEmpty) {
      final existing = {
        for (final proxy in await _allCustomProxies())
          if (isHomeExitProxyName(proxy.name)) proxy.name: proxy,
      };
      final replaced = <String>[];
      final saved = <CustomProxy>[];
      for (final (index, name) in dead.indexed) {
        if (index >= spares.length) {
          break;
        }
        final slot = existing[name];
        if (slot == null) {
          continue;
        }
        saved.add(
          slot.copyWith(
            definition: {...spares[index].definition, 'name': name},
          ),
        );
        replaced.add(name);
      }
      if (saved.isNotEmpty) {
        await _replaceSlotProxies(saved, isHomeExitProxyName);
        final reloaded = await _reload();
        if (reloaded) {
          alive = {...alive, ...await probe(replaced)};
        }
      }
    }
    final fastest = alive.values.isEmpty
        ? null
        : alive.values.reduce((a, b) => a < b ? a : b);
    return '家宽存活 ${alive.length}/$homeExitProxyCount'
        '${fastest == null ? '' : '，最快 ${fastest}ms'}';
  }

  /// Probes each region group's members for their real exit and
  /// selects a verified one: in-country WARP first (it plays
  /// locked services), same-country home only when no WARP exit
  /// verifies. Home slot names are only a hint:
  /// refreshing reassigns volunteers across slots, so every home
  /// slot is a candidate until one verifies in country.
  Future<List<String>> _verifyRegionExits(
    ({
      Map<String, String> routes,
      Map<String, List<Map<String, dynamic>>> definitionsByRegion,
      Map<String, String> homeByProxyName,
      Map<String, List<String>> homeNamesByRegion,
    })
    plan,
    Map<String, String> regionGroupNames,
  ) async {
    final summary = <String>[];
    final allHomes = homeExitProxyNames(homeExitProxyCount);
    for (final entry in regionGroupNames.entries) {
      final region = entry.key;
      final group = entry.value;
      final domains = [
        for (final route in plan.routes.entries)
          if (route.value == region) route.key,
      ];
      final warpNames = [
        for (final definition in plan.definitionsByRegion[region] ?? const [])
          definition['name'] as String,
      ];
      final hinted = plan.homeNamesByRegion[region] ?? const [];
      final homeNames = [
        ...hinted,
        for (final name in allHomes)
          if (!hinted.contains(name)) name,
      ];
      // Host API has no pinned outbound-IP probe; delay-alive is
      // the verification available, country stays unverified.
      Future<RegionExitCandidate> probe(String name, bool home) async {
        final alive = await _probeDelays([name]);
        return (
          name: name,
          country: alive.containsKey(name) ? region : null,
          ip: null,
          home: home,
        );
      }

      final candidates = <RegionExitCandidate>[];
      // Staggered batches: bursting every slot at once fails together.
      Future<void> probeBatch(List<String> names, bool home) async {
        for (var i = 0; i < names.length; i += 3) {
          candidates.addAll(
            await Future.wait([
              for (final name in names.skip(i).take(3)) probe(name, home),
            ]),
          );
          final picked = pickRegionExit(
            candidates,
            region,
            residential: domains.isNotEmpty,
          );
          if (picked != null &&
              !picked.home &&
              picked.country?.toUpperCase() == region) {
            return;
          }
        }
      }

      await probeBatch(warpNames, false);
      var picked = pickRegionExit(
        candidates,
        region,
        residential: domains.isNotEmpty,
      );
      final warpWorks =
          picked != null &&
          !picked.home &&
          picked.country?.toUpperCase() == region;
      if (!warpWorks) {
        await probeBatch(homeNames, true);
        picked = pickRegionExit(
          candidates,
          region,
          residential: domains.isNotEmpty,
        );
      }
      if (picked == null) {
        continue;
      }
      final profile = ref.read(currentProfileProvider);
      if (profile != null) {
        try {
          await ref
              .read(profilesProvider.notifier)
              .pick(profile.id, group, picked.name);
        } catch (_) {}
      }
      final exitText = picked.ip == null
          ? '出口未验证'
          : '出口 ${picked.country} ${picked.ip} ${regionExitType(picked)}';
      if (domains.isEmpty) {
        summary.add('$group → ${picked.name}（$exitText）');
      } else {
        for (final domain in domains) {
          summary.add('$domain → ${picked.name}（$exitText）');
        }
      }
    }
    await preferences.saveRegionExitSummary(summary);
    return summary;
  }

  Future<MergedProxyScan> _scanSubscriptions(
    List<Profile> subscriptions,
  ) async {
    var aiRegionNodes = 0;
    var plainNodes = 0;
    for (final subscription in subscriptions) {
      try {
        final file = await subscription.file;
        if (!await file.exists()) {
          continue;
        }
        final content = await file.readAsString();
        final label = subscription.realLabel;
        final scan = await compute(
          (input) => scanMergedProxyNames(input.$1, label: input.$2),
          (content, label),
        );
        aiRegionNodes += scan.aiRegionNodes;
        plainNodes += scan.plainNodes;
      } catch (_) {
        continue;
      }
    }
    return (aiRegionNodes: aiRegionNodes, plainNodes: plainNodes);
  }

  Future<List<HomeExitSlot>> _fetchHomeExitSlots(
    Future<String> Function(String url)? fetch,
  ) async {
    final load =
        fetch ??
        (String url) async =>
            (await request.getTextResponseForUrl(url)).data ?? '';
    for (final source in homeExitSources) {
      try {
        final definitions = homeExitSlots(await load(source), count: 48);
        if (definitions.isNotEmpty) {
          return definitions;
        }
      } catch (e) {
        commonPrint.log(
          'home exit list $source: ${compactError(e)}',
          logLevel: LogLevel.warning,
        );
      }
    }
    throw MessageException(currentAppLocalizations.homeExitFetchFailed);
  }

  Future<List<CustomProxy>> _saveHomeExitProxies(
    List<Map<String, dynamic>> definitions,
  ) async {
    final delayMap = ref.read(delayDataSourceProvider);
    final aliveNames = <String>{
      for (final delays in delayMap.values)
        for (final entry in delays.entries)
          if ((entry.value ?? 0) > 0 && isHomeExitProxyName(entry.key))
            entry.key,
    };
    final saved = await _saveSlotProxies(
      definitions,
      isHomeExitProxyName,
      (existing, definitions) => refreshedHomeExitProxies(
        existing,
        definitions,
        aliveNames: aliveNames,
      ),
    );
    await preferences.saveHomeExitFetchedAt(DateTime.now());
    return saved;
  }

  Future<List<CustomProxy>> _saveWarpCarrierProxies(
    List<Map<String, dynamic>> definitions,
  ) {
    return _saveSlotProxies(
      definitions,
      isWarpCarrierProxyName,
      refreshedWarpCarrierProxies,
    );
  }

  Future<List<CustomProxy>> _saveSlotProxies(
    List<Map<String, dynamic>> definitions,
    bool Function(String name) isSlot,
    List<CustomProxy> Function(
      List<CustomProxy> existing,
      List<Map<String, dynamic>> definitions,
    )
    refreshedOf,
  ) async {
    final existing = [
      for (final proxy in await _allCustomProxies())
        if (isSlot(proxy.name)) proxy,
    ];
    final saved = refreshedOf(existing, definitions);
    await _replaceSlotProxies(saved, isSlot);
    return saved;
  }

  /// Enrolls this device into a Zero Trust team from a pasted
  /// success-page URL or bare token. MASQUE registers first, then
  /// WireGuard; either alone is enough. Throws [MessageException]
  /// with a user-facing reason, token expiry named as such.
  Future<void> enrollWarpTeam({
    required String team,
    required String tokenInput,
    WarpHttp? warpHttp,
  }) async {
    final enrollment = parseWarpTeamEnrollment(tokenInput);
    if (enrollment == null) {
      throw MessageException(currentAppLocalizations.warpTeamTokenInvalid);
    }
    final teamName = enrollment.team ?? team.trim();
    if (teamName.isEmpty) {
      throw MessageException(currentAppLocalizations.warpTeamTokenInvalid);
    }
    WarpHttp httpFor(bool direct) {
      return (method, url, headers, body) async {
        final response = await request.sendJson(
          method,
          url,
          headers: headers,
          body: body,
          direct: direct,
        );
        return (status: response.statusCode, body: response.data ?? '');
      };
    }

    final attempts = warpHttp != null
        ? [warpHttp]
        : [httpFor(false), httpFor(true)];
    Object? lastError;
    var enrolled = false;
    for (final http in attempts) {
      try {
        final masque = await registerTeamMasqueDevice(
          http,
          jwt: enrollment.token,
          team: teamName,
        );
        await preferences.saveWarpTeamMasqueDevice(masque.toJson());
        enrolled = true;
        break;
      } on WarpTeamTokenExpiredException {
        throw MessageException(currentAppLocalizations.warpTeamTokenExpired);
      } catch (e) {
        lastError = e;
      }
    }
    for (final http in attempts) {
      try {
        final device = await registerTeamWarpDevice(
          http,
          jwt: enrollment.token,
          team: teamName,
        );
        await preferences.saveWarpTeamDevice(device.toJson());
        enrolled = true;
        break;
      } on WarpTeamTokenExpiredException {
        if (!enrolled) {
          throw MessageException(currentAppLocalizations.warpTeamTokenExpired);
        }
        break;
      } catch (e) {
        lastError = e;
      }
    }
    if (!enrolled) {
      throw MessageException(
        '${currentAppLocalizations.warpTeamEnrollFailed} $lastError',
      );
    }
    await preferences.saveWarpTeamName(teamName);
  }

  Future<void> clearWarpTeam() => preferences.clearWarpTeam();

  /// Imports the official WARP client's team registration from its
  /// local storage and enrolls our MASQUE key against it.
  Future<void> importOfficialWarpTeam({required String team}) async {
    final env = Platform.environment;
    final roots = [
      if (env['ProgramData'] != null) '${env['ProgramData']}\\Cloudflare',
      if (env['LOCALAPPDATA'] != null) '${env['LOCALAPPDATA']}\\Cloudflare',
      '/var/lib/cloudflare-warp',
    ];
    OfficialWarpRegistration? registration;
    for (final root in roots) {
      final dir = Directory(root);
      if (!await dir.exists()) {
        continue;
      }
      try {
        await for (final entity in dir.list(recursive: true)) {
          if (entity is! File) {
            continue;
          }
          final name = entity.path.split(Platform.pathSeparator).last;
          if (!name.endsWith('.json') && !name.endsWith('.xml')) {
            continue;
          }
          try {
            registration = parseOfficialWarpRegistration(
              await entity.readAsString(),
            );
          } catch (_) {
            continue;
          }
          if (registration != null) {
            break;
          }
        }
      } catch (_) {
        continue;
      }
      if (registration != null) {
        break;
      }
    }
    if (registration == null) {
      throw MessageException(currentAppLocalizations.warpTeamImportNotFound);
    }
    WarpHttp httpFor(bool direct) {
      return (method, url, headers, body) async {
        final response = await request.sendJson(
          method,
          url,
          headers: headers,
          body: body,
          direct: direct,
        );
        return (status: response.statusCode, body: response.data ?? '');
      };
    }

    Object? lastError;
    for (final http in [httpFor(false), httpFor(true)]) {
      try {
        final masque = await enrollMasqueWithRegistration(
          http,
          registration: registration,
        );
        await preferences.saveWarpTeamMasqueDevice(masque.toJson());
        await preferences.saveWarpTeamName(team.trim());
        return;
      } catch (e) {
        lastError = e;
      }
    }
    throw MessageException(
      '${currentAppLocalizations.warpTeamEnrollFailed} $lastError',
    );
  }

  /// WARP carrier definitions, registering a device when the cached
  /// one is missing or stale. Failure degrades to no carrier: the
  /// merge still succeeds on the auto-select front it had before.
  /// An enrolled Zero Trust team device wins over the free ones.
  Future<List<Map<String, dynamic>>> _warpCarrierDefinitions(
    WarpHttp? warpHttp,
    void Function()? onDegraded,
  ) async {
    WarpHttp httpFor(bool direct) {
      return (method, url, headers, body) async {
        final response = await request.sendJson(
          method,
          url,
          headers: headers,
          body: body,
          direct: direct,
        );
        return (status: response.statusCode, body: response.data ?? '');
      };
    }

    final attempts = warpHttp != null
        ? [warpHttp]
        : [httpFor(false), httpFor(true)];
    final definitions = <Map<String, dynamic>>[];
    final teamMasque = WarpMasqueDevice.fromJson(
      await preferences.getWarpTeamMasqueDevice(),
    );
    if (teamMasque != null) {
      definitions.addAll(warpTeamMasqueDefinitions(teamMasque));
    }
    final teamDevice = WarpDevice.fromJson(
      await preferences.getWarpTeamDevice(),
    );
    if (teamDevice != null) {
      definitions.addAll(
        warpCarrierDefinitions(teamDevice, prefix: teamWarpCarrierProxyPrefix),
      );
    }
    // Team and free side by side: returning team-only left every
    // WARP node dead when the team registration/ingress failed,
    // while subscription nodes still worked.
    try {
      final cached = WarpDevice.fromJson(await preferences.getWarpDevice());
      if (cached != null && !cached.isStale) {
        definitions.addAll(warpCarrierDefinitions(cached));
      } else {
        Object? lastError;
        for (final http in attempts) {
          try {
            final device = await registerWarpDevice(http);
            await preferences.saveWarpDevice(device.toJson());
            definitions.addAll(warpCarrierDefinitions(device));
            break;
          } catch (e) {
            lastError = e;
          }
        }
        if (definitions.isEmpty) {
          throw StateError('WARP registration failed: $lastError');
        }
      }
    } catch (e) {
      commonPrint.log(
        'warp carrier degraded: ${compactError(e)}',
        logLevel: LogLevel.warning,
      );
    }
    try {
      final cached = WarpMasqueDevice.fromJson(
        await preferences.getWarpMasqueDevice(),
      );
      if (cached != null && !cached.isStale) {
        definitions.addAll(warpMasqueDefinitions(cached));
      } else {
        Object? lastError;
        var registered = false;
        for (final http in attempts) {
          try {
            final device = await registerMasqueDevice(http);
            await preferences.saveWarpMasqueDevice(device.toJson());
            definitions.addAll(warpMasqueDefinitions(device));
            registered = true;
            break;
          } catch (e) {
            lastError = e;
          }
        }
        if (!registered) {
          throw StateError('MASQUE registration failed: $lastError');
        }
      }
    } catch (e) {
      commonPrint.log(
        'masque carrier degraded: ${compactError(e)}',
        logLevel: LogLevel.warning,
      );
    }
    if (definitions.isEmpty) {
      onDegraded?.call();
    }
    return definitions;
  }

  /// Fresh volunteers once the list is an hour old; failures throw for
  /// the caller to log, keeping the old exits.
  Future<void> refreshHomeExit({bool force = false}) async {
    final existing = [
      for (final proxy in await _allCustomProxies())
        if (isHomeExitProxyName(proxy.name)) proxy,
    ];
    if (existing.isEmpty && !force) {
      return;
    }
    final fetchedAt = await preferences.getHomeExitFetchedAt();
    if (!force &&
        fetchedAt != null &&
        fetchedAt.add(const Duration(hours: 1)).isAfter(DateTime.now())) {
      return;
    }
    final slots = await _fetchHomeExitSlots(null);
    _homeCandidates = slots;
    final saved = await _saveHomeExitProxies([
      for (final slot in slots.take(homeExitProxyCount)) slot.definition,
    ]);
    String endpoint(CustomProxy proxy) =>
        '${proxy.definition['server']}:${proxy.definition['port']}';
    final before = {for (final proxy in existing) proxy.name: endpoint(proxy)};
    if (saved.every((proxy) => before[proxy.name] == endpoint(proxy))) {
      commonPrint.log('home exit refresh: slots unchanged, core kept');
      return;
    }
    commonPrint.log('home exit refresh: slots changed, reloading core');
    final current = ref.read(currentProfileProvider);
    if (current == null || current.type != ProfileType.custom) {
      return;
    }
    final slotNames = {for (final proxy in existing) proxy.name};
    final groups = await host.client.proxyGroups(current.id);
    final usesHomeExit = groups.any(
      (group) => (group.proxies ?? const []).any(slotNames.contains),
    );
    if (usesHomeExit) {
      final reloaded = await _reload();
      if (reloaded) {
        await _verifyAndReplaceHomeSlots();
      }
    }
  }

  /// Null while a list that may hold an edit is not read.
  bool? isUntouched(Profile created) {
    final id = created.id;
    final profile = ref.read(profilesProvider).getProfile(id);
    if (profile == null ||
        profile.label != created.label ||
        profile.overrides != const ProfileOverrides()) {
      return false;
    }
    final lists = [
      ref.read(proxyGroupsProvider(id)).value,
      ref.read(profileRulesProvider(id)).value,
    ];
    if (lists.any((list) => list != null && list.isNotEmpty)) {
      return false;
    }
    return lists.contains(null) ? null : true;
  }

  /// The lists, once read, include the edits still being written.
  Future<void> deleteUntouched(Profile created) async {
    final groups = ref.listen(
      proxyGroupsProvider(created.id).future,
      (_, _) {},
    );
    final rules = ref.listen(
      profileRulesProvider(created.id).future,
      (_, _) {},
    );
    try {
      await (groups.read(), rules.read()).wait;
      if (isUntouched(created) ?? false) {
        await deleteProfile(created.id);
      }
    } catch (error) {
      commonPrint.log(
        'A new profile was kept, as it was not read: ${compactError(error)}',
        logLevel: LogLevel.warning,
      );
    } finally {
      groups.close();
      rules.close();
    }
  }

  void touchProfile(int id) {
    final profile = ref.read(profilesProvider).getProfile(id);
    if (profile == null) return;
    ref
        .read(profilesProvider.notifier)
        .put(profile.copyWith(lastUpdateDate: DateTime.now()));
  }

  Future<CustomProfileImport> readCustomImport(
    int profileId,
    Uint8List bytes,
  ) async {
    final profiles = ref.read(profilesProvider);
    final (ruleProviders, proxies, groupNames) = await (
      host.client.ruleSets(),
      host.client.customProxies(),
      host.client.proxyGroupNames(except: profileId),
    ).wait;
    final CustomImportApp app = (
      capabilities: ref.read(coreCapabilitiesStateProvider),
      ruleBaseTargets: ref.read(ruleBaseTargetsProvider),
      providerNames: ref.read(appProviderNamesProvider(.proxy)),
      profileLabels: {
        for (final profile in profiles) ...[profile.label, profile.realLabel],
      },
      profileSources: {
        for (final profile in profiles)
          if (profile.type == ProfileType.url)
            (url: profile.url, ageSecretKey: profile.ageSecretKey):
                profile.realLabel,
      },
      ruleProviderLabels: {
        for (final provider in ruleProviders) provider.label,
      },
      ruleProviderSources: {
        for (final provider in ruleProviders)
          if (provider.isRemote)
            (url: provider.url, ageSecretKey: ''): provider.label,
      },
      proxies: [for (final proxy in proxies) proxy.definition],
      groupNames: groupNames,
    );
    final l = currentAppLocalizations;
    try {
      final config = await compute(readCustomProfileImport, (
        bytes: bytes,
        app: app,
      ));
      if (!config.bringsRouting && !config.bringsSettings) {
        final skipped = config.skipped;
        throw MessageException(
          skipped.isEmpty ? l.importConfigInvalid : skippedImportText(skipped),
        );
      }
      return config;
    } on CustomImportException catch (error) {
      final item = error.item;
      throw MessageException(switch (error.issue) {
        CustomImportIssue.unreadable => l.importConfigInvalid,
        CustomImportIssue.ruleType => l.failedItem(item, l.ruleTextInvalid),
        CustomImportIssue.ruleOption => l.failedItem(
          item,
          l.ruleOptionUnsupported(error.detail),
        ),
        CustomImportIssue.ruleSet => l.failedItem(item, l.cannotImport),
        CustomImportIssue.entry => l.failedItem(item, error.detail),
        CustomImportIssue.proxy => l.invalidProxy(item),
        CustomImportIssue.provider => l.invalidProxyProvider(item),
      });
    }
  }

  /// [config] replaces what [profileId] holds. A provider with a URL shows
  /// before it downloads; once all have loaded, answers with what was left out.
  Future<List<String>> importCustomProfile(
    int profileId,
    CustomProfileImport config,
  ) async {
    final proxyProviders = [
      for (final (:label, :url, :ageSecretKey, :content)
          in config.proxyProviders)
        (
          profile: Profile.normal(
            label: label,
            url: url,
          ).copyWith(ageSecretKey: ageSecretKey),
          content: content,
        ),
    ];
    final ruleProviders = [
      for (final (:label, :url, ageSecretKey: _, :content)
          in config.ruleProviders)
        (
          ruleSet: ClashProvider.create(label: label, url: url),
          content: content,
        ),
    ];
    final resources = ref.read(resourcesActionProvider.notifier);
    final ruleSets = ref.read(clashProvidersActionProvider.notifier);
    final profiles = ref.read(profilesProvider.notifier);
    // The inline ones are made first, so that one the Core refuses, or that
    // cannot be written, leaves the profile as it was.
    final undo = <void Function()>[];
    final List<String> unfollowed;
    try {
      for (final (:profile, :content) in proxyProviders) {
        if (profile.url.isNotEmpty) continue;
        await _makeImported(
          profile.realLabel,
          () => _saveFile(profile, utf8.encode(content)),
        );
        undo.add(() => profiles.del(profile.id));
      }
      for (final (:ruleSet, :content) in ruleProviders) {
        if (ruleSet.isRemote) continue;
        await _makeImported(
          ruleSet.label,
          () => ruleSets.add(ruleSet, content: utf8.encode(content)),
        );
        undo.add(
          () => ref.read(clashProvidersProvider.notifier).del(ruleSet.id),
        );
      }
      final proxies = [
        for (final definition in config.proxies)
          CustomProxy.fromDefinition(definition),
      ];
      final ids = <String, int>{};
      for (final proxy in [...await host.client.customProxies(), ...proxies]) {
        ids.putIfAbsent(proxy.name, () => proxy.id);
      }
      final bringsRouting = config.bringsRouting;
      unfollowed = await profiles.import(
        profileId,
        overrides: importedOverridesRow(
          config.overrides.copyWith(
            profileProxies: [
              for (final name in config.profileProxies) ?ids[name],
            ],
          ),
          bringsRouting: bringsRouting,
        ),
        outboundNames: config.outboundNames,
        ruleSetNames: config.ruleSetNames,
        groups: bringsRouting
            ? [
                for (final group in config.proxyGroups)
                  group.copyWith(id: snowflake.id),
              ]
            : null,
        rules: bringsRouting
            ? [for (final rule in config.rules) rule.copyWith(id: snowflake.id)]
            : null,
        subscriptions: [
          for (final (:profile, content: _) in proxyProviders)
            if (profile.url.isNotEmpty) profile,
        ],
        ruleSets: [
          for (final (:ruleSet, content: _) in ruleProviders)
            if (ruleSet.isRemote) ruleSet,
        ],
        proxies: proxies,
      );
    } catch (_) {
      for (final remove in undo) {
        remove();
      }
      rethrow;
    }
    await globalState.batchRun(
      [
        for (final (:profile, content: _) in proxyProviders)
          if (profile.url.isNotEmpty)
            (
              label: profile.realLabel,
              load: () => updateProfile(profile, ifMissing: true),
            ),
        for (final (:ruleSet, content: _) in ruleProviders)
          if (ruleSet.isRemote)
            (
              label: ruleSet.label,
              load: () => resources.updateRuleProvider(ruleSet),
            ),
      ],
      (item) => item.load(),
      labelOf: (item) => item.label,
      concurrency: maxConcurrentImports,
      tag: null,
    );
    return [...unfollowed, ...config.skipped];
  }

  Future<void> _makeImported(String label, Future<void> Function() work) async {
    try {
      await work();
    } catch (error) {
      throw MessageException(
        currentAppLocalizations.failedItem(label, compactError(error)),
      );
    }
  }

  void _showProfiles() {
    if (globalState.navigatorKey.currentState?.canPop() ?? false) {
      globalState.navigatorKey.currentState?.popUntil((route) => route.isFirst);
    }
    ref.read(currentPageLabelProvider.notifier).value = PageLabel.profiles;
  }

  Future<void> addProfileFromLink(
    String link, {
    String? label,
    String ageSecretKey = '',
  }) async {
    _showProfiles();
    final systemAction = ref.read(systemActionProvider.notifier);
    if (!await systemAction.allowsLocalNetwork([link])) return;
    await globalState.loadingRun(
      tag: LoadingTag.profiles,
      () => link.isShareLink
          ? _fromShareLinks(Profile.normal(label: label), [link])
          : _withAgeSecretKey(
              Profile.normal(
                label: label,
                url: link,
              ).copyWith(ageSecretKey: ageSecretKey),
              _download,
            ),
      title: currentAppLocalizations.addProfile,
    );
  }

  /// Ids are taken up front so the list keeps the order of [links]; the share
  /// links among them make up one profile, in the place of the first.
  Future<void> addProfilesFromLinks(List<String> links) async {
    _showProfiles();
    final localAllowed = await ref
        .read(systemActionProvider.notifier)
        .allowsLocalNetwork(links);
    final shareLinks = [
      for (final link in links)
        if (link.isShareLink) link,
    ];
    await globalState.batchRun(
      [
        for (final link in links)
          if (!link.isShareLink)
            (profile: Profile.normal(url: link), shareLinks: const <String>[])
          else if (link == shareLinks.first)
            (profile: Profile.normal(), shareLinks: shareLinks),
      ],
      (item) async {
        if (!localAllowed && item.profile.url.isLocalNetworkUrl) return;
        await (item.shareLinks.isEmpty
            ? _download(item.profile)
            : _fromShareLinks(item.profile, item.shareLinks));
      },
      concurrency: maxConcurrentImports,
      tag: LoadingTag.profiles,
    );
  }

  Future<void> _download(Profile profile) async {
    await _untilCoreSettles();
    await _landed(host.client.addSubscription(profile));
  }

  /// A link may be what opened the app, whose Core is then still to connect.
  Future<void> _untilCoreSettles() async {
    final settled = Completer<void>();
    final status = ref.listen(coreStatusProvider, (_, next) {
      if (next != CoreStatus.connecting && !settled.isCompleted) {
        settled.complete();
      }
    }, fireImmediately: true);
    await settled.future;
    status.close();
  }

  Future<void> _withAgeSecretKey(
    Profile profile,
    Future<void> Function(Profile profile) save,
  ) async {
    String? refusalOf(Object error) {
      if (!_refusesAgeKey(error)) return null;
      commonPrint.log(compactError(error), logLevel: LogLevel.warning);
      return userFacingErrorMessage(error, currentAppLocalizations);
    }

    try {
      return await save(profile);
    } catch (error) {
      final refusal = refusalOf(error);
      if (refusal == null && error is! AgeSecretKeyRequiredException) rethrow;
      final saved = await dialogs.showAgeSecretKeyInput(
        value: profile.ageSecretKey,
        refusal: refusal,
        save: (key) => save(profile.copyWith(ageSecretKey: key)),
        refusalOf: refusalOf,
      );
      if (saved == null) rethrow;
      return saved();
    }
  }

  Future<void> _fromShareLinks(Profile profile, List<String> links) async {
    final appLocalizations = currentAppLocalizations;
    final decoded = await _core.decodeShareLinks(links);
    final taken = {...reservedCustomProxyNames};
    final proxies = <Map<String, dynamic>>[];
    for (final (index, definitions) in decoded.indexed) {
      if (definitions.isEmpty) {
        throw MessageException(
          links.length == 1
              ? appLocalizations.shareLinksInvalid
              : appLocalizations.shareLinkUnreadable(links[index]),
        );
      }
      for (final definition in definitions) {
        final name = freeProxyName(linkProxyName(definition), taken);
        proxies.add({...definition, 'name': name});
      }
    }
    final first = proxies.first['name'] as String;
    final label = proxies.length == 1
        ? first
        : appLocalizations.proxiesProfileLabel(first, proxies.length);
    final config = await encodeYamlTask({'proxies': proxies});
    return _saveFile(
      profile.copyWith(label: profile.label.takeFirstValid([label])),
      utf8.encode(config),
    );
  }

  Future<void> addProfileFormQrCode() async {
    final url = await globalState.safeRun(picker.pickerConfigQRCode);
    if (url == null) return;
    unawaited(addProfileFromLink(url));
  }
}
