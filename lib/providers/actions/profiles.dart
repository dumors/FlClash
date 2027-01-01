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

  Future<String?> _validateProfile(String path, String key) =>
      _core.validateProfile(path, key);

  @override
  void build() {}

  void updateCurrentSelectedMap(String groupName, String proxyName) {
    final currentProfile = ref.read(currentProfileProvider);
    if (currentProfile != null &&
        currentProfile.selectedMap[groupName] != proxyName) {
      final selectedMap = Map<String, String>.from(currentProfile.selectedMap)
        ..[groupName] = proxyName;
      ref
          .read(profilesProvider.notifier)
          .put(currentProfile.copyWith(selectedMap: selectedMap));
    }
  }

  /// An empty [proxyName] forgets the group's pick.
  void setSelection(int profileId, String groupName, String proxyName) {
    final profile = ref.read(profilesProvider).getProfile(profileId);
    if (profile == null ||
        (profile.selectedMap[groupName] ?? '') == proxyName) {
      return;
    }
    final selectedMap = Map<String, String>.from(profile.selectedMap);
    if (proxyName.isEmpty) {
      selectedMap.remove(groupName);
    } else {
      selectedMap[groupName] = proxyName;
    }
    ref
        .read(profilesProvider.notifier)
        .put(profile.copyWith(selectedMap: selectedMap));
  }

  Future<void> deleteProfile(int id) async {
    await ref.read(profilesProvider.notifier).del(id);
    await clearEffect(id);
    final currentProfileId = ref.read(currentProfileIdProvider);
    if (currentProfileId == id) {
      ref.read(currentProfileIdProvider.notifier).value = ref
          .read(profilesProvider)
          .firstOrNull
          ?.id;
    }
  }

  Future<String?> validateConfigWithData(List<int> data) async {
    return _core.validateConfigWithData(data);
  }

  void putProfile(Profile profile) {
    ref.read(profilesProvider.notifier).put(profile);
    if (ref.read(currentProfileIdProvider) != null) return;
    ref.read(currentProfileIdProvider.notifier).value = profile.id;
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

  /// Where a profile's own group takes a name, the name stands for that group.
  Future<List<Profile>> proxyUsers(Set<String> names) async {
    final (ruleTargets, dialerTargets) = await (
      database.rulesDao.targetsNaming(names),
      database.proxyDialersDao.targetsNaming(names),
    ).wait;
    final users = <Profile>[];
    for (final profile in ref.read(profilesProvider)) {
      if (profile.type != ProfileType.custom) {
        continue;
      }
      final groups = await database.proxyGroupsDao.query(profile.id).get();
      final inUse = proxyNamesInUse(
        names.difference({for (final group in groups) group.name}),
        groups: groups,
        ruleTargets: ruleTargets[profile.id] ?? const {},
        dialerTargets: dialerTargets[profile.id] ?? const {},
        overrides: profile.overrides,
      );
      if (inUse.isNotEmpty) {
        users.add(profile);
      }
    }
    return users;
  }

  Future<Set<String>> groupsInUse(int profileId, Set<int> groupIds) async {
    final groups = await database.proxyGroupsDao.query(profileId).get();
    final names = {
      for (final group in groups)
        if (groupIds.contains(group.id)) group.name,
    };
    final (ruleTargets, dialerTargets) = await (
      database.rulesDao.targetsNaming(names),
      database.proxyDialersDao.targetsNaming(names),
    ).wait;
    return proxyNamesInUse(
      names,
      groups: groups.where((group) => !groupIds.contains(group.id)),
      ruleTargets: ruleTargets[profileId] ?? const {},
      dialerTargets: dialerTargets[profileId] ?? const {},
      overrides:
          ref.read(profilesProvider).getProfile(profileId)?.overrides ??
          const ProfileOverrides(),
    );
  }

  bool _updatingAll = false;

  /// All start at once, so a save can end any one while the rest download.
  Future<void> updateProfiles() async {
    if (_updatingAll) return;
    _updatingAll = true;
    final loading = loadingProvider(LoadingTag.profilesRefresh);
    ref.read(loading.notifier).start();
    final failures = <UpdatingMessage>[];
    try {
      await Future.wait([
        for (final profile in ref.read(profilesProvider))
          if (profile.type == ProfileType.url)
            updateProfile(profile).catchError((Object e) {
              failures.add(
                UpdatingMessage(
                  label: profile.realLabel,
                  message: userFacingErrorMessage(e, currentAppLocalizations),
                ),
              );
            }),
      ]);
    } finally {
      _updatingAll = false;
      unawaited(ref.read(loading.notifier).stop());
    }
    dialogs.showFailures(failures);
  }

  Future<void> saveProfile(Profile profile) {
    ref.read(profilesProvider.notifier).put(profile);
    return updateProfile(profile);
  }

  /// A download under way for [profile] no longer lands on the saved config.
  Future<void> saveContent(Profile profile, Uint8List bytes) async {
    final keys = ref.read(updatingKeysProvider.notifier);
    final saved = await profile.saveFile(
      bytes,
      validate: _validateProfile,
      onWrite: () => keys.stopKeys([profile.updatingKey]),
    );
    putProfile(saved);
  }

  Future<void> restoreFile(Profile profile) async {
    if (profile.type == ProfileType.url) {
      await _refresh(profile, ifMissing: true);
    }
  }

  /// Null, nothing written, once [profile] is gone or reads from another URL.
  Future<Profile?> _refresh(Profile profile, {bool ifMissing = false}) async {
    final keys = ref.read(updatingKeysProvider.notifier);
    final operation = keys.start(profile.updatingKey);
    bool isCurrent() =>
        ref.read(profilesProvider).getProfile(profile.id)?.url == profile.url &&
        keys.isActive(profile.updatingKey, operation);
    try {
      if (ifMissing && await (await profile.file).exists()) return null;
      if (!isCurrent()) return null;
      final updated = await profile.refresh(
        validate: _validateProfile,
        accept: isCurrent,
      );
      final latest = ref.read(profilesProvider).getProfile(profile.id);
      if (latest == null) {
        await clearEffect(profile.id);
        return null;
      }
      if (updated == null) return null;
      final saved = latest.copyWith(
        label: latest.label.takeFirstValid([updated.label]),
        subscriptionInfo: updated.subscriptionInfo,
        lastUpdateDate: updated.lastUpdateDate,
      );
      ref.read(profilesProvider.notifier).put(saved);
      return saved;
    } finally {
      keys.stop(profile.updatingKey, operation);
    }
  }

  /// [ifMissing] leaves a profile alone that has its config by now.
  Future<void> updateProfile(Profile profile, {bool ifMissing = false}) async {
    final newProfile = await _refresh(profile, ifMissing: ifMissing);
    if (newProfile == null) return;
    if (profile.id == ref.read(currentProfileIdProvider)) {
      ref
          .read(setupActionProvider.notifier)
          .applyProfileDebounce(silence: true);
    } else {
      final label = ref
          .read(profilesProvider.notifier)
          .labeled(newProfile)
          .realLabel;
      unawaited(
        ref.read(clashProvidersActionProvider.notifier).applyIfReferenced(
          ProviderKind.proxy,
          {label},
          force: true,
        ),
      );
    }
  }

  Future<void> addProfileFormFile() async {
    final platformFile = await globalState.safeRun(picker.pickerFile);
    if (platformFile == null) return;
    final bytes = await platformFile.readBytes();
    globalState.navigatorKey.currentState?.popUntil((route) => route.isFirst);
    ref.read(currentPageLabelProvider.notifier).toProfiles();
    final profile = await globalState.loadingRun(
      tag: LoadingTag.profiles,
      () => _withAgeSecretKey(
        Profile.normal(label: platformFile.name),
        (profile) => profile.saveFile(bytes, validate: _validateProfile),
      ),
      title: currentAppLocalizations.addProfile,
    );
    if (profile != null) {
      putProfile(profile);
    }
  }

  int addCustomProfile(String label) {
    final profile = Profile.custom(label: label);
    putProfile(profile);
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
    if (carrierDefinitions.isNotEmpty) {
      await _saveWarpCarrierProxies(carrierDefinitions);
    }
    final regionProxies = regionDefinitions.isEmpty
        ? const <CustomProxy>[]
        : await _saveSlotProxies(
            regionDefinitions,
            isWarpRegionProxyName,
            refreshedWarpCarrierProxies,
          );
    final profile = Profile.custom(label: label).copyWith(
      overrides: template.overrides,
      selectedMap: template.selectedMap,
    );
    // Groups and rules reference the profile row, so it lands first; the
    // optimistic put alone would race their writes and fail the foreign key.
    await database.profiles.put(profile.toCompanion());
    putProfile(profile);
    // The writes land before the profile becomes current: applying reads
    // the groups back from the database, and a merge that never becomes
    // current leaves the previous merged profile serving its old groups.
    await Future.wait([
      ref
          .read(proxyGroupsProvider(profile.id).notifier)
          .setAll(template.groups),
      ref
          .read(profileRulesProvider(profile.id).notifier)
          .setAll(template.rules),
      if (homeProxies.isNotEmpty || regionProxies.isNotEmpty)
        ref.read(proxyDialersProvider(profile.id).notifier).setAll({
          for (final proxy in homeProxies)
            proxy.id:
                template.carrierGroupName ??
                template.frontGroupName ??
                template.autoSelectGroupName,
          // Region carriers dial through a volunteer in the target
          // country, so the WARP session lands its exit there.
          for (final proxy in regionProxies)
            if (plan.homeByProxyName[proxy.name] != null)
              proxy.id: plan.homeByProxyName[proxy.name]!,
        }),
    ]);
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
    if (carrierDefinitions.isNotEmpty) {
      await _saveWarpCarrierProxies(carrierDefinitions);
    }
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
        if (members[entry.key]?.contains(entry.value) ?? false)
          entry.key: entry.value,
    };
    ref
        .read(profilesProvider.notifier)
        .put(
          current.copyWith(
            overrides: template.overrides,
            selectedMap: selectedMap,
          ),
        );
    await Future.wait([
      ref
          .read(proxyGroupsProvider(current.id).notifier)
          .setAll(template.groups),
      ref
          .read(profileRulesProvider(current.id).notifier)
          .setAll(template.rules),
      ref.read(proxyDialersProvider(current.id).notifier).setAll({
        for (final proxy in homeProxies)
          proxy.id:
              template.carrierGroupName ??
              template.frontGroupName ??
              template.autoSelectGroupName,
        for (final proxy in regionProxies)
          if (plan.homeByProxyName[proxy.name] != null)
            proxy.id: plan.homeByProxyName[proxy.name]!,
      }),
    ]);
    // Domain region rules only run in rule mode; global bypasses them.
    if (ref.read(patchClashConfigProvider).mode == Mode.global) {
      ref.read(setupActionProvider.notifier).changeMode(Mode.rule);
    }
    // Reload the core now, not debounced, so exit verification below
    // probes the groups just written.
    final reloaded = await ref
        .read(setupActionProvider.notifier)
        .applyProfile(silence: true, force: true)
        .timeout(const Duration(seconds: 30), onTimeout: () => false)
        .catchError((_) => false);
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
  /// rules; regenerate once so they work without deleting and
  /// re-merging. No-op when the rules already match the saved list.
  Future<void> migrateDomainRegionRoutes() async {
    final current = ref.read(currentProfileProvider);
    if (current == null || current.type != ProfileType.custom) {
      return;
    }
    final routes = effectiveDomainRegionRoutes(
      await preferences.getDomainRegionRoutes(),
    );
    if (routes.isEmpty) {
      return;
    }
    final rules = await ref.read(profileRulesProvider(current.id).future);
    final present = {
      for (final rule in rules)
        if (rule.ruleAction == RuleAction.DOMAIN_SUFFIX) rule.content,
    };
    if (expandedDomainRegionRoutes(routes).keys.every(present.contains)) {
      return;
    }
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
    Future<Map<String, int>> probe(List<String> names) async {
      final alive = <String, int>{};
      for (var i = 0; i < names.length; i += 3) {
        final results = await Future.wait([
          for (final name in names.skip(i).take(3))
            _core.api
                .testDelay(name, url: defaultTestUrl, timeout: 15000)
                .then((result) => (name, result.value))
                .catchError((_) => (name, -2)),
        ]);
        for (final (name, value) in results) {
          if (value > 0) {
            alive[name] = value;
          }
        }
      }
      return alive;
    }

    final names = homeExitProxyNames(homeExitProxyCount);
    var alive = await probe(names);
    final usedServers = <Object?>{
      for (final proxy in await database.customProxiesDao.query().get())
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
        for (final proxy in await database.customProxiesDao.query().get())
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
        await database.batch(
          (b) => database.customProxiesDao.putAllWithBatch(b, saved),
        );
        final reloaded = await ref
            .read(setupActionProvider.notifier)
            .applyProfile(silence: true, force: true)
            .timeout(const Duration(seconds: 30), onTimeout: () => false)
            .catchError((_) => false);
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
      Future<RegionExitCandidate> probe(String name, bool home) async {
        try {
          final result = await lookupOutboundIp(
            _core,
            name,
            timeout: const Duration(seconds: 12),
          );
          final exit = parseOutboundIp(result);
          return (
            name: name,
            country: exit?.countryCode,
            ip: exit?.ip,
            home: home,
          );
        } catch (_) {
          return (name: name, country: null, ip: null, home: home);
        }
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
      try {
        await _core.api.selectProxy(group, picked.name);
      } catch (_) {}
      updateCurrentSelectedMap(group, picked.name);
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
      for (final proxy in await database.customProxiesDao.query().get())
        if (isSlot(proxy.name)) proxy,
    ];
    final refreshed = refreshedOf(existing, definitions);
    final orders = indexing.generateNKeysBetween(
      existing.map((proxy) => proxy.order).nonNulls.lastOrNull,
      null,
      refreshed.where((proxy) => proxy.order == null).length,
    );
    var nextOrder = 0;
    final saved = [
      for (final proxy in refreshed)
        proxy.order == null
            ? proxy.copyWith(order: orders[nextOrder++])
            : proxy,
    ];
    await database.batch(
      (b) => database.customProxiesDao.putAllWithBatch(b, saved),
    );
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
        return (status: response.statusCode ?? 0, body: response.data ?? '');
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
        return (status: response.statusCode ?? 0, body: response.data ?? '');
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
        return (status: response.statusCode ?? 0, body: response.data ?? '');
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
      for (final proxy in await database.customProxiesDao.query().get())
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
    await _saveHomeExitProxies([
      for (final slot in slots.take(homeExitProxyCount)) slot.definition,
    ]);
    final current = ref.read(currentProfileProvider);
    if (current == null || current.type != ProfileType.custom) {
      return;
    }
    final slotNames = {for (final proxy in existing) proxy.name};
    final groups = await database.proxyGroupsDao.query(current.id).get();
    final usesHomeExit = groups.any(
      (group) => (group.proxies ?? const []).any(slotNames.contains),
    );
    if (usesHomeExit) {
      final reloaded = await ref
          .read(setupActionProvider.notifier)
          .applyProfile(silence: true, force: true)
          .timeout(const Duration(seconds: 30), onTimeout: () => false)
          .catchError((_) => false);
      if (reloaded) {
        await _verifyAndReplaceHomeSlots();
      }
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
      database.clashProvidersDao.query().get(),
      database.customProxiesDao.query().get(),
      database.proxyGroupsDao.names(except: profileId).get(),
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
      groupNames: groupNames.toSet(),
    );
    final l = currentAppLocalizations;
    try {
      final config = await compute(readCustomProfileImport, (
        bytes: bytes,
        app: app,
      ));
      if (config.proxyGroups.isEmpty &&
          config.rules.isEmpty &&
          config.proxies.isEmpty &&
          config.proxyProviders.isEmpty &&
          config.ruleProviders.isEmpty) {
        final n = config.skipped;
        throw MessageException(
          n == 0 ? l.importConfigInvalid : l.customImportSkipped(n),
        );
      }
      return config;
    } on CustomImportException catch (error) {
      final item = error.item;
      throw MessageException(switch (error.issue) {
        CustomImportIssue.unreadable => l.importConfigInvalid,
        CustomImportIssue.ruleType => l.failedItem(item, l.ruleTextInvalid),
        CustomImportIssue.entry => l.failedItem(item, error.detail),
        CustomImportIssue.proxy => l.invalidProxy(item),
        CustomImportIssue.provider => l.invalidProxyProvider(item),
      });
    }
  }

  /// [config] replaces what [profileId] holds. A provider with a URL shows at
  /// once and downloads in turn; the future completes once all have loaded.
  Future<void> importCustomProfile(int profileId, CustomProfileImport config) {
    final profiles = ref.read(profilesProvider.notifier);
    final clashProviders = ref.read(clashProvidersProvider.notifier);
    final creating = TaskPool(maxConcurrentImports);
    final loads = <Future<void> Function()>[];
    // Made now, not behind the downloads; [loads] only reports how it went.
    void create(Future<void> Function() work) {
      final created = creating.run(work)..ignore();
      loads.add(() => created);
    }

    for (final (:label, :url, :ageSecretKey, :content)
        in config.proxyProviders) {
      final profile = Profile.normal(
        label: label,
        url: url,
      ).copyWith(ageSecretKey: ageSecretKey);
      if (url.isEmpty) {
        create(
          () async => profiles.put(
            await profile.saveFile(
              utf8.encode(content),
              validate: _validateProfile,
            ),
          ),
        );
      } else {
        profiles.put(profile);
        loads.add(() => updateProfile(profile, ifMissing: true));
      }
    }
    for (final (:label, :url, ageSecretKey: _, :content)
        in config.ruleProviders) {
      final provider = ClashProvider.create(label: label, url: url);
      if (url.isEmpty) {
        create(
          () => ref
              .read(clashProvidersActionProvider.notifier)
              .putProvider(provider, content: utf8.encode(content)),
        );
      } else {
        clashProviders.put(provider);
        loads.add(
          () => ref
              .read(resourcesActionProvider.notifier)
              .updateRuleProvider(provider),
        );
      }
    }
    final customProxies = ref.read(customProxiesProvider.notifier);
    customProxies.putAll([
      for (final definition in config.proxies)
        CustomProxy.fromDefinition(definition),
    ]);
    ref.read(proxyGroupsProvider(profileId).notifier).setAll([
      for (final group in config.proxyGroups) group.copyWith(id: snowflake.id),
    ]);
    ref.read(profileRulesProvider(profileId).notifier).setAll([
      for (final rule in config.rules) rule.copyWith(id: snowflake.id),
    ]);
    ref.read(proxyDialersProvider(profileId).notifier).setAll(const {});
    profiles.updateProfile(
      profileId,
      (profile) => profile.copyWith(
        overrides: config.overrides.copyWith(
          tailscaleDialerProxy: profile.overrides.tailscaleDialerProxy,
        ),
      ),
    );
    return globalState.batchRun(
      loads,
      (load) => load(),
      concurrency: maxConcurrentImports,
      tag: null,
    );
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
    final profile = await globalState.loadingRun(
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
    if (profile != null) {
      putProfile(profile);
    }
  }

  /// Ids are taken up front so the list keeps the order of [links]; the share
  /// links among them make up one profile, in the place of the first.
  Future<void> addProfilesFromLinks(List<String> links) async {
    _showProfiles();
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
      (item) async => putProfile(
        await (item.shareLinks.isEmpty
            ? _download(item.profile)
            : _fromShareLinks(item.profile, item.shareLinks)),
      ),
      concurrency: maxConcurrentImports,
      tag: LoadingTag.profiles,
    );
  }

  Future<Profile> _download(Profile profile) =>
      profile.update(validate: _validateProfile);

  Future<Profile> _withAgeSecretKey(
    Profile profile,
    Future<Profile> Function(Profile profile) save,
  ) async {
    try {
      return await save(profile);
    } on AgeSecretKeyRequiredException {
      final key = (await dialogs.showAgeSecretKeyInput())?.trim();
      if (key == null || key.isEmpty) {
        rethrow;
      }
      return save(profile.copyWith(ageSecretKey: key));
    }
  }

  Future<Profile> _fromShareLinks(Profile profile, List<String> links) async {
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
    return profile
        .copyWith(label: profile.label.takeFirstValid([label]))
        .saveFile(
          utf8.encode(config),
          validate: (path, _) => _core.validateConfig(path),
        );
  }

  Future<void> addProfileFormQrCode() async {
    final url = await globalState.safeRun(picker.pickerConfigQRCode);
    if (url == null) return;
    unawaited(addProfileFromLink(url));
  }

  Future<void> clearEffect(int profileId) async {
    for (final path in [
      await appPath.getProfilePath('$profileId'),
      await appPath.getProfileSourcePath('$profileId'),
    ]) {
      final file = File(path);
      if (await file.exists()) {
        await file.safeDelete(recursive: true);
      }
    }
    try {
      await _core.api.clearEffect(profileId);
    } catch (error) {
      commonPrint.log(
        'clearEffect($profileId) failed: $error',
        logLevel: coreFailureLogLevel(error),
      );
    }
  }
}
