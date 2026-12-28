import 'package:fl_clash/common/common.dart';
import 'package:fl_clash/enum/enum.dart';
import 'package:fl_clash/features/form/form.dart';
import 'package:fl_clash/models/models.dart';
import 'package:fl_clash/providers/providers.dart';
import 'package:fl_clash/ui/icons/icons.dart';
import 'package:fl_clash/widgets/widgets.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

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
  var _creating = false;
  late final TextEditingController _labelController;

  @override
  void initState() {
    super.initState();
    _labelController = TextEditingController(
      text: currentAppLocalizations.mergeSubscriptions,
    );
  }

  @override
  void dispose() {
    _labelController.dispose();
    super.dispose();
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
