#!/usr/bin/env bash
# Assembles the vendored OHOS NDK toolchain tarball (ohos-ndk.tar.gz) from its
# pinned upstream sources. Used by the "ohos-toolchain" workflow to publish a
# new digest-locked OCI artifact to ghcr.io/claricle/ohos-ndk.
#
# Inputs (environment):
#   SDK_SOURCE_URL     OpenHarmony SDK tarball (ohos-sdk/{linux,...}/*.zip)
#   SDK_SOURCE_SHA256  sha256 of SDK_SOURCE_URL
#   LLVM_SOURCE_URL    LLVM-19 toolchain tarball; either the OpenHarmony
#                      daily_build LLVM-19 tarball (llvm-linux-x86_64.tar.gz
#                      + ohos-sysroot.tar.gz inside) or the OpenHarmony
#                      compiler-mirror clang tarball (bin/lib/include at
#                      top level behind a single directory)
#   LLVM_SOURCE_SHA256 sha256 of LLVM_SOURCE_URL
#   SYSROOT_SOURCE     "sdk" (merge the SDK's native/sysroot into the
#                      per-arch layout clang expects) or "llvm" (the
#                      LLVM-19 tarball ships ohos-sysroot.tar.gz)
#   OUT                output path (default: $PWD/ohos-ndk.tar.gz)
#
# Output tarball layout (extracted at the prefix root by setup-ndk.sh):
#   ohos-sdk/linux/toolchains/...   binary-sign-tool etc. (SDK toolchains zip)
#   ohos-sdk/linux/native/...       ohos.toolchain.cmake, bundled cmake, llvm
#   llvm-19/llvm/...                LLVM-19 clang
#   llvm-19/sysroot/aarch64-linux-ohos/...  per-arch sysroot (headers + libs)
set -euo pipefail

: "${SDK_SOURCE_URL:?SDK_SOURCE_URL required}"
: "${SDK_SOURCE_SHA256:?SDK_SOURCE_SHA256 required}"
: "${LLVM_SOURCE_URL:?LLVM_SOURCE_URL required}"
: "${LLVM_SOURCE_SHA256:?LLVM_SOURCE_SHA256 required}"
SYSROOT_SOURCE="${SYSROOT_SOURCE:-sdk}"
OUT="${OUT:-$PWD/ohos-ndk.tar.gz}"
WORK="${WORK:-$(mktemp -d "${TMPDIR:-/tmp}/ohos-toolchain.XXXXXX")}"
mkdir -p "$WORK" "$(dirname "$OUT")"

verify_sha() {
  actual=$(sha256sum "$1" | awk '{print $1}')
  if [ "$actual" != "$2" ]; then
    echo "toolchain-pack: SHA-256 mismatch for $1" >&2
    echo "  expected: $2" >&2
    echo "  actual:   $actual" >&2
    exit 1
  fi
  echo "toolchain-pack: verified $(basename "$1") ($actual)"
}

dl() {
  curl --retry 5 --retry-delay 10 --retry-all-errors -fsSL "$1" -o "$2"
}

STAGE="$WORK/stage"
rm -rf "$STAGE"
mkdir -p "$STAGE/ohos-sdk/linux"

echo "toolchain-pack: downloading SDK: $SDK_SOURCE_URL"
dl "$SDK_SOURCE_URL" "$WORK/sdk.tar.gz"
verify_sha "$WORK/sdk.tar.gz" "$SDK_SOURCE_SHA256"

echo "toolchain-pack: extracting linux SDK zips (toolchains + native)"
mkdir -p "$WORK/sdkzips"
tar -xzf "$WORK/sdk.tar.gz" -C "$WORK/sdkzips" --wildcards \
  'ohos-sdk/linux/toolchains-*.zip' 'ohos-sdk/linux/native-*.zip'
rm -f "$WORK/sdk.tar.gz"
ls -la "$WORK/sdkzips/ohos-sdk/linux/" >&2
for z in "$WORK/sdkzips/ohos-sdk/linux/"*.zip; do
  unzip -qo "$z" -d "$STAGE/ohos-sdk/linux"
done
rm -rf "$WORK/sdkzips"

echo "toolchain-pack: downloading LLVM-19: $LLVM_SOURCE_URL"
dl "$LLVM_SOURCE_URL" "$WORK/llvm.tar.gz"
verify_sha "$WORK/llvm.tar.gz" "$LLVM_SOURCE_SHA256"

# Daily_build LLVM-19 tarballs ship llvm-linux-x86_64.tar.gz + ohos-sysroot.tar.gz
# at the top level; the compiler-mirror clang tarball is the SDK-shaped tree
# behind one top-level directory. (Empty the list into a file: piping tar to
# `grep -q` would trip `set -o pipefail` via tar's SIGPIPE.)
tar -tzf "$WORK/llvm.tar.gz" > "$WORK/llvm.list"
if grep -qE '^\./?(llvm-linux-x86_64|ohos-sysroot)\.tar\.gz$' "$WORK/llvm.list"; then
  echo "toolchain-pack: extracting daily_build LLVM-19 layout"
  mkdir -p "$STAGE/llvm-19"
  tar -xzf "$WORK/llvm.tar.gz" -C "$STAGE/llvm-19"
  ( cd "$STAGE/llvm-19" && tar -zxf llvm-linux-x86_64.tar.gz && rm -f llvm-linux-x86_64.tar.gz )
  ( cd "$STAGE/llvm-19" && tar -zxf ohos-sysroot.tar.gz && rm -f ohos-sysroot.tar.gz )
else
  echo "toolchain-pack: extracting compiler-mirror clang layout"
  mkdir -p "$STAGE/llvm-19/llvm"
  tar -zxf "$WORK/llvm.tar.gz" -C "$STAGE/llvm-19/llvm" --strip-components=1
fi
rm -f "$WORK/llvm.tar.gz"

SDK_SYSROOT="$STAGE/ohos-sdk/linux/native/sysroot"
ARCH_SYSROOT="$STAGE/llvm-19/sysroot/aarch64-linux-ohos"

if [ "$SYSROOT_SOURCE" = "sdk" ]; then
  echo "toolchain-pack: synthesizing per-arch sysroot from SDK native/sysroot"
  [ -d "$SDK_SYSROOT/usr/include/aarch64-linux-ohos" ] || {
    echo "toolchain-pack: SDK sysroot missing aarch64-linux-ohos headers" >&2
    exit 1
  }
  rm -rf "$STAGE/llvm-19/sysroot"
  mkdir -p "$ARCH_SYSROOT/usr/include" "$ARCH_SYSROOT/usr/lib"
  # Multiarch -> per-arch: the common headers stay at usr/include, the
  # arch-specific bits/ + asm/ move up into usr/include (clang --sysroot
  # for <arch>-linux-ohos looks for usr/include/bits/alltypes.h).
  cp -a "$SDK_SYSROOT/usr/include/." "$ARCH_SYSROOT/usr/include/"
  cp -a "$SDK_SYSROOT/usr/include/aarch64-linux-ohos/." "$ARCH_SYSROOT/usr/include/"
  rm -rf "$ARCH_SYSROOT/usr/include/aarch64-linux-ohos"
  cp -a "$SDK_SYSROOT/usr/lib/aarch64-linux-ohos" "$ARCH_SYSROOT/usr/lib/"
fi

# The SDK's multiarch sysroot is replaced by the per-arch symlink created by
# setup-ndk.sh after extraction; don't ship it in the artifact.
rm -rf "$SDK_SYSROOT"

echo "toolchain-pack: checking artifact layout"
for f in \
  "$STAGE/ohos-sdk/linux/toolchains/lib/binary-sign-tool" \
  "$STAGE/ohos-sdk/linux/native/build/cmake/ohos.toolchain.cmake" \
  "$STAGE/ohos-sdk/linux/native/build-tools/cmake/bin/cmake" \
  "$STAGE/llvm-19/llvm/bin/aarch64-unknown-linux-ohos-clang" \
  "$ARCH_SYSROOT/usr/include/bits/alltypes.h" \
  "$ARCH_SYSROOT/usr/lib/aarch64-linux-ohos/libc.so"; do
  if [ ! -e "$f" ]; then
    echo "toolchain-pack: missing expected path: $f" >&2
    exit 1
  fi
done

echo "toolchain-pack: writing $OUT"
tar -C "$STAGE" --sort=name --mtime='UTC 2020-01-01' \
  --owner=0 --group=0 --numeric-owner -cf - ohos-sdk llvm-19 \
  | gzip -n -1 > "$OUT"

ARTIFACT_SHA256=$(sha256sum "$OUT" | awk '{print $1}')
ARTIFACT_SIZE=$(stat -c %s "$OUT")
echo "ARTIFACT_SHA256=$ARTIFACT_SHA256"
echo "ARTIFACT_SIZE=$ARTIFACT_SIZE"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    echo "artifact_sha256=$ARTIFACT_SHA256"
    echo "artifact_size=$ARTIFACT_SIZE"
  } >> "$GITHUB_OUTPUT"
fi
