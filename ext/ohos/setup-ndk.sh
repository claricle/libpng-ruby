#!/bin/sh
# Downloads the pinned OHOS NDK toolchain (ohos-sdk + LLVM-19 + sysroot) into
# a prefix dir, from the digest-locked OCI artifact recorded in
# ext/ohos/toolchain.lock.
#
# Builds never query OpenHarmony's daily_build API: the pinned artifact in
# ghcr.io/claricle/ohos-ndk is pulled by manifest digest and its layer is
# SHA-256 verified before extraction. The scheduled "ohos-toolchain" workflow
# (.github/workflows/ohos-toolchain.yml) is the only place that discovers
# newer daily_build snapshots, republishes the artifact and opens a PR
# bumping toolchain.lock.
#
# Requires: oras (https://oras.land/cli/; oras-project/setup-oras in CI),
# tar, and either sha256sum or shasum. If the ghcr package is private, run
#   oras login ghcr.io
# once beforehand.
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
: "${OCI_REPOSITORY:?toolchain.lock must define OCI_REPOSITORY}"
: "${OCI_DIGEST:?toolchain.lock must define OCI_DIGEST}"
: "${ARTIFACT_SHA256:?toolchain.lock must define ARTIFACT_SHA256}"

command -v oras >/dev/null || {
  echo "setup-ndk: oras required (https://oras.land/cli/; oras-project/setup-oras in CI)" >&2
  exit 1
}
command -v tar >/dev/null || { echo "setup-ndk: tar required" >&2; exit 1; }

mkdir -p "$PREFIX"
TMP=$(mktemp -d "$PREFIX/.setup-ndk.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

echo "setup-ndk: pulling ${OCI_REPOSITORY}@${OCI_DIGEST}"
( cd "$TMP" && oras pull "${OCI_REPOSITORY}@${OCI_DIGEST}" )

ARTIFACT="$TMP/ohos-ndk.tar.gz"
[ -f "$ARTIFACT" ] || {
  echo "setup-ndk: OCI artifact did not contain ohos-ndk.tar.gz" >&2
  ls -la "$TMP" >&2
  exit 1
}

if command -v sha256sum >/dev/null 2>&1; then
  ACTUAL_SHA=$(sha256sum "$ARTIFACT" | awk '{print $1}')
else
  ACTUAL_SHA=$(shasum -a 256 "$ARTIFACT" | awk '{print $1}')
fi
if [ "$ACTUAL_SHA" != "$ARTIFACT_SHA256" ]; then
  echo "setup-ndk: SHA-256 mismatch for ohos-ndk.tar.gz" >&2
  echo "  expected: $ARTIFACT_SHA256" >&2
  echo "  actual:   $ACTUAL_SHA" >&2
  exit 1
fi
echo "setup-ndk: verified SHA-256 $ACTUAL_SHA"

# The tarball holds the complete layout:
#   ohos-sdk/linux/{toolchains,native}/  (binary-sign-tool, ohos.toolchain.cmake,
#                                         bundled cmake + llvm)
#   llvm-19/llvm/                        (LLVM-19 clang)
#   llvm-19/sysroot/aarch64-linux-ohos/  (per-arch sysroot: headers + libs)
tar -zxf "$ARTIFACT" -C "$PREFIX"

echo "setup-ndk: NDK ready at $PREFIX"
# The OHOS toolchain (ohos.toolchain.cmake) resolves CMAKE_SYSROOT relative
# to its own location: ohos-sdk/linux/native/sysroot/. The SDK's own sysroot
# uses the MULTIARCH layout (usr/include/aarch64-linux-ohos/bits/...), but
# the toolchain expects the PER-ARCH layout (usr/include/bits/...). Point
# native/sysroot at the artifact's per-arch aarch64-linux-ohos sysroot.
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
