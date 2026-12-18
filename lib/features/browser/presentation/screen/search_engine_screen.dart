import 'package:flutter/material.dart';
import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:mechanix_browser/core/utils/app_theme.dart';
import 'package:mechanix_browser/features/browser/bloc/search_engine/search_engine_cubit.dart';
import 'package:mechanix_browser/features/browser/data/search/search_engine.dart';
import 'package:mechanix_browser/l10n/app_localizations.dart';

/// Lets the user choose the default search engine.
class SearchEngineScreen extends StatelessWidget {
  const SearchEngineScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final colors = Theme.of(context).extension<AppColorsExtension>()!;
    final cubit = context.watch<SearchEngineCubit>();

    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back_ios_new),
          onPressed: () => Navigator.pop(context),
        ),
        title: Text(l10n.searchEngine),
      ),
      body: ListView(
        children: [
          for (final engine in SearchEngine.all)
            ListTile(
              leading: Image.asset(engine.iconAsset, width: 24, height: 24),
              title: Text(engine.name),
              trailing: engine == cubit.state
                  ? Icon(Icons.check, color: colors.accentActive)
                  : null,
              selected: engine == cubit.state,
              onTap: () => cubit.select(engine),
            ),
        ],
      ),
    );
  }
}
