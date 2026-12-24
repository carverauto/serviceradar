import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:serviceradar_mobile/app/providers.dart';
import 'package:serviceradar_mobile/core/core.dart';
import 'package:serviceradar_mobile/theme/shift_theme.dart';
import 'package:serviceradar_mobile/widgets/shift_chrome.dart';
import 'package:serviceradar_mobile/widgets/shift_rows.dart';
import 'package:serviceradar_mobile/widgets/shift_states.dart';

/// Manage multiple saved ServiceRadar installations: switch active server,
/// add a new server, or remove an installation (wiping local tokens & cache).
class InstallationsScreen extends ConsumerWidget {
  const InstallationsScreen({super.key, this.onAddServer, this.onSelected});

  final VoidCallback? onAddServer;
  final ValueChanged<InstallationRecord>? onSelected;

  Future<void> _confirmRemove(
    BuildContext context,
    WidgetRef ref,
    InstallationRecord record,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Remove ${record.displayName}?'),
        content: const Text(
          'This removes the server from this device and deletes its saved tokens, cache, and saved queries.',
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('Remove'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    final installations = ref.read(installationsProvider.notifier);
    await ref.read(authTokenResolverProvider).signOut(record);
    await installations.remove(record.id);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final palette = ShiftPalette.of(context);
    final asyncState = ref.watch(installationsProvider);

    return Scaffold(
      backgroundColor: palette.colors.canvas,
      body: Column(
        children: <Widget>[
          SafeArea(
            bottom: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(
                ShiftSpacing.side,
                ShiftSpacing.small,
                ShiftSpacing.side,
                ShiftSpacing.small,
              ),
              child: Row(
                children: <Widget>[
                  ShiftCircleButton(
                    icon: Icons.chevron_left_rounded,
                    tooltip: 'Back',
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                  const SizedBox(width: ShiftSpacing.medium),
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text(
                        'Installations',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: ShiftTypography.narrow.pageTitle.toTextStyle(
                          color: palette.colors.ink,
                          platform: palette.platform,
                        ),
                      ),
                    ),
                  ),
                  if (onAddServer != null) ...<Widget>[
                    const SizedBox(width: ShiftSpacing.small),
                    ShiftCircleButton(
                      icon: Icons.add_rounded,
                      tooltip: 'Add server',
                      onPressed: onAddServer,
                    ),
                  ],
                ],
              ),
            ),
          ),
          Expanded(
            child: asyncState.when(
              loading: () => ListView(
                padding: const EdgeInsets.all(ShiftSpacing.side),
                children: <Widget>[
                  ShiftSkeleton.block(height: 64),
                  const SizedBox(height: ShiftSpacing.small),
                  ShiftSkeleton.block(height: 64),
                ],
              ),
              error: (_, _) => ShiftErrorView(
                message: 'Could not load saved servers.',
                onRetry: () =>
                    ref.read(installationsProvider.notifier).reload(),
              ),
              data: (state) {
                if (state.installations.isEmpty) {
                  return ShiftEmptyView(
                    icon: Icons.dns_outlined,
                    title: 'No servers added',
                    message: 'Add a ServiceRadar server to sign in.',
                    actionLabel: onAddServer != null ? 'Add server' : null,
                    onAction: onAddServer,
                  );
                }

                return ListView(
                  children: <Widget>[
                    for (final record in state.installations) ...<Widget>[
                      ShiftRow(
                        title: record.displayName,
                        subtitle: record.serverAddress,
                        leading: Icon(
                          record.id == state.activeId
                              ? Icons.check_circle_rounded
                              : Icons.radio_button_unchecked_rounded,
                          color: record.id == state.activeId
                              ? palette.colors.brand
                              : palette.colors.muted,
                        ),
                        value: record.id == state.activeId ? 'Active' : null,
                        onTap: () async {
                          await ref
                              .read(installationsProvider.notifier)
                              .select(record.id);
                          if (!context.mounted) return;
                          onSelected?.call(record);
                        },
                        trailing: ShiftTrailing.none,
                      ),
                      Padding(
                        padding: const EdgeInsets.only(
                          left: ShiftSpacing.side,
                          right: ShiftSpacing.side,
                          bottom: ShiftSpacing.small,
                        ),
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: TextButton.icon(
                            key: ValueKey<String>(
                              'remove_installation_${record.id}',
                            ),
                            onPressed: () =>
                                _confirmRemove(context, ref, record),
                            icon: const Icon(
                              Icons.delete_outline_rounded,
                              size: 18,
                            ),
                            label: const Text('Remove'),
                          ),
                        ),
                      ),
                      const ShiftHairlineDivider(),
                    ],
                    if (onAddServer != null)
                      Padding(
                        padding: const EdgeInsets.all(ShiftSpacing.side),
                        child: OutlinedButton.icon(
                          onPressed: onAddServer,
                          icon: const Icon(Icons.add_rounded),
                          label: const Text('Add server'),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
