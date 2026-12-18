import 'dart:convert';
import 'dart:io';

import 'package:mechanix_browser/core/utils/app_logger.dart';
import 'package:mechanix_browser/core/utils/constants.dart';
import 'package:mechanix_browser/core/utils/important_file_writer.dart';
import 'package:path/path.dart' as p;

/// User settings, kept as JSON in `<profileDir>/Preferences` like Chromium's
/// file of the same name. Changes are written in batches by an
/// [ImportantFileWriter]; call [flush] before exit.
class Preferences {
  Preferences._(this._writer, this._values);

  final ImportantFileWriter _writer;
  final Map<String, Object?> _values;

  /// Reads [file]. A missing or unreadable file gives the defaults, as in
  /// Chromium, so a damaged file never blocks startup.
  static Future<Preferences> load(File file) async {
    var values = <String, Object?>{};
    try {
      if (await file.exists()) {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded is Map<String, Object?>) values = decoded;
      }
    } catch (e, stackTrace) {
      AppLogger.e(
        'Ignoring unreadable ${file.path}',
        error: e,
        stack: stackTrace,
      );
    }
    return Preferences._(ImportantFileWriter(file), values);
  }

  /// The Preferences file under [homeDir] (default `$HOME`).
  static File fileIn({String? homeDir}) {
    final home = homeDir ?? Platform.environment['HOME'];
    if (home == null || home.isEmpty) {
      throw StateError('HOME environment variable is not set');
    }
    return File(
      p.join(home, AppConstants.profileDir, AppConstants.preferencesFileName),
    );
  }

  String? getString(String key) {
    final value = _values[key];
    return value is String ? value : null;
  }

  void setString(String key, String value) {
    if (_values[key] == value) return;
    _values[key] = value;
    _writer.scheduleWrite(() => jsonEncode(_values));
  }

  /// Waits until pending changes are on disk.
  Future<void> flush() => _writer.flush();
}
