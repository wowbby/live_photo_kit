import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:wechat_assets_picker/wechat_assets_picker.dart';

import '../ui/media_style.dart';
import '../ui/album_route.dart';
import '../ui/first_album_grid.dart';
import '../ui/inline_motion_view.dart';
import '../ui/video_reference_preview.dart';
import 'photo_picker.dart' show PhotoKitException, PhotoKitErrorCode;

Future<String?> selectVideoReference(BuildContext context,
    {required Future<String?> Function(String id) validate,
    bool embeddedInHostRoute = false,
    AssetPickerDelegate? delegate}) async {
  final album = delegate ?? VideoAlbumDelegate(embeddedInHostRoute);
  final assets = await album.pickAssets(context,
      pageRouteBuilder: embeddedInHostRoute ? embeddedAlbumRoute : null,
      useRootNavigator: false,
      pickerConfig: AssetPickerConfig(
        maxAssets: 1,
        requestType: RequestType.video,
        pickerTheme: MediaStyle.theme,
        // PhotoKit duration is checked by the caller at selection time.
        filterOptions: CustomFilter.sql(
            where: '', orderBy: [OrderByItem.desc('creationDate')]),
        selectPredicate: (pickerContext, asset, isSelected) async {
          if (isSelected) return true;
          String? message;
          try {
            message = await validate(asset.id);
          } catch (error) {
            message = error is PhotoKitException ? error.message : '无法读取所选视频。';
          }
          if (!pickerContext.mounted) return false;
          if (message == null) return true;
          ScaffoldMessenger.of(pickerContext)
            ..hideCurrentSnackBar()
            ..showSnackBar(SnackBar(content: Text(message)));
          return false;
        },
      ));
  return assets == null || assets.isEmpty ? null : assets.single.id;
}

/// Shared single-video gallery; Android keeps the picker package's video player.
class VideoAlbumDelegate extends AssetPickerDelegate {
  const VideoAlbumDelegate(this.embedded, {this.usePlatformPlayer = false});
  final bool embedded;
  final bool usePlatformPlayer;

  @override
  Future<List<AssetEntity>?> pickAssets(BuildContext context,
      {Key? key,
      AssetPickerConfig pickerConfig = const AssetPickerConfig(),
      PermissionRequestOption? permissionRequestOption,
      bool useRootNavigator = true,
      RouteSettings? pageRouteSettings,
      AssetPickerPageRouteBuilder<List<AssetEntity>>? pageRouteBuilder}) async {
    final options = permissionRequestOption ?? const PermissionRequestOption();
    final permission = await permissionCheck(requestOption: options);
    if (!context.mounted) return null;
    final grid = _VideoGrid(
      provider: DefaultAssetPickerProvider(
          maxAssets: 1,
          initializeDelayDuration:
              embedded ? Duration.zero : const Duration(milliseconds: 250),
          requestType: RequestType.video,
          filterOptions: pickerConfig.filterOptions),
      initialPermission: permission,
      embedded: embedded,
      usePlatformPlayer: usePlatformPlayer,
      locale: usePlatformPlayer ? Localizations.maybeLocaleOf(context) : null,
      shouldAutoplayPreview: pickerConfig.shouldAutoplayPreview,
      selectPredicate: pickerConfig.selectPredicate,
      pickerTheme: pickerConfig.pickerTheme ?? MediaStyle.theme,
    );
    final picker = AssetPicker<AssetEntity, AssetPathEntity, _VideoGrid>(
        key: key, builder: grid, permissionRequestOption: options);
    return Navigator.of(context, rootNavigator: useRootNavigator).push(
      pageRouteBuilder?.call(picker) ??
          AssetPickerPageRoute<List<AssetEntity>>(
              builder: (_) => picker, settings: pageRouteSettings),
    );
  }

  @override
  Future<PermissionState> permissionCheck({
    PermissionRequestOption requestOption = const PermissionRequestOption(),
  }) async {
    try {
      return await super.permissionCheck(requestOption: requestOption);
    } on StateError {
      if (usePlatformPlayer) {
        rethrow; // Android supplies its video permission message.
      }
      throw const PhotoKitException(
          PhotoKitErrorCode.permissionDenied, '未获得照片访问权限。');
    }
  }
}

// The picker package uses bodyLarge directly for the confirmation label.
ThemeData _videoConfirmationTheme(ThemeData base) => base.copyWith(
      textTheme: base.textTheme.copyWith(
          bodyLarge:
              base.textTheme.bodyLarge?.copyWith(color: MediaStyle.onAccent)),
    );

class _VideoGrid
    extends DefaultAssetPickerBuilderDelegate<DefaultAssetPickerProvider>
    with EmbeddedAlbumGridPresentation {
  _VideoGrid(
      {required super.provider,
      required this.embedded,
      required this.usePlatformPlayer,
      required super.locale,
      required super.shouldAutoplayPreview,
      required super.initialPermission,
      required super.selectPredicate,
      required super.pickerTheme})
      : super(
          shouldRevertGrid:
              embedded && defaultTargetPlatform == TargetPlatform.android
                  ? true
                  : null,
          pathNameBuilder:
              embedded ? (album) => album.isAll ? '最近项目' : album.name : null,
        );

  final bool embedded;
  final bool usePlatformPlayer;
  @override
  bool get embeddedAlbum => embedded;

  @override
  late final ThemeData theme = _videoConfirmationTheme(super.theme);

  @override
  Widget selectIndicator(BuildContext context, int index, AssetEntity asset) {
    final width =
        (MediaQuery.sizeOf(context).width - (gridCount - 1) * itemSpacing) /
            gridCount;
    return PositionedDirectional(
        top: 0,
        end: 0,
        child: AnimatedBuilder(
            animation: provider,
            builder: (context, _) {
              final selected = provider.selectedAssets.contains(asset);
              return firstAlbumSelection(
                  asset,
                  MediaSelectionCorner(
                      key: ValueKey('video-select-${asset.id}'),
                      label:
                          '${semanticsTextDelegate.select} ${semanticsTextDelegate.sTypeVideoLabel}',
                      order: selected ? 1 : null,
                      targetSize: (width * .65).clamp(0.0, 48.0),
                      onTap: () =>
                          selectAsset(context, asset, index, selected)));
            }));
  }

  @override
  Widget selectedBackdrop(BuildContext context, int index, AssetEntity asset) =>
      Positioned.fill(
          child: GestureDetector(
              key: ValueKey('video-preview-${asset.id}'),
              excludeFromSemantics: true,
              behavior: HitTestBehavior.opaque,
              onTap: () => viewAsset(context, index, asset),
              child: AnimatedBuilder(
                  animation: provider,
                  builder: (_, __) => MediaSelectionBackdrop(
                      order: provider.selectedAssets.contains(asset)
                          ? 1
                          : null))));

  @override
  Future<void> viewAsset(
      BuildContext context, int? index, AssetEntity currentAsset) async {
    if (provider.selectedMaximumAssets &&
        !provider.selectedAssets.contains(currentAsset)) {
      return;
    }
    final list =
        index == null ? provider.selectedAssets : provider.currentAssets;
    final position = list.indexOf(currentAsset);
    if (position < 0) return;
    final reverse = effectiveShouldRevertGrid(context);
    final viewer = _VideoViewer(
      usePlatformPlayer: usePlatformPlayer,
      shouldAutoplayPreview: shouldAutoplayPreview,
      currentIndex: reverse ? list.length - 1 - position : position,
      previewAssets: list,
      themeData: super.theme,
      shouldReversePreview: reverse,
      selectedAssets: provider.selectedAssets,
      selectorProvider: provider,
      selectPredicate: selectPredicate,
      provider: AssetPickerViewerProvider<AssetEntity>(provider.selectedAssets,
          maxAssets: 1),
    );
    final result = await Navigator.of(context)
        .push<List<AssetEntity>>(AssetPickerViewerPageRoute(
      builder: (_) => AssetPickerViewer<
          AssetEntity,
          AssetPathEntity,
          AssetPickerViewerProvider<AssetEntity>,
          _VideoViewer>(builder: viewer),
    ));
    if (context.mounted && result != null) {
      if (usePlatformPlayer) {
        await Navigator.of(context).maybePop(result);
      } else {
        Navigator.of(context).pop(result);
      }
    }
  }
}

class _VideoViewer extends DefaultAssetPickerViewerBuilderDelegate<
    AssetPickerViewerProvider<AssetEntity>, DefaultAssetPickerProvider> {
  _VideoViewer(
      {required this.usePlatformPlayer,
      required super.currentIndex,
      required super.shouldAutoplayPreview,
      required super.previewAssets,
      required super.themeData,
      required super.provider,
      required super.selectedAssets,
      required super.selectorProvider,
      required super.selectPredicate,
      required super.shouldReversePreview})
      : super(maxAssets: 1);

  final bool usePlatformPlayer;

  late final _confirmationTheme = _videoConfirmationTheme(super.themeData);

  // The viewer uses the same text style for active and inactive buttons.
  @override
  ThemeData get themeData => (selectedAssets?.isNotEmpty ?? false)
      ? _confirmationTheme
      : super.themeData;

  @override
  Widget selectButton(BuildContext context) => StreamBuilder<int>(
      initialData: currentIndex,
      stream: pageStreamController.stream,
      builder: (context, snapshot) {
        final index = snapshot.requireData;
        final asset = previewAssets[
            shouldReversePreview ? previewAssets.length - index - 1 : index];
        return AnimatedBuilder(
            animation: provider!,
            builder: (context, _) {
              final selected =
                  provider!.currentlySelectedAssets.contains(asset);
              if (!selected && selectedMaximumAssets) {
                return const SizedBox.shrink();
              }
              void toggle() => onChangingSelected(context, asset, selected);
              return Semantics(
                  button: true,
                  checked: selected,
                  label: semanticsTextDelegate.select,
                  onTap: toggle,
                  excludeSemantics: true,
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    IconButton(
                        key: ValueKey('video-preview-select-${asset.id}'),
                        onPressed: toggle,
                        icon: MediaGridCheck(checked: selected)),
                    if (usePlatformPlayer)
                      Text(textDelegate.select,
                          style: const TextStyle(fontSize: 17, height: 1.2)),
                  ]));
            });
      });

  @override
  Widget assetPageBuilder(BuildContext context, int index) {
    if (usePlatformPlayer) return super.assetPageBuilder(context, index);
    final asset = previewAssets[
        shouldReversePreview ? previewAssets.length - index - 1 : index];
    return StreamBuilder<int>(
        stream: pageStreamController.stream,
        initialData: currentIndex,
        builder: (context, page) => page.data == index
            ? VideoReferencePreview(
                key: ValueKey(asset.id),
                poster: Image(
                    image: AssetEntityImageProvider(asset,
                        isOriginal: false,
                        thumbnailSize: const ThumbnailSize.square(800)),
                    fit: BoxFit.contain,
                    errorBuilder: (_, __, ___) => const SizedBox.expand()),
                player: (ready, complete, error, paused) =>
                    InlineMotionView.albumVideo(
                        id: asset.id,
                        paused: paused,
                        onReady: ready,
                        onCompleted: (_) => complete(),
                        onError: error))
            : const SizedBox.expand());
  }
}
