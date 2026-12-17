import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:mechanix_browser/core/utils/app_theme.dart';
import 'package:mechanix_browser/features/browser/bloc/browser_bloc.dart';
import 'package:mechanix_browser/l10n/app_localizations.dart';

/// Offers to open an `intent:` link in the installed app that handles it,
/// above the bottom bar of the tab that asked.
class AppPromptOverlay extends StatelessWidget {
  const AppPromptOverlay({super.key});

  static const double _bottomBarHeight = 72.0;

  @override
  Widget build(BuildContext context) {
    final state = context.watch<BrowserBloc>().state;
    final prompt = state.appPrompt;
    if (prompt == null || prompt.tabId != state.activeTab?.id) {
      return const SizedBox.shrink();
    }

    final bottomInset = MediaQuery.of(context).viewInsets.bottom;
    return AnimatedPositioned(
      duration: const Duration(milliseconds: 250),
      curve: Curves.easeInOut,
      left: 16,
      right: 16,
      bottom:
          bottomInset + (state.isBottomBarVisible ? _bottomBarHeight : 0) + 12,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: _AppPromptCard(key: ValueKey(prompt), prompt: prompt),
        ),
      ),
    );
  }
}

class _AppPromptCard extends StatelessWidget {
  final AppPrompt prompt;

  const _AppPromptCard({super.key, required this.prompt});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.extension<AppColorsExtension>()!;
    final l10n = AppLocalizations.of(context)!;
    final bloc = context.read<BrowserBloc>();

    return Material(
      elevation: 8,
      borderRadius: BorderRadius.circular(16),
      color: colors.panelBackground,
      child: Container(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: colors.panelBorder, width: 1),
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.appPromptTitle(prompt.app.name),
              style: theme.textTheme.titleMedium?.copyWith(
                color: colors.searchBarText,
                fontWeight: FontWeight.w600,
              ),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      minimumSize: const Size.fromHeight(48),
                    ),
                    onPressed: () =>
                        bloc.add(const BrowserAppPromptDecided(openApp: false)),
                    child: Text(l10n.appPromptContinueInBrowser),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    style: FilledButton.styleFrom(
                      minimumSize: const Size.fromHeight(48),
                    ),
                    onPressed: () =>
                        bloc.add(const BrowserAppPromptDecided(openApp: true)),
                    child: Text(l10n.appPromptOpenApp),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
