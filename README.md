# n950-battery-rescue

Charge an almost empty Nokia N950 battery that is too weak to boot an OS,
from ubiboot's maintenance mode, over a PC's USB port.

## The problem

When the battery of an N950 running [ubiboot](https://wiki.maemo.org/Ubiboot)
is nearly flat, the phone does not get going again. Booting ubiboot with a
PC cable plugged in lands in maintenance mode, and maintenance mode does not
charge:

- ubiboot's kernel (2.6.32) has no driver for the bq24153 charger, and
  `G_START_BME=0` (the default) keeps Nokia's bme from running.
- Without bme, nothing kicks the watchdog of the TWL5031's battery charger
  controller (BCC). After 10-20 s the BCC raises the charger's CD pin: the
  charger reports "ready", no fault and no current.
- The charger also starts with LOW_CHG set (a 325 mA cap) and a 100 mA input
  limit.

Measured on a BV-4D battery: 3.06 V at -335 mA in maintenance mode, and the
phone browned out after 2 min 40 s. Each attempt to boot drains the battery
further, so an OS that would charge it is never reached.

## What it does

`rescue.py` runs on the PC and waits for ubiboot's telnet server. As soon as
it answers, it pushes `bin/i2crw` (a static ARM build of `device/i2crw.c`)
and `device/charge-loop.sh` over netcat and starts the loop, about 1.5 s
after telnet comes up, before the battery collapses. It then follows the
loop's log and prints voltage, current, temperature and the charge put in.

`charge-loop.sh` does what bme and the Leste kernel do, every 5 s:

| Chip | Bus/addr | Write | Meaning |
|---|---|---|---|
| TWL5031 BCC | i2c-1 0x4a | reg 0xAA \|= 0x02 | watchdog kick (self-clearing) |
| bq24153 | i2c-2 0x6b | reg 0 = 0xc0 | reset the 32 s timer, STAT pin on |
| | | reg 1 = 0x48 | 500 mA input limit, termination on, charging on (0x88 with `--input 800`: 800 mA) |
| | | reg 2 = 0x8e | 4.20 V charge voltage |
| | | reg 4 = 0x19 | 650 mA charge current, 100 mA termination (0x49 with `--input 800`: 950 mA) |
| | | reg 5 = 0x04 | LOW_CHG off |

The currents assume the 68 mΩ sense resistor of the Leste device tree. 950 mA
is the most the charger's safety register allows: NOLO locks it at power-on
(0x40). Nokia's bme on an N9 (same charger) ramps up to the same 950 mA
(traced).

It reads the bq27521 gauge (i2c-2 0x55: 0x0c voltage, 0x0e current, 0x0a
temperature) and logs to `/tmp/rescue/log` on the phone.

**Safety:** the loop disables charging (bq24153 CE=1) and exits if the
battery is below 0 °C or above 45 °C, above 4300 mV, or if the gauge stops
answering three times in a row. Termination is enabled in the charger
(TE=1), but a charge all the way to full has not been tested with this loop
yet. Nothing is written persistently: the chips reset at the
next power-on, and once the loop stops the BCC cuts charging again within
20 s.

## Requirements

- Nokia N950 (RM-680) with ubiboot in the kernel partition and its
  maintenance mode with telnet (`G_START_TELNET_SERVER=1`). Tested with
  `2.6.32.54-ubiboot-02-b` (build of 23 March 2018).
- A PC with Python 3 (standard library only) and the USB network to ubiboot
  up. ubiboot's maintenance mode offers a USB network and a DHCP server. The
  phone's address is `G_IP_ADDRESS` in `MyDocs/boot/ubiboot.conf`
  (`192.168.2.15` here; pass `--host` for yours).
- A PC USB port: the script talks to ubiboot over the USB network, so a
  wall charger is no use here.

The N9 uses the same charger, gauge and BCC, so it may work there too. That
is untested.

## Usage

```sh
./rescue.py                 # waits for the phone
```

1. Start `rescue.py`.
2. With the PC cable plugged in, put the battery in. NOLO boots ubiboot,
   which goes to maintenance mode because a PC is attached.
3. Watch the output:

```
12:43:50 pushed i2crw and charge-loop.sh: ok after 1.5 s
12:43:57 device: START pid 3324 bq24153 vendor 51, input 500 mA
12:43:57  3647 mV   +281 mA   26 C  charging         +0.0 mAh since start
```

4. Once it prints `>>> ... enough to boot` (3700 mV by default), you can stop
   (`./rescue.py --stop`), pull the battery and boot normally, then charge on
   in an OS (MeeGo's charging screen on a wall charger, or Leste). You can
   also let it run on; charging to full has not been tested yet (see Safety).

If the phone dies before the loop starts, run it again: `rescue.py` waits
for the next boot by itself unless `--once` is given. It only pushes the loop
when `uname -r` on the phone says ubiboot, so it leaves a booted OS alone
(there the loop would fight bme or the kernel's charger driver).

Options:

| Option | Meaning |
|---|---|
| `--host ADDR` | ubiboot's address (default 192.168.2.15) |
| `--interval S` | seconds between readings (default 20) |
| `--boot-safe MV` | when to announce that the battery can boot (default 3700) |
| `--stop-at MV` | stop the loop at this voltage |
| `--input MA` | current drawn from the port: 500 (default) or 800 |
| `--replace` | replace a loop that is already running |
| `--once` | exit when the phone goes away instead of waiting for the next boot |
| `--stop` | stop the loop on the phone and exit |
| `--log FILE` | PC-side log (default `rescue-DATE-TIME.log`) |

Stopping the PC side with Ctrl-C leaves the loop charging on the phone.
Only one `rescue.py` runs per phone address; a second one exits, because
two would race for the netcat ports and the files on the phone.

### Faster: `--input 800`

By default the charger draws 500 mA from the port, the USB 2 limit. ubiboot
itself uses about 330 mA, so about +290 mA reach the battery. With
`--input 800` it draws up to 800 mA and charges with up to 950 mA, which
should roughly double that, unless something before the charger caps the
input anyway (not measured yet).

800 mA is above the USB 2 spec, but most PC ports supply it, USB-A ones
included; a USB-C port (1.5 or 3 A, with a USB-C to micro-USB cable) has
headroom by spec. If the port or a thin cable cannot hold the voltage, the
charger draws less by itself (DPM at 4.52 V); `rescue.py` says so once and
marks those readings `charging/dpm`. If the port's over-current protection
cuts it off instead, the phone drops off USB and runs on its battery; the PC
kernel log then shows "over-current". Use 500 mA on such a port.

To switch a running loop: Ctrl-C, then `./rescue.py --input 800 --replace`.

## Charging in ubiboot itself, no PC

`ubiboot/` makes ubiboot charge by itself whenever a cable is in, from a wall
charger too. Nothing is flashed: ubiboot reads `boot/ubiboot.conf` on the
FAT partition (MyDocs) as a shell script, and a block appended there starts
`ubiboot-charge.sh` from `boot/n950-battery-rescue/` about 4 s after
power-on, once per boot:

- **No cable:** it returns at once, ubiboot boots as before.
- **Any cable:** it starts the charge loop in the background. The loop
  charges while ubiboot runs (maintenance mode, boot menu) and ends when
  ubiboot starts an OS, whose own charging takes over.
- **Wall charger, almost empty battery:** it shows a charging screen with
  voltage, current, temperature, the charge put in and the time, and holds
  the boot until the battery reaches about 3700 mV at rest (voltage minus
  current × 400 mΩ; measured on a BV-4D: 3540 mV at rest, 3763 mV at
  +620 mA). Then ubiboot goes on; after a charger power-up that is
  the default OS. Unplugging the charger ends the wait at once. It also
  goes on if no current flows into the battery for a minute, or after 4
  hours.
- **Maintenance mode:** a status line at the bottom of the screen shows the
  charge. `rescue.py` on a PC follows the same loop.

A wall charger draws 800 mA, a PC port 500 mA. The three settings are at
the top of the block in `ubiboot.conf`:

```sh
N950_CHARGE_UNTIL=3700      # resting mV to wait for on a wall charger, 0 = never wait
N950_CHARGE_INPUT_PC=500    # mA from a PC port: 500 or 800
N950_CHARGE_INPUT_WALL=800  # mA from a wall charger: 500 or 800
```

Install it on the phone under MeeGo (or on a PC with the partition mounted
from maintenance mode):

```sh
ubiboot/install.sh /home/user/MyDocs           # backs up ubiboot.conf first
ubiboot/install.sh --remove /home/user/MyDocs
```

ubiboot stops booting if `ubiboot.conf` has a syntax error, so `install.sh`
checks the result with `sh -n` before it replaces the file, and the block
itself only calls a separate script: a failure there cannot stop the boot.
While it holds the boot it kicks the watchdogs every 5 s (open, write,
close), since NOLO may have started the TWL5031 one and the kernel re-arms
it with 30 s.

## Why not the flasher

A common tip for a flat battery is to let Nokia's flasher charge it.
flasher 3.12.1 (Harmattan) behaves like this:

- **Always on:** it waits for the battery whenever it flashes through the
  update algorithm (`-a` ape-algo). The `-Owait-charging` option it
  suggests does not exist (the option is always on).
- **Fixed threshold:** it polls the level every second, waits at 10 % or
  below, and starts flashing at 11 %. Stopping it in time is up to you.
- **No check without ape-algo:** with only `-k`, it flashes through NOLO
  without any battery check.

On the battery above, the update algorithm reported 0 % for 3.5 minutes,
then lost the connection to the device ("Unable to get
SU_PARAM_BATTERY_LEVEL"). Why it lost the device is not known.

## Files

- `rescue.py`: PC side.
- `device/charge-loop.sh`: the loop that runs on the phone (BusyBox sh).
- `device/i2crw.c`: reads or writes one i2c register through i2c-dev:
  `i2crw BUS ADDR REG [VAL]`, values in hex.
- `bin/i2crw`: static ARMv7 build of it (musl).
- `build-i2crw.sh`: rebuilds `bin/i2crw` with `zig cc`.
- `ubiboot/ubiboot-charge.sh`, `ubiboot/ubiboot.conf.append`,
  `ubiboot/install.sh`: charging in ubiboot itself (see above).

## Background

The register values come from tracing Nokia's bme on an N9 and from the
N950 Maemo Leste kernel patches 0037 (BCC watchdog kick) and 0038 (LOW_CHG)
in [n950-maemo-leste](https://github.com/smatkovi/n950-maemo-leste).
