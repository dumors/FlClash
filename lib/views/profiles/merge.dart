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
        );
    if (id != null && mounted) {
      Navigator.of(context).pop(id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final appLocalizations = context.appLocalizations;
    final subscriptions = [
      for (final profile in ref.watch(profilesProvider))
        if (profile.type != ProfileType.custom) profile,
    ];
    final canConfirm = _selectedIds.length >= 2;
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
