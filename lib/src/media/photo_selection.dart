import 'media_bridge.dart';

class PhotoSelection {
  static const limit = 9;
  List<SelectedAsset> _assets = [];

  List<SelectedAsset> get assets => List.unmodifiable(_assets);
  bool get isEmpty => _assets.isEmpty;
  int get length => _assets.length;

  void replace(List<SelectedAsset> selection) {
    final ids = <String>{};
    final unique = selection.where((asset) => ids.add(asset.id)).toList();
    if (unique.length > limit) throw StateError('最多选择 $limit 张照片');
    _assets = unique;
  }

  void remove(String id) => _assets.removeWhere((asset) => asset.id == id);

  /// Uses ReorderableListView's insertion-index convention.
  void reorder(int oldIndex, int newIndex) {
    if (newIndex > oldIndex) newIndex--;
    final asset = _assets.removeAt(oldIndex);
    _assets.insert(newIndex, asset);
  }
}
