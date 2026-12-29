import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

/// Only the Android ESS photo wall uses this provider. Keep the picker's
/// directory handling and pagination, but don't publish a transient empty page.
class AndroidPhotoWallProvider extends DefaultAssetPickerProvider {
  AndroidPhotoWallProvider({
    required super.selectedAssets,
    required super.maxAssets,
    required this.permission,
  }) : super(
          requestType: RequestType.image,
          initializeDelayDuration: Duration.zero,
          filterOptions: AdvancedCustomFilter(
              orderBy: [OrderByItem.desc(CustomColumns.android.modifiedDate)]),
        );

  final PermissionState permission;
  static const _timeout = Duration(seconds: 4);
  bool _loading = false;
  bool _useRange = false;
  int _skippedPages = 0;
  int _nextPage = 1;
  int? _knownCount;
  bool readFailed = false;

  void _trace(String stage, {int? count, int? rows, Object? error}) {
    // PlatformException messages may contain file paths or provider URIs.
    debugPrint('[PhotoWallAlbum] stage=$stage permission=${permission.name}'
        ' count=$count rows=$rows error=${error?.runtimeType}');
  }

  // DefaultAssetPickerProvider.init first requests onlyAll, then directories.
  @override
  Future<void> getPaths(
      {bool onlyAll = false, bool keepPreviousCount = false}) async {
    if (onlyAll) return _loadFirst();
    if (!mounted || (_loading && !hasAssetsToDisplay)) return;
    if (!hasAssetsToDisplay && !keepPreviousCount) return;
    try {
      await super.getPaths(keepPreviousCount: true);
      if (mounted && paths.isEmpty && currentPath != null) {
        paths = [currentPath!];
      }
    } on Exception catch (error) {
      _trace('directories', error: error);
    }
  }

  @override
  Future<void> getAssetCountFromPath(PathWrapper<AssetPathEntity> path) async {
    // The first read already supplied this count. In particular a late zero
    // from the directory index must not hide a successful fallback page.
    if (path.path.isAll && path.assetCount != null) return;
    try {
      await super.getAssetCountFromPath(path);
    } on Exception catch (error) {
      _trace('directoryCount', error: error);
    }
  }

  Future<void> retry() async {
    if (_loading || !mounted || hasAssetsToDisplay) return;
    await _loadFirst();
    await getPaths();
  }

  Future<void> _loadFirst() async {
    if (_loading || !mounted) return;
    _loading = true;
    readFailed = false;
    isAssetsEmpty = false;
    AssetPathEntity? all;
    int? count;
    try {
      for (var attempt = 0; attempt < 2; attempt++) {
        if (attempt != 0) {
          await Future<void>.delayed(const Duration(milliseconds: 180));
          if (!mounted) return;
        }
        try {
          final albums = await PhotoManager.getAssetPathList(
                  type: requestType, filterOption: filterOptions, onlyAll: true)
              .timeout(_timeout);
          if (!mounted) return;
          final path = albums.where((p) => p.isAll).firstOrNull;
          if (path == null) {
            _trace('noAlbum$attempt');
            continue;
          }
          all = path;
          final page = await _readPage(path);
          if (!mounted) return;
          count = page.count;
          _trace('page$attempt', count: count, rows: page.assets.length);
          if (page.assets.isNotEmpty) {
            _show(path, page.assets, count);
            return;
          }
          // An entire page may be filtered by Android's DATA file check.
          // Prefer the next verified page over unusable thumbnail records.
          if (attempt == 1 && count != null && count > pageSize) {
            final next = await path
                .getAssetListPaged(page: 1, size: pageSize)
                .timeout(_timeout);
            if (!mounted) return;
            _trace('next', count: count, rows: next.length);
            if (next.isNotEmpty) {
              _show(path, next, count - pageSize, skippedPages: 1);
              return;
            }
          }
        } on Exception catch (error) {
          _trace('page$attempt', error: error);
          if (!mounted) return;
        }
      }

      // photo_manager 3.12.0's Android gallery query requires a bucket and
      // skips rows whose DATA path isn't visible. Its global range query uses
      // the same MediaStore permission, type and order without either check.
      final page = await _readPage(null);
      if (!mounted) return;
      _trace('range', count: page.count, rows: page.assets.length);
      if (page.assets.isNotEmpty) {
        _show(
            all ??
                AssetPathEntity(
                    id: 'isAll',
                    name: '最近项目',
                    isAll: true,
                    type: requestType,
                    filterOption: filterOptions),
            page.assets,
            page.count,
            range: true);
        return;
      }
      readFailed = (count ?? 0) > 0 || page.count != 0;
    } on Exception catch (error) {
      _trace('range', error: error);
      readFailed = true;
    } finally {
      _loading = false;
      if (mounted && !hasAssetsToDisplay) isAssetsEmpty = true;
    }
  }

  Future<({List<AssetEntity> assets, int? count})> _readPage(
      AssetPathEntity? path) async {
    Future<int?> count() async {
      try {
        return await (path?.assetCountAsync ??
                PhotoManager.getAssetCount(
                    type: requestType, filterOption: filterOptions))
            .timeout(_timeout);
      } on Exception catch (error) {
        _trace('count', error: error);
        return null;
      }
    }

    final total = count();
    final assets =
        await (path?.getAssetListPaged(page: 0, size: pageSize) ?? _range(0))
            .timeout(_timeout);
    return (assets: assets, count: await total);
  }

  void _show(AssetPathEntity path, List<AssetEntity> assets, int? count,
      {bool range = false, int skippedPages = 0}) {
    _useRange = range;
    _skippedPages = skippedPages;
    _nextPage = 1;
    _knownCount = count != null && count >= assets.length ? count : null;
    final wrapper = PathWrapper(
        path: path, assetCount: math.max(assets.length, count ?? 0));
    currentAssets = assets;
    currentPath = wrapper;
    paths = [wrapper];
    hasAssetsToDisplay = true;
  }

  Future<List<AssetEntity>> _range(int page) async {
    final rows = await PhotoManager.getAssetListRange(
        start: page * pageSize,
        end: (page + 1) * pageSize,
        type: requestType,
        filterOption: filterOptions);
    // Android's global query can include orphaned records. Recheck through
    // the same getAssetEntity lookup used by getThumb before exposing a row.
    // Only the fallback path pays this cost. Limit concurrent channel work.
    final verified = <AssetEntity>[];
    for (var start = 0; mounted && start < rows.length; start += 8) {
      final batch = rows.skip(start).take(8);
      final available = await Future.wait(batch.map((asset) async {
        try {
          return await asset.obtainForNewProperties();
        } on Exception {
          return null; // Counted together below, without logging asset IDs.
        }
      }));
      verified.addAll(available
          .whereType<AssetEntity>()
          .where((a) => a.type == AssetType.image));
    }
    if (rows.length != verified.length) {
      _trace('verify', count: rows.length, rows: verified.length);
    }
    return verified;
  }

  // Native page indexes are offsets in the source records. Dividing the
  // displayed length by pageSize would repeat a partially filtered page.
  @override
  int get currentAssetsListPage =>
      currentPath?.path.isAll == true ? _nextPage : super.currentAssetsListPage;

  @override
  bool get hasMoreToLoad {
    if (currentPath?.path.isAll == true &&
        _knownCount != null &&
        _nextPage * pageSize >= _knownCount!) {
      return false;
    }
    return super.hasMoreToLoad;
  }

  @override
  Future<void> getAssetsFromPath([int? page, AssetPathEntity? path]) async {
    final album = path ?? currentPath?.path;
    if (page == null && !hasMoreToLoad) return;
    final index = page ?? currentAssetsListPage;
    if (album?.isAll == true && index == 0) {
      // An album switch or permission change can expose new leading rows.
      _knownCount = null;
    }
    if (album != null && album.isAll && (_useRange || _skippedPages > 0)) {
      // Route every subsequent all-photos page through the same query. The
      // base provider retains its page lock, reset logic and end-of-list flag.
      path = _AllPhotosQuery(
          album,
          _useRange
              ? _range
              : (index) async {
                  if (index == 0) {
                    final first =
                        await album.getAssetListPaged(page: 0, size: pageSize);
                    if (first.isNotEmpty) {
                      _skippedPages = 0;
                      return first;
                    }
                  }
                  return album.getAssetListPaged(
                      page: index + _skippedPages, size: pageSize);
                });
    }
    await super.getAssetsFromPath(index, path);
    if (mounted && currentPath?.path == album && album?.isAll == true) {
      _nextPage = index + 1;
    }
  }
}

class _AllPhotosQuery extends AssetPathEntity {
  _AllPhotosQuery(AssetPathEntity album, this.read)
      : super(id: album.id, name: album.name, type: album.type, isAll: true);

  final Future<List<AssetEntity>> Function(int page) read;

  @override
  Future<List<AssetEntity>> getAssetListPaged(
          {required int page, required int size, RequestType? type}) =>
      read(page);
}
