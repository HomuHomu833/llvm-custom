#!/usr/bin/env bash
# Build LLVM/clang for one cross target. Driven entirely by env vars so it runs
# identically in CI and in `docker run`.
#
#   PLATFORM    bionic | linux | bsd | windows | macos
#   TARGET      target triple, e.g.
#                 aarch64-linux-android        (bionic)
#                 x86_64-linux-gnu / -musl     (linux)
#                 aarch64-freebsd-none         (bsd)
#                 x86_64-w64-mingw32           (windows)
#                 arm64-apple-darwin           (macos)
#   PROJECTS    LLVM_ENABLE_PROJECTS (default: bolt;clang;clang-tools-extra;lld;polly)
#   ROOTDIR     work dir (default: cwd)
#   ANDROID_API bionic API level (default: 24, riscv64 forced to 35 if lower)
#   EXTRA_CMAKE_FLAGS  optional extra -D flags for the zstd + LLVM configures
#   LLVM_BUILD_ID      build id for the vendor string (CI passes the Actions run id)
#   LLVM_LTO           LLVM_ENABLE_LTO (default: Thin); forced off on macos
#   LLVM_PROFDATA_FILE optional PGO profile
#   TENSORFLOW_AOT_PATH  tensorflow pip dir; with MLGO_DIR it enables MLGO for
#                      targets whose triple the AOT compiler accepts
#   CLANG_VENDOR       overrides the composed vendor string outright
#   ZLIB_VERSION / ZSTD_VERSION  bundled dependency versions
#   BUILD_PROFDATA     1 = generate the PGO profile for this llvm revision and
#                      exit, instead of cross building. Needs only NDK_VERSION
#                      (via fetch-source.sh); PLATFORM/TARGET are unused.
#
# Reads $ROOTDIR/.build-env (written by fetch-source.sh) for SRC, NDK_DIR,
# LLVM_VERSION, LLVM_REV, LLVM_TARGETS, the CLANG_RELEASE the vendor string is
# "based on", and the resolved LLVM_PROFDATA_FILE / MLGO_DIR.
set -euo pipefail

ROOTDIR="${ROOTDIR:-$PWD}"
PROJECTS="${PROJECTS:-bolt;clang;clang-tools-extra;lld;polly}"
SCRIPT_DIR="$(cd -- "$(dirname -- "$0")" && pwd)"
PATCHES_DIR="${PATCHES_DIR:-$SCRIPT_DIR/../patches}"

# shellcheck disable=SC1091
[ -f "$ROOTDIR/.build-env" ] && . "$ROOTDIR/.build-env"

log() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }

# --- PGO profile generation -------------------------------------------------
# BUILD_PROFDATA=1 makes this a native instrumented build and training run
# instead of a cross build, leaving $ROOTDIR/<llvm rev>.profdata.xz behind.
#
# No stage1: this instruments a compiler to count how often clang runs each
# function, it doesn't bootstrap one. A frontend profile keys on function name
# and CFG hash, so one profile per tree serves every target built from it.
if [ "${BUILD_PROFDATA:-0}" = 1 ]; then
  : "${LLVM_REV:?set LLVM_REV (run fetch-source.sh first)}"
  PROF_BUILD="${PROF_BUILD:-$ROOTDIR/instr}"
  SRC="${SRC:-$ROOTDIR/llvm-project}"
  # The NDK's clang, not the image's: RawInstrProfReader wants an exact match
  # between the runtime that writes the raw profile and this tree's
  # llvm-profdata. The NDK is the same LLVM release as the tree; raw versions run
  # 8 for r25/r26, 9 for r27, 10 from r28 on, and the image clang only fits 10.
  _ndk_clang="${NDK_DIR:-/nonexistent}/toolchains/llvm/prebuilt/linux-x86_64/bin/clang"
  if [ -z "${PROF_CC:-}" ] && [ -x "$_ndk_clang" ]; then
    PROF_CC="$_ndk_clang"
  fi
  PROF_CC="${PROF_CC:-clang}"
  # handles both spellings: .../bin/clang -> clang++, and clang-20 -> clang++-20
  PROF_CXX="${PROF_CXX:-$(echo "$PROF_CC" | sed -E 's@clang(-[0-9]+)?$@clang++\1@')}"
  log "Instrumented build for $LLVM_REV (LLVM ${LLVM_VERSION:-?}) with $PROF_CC"
  # Only r26/r27 ship a host libclang_rt.profile; elsewhere clang links against a
  # path the NDK doesn't have. Build it from this tree rather than borrow one, so
  # the raw version still matches llvm-profdata, and ask clang for the path --
  # the resource dir moved from lib/linux to lib/<triple> around r29.
  _rt="$("$PROF_CC" -fprofile-instr-generate -x c /dev/null -o /dev/null -### 2>&1 \
         | tr ' ' '\n' | tr -d '"' | grep -m1 'libclang_rt\.profile' || true)"
  if [ -n "$_rt" ] && [ ! -f "$_rt" ]; then
    log "NDK has no host profile runtime, building it -> $_rt"
    cmake -S "$SRC/llvm" -B "$ROOTDIR/crt" -G Ninja \
      -DCMAKE_BUILD_TYPE=Release \
      -DCMAKE_C_COMPILER="$PROF_CC" -DCMAKE_CXX_COMPILER="$PROF_CXX" \
      -DLLVM_ENABLE_PROJECTS=compiler-rt \
      -DLLVM_TARGETS_TO_BUILD=X86 \
      -DCOMPILER_RT_BUILD_PROFILE=ON \
      -DCOMPILER_RT_BUILD_BUILTINS=OFF -DCOMPILER_RT_BUILD_SANITIZERS=OFF \
      -DCOMPILER_RT_BUILD_XRAY=OFF -DCOMPILER_RT_BUILD_LIBFUZZER=OFF \
      -DCOMPILER_RT_BUILD_MEMPROF=OFF -DCOMPILER_RT_BUILD_ORC=OFF \
      -DCOMPILER_RT_BUILD_CTX_PROFILE=OFF -DCOMPILER_RT_INCLUDE_TESTS=OFF
    cmake --build "$ROOTDIR/crt" --target profile
    _built="$(find "$ROOTDIR/crt" -name 'libclang_rt.profile*.a' | head -n1)"
    [ -n "$_built" ] || { echo "compiler-rt built no profile runtime" >&2; exit 1; }
    mkdir -p "$(dirname "$_rt")"
    cp "$_built" "$_rt"
  fi
  # LLVM_PROFDATA is the merge tool, not a build input, so pointing it into this
  # tree is fine: it only has to exist by the time the merge step runs, and being
  # the same revision as the instrumentation keeps the profraw format readable.
  cmake -S "$SRC/llvm" -B "$PROF_BUILD" -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DCMAKE_C_COMPILER="$PROF_CC" -DCMAKE_CXX_COMPILER="$PROF_CXX" \
    -DLLVM_ENABLE_PROJECTS=clang \
    -DLLVM_TARGETS_TO_BUILD="${LLVM_TARGETS:-AArch64;ARM;BPF;RISCV;WebAssembly;X86}" \
    -DLLVM_BUILD_INSTRUMENTED=ON \
    -DLLVM_INCLUDE_TESTS=ON \
    -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF \
    -DLLVM_ENABLE_RTTI=OFF -DLLVM_ENABLE_EH=OFF -DLLVM_ENABLE_WARNINGS=OFF \
    -DLLVM_PROFDATA="$PROF_BUILD/bin/llvm-profdata"
  cmake --build "$PROF_BUILD" --target llvm-profdata
  cmake --build "$PROF_BUILD" --target generate-profdata
  _prof="$(find "$PROF_BUILD" -name clang.profdata | head -n1)"
  [ -n "$_prof" ] || { echo "generate-profdata produced no clang.profdata" >&2; exit 1; }
  xz -T0 -c "$_prof" > "$ROOTDIR/$LLVM_REV.profdata.xz"
  log "Done -> $ROOTDIR/$LLVM_REV.profdata.xz ($(du -h "$ROOTDIR/$LLVM_REV.profdata.xz" | cut -f1))"
  exit 0
fi

: "${PLATFORM:?set PLATFORM}" "${TARGET:?set TARGET}"
SRC="${SRC:-$ROOTDIR/llvm-project}"
# Old trees lack some of the default projects (bolt arrived with LLVM 14, r20's
# split source has no polly); configure rejects a missing one, so drop it.
_projects=""
for _p in ${PROJECTS//;/ }; do
  if [ -d "$SRC/$_p" ]; then _projects="$_projects;$_p"; else log "$_p: not in this source tree, skipped"; fi
done
PROJECTS="${_projects#;}"
BUILD_DIR="${BUILD_DIR:-$ROOTDIR/build/$TARGET}"
INSTALL_DIR="${INSTALL_DIR:-$ROOTDIR/deps/$TARGET}"
OUT="${OUT:-$ROOTDIR/llvm-$TARGET}"

# Download with retries: re-run aria2c on any failure so transient GitHub errors
# recover. Pass aria2c args, e.g. fetch --dir=/tmp -o f.zip URL.
fetch() {
  local i=0
  until aria2c --console-log-level=error --check-certificate=false \
               --max-tries=5 --retry-wait=2 --connect-timeout=15 \
               --allow-overwrite=true --auto-file-renaming=false "$@"; do
    i=$((i + 1)); [ "$i" -ge 5 ] && { echo "fetch: giving up after $i attempts" >&2; return 1; }
    echo "fetch: aria2c failed, retry $i/5 in 2s..." >&2; sleep 2
  done
}

# Unpack ARCHIVE into DEST, picking the tool from the extension.
unpack() {
  case "$1" in
    *.tar.gz|*.tgz) tar -xzf "$1" -C "$2" ;;
    *.tar.xz)       tar -xJf "$1" -C "$2" ;;
    *.tar.bz2)      tar -xjf "$1" -C "$2" ;;
    *.zip)          unzip -qq -o "$1" -d "$2" ;;
    *) echo "unpack: don't know how to unpack $1" >&2; return 1 ;;
  esac
}

# Download URL to ARCHIVE and unpack it into DEST (default: the current
# directory), re-downloading when the unpack fails. ARCHIVE is removed on the
# way out. Usage: fetch_unpack URL ARCHIVE [DEST]
#
# aria2c's own retries cannot see a truncated download. Endpoints that generate
# archives on the fly, such as codeload, stream them chunked with no
# Content-Length, so there is no expected size to compare against: aria2 exits 0
# on a 600KiB truncation of a 200MiB archive and the damage surfaces later as
# "gzip: stdin: unexpected end of file". Unpacking is the only integrity check,
# so the retry wraps download and unpack together.
fetch_unpack() {
  local url="$1" archive="$2" dest="${3:-.}" i=0
  mkdir -p "$dest"
  while :; do
    rm -f "$archive" "$archive.aria2"
    if fetch --dir="$(dirname "$archive")" -o "$(basename "$archive")" "$url" \
       && unpack "$archive" "$dest"; then
      rm -f "$archive"
      return 0
    fi
    i=$((i + 1))
    [ "$i" -ge 8 ] && { echo "fetch_unpack: $url still incomplete after $i attempts" >&2; return 1; }
    echo "fetch_unpack: $(basename "$archive") came down incomplete, retry $i/8 in $((15 * i))s..." >&2
    sleep $((15 * i))
  done
}

# --- toolchain + platform-specific flags -----------------------------------
export ZIG_TARGET="$TARGET"
# ppc64le glibc: clang's IEEE-128 long double makes libc++ call
# glibc's __*ieee128 printf entries, which arrived in 2.32.
case "$TARGET" in powerpc64le-*-gnu*) export ZIG_TARGET="$TARGET.2.32" ;; esac
CROSS_CFLAGS="-fno-sanitize=undefined"; CROSS_CXXFLAGS="$CROSS_CFLAGS"; CROSS_LDFLAGS=""; SYSTEM_NAME="Linux"; TRIPLE="$TARGET"
# mips64 musl n64: trees without the muslabi64 environment read "abi64" as an OS version and
# reject the triple, so clang printed an error for every command. Plain musl is n64 already.
case "$TARGET" in *-linux-muslabi64) cat "$SRC"/llvm/include/llvm/TargetParser/Triple.h "$SRC"/llvm/include/llvm/ADT/Triple.h 2>/dev/null | grep -q MuslABI64 || TRIPLE="${TARGET%abi64}" ;; esac
# LLVM_BUILD_STATIC: ON for fully-static targets (bionic/musl), OFF otherwise.
LLVM_STATIC=OFF
# LLVM_ENABLE_PIC: OFF everywhere except macOS. arm64/arm64e Mach-O *requires* PIE.
LLVM_PIC=OFF

case "$PLATFORM" in
  bionic)
    API="${ANDROID_API:-24}"; [ "$TARGET" = riscv64-linux-android ] && [ "$API" -lt 35 ] && API=35
    TC="$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64"
    CROSS_CC="$TC/bin/${TARGET}${API}-clang"; CROSS_CXX="${CROSS_CC}++"
    CROSS_AR="$TC/bin/llvm-ar"; CROSS_RANLIB="$TC/bin/llvm-ranlib"; CROSS_STRIP="$TC/bin/llvm-strip"
    CROSS_OBJCOPY="$TC/bin/llvm-objcopy"; CROSS_LD="$TC/bin/ld"
    _gnu="${TARGET/armv7a/arm}"
    for _v in CROSS_RANLIB:ranlib CROSS_STRIP:strip CROSS_OBJCOPY:objcopy; do
      _n="${_v%%:*}"; [ -x "${!_n}" ] && continue
      _t="${_v#*:}"; _f="$(ls "$TC/bin/${_gnu}-$_t" "$NDK_DIR"/toolchains/*/prebuilt/linux-x86_64/bin/"${_gnu}-$_t" 2>/dev/null | head -n1 || true)"
      [ -n "$_f" ] && printf -v "$_n" %s "$_f"
    done
    TRIPLE="${TARGET}${API}"
    CROSS_CFLAGS="-static -fno-sanitize=undefined"; CROSS_LDFLAGS="-static -Wl,-z,max-page-size=16384"; LLVM_STATIC=ON
    # NDK r20/r21 still default to gold, which rejects clang's LTO -O levels.
    [ -x "$TC/bin/ld.lld" ] && CROSS_LDFLAGS="-fuse-ld=lld $CROSS_LDFLAGS"
    # Pre-4.14 kernels reject MADV_WIPEONFORK with EINVAL, and newer bionic's
    # arc4random aborts on that ("arc4random data MADV_WIPEONFORK failed").
    # Wrap madvise in every executable to emulate it (see the .c).
    mkdir -p "$BUILD_DIR"
    "$CROSS_CC" -O2 -fPIC -c "$PATCHES_DIR/bionic/wipeonfork_compat.c" -o "$BUILD_DIR/bionic_wipeonfork_compat.o"
    CROSS_LDFLAGS="$CROSS_LDFLAGS $BUILD_DIR/bionic_wipeonfork_compat.o -Wl,--wrap=madvise"
    # arm/arm64 executables need an 8-word-aligned PT_TLS to clear bionic's TCB
    # slots, or startup aborts with "executable's TLS segment is underaligned".
    # crtbegin only supplies that from API 29 (older official NDKs, e.g. r25,
    # left it at 8 bytes), so link our own copy in. No-op elsewhere.
    "$CROSS_CC" -c "$PATCHES_DIR/bionic/tls_align.S" -o "$BUILD_DIR/bionic_tls_align.o"
    CROSS_LDFLAGS="$CROSS_LDFLAGS $BUILD_DIR/bionic_tls_align.o"
    nm "$BUILD_DIR/bionic_tls_align.o" 2>/dev/null | grep -q __bionic_tls_align_anchor && CROSS_LDFLAGS="$CROSS_LDFLAGS -Wl,-u,__bionic_tls_align_anchor"
    # Static bionic runs .init_array from crtbegin's -1 marker up to crtend's 0, and
    # LTO output can land after crtend_android.o, so LLVM's own constructors (cl::opt,
    # target registration) never ran and every compile failed with "Unknown command
    # line argument". lld sorts .init_array.N by N: give crtbegin's array 0 and
    # crtend's 99999 so they always end up first and last. -B makes clang use them.
    _crt="$BUILD_DIR/bionic_crt"; mkdir -p "$_crt"
    _oc="$TC/bin/llvm-objcopy"; [ -x "$_oc" ] || _oc="$CROSS_OBJCOPY"
    for _o in crtbegin_static.o:0 crtend_android.o:99999; do
      _src=$("$CROSS_CC" -print-file-name="${_o%%:*}")
      "$_oc" --rename-section .init_array=".init_array.${_o#*:}" --rename-section .fini_array=".fini_array.${_o#*:}" \
        "$_src" "$_crt/${_o%%:*}"
    done
    CROSS_LDFLAGS="$CROSS_LDFLAGS -B$_crt"
    ;;
  linux)
    TC="/opt/zig-as-llvm"
    CROSS_CC="$TC/bin/cc"; CROSS_CXX="$TC/bin/c++"; CROSS_AR="$TC/bin/ar"; CROSS_RANLIB="$TC/bin/ranlib"
    CROSS_STRIP="$TC/bin/strip"; CROSS_OBJCOPY="$TC/bin/objcopy"; CROSS_LD="$TC/bin/ld"
    case "$TARGET" in
      *musl*) CROSS_CFLAGS="-static -fno-sanitize=undefined"; CROSS_LDFLAGS="-static"; LLVM_STATIC=ON
              [ -d "$PATCHES_DIR/musl/zig" ] && cp -R "$PATCHES_DIR/musl/zig/." "$(dirname "$(command -v zig)")/" || true
              # hexagon: a static executable crashes on thread-locals that use a
              # dynamic TLS model (lld does no TLS relaxation there), and LLVM 9-14
              # tools reached one at startup (PrettyStackTrace, signal handling).
              # Give everything the initial-exec model a static link resolves to,
              # including zig's PIC libc++abi (the same edit as make-ndk.sh).
              if [ "$TARGET" = hexagon-linux-musl ]; then
                # Without LTO lld is past the +-8 MiB reach of a direct call. The cpu
                # feature, unlike -mlong-calls, reaches zig's own runtime libraries too.
                CROSS_CFLAGS="$CROSS_CFLAGS -ftls-model=initial-exec -mcpu=baseline+long_calls"; CROSS_CXXFLAGS="$CROSS_CXXFLAGS -ftls-model=initial-exec -mcpu=baseline+long_calls"
                for _f in "$(dirname "$(command -v zig)")"/lib/libcxxabi/src/cxa_exception_storage.cpp \
                          "$(dirname "$(command -v zig)")"/lib/libcxxabi/src/cxa_thread_atexit.cpp; do
                  [ -f "$_f" ] && ! grep -q _NDK_TLS_IE "$_f" || continue
                  sed -i -e 's/^\(\s*\)static thread_local __cxa_eh_globals eh_globals;/\1_NDK_TLS_IE static thread_local __cxa_eh_globals eh_globals;/' \
                         -e 's/^\(\s*\)__thread \(DtorList\* dtors = nullptr;\|bool dtors_alive = false;\)/\1_NDK_TLS_IE __thread \2/' \
                         -e '0,/^#include/s//#if defined(__hexagon__)\n#define _NDK_TLS_IE __attribute__((tls_model("initial-exec")))\n#else\n#define _NDK_TLS_IE\n#endif\n#include/' "$_f"
                done
              fi ;;
      *)      CROSS_LDFLAGS="-static-libstdc++ -static-libgcc" ;;
    esac
    # x32: zig's lld relaxes general-dynamic TLS to local-exec one byte off, which
    # overwrites the preceding instruction (ld.lld segfaults at its first
    # thread-local access). local-exec never emits the sequence.
    case "$TARGET" in
      *x32) CROSS_CFLAGS="$CROSS_CFLAGS -ftls-model=local-exec"; CROSS_CXXFLAGS="$CROSS_CXXFLAGS -ftls-model=local-exec" ;;
      # mips64 n64: an initial-exec access read its GOT slot through a register
      # that no longer held the GOT base, so ld.lld crashed on its first link.
      # The executables are non-PIC with no shared libraries, local-exec needs no GOT.
      mips64*-linux-musl* | mips64*-linux-gnuabi64) CROSS_CFLAGS="$CROSS_CFLAGS -ftls-model=local-exec"; CROSS_CXXFLAGS="$CROSS_CXXFLAGS -ftls-model=local-exec" ;;
    esac
    ;;
  bsd)
    TC="/opt/zig-as-llvm"
    CROSS_CC="$TC/bin/cc"; CROSS_CXX="$TC/bin/c++"; CROSS_AR="$TC/bin/ar"; CROSS_RANLIB="$TC/bin/ranlib"
    CROSS_STRIP="$TC/bin/strip"; CROSS_OBJCOPY="$TC/bin/objcopy"; CROSS_LD="$TC/bin/ld"
    case "$(echo "$TARGET" | cut -d- -f2)" in
      freebsd) SYSTEM_NAME=FreeBSD ;;
      netbsd)  SYSTEM_NAME=NetBSD ;;
      openbsd) SYSTEM_NAME=OpenBSD ;;
    esac
    # riscv64 NetBSD: crtbegin calls the weak undefined __register_frame_info
    # through the PLT, and ld.elf_so fails to bind that eagerly, so every tool
    # died at startup with "Fatal error" under zig's default -z now.
    [ "$TARGET" = riscv64-netbsd-none ] && CROSS_LDFLAGS="$CROSS_LDFLAGS -Wl,-z,lazy"
    # i386 NetBSD: libc's arc4random stores SSE values to 16-byte aligned stack
    # slots, but zig keeps only 4-byte alignment, so clang crashed in it. libc
    # still calls back with 4-byte alignment, so every function realigns too.
    [ "$TARGET" = x86-netbsd-none ] && { CROSS_CFLAGS="$CROSS_CFLAGS -mstackrealign -mstack-alignment=16"; CROSS_CXXFLAGS="$CROSS_CXXFLAGS -mstackrealign -mstack-alignment=16"; }
    ;;
  macos)
    # Darwin targets use osxcross (cctools-port + clang wrappers).
    TC="/opt/osxcross"
    case "$TARGET" in
      arm64e-*)          ARCH=arm64e ;;
      aarch64-*|arm64-*) ARCH=arm64 ;;
      x86_64h-*)         ARCH=x86_64h ;;  # Haswell+ x86_64 slice (same ABI)
      x86_64-*)          ARCH=x86_64 ;;
      *) echo "Unsupported macOS arch in TARGET='$TARGET'" >&2; exit 1 ;;
    esac
    # wrapper names carry the SDK's darwin version; glob it rather than pin.
    CCWRAP="$(ls "$TC/bin/${ARCH}-apple-darwin"*-clang 2>/dev/null | head -n1 || true)"
    [ -n "$CCWRAP" ] || { echo "osxcross clang wrapper for $ARCH not found in $TC/bin" >&2; exit 1; }
    HOST="$(basename "${CCWRAP%-clang}")"
    CROSS_CC="$TC/bin/${HOST}-clang"; CROSS_CXX="$TC/bin/${HOST}-clang++"
    # Upstream clang turns on the arm64e pointer authentication ABI only from 21.
    # Older ones emit plain arm64 code in an arm64e binary, and the first signed
    # call into the system libc++ (std::call_once) faults. Route the wrappers to
    # the newer clang the image carries for this slice alone.
    if [ "$ARCH" = arm64e ]; then
      _pac="${ARM64E_CLANG_DIR:-/usr/lib/llvm-21/bin}"
      [ -x "$_pac/clang" ] || { echo "arm64e needs clang 21+ at $_pac" >&2; exit 1; }
      mkdir -p "$BUILD_DIR/arm64e-cc"
      for _t in clang clang++; do
        printf '#!/bin/sh\nexec "%s" -foc-compiler-path=%s "$@"\n' "$TC/bin/${HOST}-$_t" "$_pac" \
          > "$BUILD_DIR/arm64e-cc/${HOST}-$_t"
        chmod +x "$BUILD_DIR/arm64e-cc/${HOST}-$_t"
      done
      CROSS_CC="$BUILD_DIR/arm64e-cc/${HOST}-clang"; CROSS_CXX="$BUILD_DIR/arm64e-cc/${HOST}-clang++"
    fi
    CROSS_AR="$TC/bin/${HOST}-ar"; CROSS_RANLIB="$TC/bin/${HOST}-ranlib"
    CROSS_STRIP="$TC/bin/${HOST}-strip"; CROSS_LD="$TC/bin/${HOST}-ld"
    CROSS_OBJCOPY="" # cctools ships no objcopy; unused here
    CROSS_LDFLAGS="--ld-path=$CROSS_LD"
    SYSTEM_NAME=Darwin; TRIPLE="$HOST"
    LLVM_PIC=ON
    ;;
  windows)
    TC="/opt/llvm-mingw"
    CROSS_CC="$TC/bin/${TARGET}-clang"; CROSS_CXX="$TC/bin/${TARGET}-clang++"
    CROSS_AR="$TC/bin/${TARGET}-ar"; CROSS_RANLIB="$TC/bin/${TARGET}-ranlib"
    CROSS_STRIP="$TC/bin/${TARGET}-strip"; CROSS_OBJCOPY="$TC/bin/${TARGET}-objcopy"
    CROSS_LD="$TC/bin/${TARGET}-ld"
    SYSTEM_NAME=Windows
    CROSS_LDFLAGS="-static-libstdc++ -static-libgcc"
    # llvm-mingw ships aarch64 winpthread as an ARM64X archive carrying both
    # arm64 and arm64ec members; --whole-archive force-loads the EC ones and
    # lld rejects them. Let the linker take only what it needs there.
    case "$TARGET" in
      aarch64-*) CROSS_LDFLAGS="$CROSS_LDFLAGS -Wl,-Bstatic -lwinpthread -Wl,-Bdynamic" ;;
      *) CROSS_LDFLAGS="$CROSS_LDFLAGS -Wl,-Bstatic,--whole-archive -lwinpthread -Wl,--no-whole-archive,-Bdynamic" ;;
    esac
    ;;
  *) echo "Unknown PLATFORM='$PLATFORM'" >&2; exit 1 ;;
esac
export CROSS_CC CROSS_CXX CROSS_AR CROSS_RANLIB CROSS_STRIP CROSS_OBJCOPY CROSS_LD

# Linux and BSD: link mimalloc into every executable in place of libc's malloc. musl's
# takes a global lock, so a threaded lld or clang crawled on it.
MIMALLOC_VERSION=2.2.4
LLVM_EXE_LDFLAGS=""
if { [ "$PLATFORM" = linux ] || [ "$PLATFORM" = bsd ]; } && [ "${TARGET%%-*}" != sparc64 ]; then
  MI_SRC="$ROOTDIR/mimalloc-$MIMALLOC_VERSION"
  [ -f "$MI_SRC/src/static.c" ] || fetch_unpack "https://github.com/microsoft/mimalloc/archive/refs/tags/v$MIMALLOC_VERSION.tar.gz" \
    "$ROOTDIR/mimalloc.tar.gz" "$ROOTDIR"
  mkdir -p "$BUILD_DIR"
  "$CROSS_CC" $CROSS_CFLAGS -O2 -DNDEBUG -DMI_MALLOC_OVERRIDE -Wno-date-time -ftls-model=local-exec \
    -I"$MI_SRC/include" -c "$MI_SRC/src/static.c" -o "$BUILD_DIR/mimalloc.o"
  LLVM_EXE_LDFLAGS=" $BUILD_DIR/mimalloc.o"
fi

# Extra cmake flags for zstd + LLVM: env-supplied plus Darwin SDK/libtool/arch
# pins so CMake doesn't probe a host Xcode. Other platforms need none.
# shellcheck disable=SC2206  # intentional word-splitting of the env var
# bionic's syscall stubs end in "b.hi __set_errno_internal", a CONDBR19 that
# reaches 1MB. Link statically and the rest of libc.a settles between the two
# objects, 1.9MB apart, and lld builds range extension thunks for CALL26 and
# JUMP26 but not for conditional branches. Nothing we pass the compiler helps:
# the instruction is already assembled into Google's prebuilt libc.a, and an
# AArch64 code model governs address materialisation and BL versus BLR, never
# b.cond. Ordering is the only lever left: named symbols hoist their whole
# input section to the front of .text, so the stubs and their target end up
# adjacent.
#
# bionic assembles one object per syscall, so naming a single stub moves that
# stub and leaves the other few hundred where they were. The file has to name
# one symbol from every member that branches to __set_errno_internal, which
# libc.a itself can be asked for. Probed, since it costs a flag if the linker
# turns out not to take it.
if [ "$PLATFORM" = bionic ]; then
  mkdir -p "$BUILD_DIR"
  printf '%s\n' __set_errno_internal __bionic_setjmp_checksum_mismatch \
    > "$BUILD_DIR/symbol-order.txt"
  _libc="$TC/sysroot/usr/lib/$TARGET/libc.a"
  if [ -f "$_libc" ] && [ -x "$TC/bin/llvm-nm" ]; then
    # llvm-nm names the member either per line, as "<archive>:<member>:", or
    # once as a "<archive>(<member>):" header, and the columns shift with it.
    # The name is the last field either way and the type the one before it.
    "$TC/bin/llvm-nm" --print-file-name "$_libc" 2>/dev/null \
      > "$BUILD_DIR/libc.nm" || true
    awk '
      NF == 1 && /:$/ { mem = $0; next }
      $1 ~ /:$/ && NF > 2 { mem = $1 }
      NF >= 2 && $(NF-1) == "U" && $NF ~ /^(__set_errno_internal|__bionic_setjmp_checksum_mismatch)$/ { ref[mem] = 1; next }
      NF >= 2 && $(NF-1) ~ /^[TtWw]$/ && !(mem in first) { first[mem] = $NF }
      END { for (m in ref) if (m in first) print first[m] }
    ' "$BUILD_DIR/libc.nm" >> "$BUILD_DIR/symbol-order.txt"
  fi
  # A parse that silently yields nothing is what shipped twice, so check the
  # result against the archive rather than against a number picked by hand:
  # one symbol per referencing member, plus the target itself. Far fewer
  # members reference it than there are syscalls, because the stubs are not one
  # object each. Only aarch64 has to have the ordering work, so only aarch64
  # refuses to go on, and it shows what it read rather than guess again.
  _refs="$(grep -c 'U __set_errno_internal' "$BUILD_DIR/libc.nm" 2>/dev/null || true)"
  _sn="$(wc -l < "$BUILD_DIR/symbol-order.txt")"
  log "bionic: $_refs members branch to __set_errno_internal, ordering $_sn symbols"
  if [ "${_refs:-0}" -gt 0 ] && [ "$_sn" -le 2 ] && ["${TARGET#aarch64}" != "$TARGET" ]; then
    echo "bionic: read nothing out of $_libc, ordering would be a no-op" >&2
    echo "bionic: first lines of llvm-nm output were:" >&2
    head -n 12 "$BUILD_DIR/libc.nm" >&2 || true
    exit 1
  fi
  rm -f "$BUILD_DIR/libc.nm"
  _so="-Wl,--symbol-ordering-file=$BUILD_DIR/symbol-order.txt -Wl,--no-warn-symbol-ordering"
  echo 'int main(void){return 0;}' > "$BUILD_DIR/so-probe.c"
  # shellcheck disable=SC2086
  if "$CROSS_CC" $CROSS_CFLAGS $CROSS_LDFLAGS $_so \
       "$BUILD_DIR/so-probe.c" -o "$BUILD_DIR/so-probe" >/dev/null 2>&1; then
    CROSS_LDFLAGS="$CROSS_LDFLAGS $_so"
    log "bionic: pinning $_sn symbols next to __set_errno_internal"
  else
    log "bionic: linker will not take --symbol-ordering-file, leaving layout alone"
  fi
  rm -f "$BUILD_DIR/so-probe.c" "$BUILD_DIR/so-probe"
fi

EXTRA_CMAKE_FLAGS=(${EXTRA_CMAKE_FLAGS:-})
# r23 removed libgcc, but LLVM 12 still asks the driver for -lgcc by default, so
# every Android link fails with "unable to find library -lgcc". Google's NDK
# ships compiler-rt builtins instead; make those the default whenever the NDK
# has no libgcc.a to find. This is about the Android target sysroot, not the
# host we build clang on: the linux/macos/windows toolchains are used as NDK
# compilers too. r24 already defaults to compiler-rt, and r20-r22 still ship
# libgcc, so only r23 changes behaviour here.
_ndk_tc="${NDK_DIR:-}/toolchains/llvm/prebuilt/linux-x86_64"
WANT_COMPILER_RT=0
# Capture find rather than piping it into grep -q: under pipefail an early-exiting
# reader can fail the pipeline, which would flip this decision for r20-r22.
if [ -d "$_ndk_tc" ] && [ -z "$(find "$_ndk_tc" -name libgcc.a -print -quit 2>/dev/null)" ]; then
  WANT_COMPILER_RT=1
  EXTRA_CMAKE_FLAGS+=(-DCLANG_DEFAULT_RTLIB=compiler-rt)
  log "NDK ships no libgcc.a: defaulting the driver to compiler-rt"
fi
unset _ndk_tc
if [ "$SYSTEM_NAME" = Darwin ]; then
  SDKROOT="$(ls -d "$TC/SDK/MacOSX"*.sdk 2>/dev/null | head -n1 || true)"
  [ -n "$SDKROOT" ] && EXTRA_CMAKE_FLAGS+=(-DCMAKE_OSX_SYSROOT="$SDKROOT")
  [ -x "$TC/bin/${HOST}-libtool" ] && EXTRA_CMAKE_FLAGS+=(-DCMAKE_LIBTOOL="$TC/bin/${HOST}-libtool")
  EXTRA_CMAKE_FLAGS+=(-DCMAKE_OSX_ARCHITECTURES="$ARCH" -DCMAKE_OSX_DEPLOYMENT_TARGET=11.0)
fi
# Before LLVM 16, CrossCompile.cmake forwarded our cross compiler into the NATIVE
# sub-build, so llvm-tblgen came out for the target and the build died on
# "Exec format error". 16 guarded that on NOT CMAKE_CROSSCOMPILING; older trees
# need the host compiler named outright.
case "${LLVM_VERSION%%.*}" in
  ''|*[!0-9]*) ;;
  *) [ "${LLVM_VERSION%%.*}" -lt 16 ] && EXTRA_CMAKE_FLAGS+=(
       -DCROSS_TOOLCHAIN_FLAGS_NATIVE="-DCMAKE_C_COMPILER=/usr/bin/cc;-DCMAKE_CXX_COMPILER=/usr/bin/c++" ) ;;
esac

# --- PGO usability ----------------------------------------------------------
# Four unrelated toolchains at four LLVM versions read this profile, and an
# indexed profile is rejected by any reader older than the one that wrote it.
# Ask the compiler rather than keep a version table. Two probes, so an unrelated
# compile failure can't cost us the profile: PGO drops only when the plain
# compile works and adding the profile breaks it.
if [ -n "${LLVM_PROFDATA_FILE:-}" ]; then
  mkdir -p "$BUILD_DIR"
  echo 'int main(void){return 0;}' > "$BUILD_DIR/pgo-probe.c"
  if "$CROSS_CC" $CROSS_CFLAGS -c "$BUILD_DIR/pgo-probe.c" -o "$BUILD_DIR/pgo-probe.o" >/dev/null 2>&1 \
     && ! "$CROSS_CC" $CROSS_CFLAGS -fprofile-instr-use="$LLVM_PROFDATA_FILE" \
            -c "$BUILD_DIR/pgo-probe.c" -o "$BUILD_DIR/pgo-probe.o" >/dev/null 2>&1; then
    log "PGO: $(basename "$CROSS_CC") cannot read this profile, building without"
    LLVM_PROFDATA_FILE=""
  fi
  rm -f "$BUILD_DIR/pgo-probe.c" "$BUILD_DIR/pgo-probe.o"
fi
# A profile can also break codegen rather than just fail to load, and only a
# real translation unit the profile covers will show it: the probe above
# compiles to nothing the profile has anything to say about, and neither does
# anything in lib/Demangle, which builds clean on a target lib/Support then
# dies on. APFloat and APInt are the smallest units that do.
#
# They include llvm/Config, which the LLVM configure writes, so stub the two
# headers they reach rather than wait for it. The decision has to land before
# that configure: cmake caches every -D it is handed, so a profile passed now
# and dropped from a later configure stays in CMakeCache.txt and the build
# compiles -fprofile-instr-use regardless. Nothing in those headers decides
# whether the target's assembler can name what profiled inlining emits, so
# stubs answer the question the real ones would.
#
# A profile from one tree still misses functions that differ per target, like
# #ifdef'd code and target-specific TableGen output. Quiet the two warnings that
# reports, the pair llvm_android suppresses, so the probe fails on what the
# build would fail on, and hand the build the same flags further down.
PGO_WFLAGS="-Wno-profile-instr-out-of-date -Wno-profile-instr-unprofiled"
if [ -n "${LLVM_PROFDATA_FILE:-}" ]; then
  _tu=""
  for _c in llvm/lib/Support/APFloat.cpp llvm/lib/Support/APInt.cpp; do
    [ -f "$SRC/$_c" ] && { _tu="$SRC/$_c"; break; }
  done
  _inc="$BUILD_DIR/pgo-config"
  mkdir -p "$_inc/llvm/Config"
  printf '%s\n' '#pragma once' \
                '#define LLVM_ENABLE_ABI_BREAKING_CHECKS 0' \
                '#define LLVM_ENABLE_REVERSE_ITERATION 0' \
                > "$_inc/llvm/Config/abi-breaking.h"
  { printf '%s\n' '#pragma once' \
                  '#define LLVM_ENABLE_THREADS 1' \
                  '#define LLVM_HAS_ATOMICS 1' \
                  '#define LLVM_VERSION_MINOR 0' \
                  '#define LLVM_VERSION_PATCH 0'
    printf '#define LLVM_VERSION_MAJOR %s\n' "${LLVM_VERSION%%.*}"
    printf '#define LLVM_VERSION_STRING "%s"\n' "$LLVM_VERSION"
    printf '#define LLVM_DEFAULT_TARGET_TRIPLE "%s"\n' "$TRIPLE"
    [ "$PLATFORM" = windows ] || printf '%s\n' '#define LLVM_ON_UNIX 1'
  } > "$_inc/llvm/Config/llvm-config.h"
  _pf="-std=c++17 -Os -DNDEBUG -fno-exceptions -fno-rtti -I$_inc -I$SRC/llvm/include"
  # An inconclusive probe keeps the profile: only a plain compile that works and
  # a profiled one that doesn't says anything about the profile. Both say so out
  # loud, because either one means the profile went in unverified.
  # shellcheck disable=SC2086
  if [ -z "$_tu" ]; then
    log "PGO: no codegen probe unit in this tree, taking the profile on trust"
  elif ! "$CROSS_CXX" $CROSS_CXXFLAGS $_pf -c "$_tu" -o "$BUILD_DIR/pgo-tu.o" >/dev/null 2>&1; then
    log "PGO: $(basename "$_tu") will not compile for $TARGET, taking the profile on trust"
  elif ! "$CROSS_CXX" $CROSS_CXXFLAGS $_pf $PGO_WFLAGS -fprofile-instr-use="$LLVM_PROFDATA_FILE" \
           -c "$_tu" -o "$BUILD_DIR/pgo-tu.o" >/dev/null 2>&1; then
    log "PGO: the profile breaks codegen for $TARGET, building without"
    LLVM_PROFDATA_FILE=""
  fi
  rm -rf "$BUILD_DIR/pgo-tu.o" "$_inc"
fi

# --- MLGO -------------------------------------------------------------------
# Two things decide whether a target can do MLGO: which backends the installed
# wheel carries, and whether the Eigen-heavy xla_aot_runtime_src cross-built
# beside the model survives the target's endianness and SIMD. Neither is
# predictable from a target list and either one fails the whole build, so probe
# both and let a target that can't do it still ship a toolchain.
MLGO_ARGS=()
# tensorflow lives in a venv at /opt/tf; ask it where, rather than hardcoding a
# python version into the path.
TENSORFLOW_AOT_PATH="${TENSORFLOW_AOT_PATH:-$(/opt/tf/bin/python -c \
  'import tensorflow,os;print(os.path.dirname(tensorflow.__file__))' 2>/dev/null || true)}"
if [ -n "${MLGO_DIR:-}" ] && [ -d "${TENSORFLOW_AOT_PATH:-/nonexistent}/xla_aot_runtime_src" ]; then
  mkdir -p "$BUILD_DIR"
  _sm="$(cd "$TENSORFLOW_AOT_PATH/../../../.." && pwd)/bin/saved_model_cli"
  # tf_compile only proves the model translates. The Eigen-heavy runtime built
  # beside it is the part that breaks: on aarch64 its convolution path
  # static-asserts on the NEON register block size (nr is 8, the assert wants 4).
  # Compile one of those TUs here rather than fail ten minutes in. It has to be a
  # convolution one, and f32 for preference: only the float path instantiates the
  # gemm_pack_rhs specialisation that asserts, so f16 and the matmul TUs compile
  # fine on aarch64 and prove nothing. The names move between releases, which is
  # why these are globs and not exact: 2.18 has convolution_thunk_f32.cc, 2.21
  # convolution_lib_f32_2d.cc. Sorted, because unsorted find order picked an f16.
  _find_tu() { find "$TENSORFLOW_AOT_PATH/xla_aot_runtime_src" -name "$1" 2>/dev/null | sort | head -n1; }
  _tu="$(_find_tu '*conv*f32*.cc')"
  [ -n "$_tu" ] || _tu="$(_find_tu '*conv*.cc')"
  [ -n "$_tu" ] || _tu="$(_find_tu 'eigen_contraction_kernel.cc')"
  [ -n "$_tu" ] || _tu="$(_find_tu '*.cc')"
  # That runtime compiles as part of LLVM, so probe it at LLVM's own standard.
  # A hardcoded c++17 passed on releases that build at 14 (r25 ships LLVM 14),
  # and the real compile then failed on headers wanting the C++17 type traits.
  # 14 and earlier spell it CMAKE_CXX_STANDARD, 16 and later
  # LLVM_REQUIRED_CXX_STANDARD.
  _cxxstd="$(sed -n 's/^set(\(LLVM_REQUIRED_CXX_STANDARD\|CMAKE_CXX_STANDARD\) \([0-9]\{1,\}\).*/\2/p' \
      "$SRC/llvm/CMakeLists.txt" 2>/dev/null | head -n1)"
  [ -n "$_cxxstd" ] || _cxxstd=17
  if ! { [ -x "$_sm" ] && "$_sm" aot_compile_cpu --multithreading false \
       --dir "$MLGO_DIR/inlining-Oz-chromium" --tag_set serve \
       --signature_def_key action --output_prefix "$BUILD_DIR/mlgo-probe" \
       --cpp_class ProbeModel --target_triple "$TRIPLE" >/dev/null 2>&1; }; then
    log "MLGO: $TRIPLE not supported by the AOT compiler, building without"
  elif [ -n "$_tu" ] && ! "$CROSS_CXX" $CROSS_CXXFLAGS "-std=c++$_cxxstd" -w \
       -I"$TENSORFLOW_AOT_PATH/include" -c "$_tu" \
       -o "$BUILD_DIR/mlgo-tu.o" >/dev/null 2>&1; then
    log "MLGO: $TRIPLE cannot build the XLA runtime at c++$_cxxstd, building without"
  else
    log "MLGO: $TRIPLE accepted by the AOT compiler"
    MLGO_ARGS=(
      -DTENSORFLOW_AOT_PATH="$TENSORFLOW_AOT_PATH"
      -DLLVM_INLINER_MODEL_PATH="$MLGO_DIR/inlining-Oz-chromium"
      -DLLVM_RAEVICT_MODEL_PATH="$MLGO_DIR/regalloc-evict-aosp"
      # only set under MLGO: TensorFlowCompile reads it for --target_triple, and
      # changing it unconditionally would move every other target's host triple.
      -DLLVM_HOST_TRIPLE="$TRIPLE"
    )
    # config-ix.cmake derives LLVM_NATIVE_ARCH from that triple against a fixed
    # table and stops at "Unknown architecture" for anything not in it. thumb
    # and x86_64h are missing, though both are just their base arch's backend.
    _na="${TRIPLE%%-*}"
    case "$_na" in
      x86_64h) _na=x86_64 ;;
      thumb*)  _na=arm ;;
    esac
    MLGO_ARGS+=(-DLLVM_TARGET_ARCH="$_na")
  fi
  rm -f "$BUILD_DIR/mlgo-probe".* "$BUILD_DIR/mlgo-tu.o"
fi

# --- LTO --------------------------------------------------------------------
# Thin, and never on darwin. llvm_android's RELEASE preset sets lto for darwin
# but Stage2Builder guards LLVM_ENABLE_LTO on "not target_os.is_darwin" and drops
# it, so the mac toolchain they ship isn't LTO'd. The same guard suits us: the
# cctools ld64 osxcross calls is built without libLTO and won't take bitcode.
LLVM_LTO="${LLVM_LTO:-Thin}"
LINK_JOBS=1
if [ "$LLVM_LTO" != OFF ] && [ "$PLATFORM" = macos ]; then
  log "LTO: not applied on macos, matching llvm_android"
  LLVM_LTO=OFF
fi
# Soft-float mips gets no LTO: lld rejects the objects the LTO backend produces,
# which come out tagged -mdouble-float against an -msoft-float target. A probe
# does not reproduce it, because compiling and linking one TU in a single driver
# call keeps the ABI consistent in a way the separate link step does not. Ask the
# compiler which ABI it is instead of matching triples, so the hard-float mips
# targets keep LTO.
if [ "$LLVM_LTO" != OFF ] &&
   "$CROSS_CC" $CROSS_CFLAGS -dM -E - </dev/null 2>/dev/null | grep -q '__mips_soft_float'; then
  log "LTO: soft-float mips, lld rejects the LTO objects, building without"
  LLVM_LTO=OFF
fi
# Hexagon before r26 (LLVM 11-15): ThinLTO drops the one out-of-line definition of
# the BPFCoreSharedInfo constexpr members and clang-check fails to link. C++17 makes
# them inline in every user. Without LTO, X86 FastISel crashes on a misaligned load.
if [ "$LLVM_LTO" != OFF ] && [ "${NDK_VERSION:-0}" -lt 26 ] &&
   case "$TARGET" in hexagon-*) true ;; *) false ;; esac; then
  log "LTO: hexagon before r26, building at C++17 for the BPFCoreSharedInfo members"
  EXTRA_CMAKE_FLAGS+=(-DCMAKE_CXX_STANDARD=17)
fi
# Hexagon from r27: with ThinLTO llvm-dwarfdump and llvm-symbolizer segfault on any
# object with debug info. Without it they work and FastISel does not crash.
if [ "$LLVM_LTO" != OFF ] && [ "${NDK_VERSION:-0}" -ge 27 ] &&
   case "$TARGET" in hexagon-*) true ;; *) false ;; esac; then
  log "LTO: hexagon from r27, ThinLTO breaks the DWARF readers, building without"
  LLVM_LTO=OFF
fi
# From r29, these ARM32 targets die on "Constant Island pass failed to
# converge" compiling X86Disassembler.cpp, with or without LTO.
if [ -n "${LLVM_PROFDATA_FILE:-}" ] && [ "${NDK_VERSION:-0}" -ge 29 ] &&
   case "$TARGET" in thumb*|armv7a-linux-android*) true ;; *) false ;; esac; then
  log "PGO: ARM32, the constant island pass does not converge with the profile, building without"
  LLVM_PROFDATA_FILE=""
fi
if [ "$LLVM_LTO" != OFF ]; then
  # Probe by linking, not compiling: LTO is a link-time property. Two programs:
  # lto-a is the least that exercises LTO, with a double so the bitcode carries
  # an FP ABI module flag; lto-b adds a throw, dragging in the libc++abi
  # exception machinery the real link pulls even under LLVM_ENABLE_EH=OFF.
  #
  # Each is linked without LTO first. A target that cannot link the probe at all
  # says nothing about LTO, and blaming LTO for it drops the optimisation for a
  # reason that was never LTO. Same two-step as the PGO probe above.
  mkdir -p "$BUILD_DIR"
  printf '%s\n' 'double f(double x){return x*2.0;}' \
                'int main(){ return (int)f(1.5); }' > "$BUILD_DIR/lto-a.cc"
  printf '%s\n' '#include <stdexcept>' \
                'double f(double x){return x*2.0;}' \
                'int main(){ try { if (f(1.5) > 0) throw std::runtime_error("x"); }' \
                '            catch (const std::exception &) { return 0; } return 0; }' \
                > "$BUILD_DIR/lto-b.cc"
  _probe() { "$CROSS_CXX" $CROSS_CXXFLAGS $CROSS_LDFLAGS "${@:2}" \
    "$BUILD_DIR/$1" -o "$BUILD_DIR/lto-probe" >/dev/null 2>&1; }
  for _p in lto-a.cc lto-b.cc; do
    if _probe "$_p" && ! _probe "$_p" -flto=thin; then
      log "LTO: $(basename "$CROSS_CXX") cannot link $_p with -flto=thin, building without"
      LLVM_LTO=OFF
      break
    fi
  done
  # r28-beta1/2 ship libdl.a as bitcode built with a split LTO unit, which ours
  # must match or ThinLTO import fails. A toy link imports nothing from it, so
  # look at the archive instead of probing.
  _libdl=$("$CROSS_CXX" $CROSS_CXXFLAGS -print-file-name=libdl.a 2>/dev/null) || _libdl=
  if [ "$LLVM_LTO" != OFF ] && [ -f "$_libdl" ] &&
     [ "$("$CROSS_AR" p "$_libdl" 2>/dev/null | head -c4 | od -An -tx1 | tr -d ' \n')" = 4243c0de ]; then
    log "LTO: libdl is bitcode, adding -fsplit-lto-unit"
    CROSS_CFLAGS="$CROSS_CFLAGS -fsplit-lto-unit"
    CROSS_CXXFLAGS="$CROSS_CXXFLAGS -fsplit-lto-unit"
  fi
  # Non-PIC mips jump tables address through __gnu_local_gp, which lld only
  # defines when something references it before LTO. From r29 the first
  # reference only appears in LTO codegen (lld's own InputFiles.cpp), so ask
  # for it up front.
  if [ "$LLVM_LTO" != OFF ] &&
     "$CROSS_CC" $CROSS_CFLAGS -dM -E - </dev/null 2>/dev/null | grep -q '__mips__'; then
    if _probe lto-a.cc -flto=thin -Wl,-u,__gnu_local_gp; then
      CROSS_LDFLAGS="$CROSS_LDFLAGS -Wl,-u,__gnu_local_gp"
    else
      log "LTO: linker will not define __gnu_local_gp up front, building without"
      LLVM_LTO=OFF
    fi
  fi
  if [ "$LLVM_LTO" != OFF ] && [ ${#MLGO_ARGS[@]} -gt 0 ]; then
    # The advisor only reaches the register allocator through the linker, and zig
    # hard-errors on -mllvm: its linker args are an allowlist, with no
    # --plugin-opt to fall back on. Dropping the flag costs this build's regalloc
    # model; passing it blind costs the build.
    _adv="-Wl,-mllvm,-regalloc-enable-advisor=release"
    if _probe lto-a.cc -flto=thin "$_adv"; then
      CROSS_LDFLAGS="$CROSS_LDFLAGS $_adv"
    else
      log "LTO: linker will not take -regalloc-enable-advisor=release, leaving it off"
    fi
  fi
  # Clang 8 (NDK r20) forwards -Os to lld as -plugin-opt=Os, which lld rejects.
  # A later -O2 on the link line wins and only sets LTO codegen.
  if [ "$LLVM_LTO" != OFF ] && ! _probe lto-a.cc -flto=thin -Os &&
     _probe lto-a.cc -flto=thin -Os -O2; then
    log "LTO: linker rejects -plugin-opt=Os, linking with -O2"
    CROSS_LDFLAGS="$CROSS_LDFLAGS -O2"
  fi
  # Unprofiled, they don't rate link-time codegen worth its cost, and only on
  # linux. Probed too: linux is zig's, same allowlist.
  if [ "$LLVM_LTO" != OFF ] && [ -z "${LLVM_PROFDATA_FILE:-}" ] && [ "$PLATFORM" = linux ]; then
    if _probe lto-a.cc -flto=thin -Wl,--lto-O0; then
      CROSS_LDFLAGS="$CROSS_LDFLAGS -Wl,--lto-O0"
    else
      log "LTO: linker will not take --lto-O0, leaving codegen at default"
    fi
  fi
  rm -f "$BUILD_DIR/lto-a.cc" "$BUILD_DIR/lto-b.cc" "$BUILD_DIR/lto-probe"
fi
if [ "$LLVM_LTO" != OFF ]; then
  # They widen this to min(ncpu/2, 16), sized for their build machines. On a
  # 4-vCPU runner lld's --thinlto-jobs already uses every thread, so one link
  # saturates the box and a second only doubles peak RSS.
  LINK_JOBS="${LLVM_PARALLEL_LINK_JOBS:-1}"
  log "LTO: $LLVM_LTO ($LINK_JOBS parallel link job(s), $(nproc) cpus)"
fi
# mips glibc (dynamic) hosts: when a non-PIC object (LLVM) and a PIC one
# (zlib) both call a libc function, lld gives the PIC caller a GOT slot that no
# dynamic relocation fills, so clang called NULL (zlib's malloc under profile
# instrumentation). Build everything PIC; -mxgot keeps the GOT,
# grown by that, in one piece instead of lld's multi-GOT.
case "$TARGET" in
  mips*-linux-gnu*)
    # lld picks the LTO relocation model from the link, not -fPIC: link PIE too.
    log "mips: -fPIC -mxgot, PIE link"
    CROSS_CFLAGS="$CROSS_CFLAGS -fPIC -mxgot"; CROSS_CXXFLAGS="$CROSS_CXXFLAGS -fPIC -mxgot"
    CROSS_LDFLAGS="$CROSS_LDFLAGS -fPIE -pie"; LLVM_PIC=ON ;;   # OFF has CMake append -no-pie
esac

# --- vendor string ----------------------------------------------------------
# llvm_android's shape with our identity in it:
#
#   Android (12285214, +pgo, +bolt, +lto, +mlgo, based on r522817b)
#
# All four markers, always, in that order, "+" applied and "-" not. The build id
# is the Actions run id, not Google's. bolt is always "-": we ship the tools but
# never run the optimizer. The rest read the value that survived their probe, so
# the string can't claim work a target dropped. clang adds the trailing space,
# see clang/lib/Basic/CMakeLists.txt.
_mark() { if [ "$1" = 1 ]; then printf '+%s' "$2"; else printf -- '-%s' "$2"; fi; }
# Composed, not assigned, so a later probe that drops something can rebuild it.
# An env-supplied CLANG_VENDOR stays whatever the caller said.
VENDOR_FIXED="${CLANG_VENDOR:-}"
compose_vendor() {
  [ -z "$VENDOR_FIXED" ] || { CLANG_VENDOR="$VENDOR_FIXED"; return 0; }
  local p=0 l=0 m=0
  [ -n "${LLVM_PROFDATA_FILE:-}" ] && p=1
  [ "$LLVM_LTO" != OFF ] && l=1
  [ ${#MLGO_ARGS[@]} -gt 0 ] && m=1
  VENDOR_OPTS="$(_mark "$p" pgo), $(_mark 0 bolt), $(_mark "$l" lto), $(_mark "$m" mlgo)"
  local based=""
  [ -z "${CLANG_RELEASE:-}" ] || based=", based on $CLANG_RELEASE"
  CLANG_VENDOR="Android (${LLVM_BUILD_ID:+$LLVM_BUILD_ID, }$VENDOR_OPTS$based)"
  return 0
}
compose_vendor
log "Vendor: $CLANG_VENDOR"

# --- zlib + zstd (static, bundled) -----------------------------------------
ZLIB_VERSION="${ZLIB_VERSION:-1.3.2}"
ZSTD_VERSION="${ZSTD_VERSION:-1.5.7}"
mkdir -p "$INSTALL_DIR" "$BUILD_DIR"
if [ ! -f "$INSTALL_DIR/lib/libz.a" ]; then
  log "Building zlib $ZLIB_VERSION"
  fetch_unpack "https://github.com/madler/zlib/releases/download/v$ZLIB_VERSION/zlib-$ZLIB_VERSION.tar.xz" \
    /tmp/zlib.tar.xz "$ROOTDIR"
  (
    cd "$ROOTDIR/zlib-$ZLIB_VERSION"
    # gzwrite.c reads errno and EAGAIN, but gzguts.h only pulls errno.h when
    # NO_STRERROR is unset, so a target whose strerror probe fails loses the
    # include and not just strerror. osxcross is one, and 1.3.2 is where the
    # errno use appeared. Include it outright; the two have no business being
    # tied together.
    if ! grep -q '^#include <errno.h>' gzguts.h; then
      sed -i 's@^/\* get errno and strerror definition \*/@#include <errno.h>\n&@' gzguts.h
      grep -q '^#include <errno.h>' gzguts.h || {
        echo "zlib: could not add the errno.h include to gzguts.h" >&2; exit 1; }
    fi
    # The s390x vectorised crc32 reads AT_HWCAP for the vector facility bit, but
    # only glibc names that bit; musl's sys/auxv.h carries no HWCAP_* at all. It
    # is kernel ABI, bit 11, the value glibc's bits/hwcap.h also gives it.
    _vx=contrib/crc32vx/crc32_vx.c
    if [ -f "$_vx" ] && ! grep -q '#define HWCAP_S390_VX' "$_vx"; then
      sed -i 's@^#include <sys/auxv.h>@&\n#ifndef HWCAP_S390_VX\n#define HWCAP_S390_VX 2048\n#endif@' "$_vx"
      grep -q '#define HWCAP_S390_VX' "$_vx" || {
        echo "zlib: could not add the HWCAP_S390_VX fallback to $_vx" >&2; exit 1; }
    fi
    AR="$CROSS_AR" RANLIB="$CROSS_RANLIB" CC="$CROSS_CC" CFLAGS="$CROSS_CFLAGS" \
      ./configure --prefix="$INSTALL_DIR" --static
    # zlib 1.3.2 adds crc32_vx.o to the s390x build once its -fzvector probe
    # succeeds, but its Makefile.in substitutions have no VGFMAFLAG line, so the
    # flag that probe needed never reaches the compile and vecintrin.h refuses to
    # expand. configure.log records the value it settled on, -march=z13 and all;
    # put it back rather than give up the vectorised crc32.
    _vgfma="$(sed -n 's/^VGFMAFLAG = //p' configure.log | tail -n1)"
    if [ -n "$_vgfma" ]; then
      log "zlib: restoring VGFMAFLAG=$_vgfma that configure dropped"
      sed -i "s#^VGFMAFLAG=.*#VGFMAFLAG=$_vgfma#" Makefile
    fi
    make -j"$(nproc)" install
  )
fi
if [ ! -f "$INSTALL_DIR/lib/libzstd.a" ]; then
  log "Building zstd $ZSTD_VERSION"
  fetch_unpack "https://github.com/facebook/zstd/archive/refs/tags/v$ZSTD_VERSION.tar.gz" \
    /tmp/zstd.tar.gz "$ROOTDIR"
  # arm64ec carries x86_64's macros so datatype layouts match x64, but zstd reads
  # them as "has x86 instructions": _M_AMD64 pulls <emmintrin.h> (ZSTD_NO_INTRINSICS
  # is zstd's own opt-out), and __x86_64__/_M_X64 gate cpuid asm, .p2align hints and
  # BMI2. Each site has a portable #else.
  ZSTD_EXTRA_CFLAGS=""
  case "$TARGET" in
    arm64ec-*)
      ZSTD_EXTRA_CFLAGS=" -DZSTD_NO_INTRINSICS"
      grep -rl 'defined(__x86_64__)\|defined(_M_X64)' "$ROOTDIR/zstd-$ZSTD_VERSION/lib" 2>/dev/null | while read -r _f; do
        sed -i -e 's@defined(__x86_64__)@(defined(__x86_64__) \&\& !defined(__arm64ec__))@g' \
               -e 's@defined(_M_X64)@(defined(_M_X64) \&\& !defined(_M_ARM64EC))@g' "$_f"
      done ;;
  esac
  cmake -S "$ROOTDIR/zstd-$ZSTD_VERSION/build/cmake" -B "$BUILD_DIR/zstd" \
    -DCMAKE_C_COMPILER="$CROSS_CC" -DCMAKE_CXX_COMPILER="$CROSS_CXX" -DCMAKE_ASM_COMPILER="$CROSS_CC" \
    -DCMAKE_AR="$CROSS_AR" -DCMAKE_RANLIB="$CROSS_RANLIB" -DCMAKE_STRIP="$CROSS_STRIP" \
    ${CROSS_OBJCOPY:+-DCMAKE_OBJCOPY="$CROSS_OBJCOPY"} -DCMAKE_LINKER="$CROSS_LD" \
    -DCMAKE_C_FLAGS="$CROSS_CFLAGS$ZSTD_EXTRA_CFLAGS" -DCMAKE_CXX_FLAGS="$CROSS_CXXFLAGS$ZSTD_EXTRA_CFLAGS" \
    -DCMAKE_EXE_LINKER_FLAGS="$CROSS_LDFLAGS" -DCMAKE_SHARED_LINKER_FLAGS="$CROSS_LDFLAGS" \
    -DCMAKE_MODULE_LINKER_FLAGS="$CROSS_LDFLAGS" -DCMAKE_BUILD_TYPE=MinSizeRel \
    -DCMAKE_CROSSCOMPILING=True -DCMAKE_SYSTEM_NAME="$SYSTEM_NAME" \
    -DCMAKE_INSTALL_PREFIX="$INSTALL_DIR" -DCMAKE_POLICY_VERSION_MINIMUM=3.5 \
    -DZSTD_BUILD_SHARED=OFF -DZSTD_BUILD_STATIC=ON -DZSTD_BUILD_PROGRAMS=OFF \
    -DZSTD_BUILD_TESTS=OFF -DZSTD_BUILD_CONTRIB=OFF -DZSTD_MULTITHREAD_SUPPORT=ON \
    "${EXTRA_CMAKE_FLAGS[@]}"
  cmake --build "$BUILD_DIR/zstd" --target install -j"$(nproc)"
fi

# --- LLVM -------------------------------------------------------------------
# LLVM <= 11 probes zlib with check_include_file(zlib.h) and
# check_library_exists(z compress2), and honours neither ZLIB_INCLUDE_DIR nor
# ZLIB_LIBRARY. Without these paths the probe silently turns zlib off, and lld
# then rejects the compressed sections in Google's libgcc_real.a (r20-r24). The
# bundled copy is installed by now, so point both probes at it.
CROSS_CFLAGS="$CROSS_CFLAGS -I$INSTALL_DIR/include -L$INSTALL_DIR/lib"
CROSS_CXXFLAGS="$CROSS_CXXFLAGS -I$INSTALL_DIR/include -L$INSTALL_DIR/lib"

# Every probe has run by now, so this configure is the only one: what it is
# handed is what gets built.
# LLVM 13 and older probe zlib with check_library_exists(z ...) and link -lz, so
# the bundled libz.a has to be on the search path ahead of any system one.
LLVM_LDFLAGS="$CROSS_LDFLAGS -L$INSTALL_DIR/lib"
args=(
  -DCMAKE_INSTALL_PREFIX="$OUT"
  -DCMAKE_PREFIX_PATH="$INSTALL_DIR"
  -DLLVM_TARGETS_TO_BUILD="${LLVM_TARGETS:-AArch64;ARM;BPF;RISCV;WebAssembly;X86}"
  -DCMAKE_BUILD_TYPE=MinSizeRel
  -DCMAKE_CROSSCOMPILING=True
  -DCMAKE_SYSTEM_NAME="$SYSTEM_NAME"
  -DLLVM_DEFAULT_TARGET_TRIPLE="$TRIPLE"
  -DCMAKE_C_COMPILER="$CROSS_CC" -DCMAKE_CXX_COMPILER="$CROSS_CXX" -DCMAKE_ASM_COMPILER="$CROSS_CC"
  -DCMAKE_LINKER="$CROSS_LD" -DCMAKE_AR="$CROSS_AR" -DCMAKE_RANLIB="$CROSS_RANLIB"
  -DCMAKE_STRIP="$CROSS_STRIP"
  -DCMAKE_EXE_LINKER_FLAGS="$LLVM_LDFLAGS$LLVM_EXE_LDFLAGS"
  -DCMAKE_SHARED_LINKER_FLAGS="$LLVM_LDFLAGS"
  -DCMAKE_MODULE_LINKER_FLAGS="$LLVM_LDFLAGS"
  -DLLVM_ENABLE_PROJECTS="$PROJECTS"
  -DLLVM_ENABLE_ZLIB=FORCE_ON -DLLVM_ENABLE_ZSTD=FORCE_ON -DLLVM_USE_STATIC_ZSTD=ON
  -DLLVM_BUILD_STATIC=$LLVM_STATIC -DBUILD_SHARED_LIBS=OFF -DLLVM_LINK_LLVM_DYLIB=OFF
  -DLIBCLANG_BUILD_STATIC=ON -DCLANG_ENABLE_ARCMT=OFF -DCMAKE_SKIP_INSTALL_RPATH=TRUE
  -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_BUILD_BENCHMARKS=OFF
  -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_BUILD_EXAMPLES=OFF
  -DLLVM_BUILD_TESTS=OFF -DLLVM_INCLUDE_TESTS=OFF
  -DCLANG_INCLUDE_TESTS=OFF -DCLANG_BUILD_TESTS=OFF -DLLVM_BUILD_TOOLS=ON
  -DLLVM_ENABLE_WARNINGS=OFF -DLLVM_ENABLE_PEDANTIC=OFF -DLLVM_TOOL_C_TEST_BUILD=OFF
  -DCLANG_TOOL_CLANG_IMPORT_TEST_BUILD=OFF -DCLANG_TOOL_APINOTES_TEST_BUILD=OFF
  -DCLANG_TOOL_ARCMT_TEST_BUILD=OFF -DCLANG_TOOL_C_ARCMT_TEST_BUILD=OFF
  -DCLANG_TOOL_C_INDEX_TEST_BUILD=OFF
  -DLLVM_INSTALL_BINUTILS_SYMLINKS=ON -DLLVM_INSTALL_CCTOOLS_SYMLINKS=ON
  -DLLVM_PARALLEL_LINK_JOBS=$LINK_JOBS -DLLVM_ENABLE_PIC=$LLVM_PIC
  -DLLVM_ENABLE_LIBCXX=OFF -DLLVM_ENABLE_LLVM_LIBC=OFF
  -DLLVM_ENABLE_UNWIND_TABLES=OFF -DLLVM_ENABLE_EH=OFF -DLLVM_ENABLE_RTTI=OFF
  -DLLVM_ENABLE_LTO="$LLVM_LTO" -DLLVM_ENABLE_TERMINFO=OFF -DLLVM_ENABLE_MODULES=OFF
  -DLLVM_ENABLE_FFI=OFF -DLLVM_ENABLE_LIBPFM=OFF -DLLVM_ENABLE_LIBEDIT=OFF
  -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_CURL=OFF -DLLVM_ENABLE_THREADS=ON
  -DLLVM_VERSION_SUFFIX=""
  -DCLANG_VENDOR="$CLANG_VENDOR"
  -DCLANG_DEFAULT_LINKER=lld -DCLANG_DEFAULT_OBJCOPY=llvm-objcopy
  -DCLANG_REPOSITORY_STRING="${CLANG_REPOSITORY_STRING:-llvm-custom}"
  -DPACKAGE_BUGREPORT="${PACKAGE_BUGREPORT:-}"
)
# FORCE_ON only exists from LLVM 12. Older trees read it as a false string, so
# they built without zlib and lld rejected compressed debug sections (as in
# r20-r24's libgcc_real.a). Ask for ON there; the check after configure makes
# a missing zlib fatal instead of silent.
if ! grep -qs 'LLVM_ENABLE_ZLIB STREQUAL FORCE_ON' "$SRC/llvm/cmake/config-ix.cmake"; then
  for _i in "${!args[@]}"; do
    [ "${args[$_i]}" = -DLLVM_ENABLE_ZLIB=FORCE_ON ] && args[_i]=-DLLVM_ENABLE_ZLIB=ON
  done
fi
# Pin zlib + zstd to our bundled static builds so find_package() doesn't grab an
# incompatible host .so (which lld drops, leaving zlib/zstd symbols undefined).
args+=(
  -DZLIB_LIBRARY="$INSTALL_DIR/lib/libz.a" -DZLIB_INCLUDE_DIR="$INSTALL_DIR/include"
  -Dzstd_LIBRARY="$INSTALL_DIR/lib/libzstd.a" -Dzstd_INCLUDE_DIR="$INSTALL_DIR/include"
)
# The suppressions the codegen probe already used, added here so only the LLVM
# configure sees them and the zlib/zstd builds above don't.
if [ -n "${LLVM_PROFDATA_FILE:-}" ]; then
  CROSS_CFLAGS="$CROSS_CFLAGS $PGO_WFLAGS"; CROSS_CXXFLAGS="$CROSS_CXXFLAGS $PGO_WFLAGS"
fi
[ -n "$CROSS_CFLAGS" ] && args+=(-DCMAKE_C_FLAGS="$CROSS_CFLAGS" -DCMAKE_CXX_FLAGS="$CROSS_CXXFLAGS")
# pass CMAKE_OBJCOPY only when the toolchain has one (empty on macos).
[ -n "$CROSS_OBJCOPY" ] && args+=(-DCMAKE_OBJCOPY="$CROSS_OBJCOPY")
# the vendor string reports PGO off the same variable, so it has to reach cmake.
[ -n "${LLVM_PROFDATA_FILE:-}" ] && args+=(-DLLVM_PROFDATA_FILE="$LLVM_PROFDATA_FILE")
[ ${#MLGO_ARGS[@]} -gt 0 ] && args+=("${MLGO_ARGS[@]}")
# arm64ec: llvm-mingw skips compiler-rt for EC and builds the aarch64 builtins
# -marm64x, so LLVM's PURE_WINDOWS probes find __ashldi3 and friends but the
# EC-mangled forms do not exist. DynamicLibrary takes their address for the JIT
# symbol table and the link fails. Seed every probe in that block as absent; the
# alloca/chkstk/__main half fails the same way.
case "$TARGET" in
  arm64ec-*)
    for _v in HAVE__ALLOCA HAVE___ALLOCA HAVE___CHKSTK HAVE___CHKSTK_MS HAVE____CHKSTK HAVE____CHKSTK_MS HAVE___MAIN HAVE___ASHLDI3 HAVE___ASHRDI3 HAVE___CMPDI2 HAVE___DIVDI3 HAVE___FIXDFDI HAVE___FIXSFDI HAVE___FLOATDIDF HAVE___LSHRDI3 HAVE___MODDI3 HAVE___UDIVDI3 HAVE___UMODDI3; do
      args+=("-D${_v}=0")
    done ;;
esac
[ ${#EXTRA_CMAKE_FLAGS[@]} -gt 0 ] && args+=("${EXTRA_CMAKE_FLAGS[@]}")
# GNU/Linux: zig's glibc 2.31 headers ship sys/rseq.h but not __rseq_offset/
# __rseq_size (2.35), so GLIBC_INITS_RSEQ is defined and the link fails. Force
# the detection var off to drop the rseq path. (musl has no rseq.)
if [ "$PLATFORM" = linux ] && [[ "$TARGET" != *musl* ]]; then
  args+=(-DHAVE_BUILTIN_THREAD_POINTER=0)
fi

# --- distribution components ------------------------------------------------
# Build the tools the NDK ships and nothing else. A default build links 122
# executables per target while the NDK carries 46, and under LTO each of the
# other 76 costs a full codegen link. That includes llvm-tblgen and clang-tblgen
# built for the target, which a cross build cannot even run; the NATIVE
# sub-build supplies the ones it uses.
#
# The list covers every tool any of the 34 NDK revisions ships, not just the one
# being built: the set moves between releases, and clang-scan-deps, llvm-ifs,
# llvm-ml, llvm-lipo, llvm-dlltool and wasm-ld are each in some and not others.
#
# Components are not one per binary, and which way a symlink goes depends on how
# it was declared. llvm_install_symlink takes ALWAYS_GENERATE to mean the parent
# owns the symlink and its bare name to mean the symlink is its own component:
# lld passes ALWAYS_GENERATE so ld.lld, ld64.lld, lld-link and wasm-ld ride on
# "lld", and bolt names COMPONENT bolt so llvm-bolt, merge-fdata, perf2bolt and
# llvm-boltdiff ride on "bolt", but llvm-ar and friends pass neither, so
# llvm-ranlib, llvm-lib, llvm-strip, llvm-readelf, llvm-addr2line and
# llvm-windres each have to be asked for by name. clang++ rides on clang.
#
# Each entry is gated on its directory having a CMakeLists.txt, because an
# unknown component is a configure-time SEND_ERROR and these trees span LLVM 8
# to 21. Pruning beats pinning a list that only suits the newest. Trailing
# arguments are the symlinks that tool owns, each kept only if that CMakeLists
# declares it: LLVM 12 has scan-build-py without a CMakeLists and llvm-rc
# without llvm-windres.
DIST=()
_want() {
  local _cm="$SRC/$2/CMakeLists.txt" _s
  [ -f "$_cm" ] || return 0
  case "$1" in scan-*) grep -q add_llvm_install_targets "$_cm" || return 0 ;; esac
  DIST+=("$1"); shift 2
  for _s in "$@"; do
    grep -qw -- "$_s" "$_cm" && DIST+=("$_s")
  done
  return 0
}
_want clang                  clang/tools/driver
if grep -qsw clang-resource-headers "$SRC/clang/lib/Headers/CMakeLists.txt"; then
  _want clang-resource-headers clang/lib/Headers
else
  _want clang-headers clang/lib/Headers
fi
_want clang-check            clang/tools/clang-check
_want clang-format           clang/tools/clang-format
_want clang-scan-deps        clang/tools/clang-scan-deps
_want scan-build             clang/tools/scan-build
_want scan-view              clang/tools/scan-view
_want scan-build-py          clang/tools/scan-build-py
_want clang-tidy             clang-tools-extra/clang-tidy
_want clangd                 clang-tools-extra/clangd
_want lld                    lld
_want bolt                   bolt
if grep -qs 'add_llvm_tool(merge-fdata' "$SRC/bolt/tools/merge-fdata/CMakeLists.txt"; then
  DIST+=(merge-fdata)
fi
_want llvm-ar         llvm/tools/llvm-ar         llvm-ranlib llvm-lib llvm-dlltool
_want llvm-objcopy    llvm/tools/llvm-objcopy    llvm-strip
_want llvm-rc         llvm/tools/llvm-rc         llvm-windres
_want llvm-readobj    llvm/tools/llvm-readobj    llvm-readelf
_want llvm-symbolizer llvm/tools/llvm-symbolizer llvm-addr2line
for _t in dsymutil sancov sanstats llvm-config llvm-as llvm-cfi-verify \
          llvm-cov llvm-cxxfilt llvm-dis llvm-dwarfdump llvm-dwp llvm-ifs \
          llvm-link llvm-lipo llvm-ml llvm-modextract llvm-nm \
          llvm-objdump llvm-profdata llvm-size llvm-strings; do
  _want "$_t" "llvm/tools/$_t"
done
# ld is not one of lld's four default symlinks, but the NDK ships it and
# assemble_ndk only replaces a name it already has.
if [ -d "$SRC/lld" ]; then
  args+=(-DLLD_SYMLINKS_TO_CREATE="lld-link;ld.lld;ld64.lld;wasm-ld;ld")
fi
# Older trees install some tools with a plain install() and no install-<x>
# target, which LLVM_DISTRIBUTION_COMPONENTS rejects. Drop what configure names,
# reconfigure, and build and copy those binaries ourselves after the install.
# musl's off_t is always 64-bit and 1.2.4+ no longer declares lseek64, yet the
# link-only probe still finds the symbol; old raw_ostream.cpp then fails.
case "$TARGET" in *musl*) args+=(-DHAVE_LSEEK64=OFF) ;; esac

log "Configuring LLVM for $TARGET ($PLATFORM)"
LOOSE=()
mkdir -p "$BUILD_DIR"
while :; do
  _cfg_log="$BUILD_DIR.configure.log"
  set +e
  cmake -S "$SRC/llvm" -B "$BUILD_DIR" -G Ninja "${args[@]}" \
    -DLLVM_DISTRIBUTION_COMPONENTS="$(IFS=';'; printf '%s' "${DIST[*]}")" 2>&1 | tee "$_cfg_log"
  _rc=${PIPESTATUS[0]}
  set -e
  [ "$_rc" -eq 0 ] && break
  mapfile -t _bad < <(tr '\n' ' ' < "$_cfg_log" | grep -oE "distribution +component +'[^']+'" | grep -oE "'[^']+'" | tr -d "'" | sort -u)
  [ ${#_bad[@]} -gt 0 ] || exit "$_rc"
  for _b in "${_bad[@]}"; do
    log "  $_b has no install target, installing it by hand"
    LOOSE+=("$_b")
    for _i in "${!DIST[@]}"; do [ "${DIST[$_i]}" = "$_b" ] && unset 'DIST[_i]'; done
  done
  DIST=("${DIST[@]}")
done
log "Distribution: ${#DIST[@]} components"
grep -qsE '^#define LLVM_ENABLE_ZLIB 1' "$BUILD_DIR"/include/llvm/Config/*.h || {
  echo "LLVM configured without zlib" >&2; exit 1; }
# Same for the runtime default: the flag has to have survived into the cache, or
# every Android link on r23 fails with -lgcc again.
if [ "$WANT_COMPILER_RT" = 1 ]; then
  grep -qsE '^CLANG_DEFAULT_RTLIB:[A-Z]*=compiler-rt$' "$BUILD_DIR/CMakeCache.txt" || {
    echo "CLANG_DEFAULT_RTLIB=compiler-rt did not reach the LLVM configure" >&2; exit 1; }
fi

log "Building + installing"
cmake --build "$BUILD_DIR" --target install-distribution
_all_targets="$(ninja -C "$BUILD_DIR" -t targets all 2>/dev/null | cut -d: -f1)"
_have=()
for _b in "${LOOSE[@]}"; do
  grep -qx "$_b" <<<"$_all_targets" && _have+=("$_b") || log "  $_b is not built for this target, skipped"
done
LOOSE=("${_have[@]}")
if [ ${#LOOSE[@]} -gt 0 ]; then
  cmake --build "$BUILD_DIR" --target "${LOOSE[@]}"
  for _b in "${LOOSE[@]}"; do
    for _f in "$BUILD_DIR/bin/$_b" "$BUILD_DIR/bin/$_b.exe"; do
      [ -f "$_f" ] || continue
      install -m755 "$_f" "$OUT/bin/"
      [ -n "${CROSS_STRIP:-}" ] && "$CROSS_STRIP" "$OUT/bin/${_f##*/}" 2>/dev/null || true
    done
  done
fi

# Every ELF tool the NDK ships has to come back out, or assemble_ndk silently
# keeps Google's copy: it only replaces a file when one of the same name exists
# in ours. lldb went with the debuggers and yasm comes from android-ndk-custom.
# The NDK we read is always the linux-x86_64 one, so the names carry no suffix
# even when what we just built is a windows toolchain of clang.exe and lld.exe.
_ndk_bin="$NDK_DIR/toolchains/llvm/prebuilt/linux-x86_64/bin"
if [ -d "$_ndk_bin" ]; then
  _missing=""
  for _f in "$_ndk_bin"/*; do
    _b="$(basename "$_f")"
    case "$_b" in
      lldb*|yasm) continue ;;
      # Old NDKs rename clang-tidy to clang-tidy.real and ship a wrapper in its
      # place. We install the tool directly, so there is no wrapper backing
      # file to produce.
      *.real) continue ;;
      # cmake's VERSION property names the versioned driver on unix only, so a
      # windows build has clang.exe and no clang-<major>.exe. Google's own
      # windows prebuilt ships the same set, so nothing is missing there.
      clang-[0-9]*) if [ "$PLATFORM" = windows ]; then continue; fi ;;
      # r20-r23 ship GNU binutils as <triple>-as and friends. android-ndk-custom
      # builds those itself.
      *-linux-android*-*) continue ;;
    esac
    file -bL "$_f" 2>/dev/null | grep -q ELF || continue
    [ -e "$OUT/bin/$_b" ] || [ -e "$OUT/bin/$_b.exe" ] || _missing="$_missing $_b"
  done
  [ -z "$_missing" ] || {
    echo "install-distribution did not produce:$_missing" >&2; exit 1; }
  log "All of the NDK's tools accounted for"
fi

# Two defects only show up at link time, long after this script is done: lld
# without zlib cannot read the compressed sections in Google's libgcc_real.a, and a
# driver that still asks for a libgcc the NDK no longer ships fails every link.
# Probe both on the tools just installed, when this host can run them (a foreign
# architecture or windows toolchain cannot, and is skipped).
post_install_smoke() {
  local clang="$OUT/bin/clang" objcopy="$OUT/bin/llvm-objcopy" t out
  if ! "$clang" --version >/dev/null 2>&1; then
    log "Built clang cannot run on this host, post-install smoke checks skipped"; return 0
  fi
  t="$(mktemp -d)"
  echo 'int f(int x){return x+1;}' > "$t/z.c"
  if [ -x "$objcopy" ] && "$clang" -g -c "$t/z.c" -o "$t/z.o" >/dev/null 2>&1; then
    out="$("$objcopy" --compress-debug-sections=zlib "$t/z.o" "$t/zc.o" 2>&1)" || {
      echo "installed llvm-objcopy cannot compress debug sections, so LLVM has no zlib: $out" >&2
      rm -rf "$t"; return 1; }
    log "zlib smoke check passed"
  else
    log "No llvm-objcopy or no object for the default target, zlib smoke check skipped"
  fi
  if [ "${WANT_COMPILER_RT:-0}" = 1 ]; then
    out="$("$clang" --target=aarch64-linux-android30 -static "$t/z.c" -### 2>&1 || true)"
    if grep -q '"-lgcc"' <<<"$out" || ! grep -q 'libclang_rt.builtins' <<<"$out"; then
      echo "installed clang still links -lgcc by default although the NDK has no libgcc" >&2
      rm -rf "$t"; return 1
    fi
    log "compiler-rt default smoke check passed"
  fi
  rm -rf "$t"
}

post_install_smoke

# strip installed binaries one at a time (the zig-as-llvm strip wrapper takes
# only one file arg).
find "$OUT/bin" -type f ! -lname '*' | while IFS= read -r f; do
  "$CROSS_STRIP" "$f" 2>/dev/null || true
done
# Ad-hoc (re)sign what strip broke; Apple Silicon kills unsigned binaries.
if [ "$PLATFORM" = macos ]; then
  "$SCRIPT_DIR/macos-sign.sh" "$OUT"
fi
log "Done -> $OUT"
