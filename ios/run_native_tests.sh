#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
mkdir -p artifacts/ios-native-tests
xcrun swiftc ios/Classes/MediaResourceValidation.swift ios/Classes/MediaResourceReadBatch.swift ios/Classes/InlineMotionPlaybackSession.swift ios/NativeTests/main.swift \
  -o artifacts/ios-native-tests/resource-tests
artifacts/ios-native-tests/resource-tests

xcrun swiftc ios/Classes/CaptureActivationWait.swift ios/NativeTests/CaptureActivationTests.swift \
  -o artifacts/ios-native-tests/activation-tests
artifacts/ios-native-tests/activation-tests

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

xcrun swiftc ios/Classes/CurrentAlbumImageExport.swift ios/Classes/CurrentAlbumMediaExport.swift \
  ios/Classes/MediaResourceReadBatch.swift ios/Classes/LocalPairImport.swift ios/Classes/StandaloneVideo.swift \
  ios/NativeTests/CurrentAlbumImageTests.swift \
  -o artifacts/ios-native-tests/current-album-image-tests
artifacts/ios-native-tests/current-album-image-tests

xcrun swiftc ios/Classes/EssMediaNormalizer.swift ios/NativeTests/EssMediaNormalizerTests.swift \
  -o artifacts/ios-native-tests/ess-media-normalizer-tests
artifacts/ios-native-tests/ess-media-normalizer-tests

xcrun swiftc ios/Classes/LocalMediaProcessor.swift ios/Classes/LocalPairImport.swift \
  ios/Classes/CapturePhotoFile.swift ios/Classes/StandaloneVideo.swift ios/NativeTests/LocalMediaTests.swift \
  -o artifacts/ios-native-tests/local-media-tests
artifacts/ios-native-tests/local-media-tests

# UIKit checks run when the caller supplies a booted iOS simulator.
if [ -n "${IOS_SIMULATOR_UDID:-}" ]; then
  sdk=$(xcrun --sdk iphonesimulator --show-sdk-path)
  xcrun --sdk iphonesimulator swiftc -sdk "$sdk" -target "$(uname -m)-apple-ios15.0-simulator" \
    ios/Classes/StandaloneVideo.swift ios/Classes/CaptureCameraControls.swift ios/Classes/VideoCaptureController.swift \
    ios/NativeTests/MediaControlStyleTests.swift -o artifacts/ios-native-tests/control-style-tests
  xcrun simctl spawn "$IOS_SIMULATOR_UDID" "$PWD/artifacts/ios-native-tests/control-style-tests"
fi
