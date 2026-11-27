#!/bin/sh
# n950-battery-rescue: charge in ubiboot itself, no PC program needed.
#
# ubiboot.conf runs this script (see ubiboot.conf.append) while ubiboot's
# init reads its configuration, about 4 s after power-on, once per boot:
#   - no cable: returns at once, nothing changes.
#   - cable in: copies i2crw and charge-loop.sh to /tmp/rescue and starts the
#     charge loop in the background. It charges for as long as ubiboot runs
#     (maintenance mode, boot menu) and ends when ubiboot starts an OS, whose
#     own charging takes over.
#   - wall charger (USB_DCP) and an almost empty battery: shows a charging
#     screen and holds the boot until the battery can take it, then lets
#     ubiboot go on (after a charger power-up: to the default OS).
#     Unplugging the charger ends the wait at once.
#   - PC: no wait, maintenance mode comes up as usual.
#   - In maintenance mode (on a PC, or on a charger where ubiboot.conf does
#     not tell chargers apart), a status line at the bottom of the screen
#     shows the charge. rescue.py on a PC follows the same loop.
#
# usage: ubiboot-charge.sh SRC [UNTIL [INPUT_PC [INPUT_WALL]]]
#   SRC         directory holding i2crw and charge-loop.sh
#   UNTIL       resting mV to wait for on a wall charger (default 3700, 0: never)
#   INPUT_PC    mA drawn from a PC port: 500 (default) or 800
#   INPUT_WALL  mA drawn from a wall charger: 500 or 800 (default)

SRC=$1; UNTIL=${2:-3700}; IN_PC=${3:-500}; IN_WALL=${4:-800}
R=${RESCUE_DIR:-/tmp/rescue}
PS=${N950_PS:-/sys/class/power_supply/usb}
BL=${N950_BL:-/sys/class/backlight}
WD=${N950_WD:-/dev/watchdog /dev/twl4030_wdt}
MODS=${N950_MODULES:-/proc/modules}
MAXMIN=240    # never hold the boot longer than this
RMOHM=400     # battery, contact and cable resistance for the resting voltage estimate
              # (measured on a BV-4D: 3540 mV at rest, 3763 mV at +620 mA = 360 mOhm)
DIM=40        # backlight while waiting, after the first minute

log() { logger "n950-battery-rescue: $*"; }
plugged() { p=0; [ -r $PS/present ] && read p < $PS/present; [ "$p" = 1 ]; }
alive() { p=$(cat $R/pid 2>/dev/null); [ -n "$p" ] && kill -0 $p 2>/dev/null; }

# reading: mv ma tc state from the newest line of the loop's log, mah charged
# since the loop started, secs it has been running
reading() {
  set -- $(awk '$3 == "mV" {
      if (n++ && $1 - pu > 0 && $1 - pu < 120) q += ($4 + pa) / 2 * ($1 - pu) / 3600
      if (n == 1) t0 = $1
      pu = $1; pa = $4; mv = $2; ma = $4; tc = $6; st = $8 }
    END { if (n) printf "%d %d %d %s %d %d\n", mv, ma, tc, st, q < 0 ? 0 : q + 0.5, pu - t0 }' $R/log 2>/dev/null)
  [ $# -eq 6 ] || return 1
  mv=$1; ma=$2; tc=$3; state=$4; mah=$5; secs=$6
  est=$((mv - ma * RMOHM / 1000))
}

txt() { fb_text2screen -B000 "$@" >/dev/null 2>&1; }
clr() { fb_text2screen -c -B000 "$@" >/dev/null 2>&1; }
kick() {
  # The watchdogs, every 5 s while we hold the boot. The kernel re-arms the
  # TWL5031 one with 30 s if NOLO started it, and nothing else kicks it this
  # early. Open, write, close: init opens these devices itself later, and a
  # device still held open here would make that fail and init exit.
  for w in $WD; do [ -c $w ] && echo X > $w 2>/dev/null; done
}

plugged || exit 0
type=USB; [ -r $PS/type ] && read type < $PS/type
input=$IN_PC; [ "$type" = USB_DCP ] && input=$IN_WALL

mkdir -p $R
if ! cp "$SRC/i2crw" "$SRC/charge-loop.sh" $R/ || ! chmod 755 $R/i2crw $R/charge-loop.sh; then
  log "cannot copy i2crw and charge-loop.sh from $SRC"; exit 0
fi
setsid $R/charge-loop.sh $R $input </dev/null >/dev/null 2>&1 &
i=0
while [ $i -lt 20 ] && ! grep -q -E ' (mV|ERROR|STOP) ' $R/log 2>/dev/null; do sleep 0.25; i=$((i + 1)); done
if ! alive; then
  log "charge loop did not start: $(grep -E 'ERROR|STOP' $R/log 2>/dev/null | tail -n 1)"; exit 0
fi
reading
log "charging from $type at $input mA input, battery $mv mV $ma mA (about $est mV at rest)"

status_line() {
  # One line at the bottom of the screen while maintenance mode (g_multi) is
  # up; never over the boot menu, which starts only after it is gone.
  (
    n=0
    while plugged && alive; do
      if [ $((n % 5)) -eq 0 ] && grep -q '^g_multi ' $MODS 2>/dev/null && reading; then
        clr -x 0 -y 440 -w 854 -h 40
        txt -s 2 -x 0 -y 448 -t "  Charging: $mv mV  $ma mA  $tc C  +$mah mAh"
      fi
      n=$((n + 1)); sleep 1
    done
  ) </dev/null >/dev/null 2>&1 &
}

# hold the boot only on a wall charger with an almost empty battery
if [ "$type" != USB_DCP ] || [ "$UNTIL" -le 0 ] || [ -z "$est" ] || [ "$est" -ge "$UNTIL" ]; then
  status_line; exit 0
fi
log "holding the boot until about $UNTIL mV at rest"
bl=""
for b in $BL/*; do [ -w $b/brightness ] && bl="$bl $b:$(cat $b/brightness)"; done
clr
txt -s 4 -y 40 -H center -t "Charging the battery"
txt -s 2 -y 340 -H center -t "Boots on at about $UNTIL mV at rest."
txt -s 2 -y 370 -H center -t "Unplug the charger to boot right away."
txt -s 2 -y 430 -H center -t "$type, $input mA"
why="enough charge"; nocur=0
while :; do
  kick
  if reading; then
    clr -x 0 -y 120 -w 854 -h 190
    txt -s 5 -y 130 -H center -t "$mv mV   $ma mA"
    txt -s 3 -y 215 -H center -t "+$mah mAh   $((secs / 60)) min   $tc C"
    txt -s 2 -y 270 -H center -t "about $est mV at rest"
    [ "$est" -ge "$UNTIL" ] && break
    if [ "$ma" -le 0 ]; then nocur=$((nocur + 1)); else nocur=0; fi
    [ $nocur -ge 12 ] && { why="no charge current ($state)"; break; }
    [ "$state" = done ] && { why="charger reports done"; break; }
    [ "$secs" -ge $((MAXMIN * 60)) ] && { why="waited $MAXMIN min"; break; }
    [ "$secs" -ge 60 ] && for b in $bl; do echo $DIM > ${b%:*}/brightness 2>/dev/null; done
  fi
  alive || { why="charging stopped: $(grep -E 'ERROR|STOP' $R/log | tail -n 1 | cut -d' ' -f2-)"; break; }
  i=0
  while [ $i -lt 5 ] && plugged; do sleep 1; i=$((i + 1)); done
  plugged || { why="charger unplugged"; break; }
done
for b in $bl; do echo ${b#*:} > ${b%:*}/brightness 2>/dev/null; done
reading
log "boot goes on ($why) after $((secs / 60)) min: $mv mV $ma mA, +$mah mAh"
clr -x 0 -y 330 -w 854 -h 150
txt -s 2 -y 360 -H center -t "Booting on: $why"
sleep 3
status_line
exit 0
