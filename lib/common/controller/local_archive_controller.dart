import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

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
    this.group = '',
  });

  /// Absolute path of the archive on disk.
  final String path;

  /// Display name (file name without directory).
  final String title;

  /// Number of image pages, 0 until the archive has been opened once.
  final int pageCount;

  /// First-level folder this archive lives in, relative to the scan root.
  ///
  /// Empty when the archive sits directly in the scanned directory. Used by the
  /// local tab's folder filter so magazines and doujinshi kept in separate
  /// subfolders can be browsed apart.
  final String group;

  LocalArchiveRecord copyWith({int? pageCount, String? group}) =>
      LocalArchiveRecord(
        path: path,
        title: title,
        pageCount: pageCount ?? this.pageCount,
        group: group ?? this.group,
      );

  Map<String, dynamic> toJson() => <String, dynamic>{
    'path': path,
    'title': title,
    'pageCount': pageCount,
    'group': group,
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
      group: json['group'] is String ? json['group'] as String : '',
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
  static const String _selectedGroupKey = 'local_archive_selected_group_v1';
  static const String _lastScanKey = 'local_archive_last_scan_v2';

  /// Minimum gap between automatic re-scans of remembered directories.
  static const int _autoRescanIntervalMs = 10 * 60 * 1000;

  int _lastScanMillis = 0;
  /// Upper bound on how many archive records are kept.
  ///
  /// This list is no longer just "recently opened files" — a scan can index a
  /// whole library, so the cap has to be far above typical library sizes.
  /// Truncating it silently dropped every archive sorting after the first N,
  /// which made whole magazines disappear from the folder filters.
  static const int _maxRecents = 5000;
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

  /// Selected first-level folder filter; empty means "all local comics".
  final RxString selectedGroup = ''.obs;

  /// Bumped whenever [archives] changes, so derived views can be memoised.
  int _dataVersion = 0;
  int _groupsVersion = -1;
  List<String> _groupsCache = const <String>[];

  void _markArchivesChanged() {
    _dataVersion++;
  }

  /// First-level folders that currently contain at least one archive, sorted.
  ///
  /// Memoised because the list is read during every build of the filter row; with
  /// hundreds of archives re-sorting on each frame is wasted work.
  List<String> get groups {
    if (_groupsVersion == _dataVersion) {
      return _groupsCache;
    }
    final Set<String> unique = <String>{
      for (final LocalArchiveRecord record in archives)
        if (record.group.isNotEmpty) record.group,
    };
    _groupsCache = unique.toList()
      ..sort((String a, String b) => naturalCompareEntryNames(a, b));
    _groupsVersion = _dataVersion;
    return _groupsCache;
  }

  /// Archives after applying [selectedGroup].
  List<LocalArchiveRecord> get visibleArchives {
    final String group = selectedGroup.value;
    if (group.isEmpty) {
      return archives;
    }
    return archives
        .where((LocalArchiveRecord record) => record.group == group)
        .toList();
  }

  void selectGroup(String group) {
    if (selectedGroup.value == group) {
      return;
    }
    selectedGroup.value = group;
    _persistSelectedGroup();
  }

  Future<void> _persistSelectedGroup() async {
    try {
      await hiveHelper.setString(_selectedGroupKey, selectedGroup.value);
    } catch (e, s) {
      logger.e('persist selected group failed', error: e, stackTrace: s);
    }
  }

  @override
  void onInit() {
    super.onInit();
    _restore();

    /// Re-scan remembered directories in the background once the controller is
    /// first used, so archives added to a scanned folder show up without the
    /// user having to re-add the directory. Silent: an empty scan is normal.
    ///
    /// Throttled because a large library (hundreds of archives) makes the walk
    /// noticeable, and the result rarely changes between launches.
    if (scanDirs.isNotEmpty) {
      final int nowMs = DateTime.now().millisecondsSinceEpoch;
      if (nowMs - _lastScanMillis > _autoRescanIntervalMs) {
        Future<void>.microtask(() => rescan(silent: true));
      } else if (archives.isNotEmpty) {
        // Fresh enough, but covers may still be missing (first run after an
        // upgrade, or a previous warm-up was interrupted).
        unawaited(warmCovers());
      }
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
          _markArchivesChanged();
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
      final String? rawSelected = hiveHelper.getString(_selectedGroupKey);
      if (rawSelected != null) {
        selectedGroup.value = rawSelected;
      }

      final String? rawLastScan = hiveHelper.getString(_lastScanKey);
      final int? parsedLastScan = int.tryParse(rawLastScan ?? '');
      if (parsedLastScan != null) {
        _lastScanMillis = parsedLastScan;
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
        await _collectArchives(dir, root, found, 0);
      }

      if (found.isEmpty) {
        if (!silent) {
          showToast('所选目录内没有找到 zip / cbz');
        }
      } else {
        _merge(found);
        await _persist();

        // Front-load cover extraction: the scan is a good moment to spend a few
        // seconds once, instead of stuttering on every later scroll.
        unawaited(warmCovers());

        /// Drop a filter whose folder disappeared, otherwise the list would look
        /// empty after a rescan.
        if (selectedGroup.value.isNotEmpty &&
            !groups.contains(selectedGroup.value)) {
          selectedGroup.value = '';
          await _persistSelectedGroup();
        }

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
      _lastScanMillis = DateTime.now().millisecondsSinceEpoch;
      unawaited(_persistLastScan());
    }
  }

  Future<void> _persistLastScan() async {
    try {
      await hiveHelper.setString(_lastScanKey, '$_lastScanMillis');
    } catch (e) {
      logger.w('persist last scan failed', error: e);
    }
  }

  /// Walks [directory] recursively and appends every archive it finds.
  ///
  /// [rootPath] is the scan root the current file is under; the first path
  /// segment relative to it becomes the record's [LocalArchiveRecord.group], so
  /// the UI can offer a per-subfolder filter.
  Future<void> _collectArchives(
    String rootPath,
    Directory directory,
    List<LocalArchiveRecord> out,
    int depth,
  ) async {
    if (depth > _maxScanDepth) {
      return;
    }
    try {
      await for (final FileSystemEntity entity in directory.list(
        followLinks: false,
      )) {
        if (entity is Directory) {
          await _collectArchives(rootPath, entity, out, depth + 1);
        } else if (entity is File) {
          final String lower = entity.path.toLowerCase();
          if (!_archiveExtensions.any(lower.endsWith)) {
            continue;
          }
          out.add(
            LocalArchiveRecord(
              path: entity.path,
              title: p.basename(entity.path),
              group: _groupOf(rootPath, entity.path),
            ),
          );
        }
      }
    } on FileSystemException catch (e) {
      logger.w('skip unreadable directory $directory', error: e);
    }
  }

  /// Directory of [filePath] relative to [rootPath], used as the filter group.
  ///
  /// Returns '' when the archive sits directly in the scan root. Every segment is
  /// kept, so `beast/2012-2014` and `快乐天/2012-2014` remain separate filters
  /// instead of collapsing into one year-range label.
  String _groupOf(String rootPath, String filePath) {
    final String relative = p.relative(filePath, from: rootPath);
    final String dir = p.dirname(relative);
    if (dir.isEmpty || dir == '.' || dir == '/') {
      return '';
    }
    return dir.replaceAll('\\', '/');
  }

  /// Adds [incoming] entries, keeping existing ones (and their known page
  /// counts) when a path is already present.
  void _merge(List<LocalArchiveRecord> incoming) {
    final Map<String, LocalArchiveRecord> byPath = <String, LocalArchiveRecord>{
      for (final LocalArchiveRecord r in archives) r.path: r,
    };
    for (final LocalArchiveRecord r in incoming) {
      final LocalArchiveRecord? existing = byPath[r.path];

      /// Keep the previously discovered page count, but always adopt the freshly
      /// scanned group (records saved before the folder filter existed have none).
      byPath[r.path] = existing == null
          ? r
          : existing.copyWith(group: r.group);
    }
    final List<LocalArchiveRecord> merged = byPath.values.toList()
      ..sort(
        (LocalArchiveRecord a, LocalArchiveRecord b) =>
            naturalCompareEntryNames(a.title, b.title),
      );
    archives.assignAll(merged.take(_maxRecents));
    _markArchivesChanged();
  }

  Future<void> removeArchive(LocalArchiveRecord record) async {
    archives.removeWhere((LocalArchiveRecord r) => r.path == record.path);
    _markArchivesChanged();
    await _persist();
  }

  // ---------------------------------------------------------------------------
  // Covers
  // ---------------------------------------------------------------------------

  static const String _coverDirName = 'local_archive_covers';

  /// Width the cached cover is downscaled to. The card shows it 90pt wide, so
  /// this is already 2x for high density screens.
  static const int _coverMaxWidth = 180;

  /// Decodes [bytes] and re-encodes it as a small PNG.
  ///
  /// Returns null when the image cannot be decoded, so the caller can fall back
  /// to storing the original bytes.
  Future<Uint8List?> _downscaleCover(Uint8List bytes) async {
    ui.Codec? codec;
    try {
      codec = await ui.instantiateImageCodec(bytes, targetWidth: _coverMaxWidth);
      final ui.FrameInfo frame = await codec.getNextFrame();
      final ui.Image image = frame.image;
      final ByteData? data = await image.toByteData(
        format: ui.ImageByteFormat.png,
      );
      image.dispose();
      return data?.buffer.asUint8List();
    } catch (_) {
      return null;
    } finally {
      codec?.dispose();
    }
  }

  /// One in-flight/completed cover extraction per archive path.
  final Map<String, Future<String?>> _coverFutures = {};

  /// Requests waiting for a free extraction slot.
  final List<_CoverRequest> _coverQueue = <_CoverRequest>[];

  int _activeCoverLoads = 0;

  /// Extracting a cover opens a whole archive. A fast scroll can ask for dozens
  /// at once, and letting them all run floods storage I/O and stalls frames, so
  /// they are funnelled through a few workers instead.
  static const int _maxConcurrentCoverLoads = 3;

  /// Returns a temp file containing the archive's first page, used as its cover.
  ///
  /// Extraction is lazy (rows only ask when they are built), memoised both in
  /// memory and on disk, and rate limited, so scrolling a library of hundreds of
  /// archives stays responsive while covers fill in progressively.
  Future<String?> coverFor(String archivePath) {
    return _coverFutures.putIfAbsent(archivePath, () {
      final Completer<String?> completer = Completer<String?>();
      _coverQueue.add(_CoverRequest(archivePath, completer));
      _pumpCoverQueue();
      return completer.future;
    });
  }

  void _pumpCoverQueue() {
    while (_activeCoverLoads < _maxConcurrentCoverLoads &&
        _coverQueue.isNotEmpty) {
      final _CoverRequest request = _coverQueue.removeAt(0);
      _activeCoverLoads++;
      _extractCover(request.path).then(
        (String? value) {
          if (!request.completer.isCompleted) {
            request.completer.complete(value);
          }
        },
        onError: (Object _) {
          if (!request.completer.isCompleted) {
            request.completer.complete(null);
          }
        },
      ).whenComplete(() {
        _activeCoverLoads--;
        _pumpCoverQueue();
      });
    }
  }

  bool _warmingCovers = false;

  /// True while covers are being generated after a scan; the UI can show that
  /// the stutter is expected and temporary.
  final RxBool warmingCovers = false.obs;

  /// Extracts the cover of every known archive in the background.
  ///
  /// Opening a zip to grab its first page costs a few dozen milliseconds; doing
  /// that lazily while the user scrolls a library of hundreds of archives makes
  /// the list stutter. Warming right after a scan front-loads that work (slower
  /// scan, smooth browsing) and the disk cache makes later launches instant.
  Future<void> warmCovers() async {
    if (_warmingCovers) {
      return;
    }
    _warmingCovers = true;
    warmingCovers.value = true;
    final List<String> paths = archives
        .map((LocalArchiveRecord r) => r.path)
        .toList();
    try {
      for (final String path in paths) {
        if (_coverFutures.containsKey(path)) {
          continue;
        }
        await coverFor(path);
      }
      logger.i('local archive covers warmed: ${paths.length}');
    } catch (e, s) {
      logger.w('warm covers failed', error: e, stackTrace: s);
    } finally {
      _warmingCovers = false;
      warmingCovers.value = false;
    }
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

        // Store a downscaled copy: the raw first page is several hundred KB per
        // archive, which adds up to hundreds of MB of cache for a large library.
        // The card only shows the image 90pt wide, so ~180px is plenty.
        final Uint8List? shrunk = await _downscaleCover(content);
        final Uint8List payload = shrunk ?? content;
        final String ext = shrunk != null
            ? 'png'
            : p.extension(first.name).toLowerCase().replaceFirst('.', '');

        final File outFile = File(
          p.join(outDir, '${gid}_$archiveSize.${ext.isEmpty ? 'jpg' : ext}'),
        );
        await outFile.create(recursive: true);
        await outFile.writeAsBytes(payload, flush: true);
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
        _markArchivesChanged();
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
      String previousGroup = '';
      for (final LocalArchiveRecord existing in archives) {
        if (existing.path == archivePath || existing.path == filePath) {
          previousGroup = existing.group;
          break;
        }
      }

      final LocalArchiveRecord record = LocalArchiveRecord(
        path: filePath,
        title: p.basename(filePath),
        pageCount: pages.length,
        group: previousGroup,
      );
      archives.removeWhere(
        (LocalArchiveRecord r) => r.path == archivePath || r.path == filePath,
      );
      archives.insert(0, record);
      if (archives.length > _maxRecents) {
        archives.removeRange(_maxRecents, archives.length);
        _markArchivesChanged();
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

/// A queued cover extraction: the archive path plus the future its caller awaits.
class _CoverRequest {
  _CoverRequest(this.path, this.completer);

  final String path;
  final Completer<String?> completer;
}
