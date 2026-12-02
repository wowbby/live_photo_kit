#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p artifacts/ios-native-tests
xcrun swiftc ios/Classes/MediaResourceValidation.swift ios/Classes/MediaResourceReadBatch.swift ios/Classes/InlineMotionPlaybackSession.swift ios/NativeTests/main.swift \
  -o artifacts/ios-native-tests/resource-tests
artifacts/ios-native-tests/resource-tests

xcrun swiftc ios/Classes/CapturePhotoFile.swift ios/NativeTests/CapturePhotoFileTests.swift \
  -o artifacts/ios-native-tests/capture-file-tests
artifacts/ios-native-tests/capture-file-tests

xcrun swiftc ios/Classes/LocalPairImport.swift ios/NativeTests/LocalPairImportTests.swift \
  -o artifacts/ios-native-tests/local-import-tests
artifacts/ios-native-tests/local-import-tests

xcrun swiftc ios/Classes/LocalPairImport.swift ios/Classes/StandaloneVideo.swift ios/NativeTests/LocalPairContainerTests.swift \
  -o artifacts/ios-native-tests/local-container-tests
artifacts/ios-native-tests/local-container-tests

xcrun swiftc ios/Classes/AlbumVideoPreviewSource.swift ios/NativeTests/AlbumVideoPreviewTests.swift \
  -o artifacts/ios-native-tests/album-video-preview-tests
artifacts/ios-native-tests/album-video-preview-tests

xcrun swiftc ios/Classes/CurrentAlbumImageExport.swift ios/NativeTests/CurrentAlbumImageTests.swift \
  -o artifacts/ios-native-tests/current-album-image-tests
artifacts/ios-native-tests/current-album-image-tests
