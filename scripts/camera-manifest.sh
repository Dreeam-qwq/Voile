# Advertise the optional transport only for a matched pair. Fingerprint the
# stripped modules and their PE callers so an overlay cannot mix camera ABIs.
camera_manifest() {
    local root="$1/wine/lib/wine" module file hashes=()
    for module in avicap32 qcap; do
        [[ -f "$root/x86_64-windows/$module.dll" && -f "$root/x86_64-unix/$module.so" ]] || return 0
        LC_ALL=C grep -aFq /run/obelisk-camera/v1.sock "$root/x86_64-unix/$module.so" || return 0
    done
    for file in "$root"/x86_64-unix/{avicap32,qcap}.so "$root"/x86_64-windows/{avicap32,qcap}.dll; do
        hashes+=("$(shasum -a 256 < "$file" | cut -d' ' -f1)") || return 1
    done
    printf '    "camera": {"protocol": 1, "sha256": ["%s", "%s", "%s", "%s"]},' "${hashes[@]}"
}
