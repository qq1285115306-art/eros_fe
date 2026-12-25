import 'package:archive_async/archive_async.dart';

/// File extensions treated as readable comic pages inside an archive.
const Set<String> kArchiveImageExtensions = <String>{
  '.jpg',
  '.jpeg',
  '.png',
  '.gif',
  '.webp',
  '.bmp',
  '.avif',
};

/// True when [name] looks like an image page that should be shown in the reader.
///
/// Archives produced by comic tools often contain extra entries that must not
/// become pages: macOS resource forks (`__MACOSX/._page.jpg`), `Thumbs.db`,
/// `readme.txt`, or directory entries.
bool isArchiveImageEntry(String name) {
  final String lower = name.toLowerCase();

  // Directory entries and macOS metadata must never become a page.
  if (lower.endsWith('/')) {
    return false;
  }
  if (lower.contains('__macosx/') || lower.split('/').last.startsWith('._')) {
    return false;
  }
  return kArchiveImageExtensions.any(lower.endsWith);
}

/// Filters [files] down to image pages and orders them the way a reader expects.
///
/// The archive's own entry order is rarely the reading order (it is often the
/// order files were added), and a plain string sort puts `10.jpg` before
/// `2.jpg`, so pages are sorted with [naturalCompareEntryNames].
///
/// The returned list keeps the original [AsyncArchiveFile] instances: the reader
/// extracts pages through them, so their order defines the page order.
List<AsyncArchiveFile> filterArchiveImageEntries(List<AsyncArchiveFile> files) {
  final List<AsyncArchiveFile> pages = files
      .where((AsyncArchiveFile f) => f.isFile && isArchiveImageEntry(f.name))
      .toList()
    ..sort(
      (AsyncArchiveFile a, AsyncArchiveFile b) =>
          naturalCompareEntryNames(a.name, b.name),
    );
  return pages;
}

/// Compares two entry names treating runs of digits as numbers, so `2.jpg`
/// sorts before `10.jpg` and `p9/x.png` before `p10/x.png`.
int naturalCompareEntryNames(String a, String b) {
  final RegExp pattern = RegExp(r'(\d+|\D+)');
  final List<String> aParts =
      pattern.allMatches(a.toLowerCase()).map((m) => m.group(0)!).toList();
  final List<String> bParts =
      pattern.allMatches(b.toLowerCase()).map((m) => m.group(0)!).toList();

  final int minParts = aParts.length < bParts.length
      ? aParts.length
      : bParts.length;

  for (int i = 0; i < minParts; i++) {
    final String aPart = aParts[i];
    final String bPart = bParts[i];
    if (aPart == bPart) {
      continue;
    }

    final int? aNum = int.tryParse(aPart);
    final int? bNum = int.tryParse(bPart);
    if (aNum != null && bNum != null) {
      if (aNum != bNum) {
        return aNum - bNum;
      }
      // Same numeric value but different text, e.g. "01" vs "1".
      continue;
    }
    return aPart.compareTo(bPart);
  }

  return aParts.length - bParts.length;
}

/// Converts an Android SAF tree/document URI into a real filesystem path.
///
/// `FilePicker.platform.getDirectoryPath()` returns a `content://` tree URI on
/// Android when the picker goes through the Storage Access Framework, e.g.
///
///   content://com.android.externalstorage.documents/tree/primary%3Aerobook
///
/// `Directory(uri).list()` cannot read that, so the scanner would silently find
/// nothing. The app holds MANAGE_EXTERNAL_STORAGE, so mapping the URI back to
/// shared storage is enough and keeps a single code path for real paths.
///
/// Returns null when the URI does not denote local shared storage (for example a
/// cloud provider), letting the caller report that the folder is unusable.
String? safUriToFilePath(String uriOrPath) {
  final String value = uriOrPath.trim();
  if (value.isEmpty) {
    return null;
  }
  if (!value.startsWith('content://')) {
    return value;
  }

  final int treeIndex = value.indexOf('/tree/');
  final int documentIndex = value.indexOf('/document/');
  final int start = treeIndex >= 0
      ? treeIndex + '/tree/'.length
      : documentIndex >= 0
      ? documentIndex + '/document/'.length
      : -1;
  if (start < 0) {
    return null;
  }

  String decoded;
  try {
    decoded = Uri.decodeComponent(value.substring(start));
  } on Object {
    return null;
  }

  final int colon = decoded.indexOf(':');
  if (colon <= 0) {
    return null;
  }

  final String volume = decoded.substring(0, colon);
  String relative = decoded.substring(colon + 1).replaceAll('\\', '/');
  while (relative.startsWith('/')) {
    relative = relative.substring(1);
  }

  final String root = volume == 'primary'
      ? '/storage/emulated/0'
      : '/storage/$volume';
  return relative.isEmpty ? root : '$root/$relative';
}

/// Stable, collision-resistant id for a local archive path.
///
/// The reader keys its per-archive state (temp extraction directory, archive
/// cache, read progress) by `gid`, so a local file needs one too. It is derived
/// from the path with FNV-1a rather than [String.hashCode] because Dart does not
/// guarantee the latter is stable across runs or versions, which would lose the
/// read progress of every local archive after an app update.
///
/// The value is prefixed so it can never collide with a real E-Hentai gid
/// (which are below ~3 billion, i.e. 10 digits).
String localArchiveGid(String path) {
  int hash = 0x811c9dc5;
  for (final int byte in path.codeUnits) {
    hash ^= byte & 0xff;
    hash = (hash * 0x01000193) & 0xffffffff;
    hash ^= (byte >> 8) & 0xff;
    hash = (hash * 0x01000193) & 0xffffffff;
  }
  return '90${hash.toRadixString(10).padLeft(10, '0')}';
}
