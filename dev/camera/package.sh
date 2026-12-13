#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
source scripts/camera-manifest.sh
write_overlay() {
    local stage="$1" camera
    camera="$(camera_manifest "$stage")"
    [[ -n "$camera" ]] || { echo 'Camera transport not built' >&2; exit 1; }
    cat > "$stage/overlay.json" <<EOF
{
$camera
    "base": "v26.3.0-27",
    "fx": "v0.1.14-metalfx",
    "gstreamer": "1.28.10",
    "voile": "$(git rev-parse HEAD)",
    "wine": "$(git -C wine rev-parse HEAD)",
    "wsd": "$(git -C voile-lkd rev-parse HEAD)"
}
EOF
    jq -e '.camera.protocol == 1 and
    (.camera.sha256 | length == 4 and all(.[]; test("^[0-9a-f]{64}$"))) and
    ([.voile,.wine,.wsd] | all(.[]; test("^[0-9a-f]{40}$")))' "$stage/overlay.json" >/dev/null
}

# Check the same serializer and JSON validation before the lengthy Wine build.
if [[ ${1:-} == --preflight ]]; then
    tmp="$(mktemp -d)"
    trap 'rm -rf "$tmp"' EXIT
    mkdir -p "$tmp/wine/lib/wine"/x86_64-{windows,unix}
    for mod in avicap32 qcap; do
        echo /run/obelisk-camera/v1.sock > "$tmp/wine/lib/wine/x86_64-unix/$mod.so"
        echo "$mod" > "$tmp/wine/lib/wine/x86_64-windows/$mod.dll"
    done
    write_overlay "$tmp"
    test -s build/src-proton/lsteamclient/LICENSE
    tar -tzf build/downloads/5b89db940e0ebe3a137a6009a3589232fe084c09.tar.gz '*/LICENSE.proton'
    exit 0
fi
stage="$PWD/build/linux/stage"
out="$PWD/build/camera-dist"
lib="$stage/wine/lib/wine"
media="$stage/root/usr/lib/x86_64-linux-gnu"
mkdir -p "$out" "$stage/engine" "$stage/licenses"
install -m755 voile-lkd/wsd/bin/wsd "$stage/engine/wsd"
codesign --verify --strict "$stage/engine/wsd"
rm -rf "$stage/wine/share/man"
find "$lib" -type f \( -path '*-windows/*' -o -path '*-unix/*' \) -print0 |
    xargs -0 -n 64 -P 3 build/toolchain/llvm-mingw/bin/llvm-strip --strip-debug
for module in avicap32 qcap wineobelisk winegstreamer lsteamclient ntdll; do
    file -b "$lib/x86_64-unix/$module.so" | grep -q 'ELF 64-bit.*x86-64'
done
for module in avicap32 qcap lsteamclient ntdll; do
    file -b "$lib/x86_64-windows/$module.dll" | grep -q 'PE32+.*x86-64'
done
test -s "$lib/i386-windows/ntdll.dll"
test -x "$stage/wine/bin/wine"
test -x "$stage/wine/bin/wineserver"
test -s "$media/gstreamer-1.0/libgstlibav.so"
test -x "$media/gstreamer1.0/gstreamer-1.0/gst-plugin-scanner"
grep -Fxq 'Version: 1.28.10' build/linux/sysroot/usr/lib/x86_64-linux-gnu/pkgconfig/gstreamer-1.0.pc
write_overlay "$stage"
cp wine/COPYING.LIB "$stage/licenses/wine.txt"
cp voile-lkd/LICENSE "$stage/licenses/wsd.txt"
cp build/src-proton/lsteamclient/LICENSE "$stage/licenses/lsteamclient.txt"
tar -xzOf build/downloads/5b89db940e0ebe3a137a6009a3589232fe084c09.tar.gz '*/LICENSE.proton' > "$stage/licenses/steam_helper.txt"
cp LICENSE "$stage/licenses/gst-libav-GPL.txt"
for mod in gstreamer gst-plugins-base gst-libav; do
    cp "build/linux/src/$mod/COPYING" "$stage/licenses/$mod.txt"
done
export COPYFILE_DISABLE=1
tar -czf "$out/overlay.tar.gz" -C "$stage" overlay.json engine wine root licenses
# Include unmodified upstream inputs and our patches, never credentials or the installed FX base.
mkdir -p build/camera-source
git archive HEAD | tar -xf - -C build/camera-source
git -C wine archive HEAD | tar -xf - -C build/camera-source/wine
git -C voile-lkd archive HEAD | tar -xf - -C build/camera-source/voile-lkd
cp -R build/src-proton build/camera-source/
cp build/downloads/{gstreamer,gst-plugins-base,gst-libav}-1.28.10.tar.xz build/camera-source/
tar -czf "$out/source.tar.gz" -C build/camera-source .
(cd "$out" && shasum -a 256 overlay.tar.gz source.tar.gz | tee SHA256SUMS)
