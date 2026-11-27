#!/bin/sh
# N950 battery rescue: charge loop for ubiboot's maintenance shell.
#
# ubiboot's kernel has no driver for the bq24153 charger and nothing kicks the
# TWL5031 battery charger controller (BCC) watchdog. Without that kick the BCC
# raises the charger's CD pin within 10-20 s, so on a PC cable the phone runs
# on the battery and an almost empty one dies before any OS can charge it.
# This loop does what Nokia's bme and the Leste kernel do, every 5 s:
#   - kick the BCC watchdog (TWL5031 0x4a reg 0xAA bit 1, self-clearing)
#   - reset the bq24153 32 s timer and set: input limit, 4.20 V, charge
#     current, termination on, LOW_CHG off
#   - log voltage, current and temperature from the bq27521 gauge
# Safety: it disables charging (CE=1) and exits if the battery is below
# 0 C or above 45 C, above 4300 mV, or if the gauge stops answering.
# Nothing is written persistently; the chips reset on the next power-on.
#
# usage: charge-loop.sh [DIR [INPUT]]
#   DIR    holds i2crw (default: this script's dir)
#   INPUT  mA drawn from USB: 500 (default; charge current 650 mA, as Leste)
#          or 800 (charge current 950 mA, the most NOLO's safety limit allows).
#          Currents assume the 68 mOhm sense resistor of the Leste device tree.
# stop:  touch /tmp/rescue/stop

D=${1:-$(dirname "$0")}
I=$D/i2crw
R=${RESCUE_DIR:-/tmp/rescue}
LOG=$R/log
mkdir -p $R
rm -f $R/stop
[ -f $LOG ] && mv $LOG $LOG.old    # a fresh log per run, the previous one stays as log.old

say() { echo "$(cut -d' ' -f1 /proc/uptime) $*" >> $LOG; }
val() { $I "$@" 2>/dev/null | sed -n 's/.* = //p'; }
w() { $I "$@" >/dev/null 2>&1; }
word() { # little-endian 16-bit gauge register pair
  lo=$(val 2 55 $1); hi=$(val 2 55 $2)
  [ -n "$lo" ] && [ -n "$hi" ] && echo $((0x$hi$lo))
}
charging_off() { w 2 6b 01 4c; }   # CE=1

case ${2:-500} in
  500) R1=48; R4=19 ;;   # IINLIM 500 mA, TE=1, CE=0 / VI_CHRG 650 mA, VI_TERM 100 mA
  800) R1=88; R4=49 ;;   # IINLIM 800 mA, TE=1, CE=0 / VI_CHRG 950 mA, VI_TERM 100 mA
  *) say "ERROR input must be 500 or 800 mA, not $2"; exit 1 ;;
esac

[ -x "$I" ] || { say "ERROR no i2crw at $I"; exit 1; }
[ -n "$(val 2 6b 03)" ] || { say "ERROR no bq24153 at i2c-2 0x6b"; exit 1; }
[ -n "$(val 2 55 0c)" ] || { say "ERROR no bq27521 gauge at i2c-2 0x55"; exit 1; }
[ -n "$(val 1 4a aa)" ] || { say "ERROR no TWL5031 BCC at i2c-1 0x4a"; exit 1; }
echo $$ > $R/pid    # only after the checks, so a failed start leaves no pid behind
say "START pid $$ bq24153 vendor $(val 2 6b 03), input ${2:-500} mA"

miss=0
while [ ! -e $R/stop ]; do
  a=$(val 1 4a aa)
  [ -n "$a" ] && w 1 4a aa $(printf %02x $((0x$a | 2)))
  w 2 6b 00 c0     # TMR_RST, EN_STAT
  w 2 6b 01 $R1    # input limit, TE=1, CE=0
  w 2 6b 02 8e     # VOREG 4.20 V
  w 2 6b 04 $R4    # charge / termination current
  w 2 6b 05 04     # LOW_CHG off

  mv=$(word 0c 0d); ma=$(word 0e 0f); dk=$(word 0a 0b)
  st=$(val 2 6b 00); r5=$(val 2 6b 05)
  if [ -z "$mv" ] || [ -z "$ma" ] || [ -z "$dk" ]; then
    miss=$((miss + 1))
    say "WARN gauge read failed ($miss)"
    if [ $miss -ge 3 ]; then charging_off; say "STOP gauge not answering, charging disabled"; break; fi
    sleep 5; continue
  fi
  miss=0
  [ $ma -gt 32767 ] && ma=$((ma - 65536))
  tc=$((dk / 10 - 273))
  case $(( (0x${st:-00} >> 4) & 3 )) in
    0) state=ready ;; 1) state=charging ;; 2) state=done ;; *) state=fault$((0x${st:-00} & 7)) ;;
  esac
  # DPM_STATUS: VBUS sagged to 4.52 V (VSREG), the charger is drawing less than the limit
  [ $(( 0x${r5:-00} & 0x10 )) -ne 0 ] && state=$state/dpm
  say "${mv} mV ${ma} mA ${tc} C $state st=$st r5=$r5"

  if [ $tc -lt 0 ] || [ $tc -gt 45 ]; then charging_off; say "STOP battery at $tc C, charging disabled"; break; fi
  if [ $mv -gt 4300 ]; then charging_off; say "STOP $mv mV is above 4300 mV, charging disabled"; break; fi
  sleep 5
done
[ -e $R/stop ] && say "STOP requested"
rm -f $R/pid
