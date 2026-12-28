import 'dart:math' as math;

import 'package:eros_fe/common/controller/local_archive_controller.dart';
import 'package:eros_fe/common/service/theme_service.dart';
import 'package:eros_fe/const/eh_palette.dart';
import 'package:eros_fe/pages/item/download_archiver_item.dart'
    show kCardRadius;
import 'package:eros_fe/pages/item/download_gallery_item.dart'
    show DownloadItemCoverImage;
import 'package:eros_fe/utils/logger.dart';
import 'package:flutter/cupertino.dart';
import 'package:get/get.dart';

/// Label of the local-archives tab.
///
/// Kept out of the generated l10n table on purpose: adding a key there means
/// regenerating `lib/generated/l10n.dart` with the Flutter toolchain, which this
/// fork's CI does not do. Two languages cover the tab adequately.
String localArchiveTabLabel(BuildContext context) {
  final String code = Localizations.localeOf(context).languageCode;
  if (code == 'zh') {
    return '本地';
  }
  if (code == 'ja') {
    return 'ローカル';
  }
  return 'Local';
}

/// Pins the folder filter row so it stays reachable while the archive list
/// scrolls; without this, scrolling down hides the only way to change filters.
class _GroupChipHeader extends SliverPersistentHeaderDelegate {
  const _GroupChipHeader({required this.child, required this.background});

  final Widget child;
  final Color background;

  static const double _height = 46;

  @override
  double get minExtent => _height;

  @override
  double get maxExtent => _height;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    return ColoredBox(color: background, child: child);
  }

  @override
  bool shouldRebuild(covariant _GroupChipHeader oldDelegate) {
    return oldDelegate.child != child || oldDelegate.background != background;
  }
}

/// Third tab of the download page: local `.zip` / `.cbz` comics.
///
/// It does not download anything — it opens archives that already sit on the
/// device. Pages are read straight out of the archive by the existing reader,
/// so nothing is unpacked up front.
///
/// There is no in-page toolbar: the actions live in the page's top-right menu
/// (see `_showLocalArchiveMenu` in download_page.dart) so this tab keeps the same
/// chrome as the gallery tab.
///
/// Cards deliberately mirror [DownloadGalleryItem] (same height, margins,
/// radius, 90pt cover and typography) so the local tab is visually identical to
/// the download gallery list.
class DownloadLocalView extends StatefulWidget {
  const DownloadLocalView({super.key, this.scrollController});

  final ScrollController? scrollController;

  @override
  State<DownloadLocalView> createState() => _DownloadLocalViewState();
}

class _DownloadLocalViewState extends State<DownloadLocalView>
    with AutomaticKeepAliveClientMixin {
  LocalArchiveController get controller => Get.find<LocalArchiveController>();

  @override
  bool get wantKeepAlive => true;

  @override
  Widget build(BuildContext context) {
    super.build(context);

    // The download page puts the chrome + segmented rail offset into the
    // subtree's MediaQuery padding (see DownloadNativeScaffold), so it has to be
    // applied explicitly here: SafeArea(top: false) alone would let content draw
    // underneath the title row and the rail.
    final EdgeInsets mediaPadding = MediaQuery.paddingOf(context);

    return SafeArea(
      key: const PageStorageKey<String>('download-local-list'),
      top: false,
      bottom: false,
      child: Padding(
        padding: EdgeInsets.only(
          top: mediaPadding.top,
          bottom: mediaPadding.bottom,
        ),
        child: Obx(() {
          final List<LocalArchiveRecord> items = controller.visibleArchives;
          return CustomScrollView(
            controller: widget.scrollController,
            slivers: <Widget>[
              if (controller.groups.isNotEmpty)
                SliverPersistentHeader(
                  pinned: true,
                  delegate: _GroupChipHeader(
                    background:
                        CupertinoTheme.of(context).scaffoldBackgroundColor,
                    child: _buildFilterBar(context, items.length),
                  ),
                ),
              if (controller.opening.value)
                const SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.symmetric(vertical: 8),
                    child: Center(
                      child: CupertinoActivityIndicator(radius: 8),
                    ),
                  ),
                ),
              if (items.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: _buildEmpty(context),
                )
              else
                SliverList(
                  delegate: SliverChildBuilderDelegate((
                    BuildContext context,
                    int index,
                  ) {
                    return _buildCard(context, items[index]);
                  },
                      childCount: items.length,
                      // Hundreds of rows: keep-alives would retain every row ever
                      // built and each carries an image, so let them be recycled.
                      addAutomaticKeepAlives: false),
                ),
            ],
          );
        }),
      ),
    );
  }

  /// Filter bar, in the same position the chip row used to occupy.
  ///
  /// The category selector opens a sheet listing every folder (with its book
  /// count) instead of a horizontally scrolling chip row, so a library with
  /// dozens of categories stays one tap away and the selected one is always
  /// visible.
  Widget _buildFilterBar(BuildContext context, int itemCount) {
    final String selected = controller.selectedGroup.value;
    final String tag = controller.selectedTag.value;
    final CupertinoThemeData theme = CupertinoTheme.of(context);
    final Color accent = theme.primaryColor;
    return SizedBox(
      height: 44,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(10, 5, 10, 4),
        child: Row(
          children: <Widget>[
            Expanded(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => _showGroupSheet(context),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  decoration: BoxDecoration(
                    color: ehTheme.palette.fill.resolveFrom(context),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: <Widget>[
                      Icon(CupertinoIcons.folder, size: 15, color: accent),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          selected.isEmpty ? '全部分类' : selected,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                            color: ehTheme.palette.text1.resolveFrom(context),
                          ),
                        ),
                      ),
                      const SizedBox(width: 6),
                      Text(
                        '$itemCount 本',
                        style: TextStyle(
                          fontSize: 11,
                          color: ehTheme.palette.text3.resolveFrom(context),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Icon(
                        CupertinoIcons.chevron_down,
                        size: 13,
                        color: ehTheme.palette.text3.resolveFrom(context),
                      ),
                    ],
                  ),
                ),
              ),
            ),
            if (tag.isNotEmpty) ...<Widget>[
              const SizedBox(width: 8),
              _buildGroupChip(
                context,
                '标签：$tag ✕',
                true,
                () => controller.selectTag(''),
              ),
            ],
            if (controller.warmingCovers.value) ...<Widget>[
              const SizedBox(width: 8),
              const CupertinoActivityIndicator(radius: 6),
            ],
          ],
        ),
      ),
    );
  }

  /// Category picker sheet: every folder from the scan, with its book count.
  Future<void> _showGroupSheet(BuildContext context) async {
    final String selected = controller.selectedGroup.value;
    final List<LocalArchiveRecord> all = controller.archives;
    final Map<String, int> counts = <String, int>{'': 0};
    for (final LocalArchiveRecord record in all) {
      if (record.group.isEmpty) {
        counts[''] = (counts[''] ?? 0) + 1;
      } else {
        counts[record.group] = (counts[record.group] ?? 0) + 1;
      }
    }
    final List<String> options = <String>['', ...controller.groups];

    await showCupertinoModalPopup<void>(
      context: context,
      builder: (BuildContext sheetContext) {
        final CupertinoThemeData theme = CupertinoTheme.of(sheetContext);
        final Color accent = theme.primaryColor;
        final Color bg = theme.scaffoldBackgroundColor;
        final double maxHeight =
            MediaQuery.of(sheetContext).size.height * 0.62 < 560
            ? MediaQuery.of(sheetContext).size.height * 0.62
            : 560;
        return Container(
          height: maxHeight,
          decoration: BoxDecoration(
            color: bg,
            borderRadius: const BorderRadius.vertical(
              top: Radius.circular(14),
            ),
          ),
          child: SafeArea(
            top: false,
            child: Column(
              children: <Widget>[
                const SizedBox(height: 8),
                Container(
                  width: 36,
                  height: 4,
                  decoration: BoxDecoration(
                    color: CupertinoColors.systemGrey4.resolveFrom(sheetContext),
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
                  child: Row(
                    children: <Widget>[
                      const SizedBox(width: 56),
                      Expanded(
                        child: Text(
                          '选择分类',
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w600,
                            color: theme.textTheme.textStyle.color,
                          ),
                        ),
                      ),
                      SizedBox(
                        width: 56,
                        child: CupertinoButton(
                          padding: EdgeInsets.zero,
                          onPressed: () => Navigator.of(sheetContext).pop(),
                          child: const Text('取消', style: TextStyle(fontSize: 14)),
                        ),
                      ),
                    ],
                  ),
                ),
                Expanded(
                  child: ListView(
                    children: <Widget>[
                      for (final String value in options)
                        CupertinoListTile(
                          title: Text(
                            value.isEmpty ? '全部分类' : value,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: value == selected
                                  ? FontWeight.w600
                                  : FontWeight.normal,
                              color: value == selected
                                  ? accent
                                  : ehTheme.palette.text1.resolveFrom(sheetContext),
                            ),
                          ),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              Text(
                                '${value.isEmpty ? all.length : (counts[value] ?? 0)} 本',
                                style: TextStyle(
                                  fontSize: 12,
                                  color: ehTheme.palette.text3
                                      .resolveFrom(sheetContext),
                                ),
                              ),
                              if (value == selected) ...<Widget>[
                                const SizedBox(width: 8),
                                Icon(
                                  CupertinoIcons.checkmark_alt,
                                  size: 18,
                                  color: accent,
                                ),
                              ],
                            ],
                          ),
                          onTap: () {
                            Navigator.of(sheetContext).pop();
                            controller.selectGroup(value);
                          },
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _buildGroupChip(
    BuildContext context,
    String label,
    bool selected,
    VoidCallback onTap,
  ) {
    final CupertinoThemeData theme = CupertinoTheme.of(context);
    final Color accent = theme.primaryColor;
    return GestureDetector(
      onTap: onTap,
      child: Container(
        margin: const EdgeInsets.only(right: 8),
        padding: const EdgeInsets.symmetric(horizontal: 12),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected
              ? accent.withOpacity(0.16)
              : ehTheme.palette.fill.resolveFrom(context),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            if (selected) ...<Widget>[
              Icon(CupertinoIcons.checkmark, size: 13, color: accent),
              const SizedBox(width: 4),
            ],
            Text(
              label,
              maxLines: 1,
              style: TextStyle(
                fontSize: 13,
                fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                color: selected
                    ? accent
                    : ehTheme.palette.text2.resolveFrom(context),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmpty(BuildContext context) {
    final CupertinoThemeData theme = CupertinoTheme.of(context);
    final String group = controller.selectedGroup.value;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(
              CupertinoIcons.archivebox,
              size: 44,
              color: CupertinoColors.systemGrey.withOpacity(0.7),
            ),
            const SizedBox(height: 12),
            Text(
              group.isEmpty ? '还没有本地压缩包' : '「$group」下没有压缩包',
              style: TextStyle(
                fontSize: 15,
                color: theme.textTheme.textStyle.color,
              ),
            ),
            if (group.isEmpty) ...<Widget>[
              const SizedBox(height: 6),
              const Text(
                '点右上角菜单打开 zip / cbz，\n或者选择一个文件夹批量扫描',
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 12,
                  color: CupertinoColors.systemGrey,
                  height: 1.5,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Archive card — same geometry as [DownloadGalleryItem]'s card layout
  // ---------------------------------------------------------------------------

  Widget _buildCard(BuildContext context, LocalArchiveRecord record) {
    final double cardHeight =
        120 * math.max(1, MediaQuery.textScalerOf(context).scale(13) / 13);

    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: controller.opening.value
          ? null
          : () => _handle(context, () => controller.open(record)),
      onLongPress: () => _showCardActions(context, record),
      child: Container(
        padding: const EdgeInsets.only(right: 10),
        margin: const EdgeInsets.fromLTRB(10, 5, 10, 10),
        decoration: BoxDecoration(
          boxShadow: ehTheme.isDarkMode ? null : EhPalette.lightCardShadows,
          color: ehTheme.itemBackgroundColor,
          borderRadius: BorderRadius.circular(kCardRadius),
        ),
        height: cardHeight,
        child: Row(
          children: <Widget>[
            Column(
              children: <Widget>[
                Expanded(child: _buildCover(context, record)),
              ],
            ),
            Expanded(child: _buildCardInfo(context, record)),
          ],
        ),
      ),
    );
  }

  Widget _buildCover(BuildContext context, LocalArchiveRecord record) {
    return FutureBuilder<String?>(
      future: controller.coverFor(record.path),
      builder: (BuildContext context, AsyncSnapshot<String?> snapshot) {
        final String? coverPath = snapshot.data;
        if (coverPath == null) {
          return _buildCoverPlaceholder(context);
        }
        return DownloadItemCoverImage(filePath: coverPath, cardType: true);
      },
    );
  }

  /// Long-press menu for a card: tagging and removing from the list.
  Future<void> _showCardActions(
    BuildContext context,
    LocalArchiveRecord record,
  ) async {
    await showCupertinoModalPopup<void>(
      context: context,
      builder: (BuildContext popupContext) => CupertinoActionSheet(
        title: Text(
          record.title,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        ),
        actions: <Widget>[
          CupertinoActionSheetAction(
            onPressed: () {
              Navigator.of(popupContext).pop();
              _showTagEditor(context, record);
            },
            child: Text(
              record.tags.isEmpty ? '添加标签' : '编辑标签（${record.tags.join('、')}）',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          CupertinoActionSheetAction(
            isDestructiveAction: true,
            onPressed: () {
              Navigator.of(popupContext).pop();
              _confirm(
                context,
                '从列表移除「${record.title}」？\n（不会删除文件）',
                () async => controller.removeArchive(record),
              );
            },
            child: const Text('从列表移除'),
          ),
        ],
        cancelButton: CupertinoActionSheetAction(
          isDefaultAction: true,
          onPressed: () => Navigator.of(popupContext).pop(),
          child: const Text('取消'),
        ),
      ),
    );
  }

  /// Bottom sheet that edits the tags of one archive.
  Future<void> _showTagEditor(
    BuildContext context,
    LocalArchiveRecord record,
  ) async {
    final TextEditingController textController = TextEditingController();
    final Set<String> selected = <String>{...record.tags};
    final List<String> known = <String>{
      ...controller.allTags,
      ...record.tags,
    }.toList()..sort();

    void submit(BuildContext dialogContext, StateSetter setState) {
      final String raw = textController.text.trim();
      if (raw.isEmpty) {
        return;
      }
      setState(() {
        selected.add(raw);
        textController.clear();
      });
    }

    await showCupertinoModalPopup<void>(
      context: context,
      builder: (BuildContext sheetContext) {
        return StatefulBuilder(
          builder: (BuildContext dialogContext, StateSetter setState) {
            final List<String> options = <String>{
              ...known,
              ...selected,
            }.toList()..sort();
            return Container(
              height: 460,
              color: CupertinoTheme.of(dialogContext).scaffoldBackgroundColor,
              child: SafeArea(
                top: false,
                child: Column(
                  children: <Widget>[
                    Padding(
                      padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
                      child: Row(
                        children: <Widget>[
                          CupertinoButton(
                            padding: EdgeInsets.zero,
                            onPressed: () =>
                                Navigator.of(dialogContext).pop(),
                            child: const Text('取消'),
                          ),
                          const Expanded(
                            child: Text(
                              '标签',
                              textAlign: TextAlign.center,
                              style: TextStyle(fontWeight: FontWeight.w600),
                            ),
                          ),
                          CupertinoButton(
                            padding: EdgeInsets.zero,
                            onPressed: () async {
                              final List<String> next = selected.toList();
                              Navigator.of(dialogContext).pop();
                              await controller.setTags(record, next);
                            },
                            child: const Text('保存'),
                          ),
                        ],
                      ),
                    ),
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12),
                      child: CupertinoTextField(
                        controller: textController,
                        placeholder: '输入新标签，回车添加',
                        clearButtonMode: OverlayVisibilityMode.editing,
                        onSubmitted: (String _) => submit(dialogContext, setState),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Expanded(
                      child: options.isEmpty
                          ? const Center(
                              child: Text(
                                '还没有标签',
                                style: TextStyle(
                                  color: CupertinoColors.systemGrey,
                                  fontSize: 13,
                                ),
                              ),
                            )
                          : ListView(
                              children: <Widget>[
                                for (final String tag in options)
                                  CupertinoListTile(
                                    title: Text(tag),
                                    onTap: () => setState(() {
                                      if (selected.contains(tag)) {
                                        selected.remove(tag);
                                      } else {
                                        selected.add(tag);
                                      }
                                    }),
                                    trailing: Icon(
                                      selected.contains(tag)
                                          ? CupertinoIcons.checkmark_alt
                                          : CupertinoIcons.add,
                                      color: selected.contains(tag)
                                          ? CupertinoTheme.of(
                                              dialogContext,
                                            ).primaryColor
                                          : CupertinoColors.systemGrey3,
                                    ),
                                  ),
                              ],
                            ),
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
    textController.dispose();
  }

  /// Mirrors the cover placeholder of the download gallery list.
  Widget _buildCoverPlaceholder(BuildContext context) {
    return Container(
      width: 90,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: ehTheme.palette.fill.resolveFrom(context),
        borderRadius: const BorderRadius.only(
          topLeft: Radius.circular(kCardRadius),
          bottomLeft: Radius.circular(kCardRadius),
        ),
      ),
      child: Icon(
        CupertinoIcons.photo,
        color: ehTheme.palette.text2.resolveFrom(context),
      ),
    );
  }

  Widget _buildCardInfo(BuildContext context, LocalArchiveRecord record) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 2),
            child: Text(
              record.title,
              softWrap: true,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 13, height: 1.2),
            ),
          ),
          const Spacer(),
          Text(
            record.pageCount > 0 ? '${record.pageCount} 页' : '未打开',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: 12,
              color: ehTheme.palette.text2.resolveFrom(context),
            ),
          ),
        ],
      ),
    );
  }

  // ---------------------------------------------------------------------------
  // Helpers
  // ---------------------------------------------------------------------------

  Future<void> _handle(
    BuildContext context,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } catch (e, s) {
      logger.e('local archive action failed', error: e, stackTrace: s);
    }
  }

  Future<void> _confirm(
    BuildContext context,
    String message,
    Future<void> Function() onConfirm,
  ) async {
    final bool? ok = await showCupertinoDialog<bool>(
      context: context,
      builder: (BuildContext context) => CupertinoAlertDialog(
        content: Text(message),
        actions: <Widget>[
          CupertinoDialogAction(
            isDefaultAction: true,
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          CupertinoDialogAction(
            isDestructiveAction: true,
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('确定'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await onConfirm();
    }
  }
}
