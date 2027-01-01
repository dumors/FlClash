import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/features/form/form.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Region exit settings for an already-merged profile. The domain
/// list is the user's own: built-ins only seed it, every row can be
/// added, edited or deleted after merging, and applying rewrites the
/// merged profile in place.
class RegionExitView extends ConsumerStatefulWidget {
  final int profileId;

  const RegionExitView({super.key, required this.profileId});

  @override
  ConsumerState<RegionExitView> createState() => _RegionExitViewState();
}

class _RouteRow {
  final TextEditingController domain;
  String region;

  _RouteRow(String domain, this.region)
    : domain = TextEditingController(text: domain);
}

class _RegionExitViewState extends ConsumerState<RegionExitView> {
  String? _region;
  var _applying = false;
  final _rows = <_RouteRow>[];
  var _summary = const <String>[];

  @override
  void initState() {
    super.initState();
    preferences.getWarpExitRegion().then((region) {
      if (mounted) {
        setState(() {
          _region = region;
        });
      }
    });
    preferences.getRegionExitSummary().then((summary) {
      if (mounted) {
        setState(() {
          _summary = summary;
        });
      }
    });
    preferences.getDomainRegionRoutes().then((stored) {
      if (mounted) {
        setState(() {
          _rows.addAll([
            for (final entry in effectiveDomainRegionRoutes(stored).entries)
              _RouteRow(entry.key, entry.value),
          ]);
        });
      }
    });
  }

  @override
  void dispose() {
    for (final row in _rows) {
      row.domain.dispose();
    }
    super.dispose();
  }

  String get _routesText => [
    for (final row in _rows)
      if (row.domain.text.trim().contains('.'))
        '${row.domain.text.trim().toLowerCase()}=${row.region}',
  ].join('\n');

  Future<void> _apply(String? region) async {
    if (_applying) {
      return;
    }
    setState(() {
      _region = region;
      _applying = true;
    });
    try {
      await preferences.saveDomainRegionRoutes(_routesText);
      ref.read(currentProfileIdProvider.notifier).value = widget.profileId;
      final applied = await ref
          .read(profilesActionProvider.notifier)
          .applyWarpExitRegion(region);
      if (mounted) {
        final summary = ref
            .read(profilesActionProvider.notifier)
            .lastRegionExitSummary;
        setState(() {
          _summary = summary;
        });
        await dialogs.showAlert(
          message: TextSpan(
            text: applied
                ? [
                    context.appLocalizations.warpExitRegionApplied,
                    ...summary,
                  ].join('\n')
                : context.appLocalizations.regionExitNeedMerged,
          ),
        );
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
          _applying = false;
        });
      }
    }
  }

  void _cycleRegion(_RouteRow row) {
    final keys = warpExitRegions.keys.toList();
    setState(() {
      row.region = keys[(keys.indexOf(row.region) + 1) % keys.length];
    });
  }

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    return Scaffold(
      title: appLocalizations.regionExit,
      body: SectionsView(
        children: [
          generateSection(
            title: appLocalizations.warpExitRegion,
            footer: appLocalizations.regionExitTip,
            items: [
              for (final option in <String?>[null, ...warpExitRegions.keys])
                FormRow(
                  title: option == null
                      ? appLocalizations.warpExitRegionAuto
                      : warpExitRegions[option]!,
                  trailing: _region == option
                      ? const SelectionBadge(size: 24)
                      : null,
                  onPressed: _applying ? null : () => _apply(option),
                ),
            ],
          ),
          if (_summary.isNotEmpty)
            generateSection(
              title: '当前出口',
              items: [for (final line in _summary) FormRow(title: line)],
            ),
          generateSection(
            title: appLocalizations.domainRegionRoutes,
            footer: appLocalizations.regionExitRoutesTip,
            items: [
              for (final row in _rows)
                FormRow(
                  title: warpExitRegions[row.region] ?? row.region,
                  onPressed: () => _cycleRegion(row),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 8,
                    children: [
                      SizedBox(
                        width: 160,
                        child: FormRowTextField(
                          controller: row.domain,
                          hintText: 'example.com',
                          textInputAction: TextInputAction.done,
                          onFieldSubmitted: (_) => _apply(_region),
                        ),
                      ),
                      IconButton(
                        icon: const GlyphIcon(AppGlyphs.delete),
                        onPressed: () {
                          setState(() {
                            _rows.remove(row);
                          });
                          row.domain.dispose();
                        },
                      ),
                    ],
                  ),
                ),
              FormRow(
                title: appLocalizations.regionExitAddDomain,
                onPressed: () {
                  setState(() {
                    _rows.add(_RouteRow('', 'SG'));
                  });
                },
              ),
              FormRow(
                title: appLocalizations.regionExitApply,
                onPressed: _applying ? null : () => _apply(_region),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
