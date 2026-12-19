#!/usr/bin/env bash
# Reproducible build script for Signal Android v7.61.3
# Based on: https://github.com/signalapp/Signal-Android/blob/main/reproducible-builds/README.md
#
# Prerequisites: git, docker, python3, uv, adb, bundletool, aapt2
# Your Android device must have Developer Options + USB Debugging enabled.

set -euo pipefail

TAG="v8.9.1"
WORK_DIR=~/reproducible-signal


echo "==> [1/6] Creating working directories..."
mkdir -p "$WORK_DIR/apks-from-device"
mkdir -p "$WORK_DIR/apks-i-built"

echo "==> [2/6] Cloning Signal Android at tag ${TAG}..."
# --depth 1 only works with tags/branches; for a specific commit we need a
# full clone and then a checkout. We use --filter=blob:none (a partial/lazy
# clone) to avoid downloading the full object history up front.
git clone --filter=blob:none https://github.com/signalapp/Signal-Android.git
cd Signal-Android
git checkout "$TAG"
cd ..


echo "==> [3/6] Building Docker image..."
cd Signal-Android/reproducible-builds
docker build -t signal-android .

echo "==> [4/6] Building Signal app bundle inside Docker..."
cd ..

# The Signal Dockerfile has no USER directive — it runs as root inside the
# container. Passing --user $(id -u) breaks it because that UID has no home
# directory inside the image, so Gradle can't write its lock files.
# Instead we run as root inside the container (the intended usage) and mount
# a persistent local Gradle cache so downloads survive across runs.
mkdir -p .gradle-signal-cache

docker run --rm \
  -v "$(pwd)":/build/Signal-Android \
  -v .gradle-signal-cache:/root/.gradle \
  -v /nix/store:/nix/store:ro \
  -e JAVA_HOME=/nix/store/mfg02prkjhwv8z6z36b953h8k34dcfwc-openjdk-17.0.18+8 \
-e ANDROID_HOME=/nix/store/yjpy72pfz619hpsd09dlhczsigqzs7yk-androidsdk/libexec/android-sdk \
-e ANDROID_SDK_ROOT=/nix/store/yjpy72pfz619hpsd09dlhczsigqzs7yk-androidsdk/libexec/android-sdk \
  -e PATH=/nix/store/mfg02prkjhwv8z6z36b953h8k34dcfwc-openjdk-17.0.18+8/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  -w /build/Signal-Android \
  signal-android \
  /nix/store/8ahm8jz4nwpilm0ir3b7fi8dk98qd1nf-gradle-8.13/bin/gradle bundlePlayProdRelease \
  -Dorg.gradle.java.home=/nix/store/mfg02prkjhwv8z6z36b953h8k34dcfwc-openjdk-17.0.18+8/lib/openjdk


# docker run --rm \
#   -v "$(pwd)":/build/Signal-Android \
#   -w /build/Signal-Android \
#   signal-android \
#   ./gradlew bundlePlayProdRelease
  # /nix/store/8ahm8jz4nwpilm0ir3b7fi8dk98qd1nf-gradle-8.13/bin/gradle bundlePlayProdRelease --refresh-dependencies  -Dorg.gradle.java.home=/nix/store/zmj3m7wrgqf340vqd4v90w8dw371vhjg-openjdk-17.0.7+7/lib/openjdk --debug 2>&1 | grep -iE "libsignal" > gradle-network.log



echo "==> [5/6] Copying app bundle and generating device-specific APKs..."
cp app/build/outputs/bundle/playProdRelease/Signal-Android-play-prod-release.aab \
  "$WORK_DIR/apks-i-built/bundle.aab"

# cd "$WORK_DIR/apks-i-built"
# bundletool build-apks \
#   --bundle=bundle.aab \
#   --output-format=DIRECTORY \
#   --output=apks \
#   --connected-device

# # Flatten APKs into apks-i-built/ for easier comparison
# cp apks/splits/base-master.apk "$WORK_DIR/apks-i-built/"
# cp apks/splits/base-*.apk      "$WORK_DIR/apks-i-built/" 2>/dev/null || true

# echo "==> [6/6] Pulling APKs from connected device..."
# cd "$WORK_DIR"
# adb shell pm path org.thoughtcrime.securesms \
#   | sed 's/package://' \
#   | xargs -I{} adb pull {} apks-from-device/

# echo ""
# echo "==> Comparing APKs..."
# APKDIFF=~/Signal-Android/reproducible-builds/apkdiff

# cd "$APKDIFF"
# uv sync

# uv run apkdiff.py \
#   "$WORK_DIR/apks-i-built/base-master.apk" \
#   "$WORK_DIR/apks-from-device/base.apk"

# # Compare architecture and density splits (filenames vary by device)
# for built in "$WORK_DIR"/apks-i-built/base-*.apk; do
#   filename=$(basename "$built")
#   suffix="${filename#base-}"  # e.g. arm64-v8a.apk
#   device_apk="$WORK_DIR/apks-from-device/split_config.${suffix}"
#   if [[ -f "$device_apk" ]]; then
#     uv run apkdiff.py "$built" "$device_apk"
#   else
#     echo "  [SKIP] No matching device APK found for: $filename"
#   fi
# done

# echo ""
# echo "Done! If all comparisons printed 'APKs match!' your build is verified."
