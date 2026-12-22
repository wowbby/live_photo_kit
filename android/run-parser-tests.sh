#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
classes="$(mktemp -d)"
trap 'rm -rf "$classes"' EXIT
javac -encoding UTF-8 -d "$classes" \
  android/src/main/java/dev/livephoto/kit/MotionPhotoParser.java \
  android/src/main/java/dev/livephoto/kit/HeifContainer.java \
  android/src/main/java/dev/livephoto/kit/CachedResources.java \
  android/src/main/java/dev/livephoto/kit/ProcessWorkspace.java \
  android/src/main/java/dev/livephoto/kit/CaptureOrientation.java \
  android/src/test/java/dev/livephoto/kit/ProcessWorkspaceTest.java \
  android/src/test/java/dev/livephoto/kit/CaptureOrientationTest.java \
  android/src/main/java/dev/livephoto/kit/ResourceCache.java \
  android/src/main/java/dev/livephoto/kit/PreviewResultState.java \
  android/src/main/java/dev/livephoto/kit/InlinePlaybackState.java \
  android/src/main/java/dev/livephoto/kit/LocalPairSource.java \
  android/src/main/java/dev/livephoto/kit/StandaloneStill.java \
  android/src/main/java/dev/livephoto/kit/AlbumDraftDirectory.java \
  android/src/test/java/dev/livephoto/kit/AlbumDraftDirectoryTest.java \
  android/src/main/java/dev/livephoto/kit/CaptureDestination.java \
  android/src/main/java/dev/livephoto/kit/CaptureRequestState.java \
  android/src/main/java/dev/livephoto/kit/CameraZoomStops.java \
  android/src/main/java/dev/livephoto/kit/CameraSessionPolicy.java \
  android/src/test/java/dev/livephoto/kit/CameraSessionPolicyTest.java \
  android/src/test/java/dev/livephoto/kit/CameraZoomStopsTest.java \
  android/src/test/java/dev/livephoto/kit/CaptureRequestStateTest.java \
  android/src/test/java/dev/livephoto/kit/CaptureDestinationTest.java \
  android/src/test/java/dev/livephoto/kit/LocalPairSourceTest.java \
  android/src/test/java/dev/livephoto/kit/LocalPairCopyTest.java \
  android/src/test/java/dev/livephoto/kit/StandaloneStillTest.java \
  android/src/test/java/dev/livephoto/kit/MotionPhotoParserTest.java \
  android/src/test/java/dev/livephoto/kit/CachedResourcesTest.java \
  android/src/test/java/dev/livephoto/kit/ResourceCacheTest.java \
  android/src/test/java/dev/livephoto/kit/InlinePlaybackStateTest.java \
  android/src/test/java/dev/livephoto/kit/PreviewResultStateTest.java
java -cp "$classes" dev.livephoto.kit.MotionPhotoParserTest
java -cp "$classes" dev.livephoto.kit.CachedResourcesTest

java -cp "$classes" dev.livephoto.kit.ProcessWorkspaceTest
java -cp "$classes" dev.livephoto.kit.CaptureOrientationTest
java -cp "$classes" dev.livephoto.kit.ResourceCacheTest

java -cp "$classes" dev.livephoto.kit.PreviewResultStateTest

java -cp "$classes" dev.livephoto.kit.InlinePlaybackStateTest
java -cp "$classes" dev.livephoto.kit.LocalPairSourceTest

java -cp "$classes" dev.livephoto.kit.AlbumDraftDirectoryTest
java -cp "$classes" dev.livephoto.kit.CaptureDestinationTest
java -cp "$classes" dev.livephoto.kit.CameraZoomStopsTest
java -cp "$classes" dev.livephoto.kit.CameraSessionPolicyTest
java -cp "$classes" dev.livephoto.kit.CaptureRequestStateTest

java -cp "$classes" dev.livephoto.kit.LocalPairCopyTest
java -cp "$classes" dev.livephoto.kit.StandaloneStillTest
