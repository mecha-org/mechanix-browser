import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:mechanix_browser/core/services/preferences.dart';
import 'package:mechanix_browser/features/browser/data/search/search_engine.dart';

/// The default search engine, saved in [Preferences] when given.
class SearchEngineCubit extends Cubit<SearchEngine> {
  SearchEngineCubit([this._preferences])
    : super(SearchEngine.byId(_preferences?.getString(prefKey)));

  /// Chromium's preference name.
  static const prefKey = 'default_search_provider';

  final Preferences? _preferences;

  void select(SearchEngine engine) {
    if (engine == state) return;
    emit(engine);
    _preferences?.setString(prefKey, engine.id);
  }
}
