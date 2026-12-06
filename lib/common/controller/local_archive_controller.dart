import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive_async/archive_async.dart';
import 'package:eros_fe/common/global.dart';
import 'package:eros_fe/route/navigator_util.dart';
import 'package:eros_fe/store/archive_async.dart';
import 'package:eros_fe/utils/archive_entry_utils.dart';
import 'package:eros_fe/utils/logger.dart';
import 'package:eros_fe/utils/toast.dart';
import 'package:file_picker/file_picker.dart';
import 'package:get/get.dart';
import 'package:path/path.dart' as p;

/// One `.zip` / `.cbz` file that the user can open from the download page.
class LocalArchiveRecord {
  const LocalArchiveRecord({
    required this.path,
    required this.title,
    this.pageCount = 0,
  });

  /// Absolute path of the archive on disk.
  final String path;

  /// Display name (file name without directory).
  final String title;

  /// Number of image pages, 0 until the archive has been opened once.
  final int pageCount;

  LocalArchiveRecord copyWith({int? pageCount}) => LocalArchiveRecord(
    path: path,
    title: title,
    pageCount: pageCount ?? this.pageCount,
  );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'path': path,
    'title': title,
    'pageCount': pageCount,
  };

  static LocalArchiveRecord? fromJson(Object? json) {
    if (json is! Map) {
      return null;
    }
    final Object? rawPath = json['path'];
    if (rawPath is! String || rawPath.isEmpty) {
      return null;
    }
    return LocalArchiveRecord(
      path: rawPath,
      title: json['title'] is String
          ? json['title'] as String
          : p.basename(rawPath),
      pageCount: json['pageCount'] is num
          ? (json['pageCount'] as num).toInt()
          : 0,
    );
  }
}

/// Backs the "local" tab of the download page: it remembers which archive files
/// the user opened, can scan a directory for archives, and hands a filtered page
/// list to the existing reader.
///
/// The reader already knows how to display pages that live inside a zip (that is
/// how downloaded archives are read), so this controller only supplies the entry
/// list plus a stable id per file and does not touch reader internals.
class LocalArchiveController extends GetxController {
  static const String _recentsKey = 'local_archive_recents_v1';
  static const String _scanDirsKey = 'local_archive_scan_dirs_v1';
  static const int _maxRecents = 200;
  static const int _maxScanDepth = 3;

  static const Set<String> _archiveExtensions = <String>{'.zip', '.cbz'};

  /// Archives the user opened or that were discovered by scanning, newest first.
  final RxList<LocalArchiveRecord> archives = <LocalArchiveRecord>[].obs;

  /// Directories that are scanned for archives.
  final RxList<String> scanDirs = <String>[].obs;

  /// True while an archive is being opened (guards against double taps).
  final RxBool opening = false.obs;

  /// True while a directory scan is running.
  final RxBool scanning = false.obs;

  @override
  void onInit() {
    super.onInit();
    _restore();

    /// Re-scan remembered directories in the background once the controller is
    /// first used, so archives added to a scanned folder show up without the
    /// user having to re-add the directory. Silent: an empty scan is normal.
    if (scanDirs.isNotEmpty) {
      Future<void>.microtask(() => rescan(silent: true));
    }
  }

  // ---------------------------------------------------------------------------
  // Persistence
  // ---------------------------------------------------------------------------

  void _restore() {
    try {
      final String? rawRecents = hiveHelper.getString(_recentsKey);
      if (rawRecents != null && rawRecents.isNotEmpty) {
        final Object? decoded = jsonDecode(rawRecents);
        if (decoded is List) {
          final List<LocalArchiveRecord> restored = <LocalArchiveRecord>[];
          for (final Object? item in decoded) {
            final LocalArchiveRecord? record = LocalArchiveRecord.fromJson(item);
            if (record != null) {
              restored.add(record);
            }
          }
          archives.assignAll(restored);
        }
      }

      final String? rawDirs = hiveHelper.getString(_scanDirsKey);
      if (rawDirs != null && rawDirs.isNotEmpty) {
        final Object? decoded = jsonDecode(rawDirs);
        if (decoded is List) {
          scanDirs.assignAll(
            decoded.whereType<String>().where((String d) => d.isNotEmpty),
          );
        }
      }
    } catch (e, s) {
      logger.e('restore local archives failed', error: e, stackTrace: s);
    }
  }

  Future<void> _persist() async {
    try {
      await hiveHelper.setString(
        _recentsKey,
        jsonEncode(
          archives.map((LocalArchiveRecord r) => r.toJson()).toList(),
        ),
      );
      await hiveHelper.setString(_scanDirsKey, jsonEncode(scanDirs.toList()));
    } catch (e, s) {
      logger.e('persist local archives failed', error: e, stackTrace: s);
    }
  }

  // ---------------------------------------------------------------------------
  // Actions
  // ---------------------------------------------------------------------------

  /// Lets the user pick a single archive and opens it immediately.
  Future<void> pickAndOpen() async {
    if (opening.value) {
      return;
    }
    try {
      final FilePickerResult? result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: const <String>['zip', 'cbz'],
      );
      final String? picked = result?.files.single.path;
      if (picked == null || picked.isEmpty) {
        return;
      }
      await openArchive(picked);
    } catch (e, s) {
      logger.e('pick local archive failed', error: e, stackTrace: s);
      showToast('无法打开文件选择器');
    }
  }

  /// Asks for a directory and scans it for archives.
  Future<void> addScanDirectory() async {
    try {
      final String? picked = await FilePicker.platform.getDirectoryPath();
      if (picked == null || picked.isEmpty) {
        return;
      }

      // On Android the SAF picker returns a content:// tree URI, which cannot be
      // listed as a Directory. Map it back to shared storage first.
      final String? dir = safUriToFilePath(picked);
      if (dir == null) {
        showToast('无法访问该目录（可能不是本地存储）');
        return;
      }

      if (!scanDirs.contains(dir)) {
        scanDirs.add(dir);
        await _persist();
      }
      await rescan();
    } catch (e, s) {
      logger.e('add scan directory failed', error: e, stackTrace: s);
      showToast('无法选择目录');
    }
  }

  Future<void> removeScanDirectory(String dir) async {
    scanDirs.remove(dir);
    await _persist();
  }

  /// Lists archives under [scanDirs] and merges them into [archives].
  ///
  /// [silent] suppresses toasts, used by the automatic scan that runs when the
  /// tab is first opened: finding nothing there is expected, not an error.
  Future<void> rescan({bool silent = false}) async {
    if (scanning.value) {
      return;
    }
    if (scanDirs.isEmpty) {
      if (!silent) {
        showToast('请先添加扫描目录');
      }
      return;
    }

    scanning.value = true;
    try {
      final List<LocalArchiveRecord> found = <LocalArchiveRecord>[];
      for (final String stored in scanDirs.toList()) {
        final String? dir = safUriToFilePath(stored);
        if (dir == null) {
          logger.w('unsupported scan dir: $stored');
          continue;
        }
        final Directory root = Directory(dir);
        if (!await root.exists()) {
          logger.w('scan dir missing: $dir');
          continue;
        }
        await _collectArchives(root, found, 0);
      }

      if (found.isEmpty) {
        if (!silent) {
          showToast('所选目录内没有找到 zip / cbz');
        }
      } else {
        _merge(found);
        await _persist();
        if (!silent) {
          showToast('找到 ${found.length} 个压缩包');
        }
      }
    } catch (e, s) {
      logger.e('scan local archives failed', error: e, stackTrace: s);
      if (!silent) {
        showToast('扫描目录失败');
      }
    } finally {
      scanning.value = false;
    }
  }

  Future<void> _collectArchives(
    Directory dir,
    List<LocalArchiveRecord> out,
    int depth,
  ) async {
    if (depth > _maxScanDepth) {
      return;
    }
    try {
      await for (final FileSystemEntity entity in dir.list(followLinks: false)) {
        if (entity is Directory) {
          await _collectArchives(entity, out, depth + 1);
        } else if (entity is File) {
          final String lower = entity.path.toLowerCase();
          if (_archiveExtensions.any(lower.endsWith)) {
            out.add(
              LocalArchiveRecord(
                path: entity.path,
                title: p.basename(entity.path),
              ),
            );
          }
        }
      }
    } on FileSystemException catch (e) {
      logger.w('skip unreadable directory $dir', error: e);
    }
  }

  /// Adds [incoming] entries, keeping existing ones (and their known page
  /// counts) when a path is already present.
  void _merge(List<LocalArchiveRecord> incoming) {
    final Map<String, LocalArchiveRecord> byPath = <String, LocalArchiveRecord>{
      for (final LocalArchiveRecord r in archives) r.path: r,
    };
    for (final LocalArchiveRecord r in incoming) {
      byPath[r.path] ??= r;
    }
    final List<LocalArchiveRecord> merged = byPath.values.toList()
      ..sort(
        (LocalArchiveRecord a, LocalArchiveRecord b) =>
            naturalCompareEntryNames(a.title, b.title),
      );
    archives.assignAll(merged.take(_maxRecents));
  }

  Future<void> removeArchive(LocalArchiveRecord record) async {
    archives.removeWhere((LocalArchiveRecord r) => r.path == record.path);
    await _persist();
  }

  // ---------------------------------------------------------------------------
  // Covers
  // ---------------------------------------------------------------------------

  static const String _coverDirName = 'local_archive_covers';

  /// One in-flight/completed cover extraction per archive path.
  final Map<String, Future<String?>> _coverFutures = {};

  /// Returns a temp file containing the archive's first page, used as its cover.
  ///
  /// Extraction is lazy (rows only ask when they are built) and memoised both in
  /// memory and on disk, so scrolling a long scanned list never decompresses the
  /// same cover twice.
  Future<String?> coverFor(String archivePath) {
    return _coverFutures.putIfAbsent(
      archivePath,
      () => _extractCover(archivePath),
    );
  }

  Future<String?> _extractCover(String archivePath) async {
    final String filePath = safUriToFilePath(archivePath) ?? archivePath;
    try {
      final File archive = File(filePath);
      if (!await archive.exists()) {
        return null;
      }
      final int archiveSize = await archive.length();
      final String gid = localArchiveGid(filePath);
      final String outDir = p.join(Global.tempPath, _coverDirName);

      /// Reuse a previously extracted cover. The file name carries the archive
      /// size so replacing an archive invalidates its old cover.
      for (final String candidateExt in _coverExtensions) {
        final File cached = File(
          p.join(outDir, '${gid}_$archiveSize.$candidateExt'),
        );
        if (await cached.exists()) {
          return cached.path;
        }
      }

      final ({AsyncArchive asyncArchive, AsyncInputStream asyncInputStream})
      opened = await readAsyncArchive(filePath);
      try {
        final List<AsyncArchiveFile> pages = filterArchiveImageEntries(
          opened.asyncArchive.files,
        );
        if (pages.isEmpty) {
          return null;
        }

        final AsyncArchiveFile first = pages.first;
        final Object? content = await first.getContent();
        if (content is! Uint8List) {
          return null;
        }

        String ext = p.extension(first.name).toLowerCase().replaceFirst('.', '');
        if (ext.isEmpty) {
          ext = 'jpg';
        }

        final File outFile = File(
          p.join(outDir, '${gid}_$archiveSize.$ext'),
        );
        await outFile.create(recursive: true);
        await outFile.writeAsBytes(content, flush: true);
        return outFile.path;
      } finally {
        try {
          await opened.asyncInputStream.close();
        } catch (_) {}
      }
    } catch (e, s) {
      logger.w('extract cover failed: $archivePath', error: e, stackTrace: s);
      return null;
    }
  }

  static const List<String> _coverExtensions = <String>[
    'jpg',
    'jpeg',
    'png',
    'webp',
    'gif',
    'bmp',
    'avif',
  ];

  /// Opens [record] in the reader.
  ///
  /// The reader records its own progress keyed by the synthetic gid derived from
  /// the path, so no progress bookkeeping is needed here.
  Future<void> open(LocalArchiveRecord record) => openArchive(record.path);

  /// Opens the archive at [archivePath].
  Future<void> openArchive(String archivePath) async {
    if (opening.value) {
      return;
    }

    // Picked files can arrive as a content:// URI on Android; the archive reader
    // needs a real file path.
    final String filePath = safUriToFilePath(archivePath) ?? archivePath;

    opening.value = true;

    ({AsyncArchive asyncArchive, AsyncInputStream asyncInputStream})? opened;
    try {
      final File file = File(filePath);
      if (!await file.exists()) {
        showToast('文件已不存在，已从列表移除');
        archives.removeWhere((LocalArchiveRecord r) => r.path == archivePath);
        await _persist();
        return;
      }

      opened = await readAsyncArchive(filePath);
      final List<AsyncArchiveFile> pages = filterArchiveImageEntries(
        opened.asyncArchive.files,
      );

      if (pages.isEmpty) {
        showToast('压缩包内没有可显示的图片');
        return;
      }

      // Remember the archive (and its real page count) before opening, so the
      // list is already correct if the app is killed while reading.
      final LocalArchiveRecord record = LocalArchiveRecord(
        path: filePath,
        title: p.basename(filePath),
        pageCount: pages.length,
      );
      archives.removeWhere(
        (LocalArchiveRecord r) => r.path == archivePath || r.path == filePath,
      );
      archives.insert(0, record);
      if (archives.length > _maxRecents) {
        archives.removeRange(_maxRecents, archives.length);
      }
      await _persist();

      await NavigatorUtil.goGalleryViewPageLocalArchive(
        0,
        pages,
        localArchiveGid(filePath),
        sourcePath: filePath,
      );
    } catch (e, s) {
      logger.e(
        'open local archive failed: $archivePath',
        error: e,
        stackTrace: s,
      );
      showToast('无法读取该压缩包');
    } finally {
      // The reader has been closed by now, so the file handle can be released.
      // Pages are already materialised in the reader's temp directory.
      final ({AsyncArchive asyncArchive, AsyncInputStream asyncInputStream})?
      handle = opened;
      if (handle != null) {
        try {
          await handle.asyncInputStream.close();
        } catch (_) {}
      }
      opening.value = false;
    }
  }
}
