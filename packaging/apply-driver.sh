#!/bin/bash
set -euo pipefail

# Overlay the bcachefs graphdriver onto an unpacked containers/storage tree.
#
# Usage: apply-driver.sh [--module PATH] [--strip-tests] <storage-tree> <driver-dir>
#
# <storage-tree> is a directory containing drivers/ and pkg/archive/ — either a
# containers/storage source tree or podman's vendor/go.podman.io/storage.

usage() {
    echo "usage: apply-driver.sh [--module PATH] [--strip-tests] <storage-tree> <driver-dir>" >&2
    exit 2
}

module=""
strip_tests=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --module) [[ $# -ge 2 ]] || usage; module="$2"; shift 2 ;;
        --strip-tests) strip_tests=1; shift ;;
        --) shift; break ;;
        -*) echo "unknown option: $1" >&2; usage ;;
        *) break ;;
    esac
done

[[ $# -eq 2 ]] || usage

src="$1"
driver="$2"
linux="$src/drivers/driver_linux.go"
generic="$src/drivers/driver.go"

for f in "$linux" "$generic" "$src/pkg/archive/changes_linux.go" "$driver/bcachefs.go"; do
    [[ -f "$f" ]] || { echo "missing $f" >&2; exit 1; }
done

install -d "$src/drivers/bcachefs"
install -m 0644 "$driver/bcachefs.go" "$driver/dummy_unsupported.go" "$src/drivers/bcachefs/"
install -m 0644 "$driver/register_bcachefs.go" "$src/drivers/register/"

if [[ $strip_tests -eq 0 ]]; then
    install -m 0644 "$driver/bcachefs_test.go" "$src/drivers/bcachefs/"
fi

# ProtoDriver keeps growing, and the types the new methods name do not exist in
# older trees (no SyncMode type before storage 1.63, no internal/tempdir package
# before 1.59). Each such method therefore sits in its own file, installed only
# when the target tree asks for it. Ask the target instead of tracking a
# per-distro flag: it is the authority, and either mistake is a loud compile
# error (a missing method fails to satisfy ProtoDriver, a stray one references
# an undefined type or package).
install_optional() {
    local file="$1" what="$2"
    [[ -f "$driver/$file" ]] || {
        echo "$generic declares $what but $driver/$file is missing" >&2
        exit 1
    }
    echo "apply-driver: storage declares $what, installing $file"
    install -m 0644 "$driver/$file" "$src/drivers/bcachefs/"
}

if grep -qE '^type SyncMode ' "$generic"; then
    install_optional syncmode.go SyncMode
else
    echo "apply-driver: storage has no SyncMode type, omitting syncmode.go"
fi

if grep -qF 'DeferredRemove(id string)' "$generic"; then
    install_optional deferredremove.go DeferredRemove
else
    echo "apply-driver: storage has no DeferredRemove, omitting deferredremove.go"
fi

# One walker file per walkchunk signature. An unknown signature is an error:
# falling back to the standalone walker would drop upstream's xattr handling.
changes="$src/pkg/archive/changes_linux.go"
sig=$(awk '/^func walkchunk\(/ { print; exit }' "$changes")
case "$sig" in
    'func walkchunk(path string, fi os.FileInfo, dir string, root *FileInfo) error {')
        full=changes_full.go ;;
    'func walkchunk(root *os.Root, fsPath string, fi os.FileInfo, rootFI *FileInfo) error {')
        full=changes_full_root164.go ;;
    'func walkchunk(rootFI *FileInfo, fsPath string, parentRoot *os.Root, fsBasename string, fi os.FileInfo, rootCache *rootlookupcache.Cache) error {')
        full=changes_full_linux.go ;;
    *)
        echo "unknown walkchunk in $changes: ${sig:-<none>}" >&2
        exit 1 ;;
esac
[[ -f "$driver/$full" ]] || { echo "missing $driver/$full" >&2; exit 1; }
echo "apply-driver: installing $full"
install -m 0644 "$driver/$full" "$src/pkg/archive/"

# storage >= 1.60 renamed the module to go.podman.io/storage
if [[ -n "$module" && "$module" != "github.com/containers/storage" ]]; then
    find "$src/drivers/bcachefs" \
         "$src/drivers/register/register_bcachefs.go" \
         "$src/pkg/archive/$full" \
         -name '*.go' -exec sed -i "s|github.com/containers/storage|$module|g" {} +
fi

# driver_linux.go needs three independent edits. Each is guarded and verified
# separately: a single shared guard would skip edits that are still missing, and
# a single shared check would let a reformatted upstream silently no-op two of
# them while the build still succeeds — yielding a driver that never appears in
# Priority/FsNames. awk does the anchored matching because `grep` may be ugrep.
has_const()    { grep -qF 'FsMagicBcachefs = FsMagic(0xca451a4e)' "$linux"; }
has_fsname()   { grep -qF 'FsMagicBcachefs:' "$linux"; }
has_priority() { awk '/^\t\t"bcachefs",$/ { found = 1 } END { exit !found }' "$linux"; }

has_const || sed -i \
    '/FsMagicZfs = FsMagic(0x2fc12fc1)/a\\t// FsMagicBcachefs filesystem id for bcachefs\n\tFsMagicBcachefs = FsMagic(0xca451a4e)' "$linux"
has_priority || sed -i '/^\t\t"btrfs",$/a\\t\t"bcachefs",' "$linux"
has_fsname || sed -i '/FsMagicBtrfs:.*"btrfs",/a\\t\tFsMagicBcachefs:    "bcachefs",' "$linux"

failed=()
has_const    || failed+=("FsMagicBcachefs constant")
has_priority || failed+=("Priority entry")
has_fsname   || failed+=("FsNames entry")

if [[ ${#failed[@]} -gt 0 ]]; then
    printf 'driver_linux.go: anchor did not match, edit not applied: %s\n' "${failed[@]}" >&2
    echo "upstream $linux likely changed formatting; fix the sed anchors" >&2
    exit 1
fi
