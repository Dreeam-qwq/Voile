#!/bin/bash
# One Voile archive for all three engines, with the Linux engine in linux/
# and Mach9 in arm64/, plus the archive's SHA-256.
set -euo pipefail
RUNTIME="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$RUNTIME/build"
DOWNLOADS="$WORK/downloads"
VERSION="${1:-}"
NAME="voile-$VERSION"
PACKAGE="$WORK/package/$NAME"
RELEASE="$WORK/release"
ARCHIVE="$RELEASE/$NAME.tar.xz"
STRIP="$WORK/toolchain/llvm-mingw/bin/llvm-strip"
JOBS="$(sysctl -n hw.ncpu)"
WINE_ENVIRONMENT=(WINEDEBUG=-all "WINEDLLOVERRIDES=mscoree,mshtml=;winemenubuilder.exe=d")

fail() {
    echo "$*" >&2
    exit 1
}

source "$RUNTIME/scripts/download.sh"

download() {
    echo "$WORK/downloads/$(basename "$(field "$1" url)")"
}

# A -dev suffix, numbered or not (-dev2), names a local build that is never published; a .beta<n> one, the betas
# of a revision before it, published as pre-releases.
[[ "$VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+-[0-9]+(\.beta[0-9]+)?(-dev[0-9]*)?$ ]] ||
    fail "Usage: package.sh v<CrossOver version>-<revision>[.beta<n>][-dev[<n>]], such as v26.3.0-1"
CROSSOVER="$(basename "$(field crossover url)" .tar.gz)"
CROSSOVER="${CROSSOVER#crossover-sources-}"
[[ "$VERSION" == "v$CROSSOVER-"* ]] || fail "$VERSION does not match CrossOver $CROSSOVER in sources.json"
command -v xz >/dev/null || fail "xz is missing: brew install xz"
# runtime.json names commits, so the archive must hold exactly what they contain.
for repository in "$RUNTIME" "$RUNTIME/wine" "$RUNTIME/voile-lkd" "$RUNTIME/neptune" "$RUNTIME/dxmt"; do
    [[ -z "$(git -C "$repository" status --porcelain)" ]] || fail "$repository has uncommitted changes"
done

# Time completed stages without wrapping the commands or changing error handling.
stage_start=$SECONDS
stage_done() {
    local elapsed=$((SECONDS - stage_start))
    echo "==> $1: ${elapsed}s"
    if [[ -n "${GITHUB_STEP_SUMMARY:-}" ]]; then
        printf -- '- %s: %dm %02ds\n' "$1" "$((elapsed / 60))" "$((elapsed % 60))" >> "$GITHUB_STEP_SUMMARY"
    fi
    stage_start=$SECONDS
}

phase=${3:-all}
xz_level=-9
LINUX_WINE="$RUNTIME/wine"
if [[ ${2:-} == --dev || ${2:-} == --fx ]]; then
    xz_level=-3
    LINUX_WINE="$WORK/dev/wine"
elif [[ "$phase" != all ]]; then
    fail "Split packaging is for development builds only"
fi

build_rosetta() {
    "$RUNTIME/scripts/build.sh"
    stage_done "Rosetta"
}

build_mach9() {
    "$RUNTIME/scripts/build-mach9.sh"
    stage_done "Mach9"
}

build_linux() {
    if [[ "$LINUX_WINE" != "$RUNTIME/wine" ]]; then
        "$RUNTIME/scripts/build.sh" --linux-tools --dev
        stage_done "Linux Wine host tools"
        "$RUNTIME/scripts/build-linux.sh" --dev
    else
        "$RUNTIME/scripts/build-linux.sh"
    fi
    stage_done "Linux"
}

# The build keeps its debug information for development. Without it, the
# runtime shrinks from about 1 GB to 400 MB. Mach-O files lose their debug map,
# which points into this build tree, and are signed again.
strip_debug() {
    local binary
    find "$PACKAGE/lib/wine" "$PACKAGE/lib/dxmt" -path '*-windows/*' -type f -print0 |
        xargs -0 -n 64 -P "$JOBS" "$STRIP" --strip-debug
    for binary in "$PACKAGE"/bin/* "$PACKAGE"/lib/wine/x86_64-unix/* "$PACKAGE"/lib/dxmt/x86_64-unix/*; do
        codesign --remove-signature "$binary"
        strip -S "$binary"
        codesign --sign - "$binary"
    done
}

# Apple's license forbids modifying D3DMetal, so it goes in after stripping:
# its unix libraries link to libd3dshared.dylib, which strip would follow. Its
# DLLs go in lib/d3dmetal, beside Wine's own, as DXMT's go in lib/dxmt: Obelisk
# puts the folder of a game's graphics backend first in Wine's DLL search.
#
# D3DMetal has no d3d10core, and lib/dxmt comes after it for 32-bit programs,
# so a 64-bit program found DXMT's. That one imports D3D11CoreCreateDevice,
# which D3DMetal's d3d11 lacks, and Wine stopped the program, as it stopped
# Rockstar's games. Wine's own d3d10core goes beside D3DMetal's DLLs, as in
# CrossOver: it asks D3DMetal's dxgi, which refuses Direct3D 10 with an error
# the program can handle.
add_d3dmetal() {
    ditto "$WORK/d3dmetal/lib/external" "$PACKAGE/lib/external"
    ditto "$WORK/d3dmetal/lib/wine" "$PACKAGE/lib/d3dmetal"
    cp "$PACKAGE/lib/wine/x86_64-windows/d3d10core.dll" "$PACKAGE/lib/d3dmetal/x86_64-windows/"
}

# The Linux engine's runtime: the engine, the render servers with DXMT and
# d3dmetal-native, Neptune's DLLs for the prefix, voile-wine built for Linux with
# Proton's Steam bridge, Valve's Linux steamclient and the Debian root. Wine's ELF
# and PE files lose their debug information, which points into this build tree;
# Valve's steamclient, outside wine/, stays as Valve ships it. The D3DMetal
# backend uses the runtime's own lib/external/D3DMetal.framework.
add_linux() {
    local linux="$PACKAGE/linux"
    cp -cR "$WORK/linux/stage" "$linux"
    if [[ "$LINUX_WINE" != "$RUNTIME/wine" ]]; then
        # Additional streaming plugins only, never overlay the built Wine or GStreamer core.
        local archive
        archive="$(fetch fx-rtsp)"
        tar -xzf "$archive" -C "$linux/root"
    fi
    rm -rf "$linux/wine/share/man"
    find "$linux/wine/lib/wine" -type f \( -path '*-windows/*' -o -path '*-unix/*' \) -print0 |
        xargs -0 -n 64 -P "$JOBS" "$STRIP" --strip-debug
}

# A function the SDK declares for a newer macOS than the runtime supports is a weak import, NULL on older
# macOS, so calling it crashes: Wine and glib called macOS 27's pipe2 on macOS 26. Only these libSystem
# symbols may be weak, as their callers check them first. Apple's D3DMetal, in lib/external, is as Apple ships it.
WEAK_LIBSYSTEM=(___ulock_wait2 __availability_version_check)
check_weak_imports() {
    local binary symbol
    while IFS= read -r binary; do
        file -b "$binary" | grep -q Mach-O || continue
        while IFS= read -r symbol; do
            [[ " ${WEAK_LIBSYSTEM[*]} " == *" $symbol "* ]] ||
                fail "${binary#"$PACKAGE"/} weak-imports $symbol, which older macOS lacks"
        done < <(xcrun dyld_info -imports "$binary" | awk '/\[weak-import\] \(from libSystem\)/ { print $2 }')
    done < <(find "$PACKAGE/bin" "$PACKAGE/lib" "$PACKAGE/linux/engine" "$PACKAGE/linux/graphics" \
        \( -path "$PACKAGE/lib/external" -o -name '*-windows' \) -prune -o -type f -print)
}

# The licenses of everything the archive ships. Valve's steamclient libraries,
# Windows and Linux, come with none. Those of LLVM and of GnuTLS's and
# GStreamer's dependencies come from their downloads: the release workflow keeps
# what those steps install, not their build folders.
copy_macos_licenses() {
    local licenses="$1" module
    mkdir -p "$licenses/d3dmetal"
    cp "$WORK/d3dmetal/License.rtf" "$WORK/d3dmetal/Acknowledgements.rtf" "$licenses/d3dmetal/"
    cp "$RUNTIME/wine/COPYING.LIB" "$licenses/wine.txt"
    cp "$WORK/src/freetype/docs/FTL.TXT" "$licenses/freetype.txt"
    cp "$WORK/src/gnutls/gnutls/doc/COPYING.LESSER" "$licenses/gnutls.txt"
    cp "$WORK/src/gnutls/gmp/COPYING.LESSERv3" "$licenses/gmp.txt"
    tar -xzOf "$(download nettle)" '*/COPYING.LESSERv3' > "$licenses/nettle.txt"
    # glib's COPYING is a link to this file.
    tar -xJOf "$(download glib)" '*/LICENSES/LGPL-2.1-or-later.txt' > "$licenses/glib.txt"
    tar -xjOf "$(download pcre2)" '*/LICENCE' > "$licenses/pcre2.txt"
    tar -xzOf "$(download proxy-libintl)" '*/COPYING' > "$licenses/proxy-libintl.txt"
    cp "$RUNTIME/dxmt/LICENSE" "$licenses/dxmt.txt"
    cp "$RUNTIME/dxmt/COPYING.LIB" "$licenses/dxmt-COPYING.LIB.txt"
    tar -xJOf "$(download llvm)" '*/llvm/LICENSE.TXT' > "$licenses/llvm.txt"
    mkdir -p "$licenses/gstreamer"
    for module in gstreamer gst-plugins-base gst-plugins-good gst-plugins-bad gst-plugins-ugly; do
        cp "$WORK/src/gstreamer/subprojects/$module/COPYING" "$licenses/gstreamer/$module.txt"
    done
    cp "$WORK/src-proton/lsteamclient/LICENSE" "$licenses/lsteamclient.txt"
    cp "$(download wine-mono-license)" "$licenses/wine-mono.txt"
    tar -xzOf "$(download proton)" '*/LICENSE.proton' > "$licenses/steam_helper.txt"
}

copy_linux_licenses() {
    local licenses="$1" module
    mkdir -p "$licenses/linux"
    cp "$WORK"/linux/lkd/licenses/* "$WORK"/linux/neptune/licenses/* "$WORK"/linux/dxmt/licenses/* \
        "$WORK"/linux/d3dmetal-native/licenses/* "$licenses/linux/"
    cp "$WORK/linux/dxmt/SOURCE" "$licenses/linux/dxmt-source.txt"
    for module in gstreamer gst-plugins-base gst-libav; do
        cp "$WORK/linux/src/$module/COPYING" "$licenses/linux/$module.txt"
    done
    # gst-libav uses the GPL build of FFmpeg in the Debian root.
    cp "$RUNTIME/LICENSE" "$licenses/linux/gst-libav-GPL.txt"
    # The Debian root: every package with its version and URL, which also locate its source package.
    cp "$WORK"/linux/debian-root/lock*.json "$licenses/linux/"
}

source "$RUNTIME/scripts/camera-manifest.sh"

write_manifest() {
    local proton gst_linux camera
    camera="$(camera_manifest "$PACKAGE/linux")"
    proton="$(basename "$(field proton url)" .tar.gz)"
    gst_linux="$(PKG_CONFIG_PATH= PKG_CONFIG_LIBDIR="$WORK/linux/sysroot/usr/lib/x86_64-linux-gnu/pkgconfig" \
        pkg-config --modversion gstreamer-1.0)"
    cat > "$PACKAGE/runtime.json" <<EOF
{
  "version": "$VERSION",
  "contract": $(tr -d '[:space:]' < "$RUNTIME/CONTRACT"),
  "voile": "$(git -C "$RUNTIME" rev-parse HEAD)",
  "crossover": "$CROSSOVER",
  "voile-wine": "$(git -C "$RUNTIME/wine" rev-parse HEAD)",
  "proton": "$proton",
  "wine-mono": "$(basename "$(field wine-mono url)" -x86.tar.xz | sed 's/^wine-mono-//')",
  "gstreamer": "$(PKG_CONFIG_LIBDIR="$WORK/deps/gstreamer/lib/pkgconfig" pkg-config --modversion gstreamer-1.0)",
  "glib": "$(basename "$(field glib url)" .tar.xz | sed 's/^glib-//')",
  "dxmt": "$(git -C "$RUNTIME/dxmt" rev-parse HEAD)",
  "llvm": "$(basename "$(field llvm url)" .src.tar.xz | sed 's/^llvm-project-//')",
  "d3dmetal": "$(cat "$WORK/d3dmetal/VERSION")",
  "mach9": "$(basename "$(dirname "$(field mach9 url)")")",
  "linux": {
    "voile-wine": "$linux_wine_commit",
    "voile-lkd": "$(plutil -extract voile-lkd raw -o - "$WORK/linux/lkd/VERSION.json")",
    "fex": "$(plutil -extract fex raw -o - "$WORK/linux/lkd/VERSION.json")",
    "neptune": "$(plutil -extract neptune raw -o - "$WORK/linux/neptune/VERSION.json")",
    "dxmt": "$(git -C "$RUNTIME/dxmt" rev-parse HEAD)",
    "d3dmetal-native": "$(basename "$(field d3dmetal-native url)" .tar.gz)",
    "steamclient": "$(basename "$(field steam-linux url)")",
    "gstreamer": "$gst_linux",
$camera
    "debian-root": "$(basename "$(field debian-root url)" .tar.xz)"
  }
}
EOF
}

# Extracted anywhere, the archive must create a prefix and run Windows programs
# of both architectures, with each engine.
verify() {
    local root="$WORK/verify" output program status programs=(cmd 'C:\windows\syswow64\cmd.exe')
    rm -rf "$root"
    mkdir -p "$root"
    tar -xJf "$ARCHIVE" -C "$root"
    local wine="$root/$NAME/bin/wine" prefix="WINEPREFIX=$root/prefix"
    env "$prefix" "${WINE_ENVIRONMENT[@]}" "$wine" wineboot --init
    for program in "${programs[@]}"; do
        output="$(env "$prefix" "${WINE_ENVIRONMENT[@]}" "$wine" "$program" /c ver)"
        [[ "$output" == *Windows* ]] || fail "$program did not run from the archive: $output"
    done
    env "$prefix" "$root/$NAME/bin/wineserver" -w
    "$RUNTIME/tests/process-rules.sh" "$root/$NAME"
    # The first run creates the prefix, and wineboot's Wow64Install pass runs 32-bit code in it. The 32-bit cmd
    # runs Wine's i386 modules in a 64-bit process (new WoW64), which needs the engine to serve WoW64's int $0x80
    # set_thread_area and its mov to %fs in 64-bit code. If wineboot hangs, cmd still prints its version after
    # 5 minutes and wineserver -w waits until the timeout, so a run that the timeout or a signal stops
    # (128 + signal) fails whatever it printed.
    local linux="$root/$NAME/linux"
    mkdir -p "$root/home"
    # Use the build's inspection tool, but only the extracted runtime's libraries, plugins and scanner.
    local gst_version
    gst_version="$(plutil -extract linux.gstreamer raw -o - "$root/$NAME/runtime.json")"
    FEXDARWIN_LKD=1 FEXDARWIN_ROOT="$linux/root" FEXDARWIN_ROOT_RO=1 \
        FEXDARWIN_BIND="/opt/tools=$WORK/linux/sysroot/usr/bin:ro;/opt/obelisk=$linux/guest:ro;/home/user=$root/home" \
        "$linux/engine/run-with-timeout.sh" 60 "$linux/engine/fexdarwin-run" \
        --env HOME=/home/user --env PATH=/opt/tools:/usr/bin:/bin \
        /bin/sh -ec 'for element in filesrc videoconvert avdec_h264; do
            gst-inspect-1.0 --atleast-version="$1" "$element"
        done' sh "$gst_version" || fail "Missing GStreamer $gst_version elements in the Linux runtime"
    for program in "${programs[@]}"; do
        status=0
        output="$(FEXDARWIN_LKD=1 FEXDARWIN_ROOT="$linux/root" FEXDARWIN_ROOT_RO=1 \
            FEXDARWIN_BIND="/opt/wine=$linux/wine:ro;/home/user=$root/home" \
            "$linux/engine/run-with-timeout.sh" 600 "$linux/engine/fexdarwin-run" \
            --env HOME=/home/user --env USER=user --env PATH=/opt/wine/bin:/usr/bin:/bin \
            --env WINEPREFIX=/home/user/prefix --env WINEDEBUG=-all \
            --env 'WINEDLLOVERRIDES=mscoree,mshtml=;winemenubuilder.exe=d' \
            /bin/sh -c "/opt/wine/bin/wine '$program' /c ver; /opt/wine/bin/wineserver -w" 2>/dev/null)" ||
            status=$?
        ((status < 128)) ||
            fail "$program was stopped on the Linux engine ($status: the 600 s timeout or a signal): $output"
        [[ "$output" == *Windows* ]] ||
            fail "$program did not run through the Linux engine from the archive: $output"
    done
    "$RUNTIME/scripts/verify-mach9.sh" "$root/$NAME" "$root/arm64-prefix"
    rm -rf "$root"
}

# CI builds the engines on separate Macs. Transfer only installed files,
# licensing, manifest inputs and the tools used by the final smoke tests.
# Tar preserves executable bits and symlinks that Actions artifacts lose.
case "$phase" in
    macos)
        build_rosetta
        build_mach9
        copy_macos_licenses "$WORK/mac-licenses"
        git -C "$RUNTIME" rev-parse HEAD > "$WORK/macos.commit"
        COPYFILE_DISABLE=1 tar -C "$WORK" -cf - macos.commit stage steam-windows d3dmetal \
            mach9/stage mac-licenses deps/gstreamer/lib/pkgconfig toolchain/llvm-mingw |
            zstd -T0 -1 -o "$WORK/macos.tar.zst"
        exit 0
        ;;
    linux)
        build_linux
        copy_linux_licenses "$WORK/guest-licenses"
        git -C "$RUNTIME" rev-parse HEAD > "$WORK/linux.commit"
        git -C "$LINUX_WINE" rev-parse HEAD > "$WORK/linux/wine-revision"
        COPYFILE_DISABLE=1 tar -C "$WORK" -cf - linux.commit linux/stage guest-licenses \
            linux/wine-revision linux/{lkd,neptune}/VERSION.json linux/sysroot/usr/bin \
            linux/sysroot/usr/lib/x86_64-linux-gnu/pkgconfig |
            zstd -T0 -1 -o "$WORK/linux.tar.zst"
        exit 0
        ;;
    assemble)
        revision="$(git -C "$RUNTIME" rev-parse HEAD)"
        for engine in macos linux; do
            zstd -dc "$WORK/$engine.tar.zst" | tar -xf - -C "$WORK"
            [[ "$(<"$WORK/$engine.commit")" == "$revision" ]] || fail "Wrong $engine revision"
        done
        linux_wine_commit="$(cat "$WORK/linux/wine-revision")"
        [[ "$linux_wine_commit" =~ ^[0-9a-f]{40}$ ]] || fail "Invalid Linux Wine revision"
        stage_done "Restore engines"
        ;;
    all)
        build_rosetta
        build_linux
        build_mach9
        linux_wine_commit="$(git -C "$LINUX_WINE" rev-parse HEAD)"
        ;;
    *) fail "Unknown package phase: $phase" ;;
esac

echo "==> $NAME"
rm -rf "$WORK/package" "$RELEASE"
mkdir -p "$WORK/package" "$RELEASE"
cp -cR "$WORK/stage" "$PACKAGE"
rm -rf "$PACKAGE/share/man"
mkdir "$PACKAGE/steam"
cp "$WORK/steam-windows/steamclient.dll" "$WORK/steam-windows/steamclient64.dll" "$PACKAGE/steam/"
strip_debug
add_d3dmetal
"$RUNTIME/scripts/build-process-support.sh" "$PACKAGE"
add_linux
# Its minimum macOS is 27. The older systems checked below run the other
# engines. Copy Mach9 with its symlinks, licences and signature intact.
cp -cR "$WORK/mach9/stage" "$PACKAGE/arm64"
check_weak_imports
if [[ "$phase" == assemble ]]; then
    ditto "$WORK/mac-licenses" "$PACKAGE/licenses"
    ditto "$WORK/guest-licenses" "$PACKAGE/licenses"
else
    copy_macos_licenses "$PACKAGE/licenses"
    copy_linux_licenses "$PACKAGE/licenses"
fi
write_manifest
if [[ "$LINUX_WINE" != "$RUNTIME/wine" ]]; then
    jq -e --arg sha "$(git -C "$RUNTIME" rev-parse HEAD)" '
        .voile == $sha and .linux.camera.protocol == 1 and
        (.linux.camera.sha256 | length == 4) and .linux.gstreamer == "1.28.10"
    ' "$PACKAGE/runtime.json" >/dev/null
    for arch in x86_64 i386; do
        test -s "$PACKAGE/linux/wine/lib/wine/$arch-windows/mf.dll"
    done
fi
stage_done "Assembly and stripping"
# Use parallel xz for both formats, with faster compression for development builds.
COPYFILE_DISABLE=1 tar --create --no-mac-metadata --no-xattrs --uid 0 --gid 0 --numeric-owner \
    --file - -C "$WORK/package" "$NAME" | xz "$xz_level" -T0 > "$ARCHIVE"
stage_done "Compression (xz $xz_level)"
(cd "$RELEASE" && shasum -a 256 "$NAME.tar.xz" > "$NAME.tar.xz.sha256")
echo "==> Checking the archive"
verify
stage_done "Checksum and smoke tests"
echo "Runtime archive: $ARCHIVE ($(du -h "$ARCHIVE" | cut -f1))"
