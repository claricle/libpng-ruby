#!/bin/sh
# Downloads the pinned OHOS NDK toolchain (ohos-sdk + LLVM-19 + sysroot) into
# a prefix dir, from the sha256-pinned openharmony-rs community mirror
# releases recorded in ext/ohos/toolchain.lock.
#
# Builds never query OpenHarmony's daily_build API: the exact upstream
# tarballs (the SDK split into .aa/.ab release assets, and the compiler-mirror
# clang tarball) are downloaded from GitHub Releases by the pinned repo/tag
# and verified against the SHA-256 pins in toolchain.lock before extraction.
# The scheduled "ohos-toolchain" workflow (.github/workflows/ohos-toolchain.yml)
# compares the mirrors' latest releases with toolchain.lock and opens a
# PR/issue when a newer toolchain becomes available.
#
# Requires: curl, tar (GNU tar, for --wildcards), unzip, and either
# sha256sum or shasum. All are preinstalled on the GitHub-hosted Ubuntu
# runners used by CI (the workflows also apt-install file + unzip).
#
# Idempotent: skips if the destination already has the critical files.
#
# Usage:
#   ./setup-ndk.sh [--prefix <dir>]
# Default prefix: $PWD/ext/ohos/ndk
set -e

PREFIX="$PWD/ext/ohos/ndk"
while [ $# -gt 0 ]; do
  case "$1" in
    --prefix) PREFIX="$2"; shift 2 ;;
    *) echo "setup-ndk: unknown arg: $1" >&2; exit 2 ;;
  esac
done

# Resolve to an absolute path so the relative sysroot symlink below is
# created correctly (and still resolves when the tree is mounted inside the
# docker build container at a different path).
mkdir -p "$PREFIX"
PREFIX="$(cd "$PREFIX" && pwd)"

SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd)
LOCK="${NDK_TOOLCHAIN_LOCK:-$SCRIPT_DIR/toolchain.lock}"

SDK_DIR="$PREFIX/ohos-sdk/linux"
LLVM_DIR="$PREFIX/llvm-19/llvm"
SYSROOT_DIR="$PREFIX/llvm-19/sysroot"
ARCH_SYSROOT="$SYSROOT_DIR/aarch64-linux-ohos"

# Critical-path checks. If all of them exist, declare victory.
if [ -f "$SDK_DIR/toolchains/lib/binary-sign-tool" ] \
  && [ -f "$SDK_DIR/native/build/cmake/ohos.toolchain.cmake" ] \
  && [ -f "$LLVM_DIR/bin/aarch64-unknown-linux-ohos-clang" ] \
  && [ -d "$ARCH_SYSROOT/usr/lib/aarch64-linux-ohos" ] \
  && [ -L "$SDK_DIR/native/sysroot" ]; then
  echo "setup-ndk: NDK already present at $PREFIX"
  exit 0
fi

[ -f "$LOCK" ] || { echo "setup-ndk: missing toolchain lock file: $LOCK" >&2; exit 1; }
# shellcheck disable=SC1090
. "$LOCK"
: "${SDK_RELEASE_REPO:?toolchain.lock must define SDK_RELEASE_REPO}"
: "${SDK_RELEASE_TAG:?toolchain.lock must define SDK_RELEASE_TAG}"
: "${SDK_ASSET_PREFIX:?toolchain.lock must define SDK_ASSET_PREFIX}"
: "${SDK_SOURCE_SHA256:?toolchain.lock must define SDK_SOURCE_SHA256}"
: "${LLVM_RELEASE_REPO:?toolchain.lock must define LLVM_RELEASE_REPO}"
: "${LLVM_RELEASE_TAG:?toolchain.lock must define LLVM_RELEASE_TAG}"
: "${LLVM_ASSET:?toolchain.lock must define LLVM_ASSET}"
: "${LLVM_SOURCE_SHA256:?toolchain.lock must define LLVM_SOURCE_SHA256}"

for tool in curl tar unzip; do
  command -v "$tool" >/dev/null || { echo "setup-ndk: $tool required" >&2; exit 1; }
done

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

download() {
  curl --retry 5 --retry-delay 10 --retry-all-errors -fsSL "$1" -o "$2"
}

mkdir -p "$PREFIX"
TMP=$(mktemp -d "$PREFIX/.setup-ndk.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

# --- OHOS SDK: split across two release assets (.aa + .ab) ---
SDK_BASE_URL="https://github.com/${SDK_RELEASE_REPO}/releases/download/${SDK_RELEASE_TAG}/${SDK_ASSET_PREFIX}"
SDK_TAR="$TMP/sdk.tar.gz"
echo "setup-ndk: downloading OHOS SDK ${SDK_VERSION} from ${SDK_RELEASE_REPO}@${SDK_RELEASE_TAG}"
download "${SDK_BASE_URL}.aa" "$TMP/sdk.tar.gz.aa"
download "${SDK_BASE_URL}.ab" "$TMP/sdk.tar.gz.ab"
# Concatenate in place, dropping each part as soon as it has been appended
# (~3.4 GB combined; keeping only one copy keeps the peak disk use down).
: > "$SDK_TAR"
for part in "$TMP/sdk.tar.gz.aa" "$TMP/sdk.tar.gz.ab"; do
  cat "$part" >> "$SDK_TAR"
  rm -f "$part"
done

ACTUAL_SHA=$(sha256_of "$SDK_TAR")
if [ "$ACTUAL_SHA" != "$SDK_SOURCE_SHA256" ]; then
  echo "setup-ndk: SHA-256 mismatch for ${SDK_ASSET_PREFIX}" >&2
  echo "  expected: $SDK_SOURCE_SHA256" >&2
  echo "  actual:   $ACTUAL_SHA" >&2
  exit 1
fi
echo "setup-ndk: verified SDK SHA-256 $ACTUAL_SHA"

# Extract only the linux SDK zips (toolchains + native) from the combined
# tarball. The zips carry binary-sign-tool, ohos.toolchain.cmake, the
# bundled cmake and the multiarch sysroot.
echo "setup-ndk: extracting linux SDK zips (toolchains + native)"
mkdir -p "$TMP/sdkzips"
tar -xzf "$SDK_TAR" -C "$TMP/sdkzips" --wildcards \
  'ohos-sdk/linux/toolchains-*.zip' 'ohos-sdk/linux/native-*.zip'
rm -f "$SDK_TAR"
ls -la "$TMP/sdkzips/ohos-sdk/linux/" >&2
mkdir -p "$SDK_DIR"
for z in "$TMP/sdkzips/ohos-sdk/linux/"*.zip; do
  unzip -qo "$z" -d "$SDK_DIR"
done
rm -rf "$TMP/sdkzips"

# --- LLVM-19 clang toolchain (SDK-shaped tree behind one top-level dir) ---
LLVM_URL="https://github.com/${LLVM_RELEASE_REPO}/releases/download/${LLVM_RELEASE_TAG}/${LLVM_ASSET}"
LLVM_TAR="$TMP/llvm.tar.gz"
echo "setup-ndk: downloading LLVM ${LLVM_VERSION} from ${LLVM_RELEASE_REPO}@${LLVM_RELEASE_TAG}"
download "$LLVM_URL" "$LLVM_TAR"
ACTUAL_SHA=$(sha256_of "$LLVM_TAR")
if [ "$ACTUAL_SHA" != "$LLVM_SOURCE_SHA256" ]; then
  echo "setup-ndk: SHA-256 mismatch for ${LLVM_ASSET}" >&2
  echo "  expected: $LLVM_SOURCE_SHA256" >&2
  echo "  actual:   $ACTUAL_SHA" >&2
  exit 1
fi
echo "setup-ndk: verified LLVM SHA-256 $ACTUAL_SHA"
mkdir -p "$LLVM_DIR"
tar -zxf "$LLVM_TAR" -C "$LLVM_DIR" --strip-components=1
rm -f "$LLVM_TAR"

# --- Synthesize the per-arch sysroot from the SDK's multiarch sysroot ---
SDK_SYSROOT="$SDK_DIR/native/sysroot"
if [ "${SYSROOT_SOURCE:-sdk}" = "sdk" ]; then
  echo "setup-ndk: synthesizing per-arch sysroot from SDK native/sysroot"
  [ -d "$SDK_SYSROOT/usr/include/aarch64-linux-ohos" ] || {
    echo "setup-ndk: SDK sysroot missing aarch64-linux-ohos headers" >&2
    exit 1
  }
  rm -rf "$SYSROOT_DIR"
  mkdir -p "$ARCH_SYSROOT/usr/include" "$ARCH_SYSROOT/usr/lib"
  # Multiarch -> per-arch: the common headers stay at usr/include, the
  # arch-specific bits/ + asm/ move up into usr/include (clang --sysroot
  # for <arch>-linux-ohos looks for usr/include/bits/alltypes.h).
  cp -a "$SDK_SYSROOT/usr/include/." "$ARCH_SYSROOT/usr/include/"
  cp -a "$SDK_SYSROOT/usr/include/aarch64-linux-ohos/." "$ARCH_SYSROOT/usr/include/"
  rm -rf "$ARCH_SYSROOT/usr/include/aarch64-linux-ohos"
  cp -a "$SDK_SYSROOT/usr/lib/aarch64-linux-ohos" "$ARCH_SYSROOT/usr/lib/"
fi

echo "setup-ndk: checking layout"
for f in \
  "$SDK_DIR/toolchains/lib/binary-sign-tool" \
  "$SDK_DIR/native/build/cmake/ohos.toolchain.cmake" \
  "$SDK_DIR/native/build-tools/cmake/bin/cmake" \
  "$LLVM_DIR/bin/aarch64-unknown-linux-ohos-clang" \
  "$ARCH_SYSROOT/usr/include/bits/alltypes.h" \
  "$ARCH_SYSROOT/usr/lib/aarch64-linux-ohos/libc.so"; do
  if [ ! -e "$f" ]; then
    echo "setup-ndk: missing expected path: $f" >&2
    exit 1
  fi
done

echo "setup-ndk: NDK ready at $PREFIX"
# The OHOS toolchain (ohos.toolchain.cmake) resolves CMAKE_SYSROOT relative
# to its own location: ohos-sdk/linux/native/sysroot/. The SDK's own sysroot
# uses the MULTIARCH layout (usr/include/aarch64-linux-ohos/bits/...), but
# the toolchain expects the PER-ARCH layout (usr/include/bits/...). Point
# native/sysroot at the synthesized per-arch aarch64-linux-ohos sysroot.
#
# IMPORTANT: use a RELATIVE symlink target. The build itself runs inside a
# docker container that mounts $PREFIX at a different absolute path (/work/...)
# than the host. An absolute target would dangle inside the container; a
# relative target resolves correctly in both contexts.
NATIVE_DIR="$SDK_DIR/native"
if [ -d "$ARCH_SYSROOT/usr/include" ] && [ -d "$NATIVE_DIR" ]; then
  rm -rf "$NATIVE_DIR/sysroot"
  ln -s "../../../llvm-19/sysroot/aarch64-linux-ohos" "$NATIVE_DIR/sysroot"
else
  echo "setup-ndk: WARNING - $ARCH_SYSROOT missing; SDK sysroot will be incomplete"
fi
echo "setup-ndk: locating critical files..."
find "$PREFIX" -maxdepth 9 \( -name 'ohos.toolchain.cmake' -o -name 'binary-sign-tool' -o -name 'aarch64-unknown-linux-ohos-clang' -o -name 'alltypes.h' \) -print | head -20
echo "setup-ndk: SDK sysroot is symlink to:"
readlink "$SDK_DIR/native/sysroot" 2>&1 || echo "(not a symlink)"
echo "setup-ndk: SDK sysroot/usr/lib/ contents:"
ls "$SDK_DIR/native/sysroot/usr/lib" 2>&1 | head -10
