import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/form/form.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/views/profiles/warp_team_login.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:url_launcher/url_launcher.dart';

/// Picks the subscriptions a merged profile spans. Pops with the new
/// profile's id, or null when left without confirming.
class MergeSubscriptionsView extends ConsumerStatefulWidget {
  const MergeSubscriptionsView({super.key});

  @override
  ConsumerState<MergeSubscriptionsView> createState() =>
      _MergeSubscriptionsViewState();
}

class _MergeSubscriptionsViewState
    extends ConsumerState<MergeSubscriptionsView> {
  final _selectedIds = <int>{};
  var _homeExit = true;
  String? _warpExitRegion;
  var _creating = false;
  var _refreshingHome = false;
  var _enrolling = false;
  String? _enrolledTeam;
  late final TextEditingController _labelController;
  late final TextEditingController _teamController;
  late final TextEditingController _tokenController;
  late final TextEditingController _domainRoutesController;

  @override
  void initState() {
    super.initState();
    _labelController = TextEditingController(
      text: currentAppLocalizations.mergeSubscriptions,
    );
    _teamController = TextEditingController(text: 'dumors');
    _tokenController = TextEditingController();
    _domainRoutesController = TextEditingController();
    preferences.getDomainRegionRoutes().then((routes) {
      if (mounted) {
        _domainRoutesController.text = routes ?? defaultDomainRegionRoutesText;
      }
    });
    preferences.getWarpExitRegion().then((region) {
      if (mounted) {
        setState(() {
          _warpExitRegion = region;
        });
      }
    });
    preferences.getWarpTeamName().then((team) {
      if (mounted && team != null) {
        setState(() {
          _enrolledTeam = team;
          _teamController.text = team;
        });
      }
    });
  }

  @override
  void dispose() {
    _labelController.dispose();
    _teamController.dispose();
    _tokenController.dispose();
    _domainRoutesController.dispose();
    super.dispose();
  }

  Future<void> _handleEnroll() async {
    if (_enrolling) {
      return;
    }
    if (_tokenController.text.trim().isEmpty) {
      final team = _teamController.text.trim();
      if (team.isEmpty) {
        return;
      }
      final token = await BaseNavigator.push<String>(
        context,
        WarpTeamLoginView(team: team),
      );
      if (token == null || !mounted) {
        return;
      }
      _tokenController.text = token;
    }
    setState(() {
      _enrolling = true;
    });
    try {
      await ref
          .read(profilesActionProvider.notifier)
          .enrollWarpTeam(
            team: _teamController.text,
            tokenInput: _tokenController.text,
          );
      final team = await preferences.getWarpTeamName();
      if (mounted) {
        setState(() {
          _enrolledTeam = team;
          _tokenController.clear();
        });
      }
    } catch (e) {
      if (mounted) {
        await dialogs.showAlert(
          message: TextSpan(text: e is MessageException ? e.message : '$e'),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _enrolling = false;
        });
      }
    }
  }

  Future<void> _handleClearTeam() async {
    await ref.read(profilesActionProvider.notifier).clearWarpTeam();
    if (mounted) {
      setState(() {
        _enrolledTeam = null;
      });
    }
  }

  void _handleToggle(int id) {
    setState(() {
      _selectedIds.addOrRemove(id);
    });
  }

  Future<void> _handleConfirm(List<Profile> subscriptions) async {
    if (_creating) {
      return;
    }
    setState(() {
      _creating = true;
    });
    var carrierDegraded = false;
    try {
      final label = _labelController.text.trim();
      final id = await ref
          .read(profilesActionProvider.notifier)
          .createMergedProfile(
            label: label.isEmpty
                ? currentAppLocalizations.mergeSubscriptions
                : label,
            subscriptionIds: [
              for (final subscription in subscriptions)
                if (_selectedIds.contains(subscription.id)) subscription.id,
            ],
            homeExit: _homeExit,
            warpExitRegion: _warpExitRegion,
            onCarrierDegraded: () => carrierDegraded = true,
          );
      if (id != null && mounted) {
        if (carrierDegraded) {
          await dialogs.showAlert(
            message: TextSpan(
              text: currentAppLocalizations.warpCarrierDegraded,
            ),
          );
        }
        if (mounted) {
          Navigator.of(context).pop(id);
        }
      }
    } catch (e) {
      if (mounted) {
        await dialogs.showAlert(
          message: TextSpan(text: e is MessageException ? e.message : '$e'),
        );
      }
    } finally {
      if (mounted) {
        setState(() {
          _creating = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final subscriptions = [
      for (final profile in ref.watch(profilesProvider))
        if (profile.type != ProfileType.custom) profile,
    ];
    final canConfirm = _selectedIds.length >= 2 && !_creating;
    return Scaffold(
      title: appLocalizations.mergeSubscriptions,
      confirmationAction: canConfirm
          ? IconButtonData(
              glyph: AppGlyphs.check,
              onPressed: () => _handleConfirm(subscriptions),
              tooltip: appLocalizations.confirm,
            )
          : null,
      body: SectionsView(
        children: [
          generateSection(
            items: [
              FormRow(
                title: appLocalizations.name,
                trailing: FormRowTextField(
                  controller: _labelController,
                  hintText: appLocalizations.required,
                  textInputAction: TextInputAction.done,
                  inputFormatters: TextInputLimits.limit(TextInputLimits.name),
                ),
              ),
            ],
          ),
          generateSection(
            footer: appLocalizations.homeExitTip,
            items: [
              FormRow(
                title: appLocalizations.homeExit,
                onPressed: _creating
                    ? null
                    : () {
                        setState(() {
                          _homeExit = !_homeExit;
                        });
                      },
                trailing: Switch(
                  value: _homeExit,
                  onChanged: _creating
                      ? null
                      : (value) {
                          setState(() {
                            _homeExit = value;
                          });
                        },
                ),
              ),
              FormRow(
                title: appLocalizations.warpExitRegion,
                trailing: Text(
                  _warpExitRegion == null
                      ? appLocalizations.warpExitRegionAuto
                      : warpExitRegions[_warpExitRegion] ?? _warpExitRegion!,
                ),
                onPressed: _creating
                    ? null
                    : () async {
                        final options = <String?>[
                          null,
                          ...warpExitRegions.keys,
                        ];
                        final next =
                            options[(options.indexOf(_warpExitRegion) + 1) %
                                options.length];
                        setState(() {
                          _warpExitRegion = next;
                          _creating = true;
                        });
                        try {
                          final applied = await ref
                              .read(profilesActionProvider.notifier)
                              .applyWarpExitRegion(next);
                          if (applied && mounted) {
                            await dialogs.showAlert(
                              message: TextSpan(
                                text: appLocalizations.warpExitRegionApplied,
                              ),
                            );
                          }
                        } catch (e) {
                          if (mounted) {
                            await dialogs.showAlert(
                              message: TextSpan(
                                text: e is MessageException ? e.message : '$e',
                              ),
                            );
                          }
                        } finally {
                          if (mounted) {
                            setState(() {
                              _creating = false;
                            });
                          }
                        }
                      },
              ),
              FormRow(
                title: appLocalizations.domainRegionRoutes,
                trailing: FormRowTextField(
                  controller: _domainRoutesController,
                  hintText: appLocalizations.domainRegionRoutesHint,
                  textInputAction: TextInputAction.done,
                  onFieldSubmitted: (value) async {
                    await preferences.saveDomainRegionRoutes(value);
                    await ref
                        .read(profilesActionProvider.notifier)
                        .applyWarpExitRegion(_warpExitRegion);
                  },
                ),
              ),
              FormRow(
                title: appLocalizations.homeExitRefresh,
                onPressed: _creating || _refreshingHome
                    ? null
                    : () async {
                        setState(() {
                          _refreshingHome = true;
                        });
                        try {
                          await ref
                              .read(profilesActionProvider.notifier)
                              .refreshHomeExit(force: true);
                          if (mounted) {
                            await dialogs.showAlert(
                              message: TextSpan(
                                text: appLocalizations.homeExitRefreshed,
                              ),
                            );
                          }
                        } catch (e) {
                          if (mounted) {
                            await dialogs.showAlert(
                              message: TextSpan(
                                text: e is MessageException ? e.message : '$e',
                              ),
                            );
                          }
                        } finally {
                          if (mounted) {
                            setState(() {
                              _refreshingHome = false;
                            });
                          }
                        }
                      },
              ),
            ],
          ),
          generateSection(
            footer: appLocalizations.warpTeamTip,
            items: [
              FormRow(
                title: appLocalizations.warpTeamName,
                trailing: FormRowTextField(
                  controller: _teamController,
                  hintText: appLocalizations.required,
                  textInputAction: TextInputAction.next,
                ),
              ),
              FormRow(
                title: appLocalizations.warpTeamOpenLogin,
                onPressed: () {
                  final team = _teamController.text.trim();
                  if (team.isNotEmpty) {
                    launchUrl(
                      Uri.parse('https://$team.cloudflareaccess.com/warp'),
                    );
                  }
                },
              ),
              FormRow(
                title: appLocalizations.warpTeamCopyCommand,
                onPressed: () {
                  Clipboard.setData(
                    const ClipboardData(
                      text:
                          "copy(document.getElementById('redirect-button')"
                          ".getAttribute('onclick'))",
                    ),
                  );
                },
              ),
              FormRow(
                title: appLocalizations.warpTeamToken,
                trailing: FormRowTextField(
                  controller: _tokenController,
                  textInputAction: TextInputAction.done,
                ),
              ),
              FormRow(
                title: _enrolledTeam == null
                    ? appLocalizations.warpTeamEnroll
                    : '${appLocalizations.warpTeamEnrolled}: $_enrolledTeam',
                onPressed: _enrolling ? null : _handleEnroll,
              ),
              FormRow(
                title: appLocalizations.warpTeamImportOfficial,
                onPressed: _enrolling
                    ? null
                    : () async {
                        setState(() {
                          _enrolling = true;
                        });
                        try {
                          await ref
                              .read(profilesActionProvider.notifier)
                              .importOfficialWarpTeam(
                                team: _teamController.text,
                              );
                          final team = await preferences.getWarpTeamName();
                          if (mounted) {
                            setState(() {
                              _enrolledTeam = team;
                            });
                          }
                        } catch (e) {
                          if (mounted) {
                            await dialogs.showAlert(
                              message: TextSpan(
                                text: e is MessageException ? e.message : '$e',
                              ),
                            );
                          }
                        } finally {
                          if (mounted) {
                            setState(() {
                              _enrolling = false;
                            });
                          }
                        }
                      },
              ),
              if (_enrolledTeam != null)
                FormRow(
                  title: appLocalizations.warpTeamClear,
                  onPressed: _enrolling ? null : _handleClearTeam,
                ),
            ],
          ),
          generateSection(
            footer: appLocalizations.mergeSubscriptionsTip,
            items: [
              for (final subscription in subscriptions)
                DecorationListItem(
                  title: Text(subscription.realLabel),
                  subtitle: Text(
                    subscription.type == ProfileType.url
                        ? appLocalizations.remote
                        : appLocalizations.local,
                  ),
                  isSelected: _selectedIds.contains(subscription.id),
                  trailing: _selectedIds.contains(subscription.id)
                      ? const SelectionCheck()
                      : null,
                  onPressed: () => _handleToggle(subscription.id),
                ),
            ],
          ),
        ],
      ),
    );
  }
}
