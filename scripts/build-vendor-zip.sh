#!/usr/bin/env bash
# Package prebuilt vendor blobs into a flashable erofs vendor.img zip.
# Usage: build-vendor-zip.sh <blob_dir> <file_contexts> <out_dir>
#   blob_dir       : directory whose CONTENTS become the /vendor image root
#   file_contexts  : device-tree sepolicy/vendor/file_contexts
#   out_dir        : where vendor.img and the flashable zip are written
set -euo pipefail

BLOBS="$1"
FC="$2"
OUT="$3"
PART_SIZE=805306368   # BOARD_VENDORIMAGE_PARTITION_SIZE (768 MiB)
BY_NAME=/dev/block/platform/bootdevice/by-name/vendor

[ -d "$BLOBS" ] || { echo "ERROR: blob dir missing: $BLOBS" >&2; exit 1; }
[ -f "$FC" ]     || { echo "ERROR: file_contexts missing: $FC" >&2; exit 1; }
mkdir -p "$OUT"
# The zip step below cd's into $ZIPDIR; a relative $OUT would no longer resolve there.
OUT="$(cd "$OUT" && pwd)"

STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
mkdir -p "$STAGE/root"
cp -a "$BLOBS/." "$STAGE/root/"

# Modes: dirs 0755, regular files 0644, executables (ELF / *.sh) 0755.
find "$STAGE/root" -type d -exec chmod 0755 {} +
find "$STAGE/root" -type f -exec chmod 0644 {} +
python3 - "$STAGE/root" <<'PY'
import os, sys
root = sys.argv[1]
for dp, dn, fn in os.walk(root):
    for f in fn:
        p = os.path.join(dp, f)
        if os.path.islink(p):
            continue
        with open(p, 'rb') as fh:
            magic = fh.read(4)
        if magic == b'\x7fELF' or f.endswith('.sh'):
            os.chmod(p, 0o755)
PY

# SELinux: catch-all vendor_file, then device file_contexts (last match wins).
# security.selinux xattrs can only be written by root on the CI runner, so the
# whole labeling pass runs under sudo (one sudo, not one per file).
sudo python3 - "$STAGE/root" "$FC" <<'PY'
import os, re, sys, subprocess
root, fc = sys.argv[1], sys.argv[2]
rules = [('/vendor(/.*)?', 'u:object_r:vendor_file:s0')]
for ln in open(fc, encoding='utf-8', errors='replace'):
    ln = ln.strip()
    if not ln or ln.startswith('#'):
        continue
    parts = ln.split()
    if len(parts) >= 2:
        rules.append((parts[0], parts[1]))
comp = [(re.compile(rx), ctx) for rx, ctx in rules]
def ctx_for(mp):
    best = None
    for rx, ctx in comp:
        if rx.fullmatch(mp):
            best = ctx
    return best
n = 0
for dp, dn, fn in os.walk(root):
    for name in dn + fn:
        p = os.path.join(dp, name)
        if os.path.islink(p):
            continue
        mp = '/vendor/' + os.path.relpath(p, root)
        c = ctx_for(mp)
        if c:
            subprocess.run(['setfattr', '-n', 'security.selinux', '-v', c, p],
                           check=True)
            n += 1
print('labeled', n, 'paths')
PY

# Uncompressed 4KiB erofs: matches the MT6765 erofs backport (LZ4/4KiB, no
# dedupe/fragments/tail-packing); uncompressed is a safe subset of that.
# Root is also required to READ security.selinux xattrs back out of the stage.
# erofs-utils 1.4 (ubuntu-22.04) has no -b flag; its default block size is the
# host page size (4096 on x86_64). Assert it below via superblock blkszbits.
sudo mkfs.erofs "$OUT/vendor.img" "$STAGE/root"
sudo chown "$(id -u):$(id -g)" "$OUT/vendor.img"
BLKZ="$(python3 -c "import sys; print(open(sys.argv[1],'rb').read(1037)[1036])" "$OUT/vendor.img")"
[ "$BLKZ" = "12" ] || { echo "ERROR: erofs block size is not 4096 (blkszbits=$BLKZ)" >&2; exit 1; }
SIZE="$(stat -c%s "$OUT/vendor.img")"
echo "vendor.img size: $SIZE (limit $PART_SIZE)"
if [ "$SIZE" -gt "$PART_SIZE" ]; then
  echo "ERROR: vendor.img exceeds vendor partition" >&2; exit 1
fi

# Verify: loop-mount and confirm SELinux labels are present.
MNT="$STAGE/mnt"
mkdir -p "$MNT"
if sudo mount -t erofs -o loop "$OUT/vendor.img" "$MNT"; then
  sudo ls -Z "$MNT" | head -20
  sudo umount "$MNT"
else
  echo "WARN: erofs loop-mount unavailable on runner; verifying with fsck.erofs"
  fsck.erofs "$OUT/vendor.img"
fi

# Recovery installer (shell update-binary, TWRP/OrangeFox compatible).
ZIPDIR="$STAGE/zip"
mkdir -p "$ZIPDIR/META-INF/com/google/android"
cp "$OUT/vendor.img" "$ZIPDIR/vendor.img"
cat > "$ZIPDIR/META-INF/com/google/android/update-binary" <<'SH'
#!/sbin/sh
# $1 = api, $2 = status fd, $3 = zip path
OUTFD="$2"
ZIP="$3"
ui_print() { echo "ui_print $1" > /proc/self/fd/"$OUTFD"; echo "ui_print" > /proc/self/fd/"$OUTFD"; }
abort() { ui_print "ERROR: $1"; exit 1; }
DEV="$(getprop ro.product.device)"
[ "$DEV" = "cereus" ] || abort "this package is for cereus, got $DEV"
ui_print "Remine vendor (erofs, 4.19 / Lineage-24)"
WORK=/tmp/remine-vendor
rm -rf "$WORK"; mkdir -p "$WORK"
unzip -o "$ZIP" vendor.img -d "$WORK" || abort "extract failed"
TARGET=/dev/block/platform/bootdevice/by-name/vendor
[ -b "$TARGET" ] || abort "vendor block device not found"
PSIZE="$(blockdev --getsize64 "$TARGET")"
ISIZE="$(stat -c%s "$WORK/vendor.img")"
[ "$ISIZE" -le "$PSIZE" ] || abort "image $ISIZE > partition $PSIZE"
ui_print "Writing vendor.img ($ISIZE bytes)"
dd if="$WORK/vendor.img" of="$TARGET" bs=4194304 || abort "dd failed"
sync
rm -rf "$WORK"
ui_print "Done. Flash the matching Lineage-24 system + remine kernel."
exit 0
SH
chmod 0755 "$ZIPDIR/META-INF/com/google/android/update-binary"
cat > "$ZIPDIR/META-INF/com/google/android/updater-script" <<'ED'
# Shell update-binary handles installation (TWRP/OrangeFox).
ui_print("Remine vendor: installed by update-binary");
ED
( cd "$ZIPDIR" && zip -q -r "$OUT/RemineVendor-flashable.zip" . )
ls -l "$OUT/RemineVendor-flashable.zip"
echo "OK"
