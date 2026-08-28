#!/bin/bash

# Copyright 2025 Google LLC
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#      http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

set -e

IAMF_TOOLS_REPO="https://github.com/AOMediaCodec/iamf-tools.git"
SCRIPT_DIR="$( cd "$( dirname "${BASH_SOURCE[0]}" )" && pwd )"
ROOT_DIR="$(dirname "$SCRIPT_DIR")"
TEMP_DIR="$SCRIPT_DIR/iamf_tools_temp"
DEST_LIB_DIR="$ROOT_DIR/lib"
DEST_PROTO_DIR="$ROOT_DIR/iamf/cli/proto"
DEST_INCLUDE_DIR="$ROOT_DIR/iamf/include/iamf_tools"

# The commit we've actually built, benchmarked, and fixed against this
# session (see the OBR patch step below) -- not necessarily upstream's
# latest release. With no argument, this default keeps `./update.sh`
# reproducing our validated build instead of silently drifting to
# whatever's newest upstream, which previously caused a real regression
# (an unoptimized, un-gain-patched rebuild against iamf-tools 2.1.0
# landing where 7542365c was expected). Pass "latest" as $1 to
# deliberately fetch upstream's latest release instead (the old default
# behavior), or an explicit tag/branch/commit to pick something else.
DEFAULT_VERSION="7542365c18d02ea4857c492963c50788cf20158e"
if [ -z "$1" ]; then
    VERSION="$DEFAULT_VERSION"
    echo "No version given; using pinned/validated commit $VERSION" \
         "(pass \"latest\" for upstream's latest release, or an" \
         "explicit tag/branch/commit, to override)."
elif [ "$1" = "latest" ]; then
    echo "Fetching latest iamf-tools release..."
    VERSION=$(curl -s "https://api.github.com/repos/AOMediaCodec/iamf-tools/releases/latest" \
        | python3 -c "import json,sys; print(json.load(sys.stdin)['tag_name'])")
    echo "Latest release: $VERSION"
else
    VERSION="$1"
fi

# Clone the repo. For a tag or branch, use a fast shallow clone.
# For a raw commit hash, do a treeless clone then check out the commit.
echo "Cloning iamf-tools $VERSION..."
rm -rf "$TEMP_DIR"
if [[ "$VERSION" =~ ^[0-9a-f]{40}$ ]]; then
    git clone --filter=blob:none "$IAMF_TOOLS_REPO" "$TEMP_DIR"
    git -C "$TEMP_DIR" checkout "$VERSION"
else
    git clone --branch "$VERSION" --depth 1 "$IAMF_TOOLS_REPO" "$TEMP_DIR"
fi
COMMIT_HASH=$(git -C "$TEMP_DIR" rev-parse HEAD)

# Resolve a Bazel binary matching the version this commit's own
# .bazelversion pins, downloading it into a script-local cache if the
# system's `bazel` doesn't already match -- this repo mixes Bzlmod with
# legacy WORKSPACE-style git_repository() calls for a few dependencies
# (flac, opus, fdk_aac, pffft, expat, and the OBR patch step below), and
# that legacy resolution path has proven sensitive to exact Bazel
# version in ways that produce confusing fetch failures, not a clear
# version-mismatch error. Never touches any globally-installed bazel
# (e.g. Homebrew's) -- the cache lives under this script's own
# directory and is reused across runs once downloaded.
resolve_bazel() {
    local required_version=""
    if [ -f "$TEMP_DIR/.bazelversion" ]; then
        required_version=$(cat "$TEMP_DIR/.bazelversion")
    fi
    if [ -z "$required_version" ]; then
        echo "bazel"
        return
    fi

    if command -v bazel > /dev/null 2>&1; then
        local system_version
        system_version=$(bazel --version 2>/dev/null | awk '{print $2}')
        if [ "$system_version" = "$required_version" ]; then
            echo "bazel"
            return
        fi
    fi

    local cache_dir="$SCRIPT_DIR/.bazel-cache"
    local cached_bin="$cache_dir/bazel-$required_version"
    if [ -x "$cached_bin" ]; then
        echo "$cached_bin"
        return
    fi

    local os arch
    case "$(uname -s)" in
        Darwin) os="darwin" ;;
        Linux)  os="linux" ;;
        *)
            echo "ERROR: unsupported OS $(uname -s) for auto-downloading" \
                 "Bazel $required_version -- install it manually and put" \
                 "it on PATH." >&2
            exit 1
            ;;
    esac
    case "$(uname -m)" in
        arm64|aarch64) arch="arm64" ;;
        x86_64)        arch="x86_64" ;;
        *)
            echo "ERROR: unsupported architecture $(uname -m) for" \
                 "auto-downloading Bazel $required_version -- install it" \
                 "manually and put it on PATH." >&2
            exit 1
            ;;
    esac

    mkdir -p "$cache_dir"
    echo "System bazel is ${system_version:-not found}, but this commit" \
         "requires $required_version -- downloading a pinned copy into" \
         "$cache_dir (does not touch any system/Homebrew install)..." >&2
    curl -fL -o "$cached_bin" \
        "https://releases.bazel.build/$required_version/release/bazel-$required_version-$os-$arch" >&2
    chmod +x "$cached_bin"
    echo "$cached_bin"
}
BAZEL=$(resolve_bazel)
echo "Using bazel: $BAZEL ($("$BAZEL" --version))"

# Append shared library target to BUILD file.
echo "Adding shared library target..."
cat >> "$TEMP_DIR/iamf/include/iamf_tools/BUILD" << 'EOL'

cc_shared_library(
    name = "iamf_tools",
    deps = [
        ":iamf_decoder_factory",
        ":iamf_decoder_interface",
        ":iamf_encoder_factory",
        ":iamf_encoder_interface",
        ":iamf_tools_api_types",
        ":iamf_tools_encoder_api_types"
    ],
    visibility = ["//visibility:public"],
)
EOL

# Build the shared library.
#
# --compilation_mode=opt: this was previously missing here (unlike the
# sibling obr/scripts/update.sh, which already builds OBR itself with
# --compilation_mode=opt). Without it, DCHECK-guarded bounds checks stay
# compiled in and no optimizations are applied -- measured directly on a
# real 96kHz 7.1.4 binaural decode: 0.88x real-time (cannot sustain
# playback) unoptimized vs 14.2x real-time with just this flag added, no
# other code changes. Keep this in sync with obr/scripts/update.sh.
BAZEL_BUILD_ARGS=(
    --compilation_mode=opt
    --copt="-g"
    --strip="never"
    --macos_minimum_os=14
    --spawn_strategy=standalone
    --cxxopt="-std=c++20"
)
echo "Building shared library..."
(cd "$TEMP_DIR" && "$BAZEL" build "${BAZEL_BUILD_ARGS[@]}" //iamf/include/iamf_tools:iamf_tools)

# Patch OBR (unreported-until-recently upstream bug, our pinned commit
# google/obr@478dc7c predates the fix): the HRIR filter kernels iamf-tools'
# OBR dependency convolves with audio are resampled to match content sample
# rate using a signal-amplitude-preserving resampler, but a filter kernel
# needs an extra wav_rate/target_rate gain compensation on top of that when
# it's going to be used in a convolution (discrete convolution implicitly
# assumes a fixed per-sample dt, which halves at 2x the sample rate) --
# without it, binaural rendering of content above OBR's native HRIR asset
# rate (measured: 48kHz assets) comes out exactly 2x (+6.02dB) too loud.
#
# Since fixed upstream in AOMediaCodec/oar@b8ceea9 ("Fix OBR resampler
# downsampling errors and rate-dependent binaural loudness"), but we stay
# pinned to google/obr@478dc7c (see MODULE.bazel above) rather than
# tracking oar, so this one fix from that commit is applied by hand:
# patches/sh_hrir_creator.cc is our own copy of the file with just that
# fix (see the LOCAL PATCH comment inside it for exactly what and why).
#
# Applied by overwriting OBR's fetched copy of the file in Bazel's own
# external-repository cache (found via `bazel info output_base`, stable
# and machine-independent) after the first build has fetched it, then
# rebuilding -- Bazel picks up the on-disk change and only recompiles
# what depends on it, so this second build is fast. Re-applied on every
# run of this script, on any machine -- no persistent local state
# required beyond the vendored .cc file itself.
#
# TO REMOVE: once we bump our OBR pin to a commit at or past
# b8ceea912bcee75c02171ec1b07670090d67abe0, delete this step and
# patches/sh_hrir_creator.cc.
echo "Patching OBR dependency (HRIR resample gain fix)..."
OBR_OUTPUT_BASE=$(cd "$TEMP_DIR" && "$BAZEL" info output_base)
OBR_SH_HRIR_CREATOR="$OBR_OUTPUT_BASE/external/+_repo_rules+com_google_obr/obr/ambisonic_binaural_decoder/sh_hrir_creator.cc"
if [ ! -f "$OBR_SH_HRIR_CREATOR" ]; then
    echo "ERROR: expected fetched OBR source not found at $OBR_SH_HRIR_CREATOR" \
         "-- iamf-tools' MODULE.bazel or Bazel's external-repository naming" \
         "may have changed. Update this script's patch step to match." >&2
    exit 1
fi
chmod u+w "$OBR_SH_HRIR_CREATOR"
cp "$ROOT_DIR/patches/sh_hrir_creator.cc" "$OBR_SH_HRIR_CREATOR"

echo "Rebuilding shared library with OBR patch applied..."
(cd "$TEMP_DIR" && "$BAZEL" build "${BAZEL_BUILD_ARGS[@]}" //iamf/include/iamf_tools:iamf_tools)

mkdir -p "$DEST_LIB_DIR" "$DEST_PROTO_DIR" "$DEST_INCLUDE_DIR"

# Copy the built library.
echo "Copying library files..."
cp "$TEMP_DIR/bazel-bin/iamf/include/iamf_tools/libiamf_tools.dylib" "$DEST_LIB_DIR/"

# Copy and patch proto files, preserving any existing CMakeLists.txt.
echo "Copying and updating proto files..."
CMAKELISTS_BACKUP=""
if [ -f "$DEST_PROTO_DIR/CMakeLists.txt" ]; then
    CMAKELISTS_BACKUP=$(mktemp)
    cp "$DEST_PROTO_DIR/CMakeLists.txt" "$CMAKELISTS_BACKUP"
fi

PROTO_TEMP_DIR=$(mktemp -d)
cp "$TEMP_DIR/iamf/cli/proto/"*.proto "$PROTO_TEMP_DIR/"
for file in "$PROTO_TEMP_DIR"/*.proto; do
    sed -i '' 's|import "iamf/cli/proto/|import "|g' "$file"
done
cp "$PROTO_TEMP_DIR/"*.proto "$DEST_PROTO_DIR/"
rm -rf "$PROTO_TEMP_DIR"

if [ -n "$CMAKELISTS_BACKUP" ]; then
    cp "$CMAKELISTS_BACKUP" "$DEST_PROTO_DIR/CMakeLists.txt"
    rm "$CMAKELISTS_BACKUP"
fi

# Copy header files.
echo "Copying header files..."
cp "$TEMP_DIR/iamf/include/iamf_tools/"*.h "$DEST_INCLUDE_DIR/"

# Fix rpaths in the dylib.
echo "Fixing rpaths in dylib..."
install_name_tool -add_rpath "@rpath/third_party/iamftools/lib/" "$DEST_LIB_DIR/libiamf_tools.dylib"
install_name_tool -add_rpath "@rpath/third_party/iamftools/lib/libiamf_tools.dylib" "$DEST_LIB_DIR/libiamf_tools.dylib"
install_name_tool -id "@rpath/third_party/iamftools/lib/libiamf_tools.dylib" "$DEST_LIB_DIR/libiamf_tools.dylib"

# Update commit and version in README.
echo "Updating README.md..."
VERSION_NUM="${VERSION#v}"
sed -i '' "s|^- Commit:.*|- Commit: https://github.com/AOMediaCodec/iamf-tools/commit/$COMMIT_HASH|" "$ROOT_DIR/README.md"
sed -i '' "s|^- Version:.*|- Version: $VERSION_NUM|" "$ROOT_DIR/README.md"

echo "Cleaning up..."
rm -rf "$TEMP_DIR"

echo "Updated to $VERSION ($COMMIT_HASH) successfully!"
