import 'dart:async';
import 'dart:io';

import 'package:eros_fe/common/global.dart';
import 'package:eros_fe/utils/logger.dart';
import 'package:path/path.dart' as p;

/// Bounds the decompressed-page cache that the archive reader writes to disk.
///
/// Reading a zip extracts each page to `tempPath/archive_<gid>/`, and those files
/// are never deleted by the reader itself — after reading a whole 150 GB library
/// they would fill the device. Only the most recently used books keep their
/// extracted pages; older ones are dropped and re-extracted if opened again.
class ArchivePageCache {
  ArchivePageCache._();

  /// How many books keep their extracted pages at the same time.
  static const int _maxCachedBooks = 8;

  /// Directory-name prefix the reader uses for one book.
  static const String _dirPrefix = 'archive_';

  /// Only scan the temp directory every N page writes: the scan lists and stats
  /// entries, which is too costly to run per page.
  static const int _writesPerCheck = 25;

  static int _writesSinceCheck = 0;

  /// Called by the reader after it materialises a page for [gid].
  static void notePageWritten(String? gid) {
    _writesSinceCheck++;
    if (_writesSinceCheck < _writesPerCheck) {
      return;
    }
    _writesSinceCheck = 0;
    unawaited(trim(keepGid: gid));
  }

  /// Deletes the extracted pages of books beyond the most recent
  /// [_maxCachedBooks], never touching [keepGid] (the book being read).
  static Future<void> trim({String? keepGid}) async {
    try {
      final Directory root = Directory(Global.tempPath);
      if (!await root.exists()) {
        return;
      }

      final List<Directory> books = <Directory>[];
      await for (final FileSystemEntity entity in root.list()) {
        if (entity is Directory &&
            p.basename(entity.path).startsWith(_dirPrefix)) {
          books.add(entity);
        }
      }
      if (books.length <= _maxCachedBooks) {
        return;
      }

      final List<({Directory dir, DateTime modified})> ranked =
          <({Directory dir, DateTime modified})>[];
      for (final Directory dir in books) {
        try {
          ranked.add((dir: dir, modified: (await dir.stat()).modified));
        } catch (_) {
          // Directory vanished meanwhile; ignore.
        }
      }
      ranked.sort(
        (a, b) => b.modified.compareTo(a.modified),
      );

      final String keepName = keepGid == null ? '' : '$_dirPrefix$keepGid';
      for (final ({Directory dir, DateTime modified}) entry
          in ranked.skip(_maxCachedBooks)) {
        final String name = p.basename(entry.dir.path);
        if (name == keepName) {
          continue;
        }
        try {
          await entry.dir.delete(recursive: true);
          logger.i('archive page cache trimmed: $name');
        } catch (e) {
          logger.w('archive page cache trim failed for $name', error: e);
        }
      }
    } catch (e, s) {
      logger.w('archive page cache trim failed', error: e, stackTrace: s);
    }
  }
}
