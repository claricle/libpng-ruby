# Changelog

All notable changes to the `libpng` Ruby gem are documented here.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

This gem follows a `{LIBPNG_VERSION}.{LIBPNG_RUBY_ITERATION}` version
scheme. `LIBPNG_VERSION` is the upstream libpng release; `ITERATION`
bumps for Ruby-side changes and resets to 0 when LIBPNG_VERSION bumps.

## [1.6.58.8] - 2026-12-28

### Changed
- OHOS (`aarch64-linux-ohos`) builds now use a pinned, digest-locked OHOS
  NDK + LLVM-19 toolchain pulled from the `ghcr.io/claricle/ohos-ndk` OCI
  artifact (`ext/ohos/toolchain.lock`) and verified by SHA-256 before
  extraction. The OpenHarmony `daily_build` API is no longer consulted in
  the build path (a weekly refresh workflow probes it and opens a digest
  bump PR). The OHOS leg is blocking again (`continue-on-error` removed)
  and ships the `aarch64-linux-ohos` platform gem.

## [1.6.58.7] - 2026-12-26

### Changed
- CI: Ruby 4.1 is now tested on `ubuntu-latest` and `macos-latest` (the
  shared matrix excludes Windows until ruby/setup-ruby ships a Windows
  4.1 build).
- CI: every `ruby/setup-ruby@master` reference is now the floating
  `ruby/setup-ruby@v1` (v1.350.0+ ships the Ruby 4.1.0 builds).

## [1.6.58.6] - 2026-07-26

### Changed
- **OHOS (`aarch64-linux-ohos`) is now cross-compiled with the official OHOS
  NDK** (Huawei's `ohos.toolchain.cmake` + LLVM-19 clang), replacing the
  1.6.58.4/.5 approach of shipping Alpine-built musl bytes labeled as OHOS.

  The build runs on `ubuntu-24.04-arm`. The OHOS NDK clang is an x86_64
  binary and runs transparently via `binfmt_misc` + `qemu-user-static`.
  zlib is built statically with the same toolchain and linked into
  `libpng16.so` (avoids the OHOS non-standard zlib SONAME
  `libshared_libz.z.so`). The freshly built `.so` is code-signed with
  `binary-sign-tool sign -selfSign 1` (mandatory for runtime loading on
  production OHOS devices).

  Verification: the signed `.so` is loaded by a smoke-test binary inside
  real OHOS userland (the `dockerharmony` container running natively on
  the same arm64 host -- no qemu). Build fails if the smoke test fails.

### Added
- `lib/libpng/ohos.rb`, `lib/libpng/ohos/{ndk,zlib_builder,code_signer,recipe}.rb`
  -- OHOS cross-compile support. Lazy-loaded only when building for OHOS.
  - `Libpng::OHOS::NDK` -- pure-data class for NDK path discovery.
  - `Libpng::OHOS::ZlibBuilder < MiniPortileCMake` -- static zlib build.
  - `Libpng::OHOS::CodeSigner` -- wraps `binary-sign-tool`.
  - `Libpng::OHOS::Recipe < Libpng::Recipe` -- orchestrates the OHOS build.
- `lib/libpng/recipe.rb`: `Recipe.for_target(platform)` factory -- OCP seam
  that returns `OHOS::Recipe` for `*-ohos` targets, base `Recipe` otherwise.
- `ext/ohos/setup-ndk.sh` -- downloads OHOS SDK + LLVM-19 via daily_build API
  (adapted from ohos-node's `build.sh`).
- `ext/ohos/smoke-test.c` -- minimal libpng round-trip test for dockerharmony.
- `ext/ohos/verify-prepare.sh` -- cross-compiles smoke-test with NDK clang,
  bundles signed `.so` + SONAME symlinks (fixes PR #12's symlink bug).
- 49 new specs under `spec/ohos/` + `spec/recipe_factory_spec.rb`.

### Caveats
- The 1.6.58.4/.5 OHOS gems shipped Alpine-built bytes without NDK
  verification. This version is the first with proper OHOS NDK
  cross-compilation + signing.
- Code signing uses `-selfSign 1` (self-signed). Sufficient for OHOS
  userland load. Production deployment on Huawei-managed hardware may
  require re-signing with an enrolled cert.

### Superseded
- PR #11 (closed) -- hand-written `toolchain.cmake` + system CMake. Replaced
  by NDK's bundled `ohos.toolchain.cmake`.
- PR #12 (closed) -- dockerharmony verification of Alpine bytes. The
  verification step is reused here; the Alpine-built `.so` is replaced
  with the NDK-built, signed one.

## [1.6.58.5] - 2026-07-26

### Added
- **Write-side metadata on `encode_standard`**. Six new keyword options:
  - `text:` -- `Hash<String,String>` of tEXt/iTXt entries. Non-ASCII
    values automatically use iTXt (UTF-8) instead of tEXt (Latin-1).
  - `gamma:` -- `Float` file gamma (e.g. `0.45455` for sRGB).
  - `srgb_intent:` -- `Integer 0..3` rendering intent.
  - `chromaticities:` -- `Hash` with the 8 cHRM primaries.
  - `icc_profile:` -- `Hash` with `:name` and `:data` for an ICC
    color profile (libpng compresses internally).
  - `phys:` -- `Hash` with `:pixels_per_unit_x/y` and `:unit`
    (`0` unknown, `1` meters).
- **`pHYs` chunk read support**. `Libpng::ChunkWalker#phys_chunk`
  returns a Hash with `:pixels_per_unit_x/y`, `:unit`, and (when
  `unit==1`) computed `:dpi_x/y`. `DecodedImage#phys` is populated
  by both decode paths.
- **`Libpng.decode_standard`** -- standard libpng read API
  (`png_create_read_struct` -> `png_read_info` -> transforms ->
  `png_read_image`). Counterpart to `encode_standard`; gives
  callers explicit control over which transforms apply
  (palette-to-RGB, gray-to-RGB, alpha add/strip, 16-to-8 demotion,
  interlace handling). Returns the same `DecodedImage` shape as
  `decode`, so metadata access is uniform across both decode paths.
- New classes/modules: `Libpng::StandardDecoder`,
  `Libpng::MetadataWriter`, `Libpng::TextWriter`, `Libpng::TextEntry`.
- 27 new specs across `spec/write_metadata_spec.rb` (round-trips for
  every metadata type + validation errors) and
  `spec/standard_decoder_spec.rb` (transform coverage + Ractor safety).

### Fixed
- Internal: refactored `StandardEncoder` to delegate metadata writing
  to `MetadataWriter`. Class length back under rubocop limits.
- Corrected `FILLER_BEFORE`/`FILLER_AFTER` constant values (the code
  had them swapped -- libpng uses `BEFORE=0, AFTER=1`).

## [1.6.58.4] - 2026-07-26

### Added
- `Libpng::ChunkWalker#text_chunks` -- parses `tEXt`, `zTXt`, and `iTXt`
  chunks into a flat Hash of keyword -> UTF-8 String. zTXt values are
  zlib-inflated; tEXt/zTXt values are transcoded from Latin-1 to UTF-8;
  iTXt values stay UTF-8 (with optional compression). Malformed chunks
  are silently skipped so a single broken entry doesn't poison the rest
  of the decode.
- `Libpng::ChunkWalker#color_chunks` -- parses `gAMA`, `cHRM`, `sRGB`,
  and `iCCP` chunks into a Hash with Symbol keys (`:gamma`,
  `:white_point_x/y`, `:red_x/y`, `:green_x/y`, `:blue_x/y`,
  `:srgb_intent`, `:icc_profile_name`, `:icc_profile`). iCCP profiles
  are zlib-decompressed into raw binary bytes for downstream ICC
  libraries.
- `Libpng::DecodedImage#text` and `#color` -- new keyword Struct fields,
  populated by `Libpng.decode` via the new ChunkWalker accessors. Both
  default to an empty Hash when the source PNG has no relevant chunks.
- New platform: `aarch64-linux-ohos` (OpenHarmony / Huawei HarmonyOS PC).
  OHOS is musl-based arm64 -- the resulting shared library is
  byte-compatible with `aarch64-linux-musl`; only the gem's platform
  label differs so RubyGems on OHOS selects the right variant. Built in
  the same Alpine container as the musl gem.
- Specs: 24 new specs across `spec/text_chunk_spec.rb` and
  `spec/color_metadata_spec.rb` covering all 7 chunk types, malformed
  input handling, Ractor moving, and end-to-end metadata exposure on
  `DecodedImage`.

## [1.6.58.3] - 2026-07-26

### Added
- `Libpng.encode_standard` -- standard libpng write API
  (`png_create_write_struct` -> `png_set_IHDR` -> `png_set_rows` ->
  `png_write_png(PNG_TRANSFORM_IDENTITY)`). Mirrors libemf2svg's
  `rgb2png` byte layout and emits only IHDR/IDAT/IEND directly (no
  post-hoc chunk stripping).
- `interlace:` option on `encode_standard` -- `:none` (default) or
  `:adam7`.
- `bit_depth:` option on `encode_standard` -- 8 (default) or 16 for
  RGB/RGBA/GRAY.
- `pixel_format: :palette` with `palette:` option on `encode_standard` --
  emits PNG_COLOR_TYPE_PALETTE via `png_set_PLTE` (and `png_set_tRNS`
  when any palette entry has alpha).
- `Libpng::DecodedImage#bit_depth`, `#color_type`, `#interlace` -- IHDR
  metadata fields populated by walking the source PNG after decode.
- `Libpng::ChunkWalker` -- public class for walking PNG chunks:
  `#each_chunk`, `#strip_ancillary`, `#ihdr_fields`.
- `Libpng::BytesPerPixel` -- pure-data helper module mapping formats
  and color types to bytes-per-pixel (8- and 16-bit aware).
- Architecture refactor: split the monolithic `lib/libpng.rb` (466
  lines) into MECE per-concern files using Ruby `autoload`. New files:
  `lib/libpng/error.rb`, `decoded_image.rb`, `chunk_walker.rb`,
  `bytes_per_pixel.rb`, `simplified_encoder.rb`,
  `simplified_decoder.rb`, `standard_encoder.rb`. Public API
  unchanged.
- Specs: malformed-input suite, encode_standard Ractor suite,
  benchmark suite, options suite for interlace/bit_depth/palette,
  metadata suite for DecodedImage + ChunkWalker.

### Changed
- `mini_portile2` dependency bumped from `~> 2.6` to `~> 2.8`.
- Removed all `require_relative` from library code in favor of
  `autoload` (per project code-quality rules).
- `ext/extconf.rb` now triggers `Libpng::Recipe` autoload via
  `require 'libpng'` instead of reaching into `lib/libpng/recipe.rb`
  directly.

### Fixed
- Filter option documentation: clarified that `:default`, `:adaptive`,
  and `:all` produce byte-identical output but exercise different
  libpng code paths. `:none` forces no filtering.
- Removed redundant `.dup.freeze` on `LIBPNG_VER_STRING_C` (the source
  string is already a frozen literal).

## [1.6.58.2] - 2026-07-26

### Added
- `Libpng.encode_standard` initial release -- standard libpng write
  API with memory-stream output via `png_set_write_fn` FFI callback
  (no Tempfile), filter control, compression level control, and error
  handling via `png_set_error_fn` callback.
- Specs: 32 specs covering encode_standard round-trips, filter
  variants, compression levels, chunk-layout assertions, parity check
  against simplified `encode`.

## [1.6.58.1] - 2026-07-25

### Added
- Full platform coverage: `aarch64-linux-musl`, `aarch64-linux` (native
  on `ubuntu-24.04-arm`), `aarch64-mingw-ucrt` (native on
  `windows-11-arm`), `x86_64-linux-musl` (Alpine via `docker run`).
- `step-security/msvc-dev-cmd@v1` replaces deleted `ilammy/msvc-dev-tools`
  action.
- Release workflow tolerates already-published gems (skip-on-conflict).
- Specs: Ractor safety suite for `encode` and `decode` (Ruby 3.x and 4.0).

### Fixed
- `ext/extconf.rb` now emits a dummy Makefile so RubyGems is satisfied
  when installing the source (`ruby` platform) gem.
- Recipe globs `{bin,lib}/libpng16*.dll` on Windows (CMake's
  GNUInstallDirs puts the .dll in `bin/`, not `lib/`).
- Alpine build runs inside `docker run` (not the `container:` field)
  so it works on arm64 Ubuntu runners.
- `git config --global --add safe.directory /work` in Alpine container
  so `git ls-files` works for the gemspec.

## [1.6.58.0] - 2026-07-25

### Added
- Initial pre-compiled libpng gem. Bundles libpng 1.6.58 shared
  libraries for x86_64 Linux, x86_64 macOS, arm64 macOS, x64 Windows
  (MSVCRT and UCRT).
- `Libpng.encode` / `Libpng.decode` -- simplified API binding via FFI.
- `strip_colorspace:` option on `encode` to drop sRGB/gAMA chunks the
  simplified API emits by default.
- `convert_to_8bit:` option on `encode` for 16-bit input.
- MiniPortile-based recipe for building libpng from source when
  installing the platform-agnostic `ruby` gem.
