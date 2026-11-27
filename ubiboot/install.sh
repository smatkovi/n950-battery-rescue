#!/bin/sh
# Install (or remove) charging in ubiboot: copies ubiboot-charge.sh,
# charge-loop.sh and i2crw to MYDOCS/boot/n950-battery-rescue/ and appends
# ubiboot.conf.append to MYDOCS/boot/ubiboot.conf (after a backup; an
# earlier copy of the block is replaced).
#
# MYDOCS is the FAT partition that holds boot/ubiboot.conf: /home/user/MyDocs
# when run on the phone under MeeGo, or that partition mounted on a PC from
# ubiboot's maintenance mode.
#
# usage: install.sh MYDOCS
#        install.sh --remove MYDOCS
set -e
remove=0
[ "$1" = --remove ] && { remove=1; shift; }
M=${1:?usage: install.sh [--remove] MYDOCS}
B=$M/boot; C=$B/ubiboot.conf; D=$B/n950-battery-rescue
HERE=$(cd "$(dirname "$0")" && pwd)
[ -f "$C" ] || { echo "no $C" >&2; exit 1; }
for f in "$HERE/ubiboot-charge.sh" "$HERE/ubiboot.conf.append" "$HERE/../device/charge-loop.sh" "$HERE/../bin/i2crw"; do
  [ -f "$f" ] || { echo "missing $f" >&2; exit 1; }
done

bak=$C.bak-battery-rescue-$(date +%Y%m%d%H%M%S)
cp "$C" "$bak"
# the config without an earlier copy of the block and without trailing blank lines
awk '/^# --- n950-battery-rescue/ { skip = 1 }
     !skip { l[++n] = $0 }
     /^# --- end n950-battery-rescue ---/ { skip = 0 }
     END { while (n && l[n] ~ /^[ \t\r]*$/) n--; for (i = 1; i <= n; i++) print l[i] }' "$C" > "$C.new"
if [ $remove = 0 ]; then
  mkdir -p "$D"
  cp "$HERE/ubiboot-charge.sh" "$HERE/../device/charge-loop.sh" "$HERE/../bin/i2crw" "$D/"
  { echo; cat "$HERE/ubiboot.conf.append"; } >> "$C.new"
fi
sh -n "$C.new"   # ubiboot sources this file: a syntax error there would stop its boot
mv "$C.new" "$C"
[ $remove = 1 ] && rm -rf "$D"
sync
echo "$( [ $remove = 1 ] && echo removed || echo installed ). Backup of the old config: $bak"
