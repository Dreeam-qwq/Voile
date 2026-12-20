#!/bin/bash
# Only in a clean, disposable checkout. Never switch an existing submodule.
set -euo pipefail
cd "$(dirname "$0")/../.."
checkout() {
    local dir="$1" repo="$2" commit="$3"
    [[ ! -e "$dir" || (-d "$dir" && ! -L "$dir" && -z "$(ls -A "$dir")") ]] ||
        { echo "$dir is not empty" >&2; exit 1; }
    git init -q "$dir"
    git -C "$dir" remote add origin "https://github.com/SpecialOperations/$repo.git"
    git -C "$dir" fetch --depth=1 origin "$commit"
    git -C "$dir" checkout --detach FETCH_HEAD
    test "$(git -C "$dir" rev-parse HEAD)" = "$commit"
}
patches="$PWD/dev/camera"
if [[ ${1:-} == --full ]]; then
    # Keep the macOS Wine submodule intact for Rosetta and Mach9.
    mkdir -p build/dev
    cd build/dev
fi
checkout wine voile-wine 320857edd847f6623518b3ef936dfbfe815e6fb1
checkout voile-lkd voile-lkd e5b5d48ce4e22c07175ec06d5193802603e21346
git -C wine apply --index "$patches"/wine-*.patch
git -C voile-lkd apply --index "$patches/wsd-ime.patch"
if [[ ${1:-} == --full ]]; then
    git -C voile-lkd submodule update --init --depth 1 fex
    for bins in fex-gcc-target-tests-bins fex-gvisor-tests-bins fex-posixtest-bins; do
        git -C voile-lkd/fex config "submodule.External/$bins.update" none
    done
    git -C voile-lkd/fex submodule update --init --recursive --depth 1 --jobs 4
    exit 0
fi
MACOSX_DEPLOYMENT_TARGET=26.0 bash voile-lkd/wsd/build.sh
codesign --verify --strict voile-lkd/wsd/bin/wsd
test "$(lipo -archs voile-lkd/wsd/bin/wsd)" = arm64
mkdir -p build/deps/gstreamer/bin
for tool in glib-mkenums glib-genmarshal; do
    ln -s "$(brew --prefix glib)/bin/$tool" "build/deps/gstreamer/bin/$tool"
    test -x "build/deps/gstreamer/bin/$tool"
done
