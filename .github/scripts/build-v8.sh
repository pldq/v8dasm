#!/usr/bin/env bash
set -euo pipefail

: "${TARGET_CPU:?TARGET_CPU must be set}"
: "${BUILD_NAME:?BUILD_NAME must be set}"
: "${V8_VERSION:?V8_VERSION must be set}"

BUILD_VARIANT="${BUILD_VARIANT:-default}"

HOST_OS="$(uname -s)"
case "$HOST_OS" in
  Linux*) HOST_OS=linux ;;
  Darwin*) HOST_OS=mac ;;
  *)
    echo "Unsupported host OS: $HOST_OS" >&2
    exit 1
    ;;
esac

WORKSPACE="${GITHUB_WORKSPACE:-$(pwd)}"
RUNNER_TEMP="${RUNNER_TEMP:-/tmp}"
DEPOT_TOOLS_DIR="${RUNNER_TEMP}/depot_tools"

export DEPOT_TOOLS_UPDATE=0
export DEPOT_TOOLS_WIN_TOOLCHAIN=0

if [ ! -d "${DEPOT_TOOLS_DIR}/.git" ]; then
  git clone --depth 1 \
    https://chromium.googlesource.com/chromium/tools/depot_tools.git \
    "${DEPOT_TOOLS_DIR}"
fi
export PATH="${DEPOT_TOOLS_DIR}:${PATH}"

cd "${WORKSPACE}"

# The v8 submodule is already checked out at the pinned commit, so use an
# unmanaged gclient solution: gclient syncs DEPS into the existing checkout
# without trying to update v8 itself.
cat > .gclient <<EOF
solutions = [
  {
    "name": "v8",
    "url": "https://github.com/v8/v8.git",
    "deps_file": "DEPS",
    "managed": False,
    "custom_deps": {
      "v8/test/benchmarks/data": None,
      "v8/test/mozilla/data": None,
      "v8/test/test262/data": None,
    },
    "custom_vars": {},
  },
]
target_cpu = ["${TARGET_CPU}"]
EOF

gclient sync --no-history --shallow

# Apply the v8dasm patch (idempotently) and copy the tool source into the V8
# tree so the GN target added by the patch can build it.
PATCH_FILE="${WORKSPACE}/patches/v8dasm.patch"
if [ ! -f "${PATCH_FILE}" ]; then
  echo "::error::v8dasm patch not found at ${PATCH_FILE}" >&2
  exit 1
fi
if ! git -C v8 apply --ignore-whitespace --reverse --check "${PATCH_FILE}" >/dev/null 2>&1; then
  git -C v8 apply --ignore-whitespace "${PATCH_FILE}"
fi
rm -rf v8/v8dasm
mkdir -p v8/v8dasm
cp -R "${WORKSPACE}/v8dasm/." v8/v8dasm/

cd v8

if [ "${HOST_OS}" = "mac" ]; then
  GN_BIN="buildtools/mac/gn"
else
  GN_BIN="buildtools/linux64/gn"
fi
NINJA_BIN="third_party/ninja/ninja"

if [ ! -x "${GN_BIN}" ]; then
  echo "gn not found at ${GN_BIN}" >&2
  exit 1
fi
if [ ! -x "${NINJA_BIN}" ]; then
  echo "ninja not found at ${NINJA_BIN}" >&2
  exit 1
fi

mkdir -p out/release
cat > out/release/args.gn <<EOF
is_debug = false
is_component_build = false
is_clang = true
symbol_level = 0
target_cpu = "${TARGET_CPU}"
v8_target_cpu = "${TARGET_CPU}"
v8_use_external_startup_data = true
v8_enable_disassembler = true
v8_enable_object_print = true
v8_enable_google_benchmark = false
use_remoteexec = false
cc_wrapper = "sccache"
EOF

if [ "${BUILD_VARIANT}" = "electron" ]; then
  # Match Electron's V8 build configuration (see Electron's build/args/all.gn
  # and build/args/release.gn) so the binary can consume Electron snapshots.
  cat >> out/release/args.gn <<EOF
is_official_build = true
chrome_pgo_phase = 0
is_cfi = false
enable_cet_shadow_stack = false
use_thin_lto = false
compute_build_timestamp = "//v8dasm/compute_build_timestamp.py"
v8_embedder_string = "-electron.0"
v8_promise_internal_field_count = 1
v8_enable_snapshot_native_code_counters = false
v8_enable_javascript_promise_hooks = true
v8_builtins_profiling_log_file = ""
v8_expose_public_symbols = true
v8_enable_private_mapping_fork_optimization = true
EOF
fi

"${GN_BIN}" gen out/release
"${NINJA_BIN}" -C out/release d8 v8dasm

# Smoke-test native builds only; cross-compiled binaries cannot run here.
HOST_CPU=""
case "$(uname -m)" in
  x86_64|amd64) HOST_CPU=x64 ;;
  arm64|aarch64) HOST_CPU=arm64 ;;
esac
if [ "${HOST_CPU}" = "${TARGET_CPU}" ]; then
  ./out/release/d8 --version
  ./out/release/v8dasm --help
fi

PKG_NAME="v8-${V8_VERSION}-${BUILD_NAME}"
DIST_DIR="${WORKSPACE}/dist"
STAGE_DIR="${DIST_DIR}/${PKG_NAME}"

rm -rf "${STAGE_DIR}"
mkdir -p "${STAGE_DIR}"

for f in d8 v8dasm icudtl.dat snapshot_blob.bin; do
  if [ ! -f "out/release/${f}" ]; then
    echo "::error::Expected build output out/release/${f} is missing" >&2
    exit 1
  fi
  cp "out/release/${f}" "${STAGE_DIR}/${f}"
done
cp out/release/args.gn "${STAGE_DIR}/args.gn"
if [ -f out/release/v8_build_config.json ]; then
  cp out/release/v8_build_config.json "${STAGE_DIR}/v8_build_config.json"
fi
printf '%s\n' "${V8_VERSION}" > "${STAGE_DIR}/VERSION"

tar -C "${DIST_DIR}" -czf "${DIST_DIR}/${PKG_NAME}.tar.gz" "${PKG_NAME}"
ls -lh "${DIST_DIR}/${PKG_NAME}.tar.gz"
