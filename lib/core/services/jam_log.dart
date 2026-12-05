import 'dart:io';

import 'app_storage_paths.dart';
import 'persistent_log.dart';

/// The log of the Jam Lab test screen: `jam_lab.log` in the app data folder.
/// It is separate from kerlyss.log on purpose: a stress test writes a line every few seconds,
/// and that must not push the normal log out of its size limit.
/// "Report a Problem" adds the end of this file to the report.
class JamLog {
  JamLog._();

  static const String fileName = 'jam_lab.log';

  static final PersistentLogFile _file = PersistentLogFile(
    directory: AppStoragePaths.appRootDirectory,
    fileName: fileName,
  );

  /// One line, with time. Personal data is removed by [PersistentLogFile].
  static void write(String text) {
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    _file.write('JAM', text);
  }

  /// The newest [count] lines of the file (empty when there is none).
  static Future<List<String>> tail(int count) async {
    try {
      final dir = await AppStoragePaths.appRootDirectory();
      return PersistentLogFile.tailOf(File('${dir.path}${Platform.pathSeparator}$fileName'), count);
    } catch (_) {
      return const <String>[];
    }
  }
}
