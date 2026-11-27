#!/usr/bin/env python3
"""N950 battery rescue: charge an almost empty battery from ubiboot.

Waits for ubiboot's maintenance telnet, pushes a static i2crw and
device/charge-loop.sh over netcat and starts the loop within ~1.5 s of
ubiboot coming up, then follows its log and prints voltage, current,
temperature and the charge put in. See README.md.
"""
import argparse, fcntl, os, re, socket, sys, tempfile, time

HERE = os.path.dirname(os.path.abspath(__file__))
I2CRW = os.path.join(HERE, 'bin', 'i2crw')
LOOP = os.path.join(HERE, 'device', 'charge-loop.sh')
R = '/tmp/rescue'
LINE = re.compile(r'^\s*(\d+\.\d+) (?:(\d+) mV (-?\d+) mA (-?\d+) C (\S+)|(START|STOP|WARN|ERROR)\b(.*))')

args = None
logf = None


def out(msg):
    line = '%s %s' % (time.strftime('%H:%M:%S'), msg)
    print(line, flush=True)
    if logf:
        logf.write(line + '\n'); logf.flush()


def clean(b):
    res = bytearray(); i = 0
    while i < len(b):
        if b[i] == 255 and i + 2 < len(b):   # skip telnet IAC negotiation
            i += 3; continue
        res.append(b[i]); i += 1
    return res.decode('latin-1')


def telnet(cmd, wait=1.5, first=0.3):
    """Run one command line in ubiboot's telnet root shell, return its output."""
    s = socket.create_connection((args.host, 23), timeout=3)
    try:
        def drain(t):
            end = time.time() + t; buf = b''
            s.settimeout(0.2)
            while time.time() < end:
                try:
                    d = s.recv(65536)
                    if not d:
                        break
                    buf += d
                except socket.timeout:
                    pass
            return buf
        drain(first)
        s.sendall(cmd.encode() + b'\r\n')     # ubiboot's telnetd wants CRLF
        return clean(drain(wait))
    finally:
        s.close()


def send(port, path, tries=50):
    data = open(path, 'rb').read()
    for _ in range(tries):
        try:
            s = socket.create_connection((args.host, port), timeout=2)
            s.sendall(data); s.shutdown(socket.SHUT_WR); time.sleep(0.3); s.close()
            return True
        except OSError:
            time.sleep(0.1)
    return False


def reachable():
    try:
        socket.create_connection((args.host, 23), timeout=0.5).close()
        return True
    except OSError:
        return False


def loop_pid():
    o = telnet('p=$(cat %s/pid 2>/dev/null); [ -n "$p" ] && kill -0 $p 2>/dev/null && echo LOOP_RUNNING $p' % R, 1.0)
    m = re.search(r'^LOOP_RUNNING (\d+)', o, re.M)
    return m.group(1) if m else None


def stop_loop(wait=10):
    telnet('touch %s/stop' % R, 0.5)
    end = time.time() + wait
    while time.time() < end:
        if not loop_pid():
            return True
        time.sleep(1)
    return False


def push_cmd():
    # Receive into .new files and go on only if both transfers worked: BusyBox nc exits 1 when
    # its port is busy, but "> file" has truncated the file by then, which would empty the
    # files of a loop that is already being started.
    return ('mkdir -p {R}; rm -f {R}/stop {R}/*.new; setsid sh -c "nc -l -p 5555 > {R}/i2crw.new && '
            'nc -l -p 5556 > {R}/charge-loop.sh.new && chmod 755 {R}/i2crw.new {R}/charge-loop.sh.new && '
            'mv -f {R}/i2crw.new {R}/i2crw && mv -f {R}/charge-loop.sh.new {R}/charge-loop.sh && '
            'exec {R}/charge-loop.sh {R} {I}" </dev/null >/dev/null 2>&1 &').format(R=R, I=args.input)


def push_and_start():
    t0 = time.time()
    telnet(push_cmd(), wait=0.3)
    ok = send(5555, I2CRW) and send(5556, LOOP)
    out('pushed i2crw and charge-loop.sh: %s after %.1f s' % ('ok' if ok else 'FAILED', time.time() - t0))
    time.sleep(2)
    if loop_pid():
        return   # follow() prints the loop's START or ERROR line from its log
    if not ok:
        out('the push failed and no charge loop is running')
        return
    out('loop did not start by itself, starting it directly')
    telnet('cd {R} && for f in i2crw charge-loop.sh; do [ -s $f.new ] && mv -f $f.new $f; done; '
           'chmod 755 i2crw charge-loop.sh; setsid {R}/charge-loop.sh {R} {I} </dev/null >/dev/null 2>&1 &'.format(R=R, I=args.input), 0.5)
    time.sleep(2)


def show(reading, mah):
    if reading:
        mv, ma, tc, state = reading
        mah = round(mah, 1) + 0.0   # no "-0.0"
        out('%5d mV  %+5d mA  %3d C  %-12s  %+6.1f mAh since start' % (mv, ma, tc, state, mah))


def follow():
    """Print new log lines until the loop ends or the device disappears.
    Returns 'gone', 'ended' or 'target'."""
    last_up = None; mah = 0.0; prev = None
    announced = False; gone_since = None; dpm_seen = dpm_note = False
    while True:
        try:
            o = telnet('tail -n %d %s/log; p=$(cat %s/pid 2>/dev/null); [ -n "$p" ] && kill -0 $p 2>/dev/null '
                       '&& echo LOOP_RUNNING $p' % (int(args.interval / 5) + 4, R, R), 1.0)
            gone_since = None
        except OSError:
            if gone_since is None:
                gone_since = time.time()
                out('device not reachable')
            if time.time() - gone_since > 60:
                out('device gone (it powered off or rebooted)')
                return 'gone'
            time.sleep(5)
            continue
        newest = None
        for l in o.splitlines():
            m = LINE.match(l)
            if not m:
                continue
            up = float(m.group(1))
            if last_up is not None and up <= last_up:
                continue
            last_up = up
            if m.group(6):
                show(newest, mah); newest = None   # keep the order of the device log
                out('device: %s%s' % (m.group(6), m.group(7)))
                continue
            mv, ma, tc, state = int(m.group(2)), int(m.group(3)), int(m.group(4)), m.group(5)
            if prev is not None and 0 < up - prev[0] < 120:
                mah += (ma + prev[1]) / 2.0 * (up - prev[0]) / 3600.0
            prev = (up, ma)
            newest = (mv, ma, tc, state)
            if state.endswith('/dpm') and not dpm_seen:
                dpm_seen = dpm_note = True
        show(newest, mah)   # every reading counts towards mAh, only the newest is shown
        if dpm_note:
            dpm_note = False
            out('the USB voltage sagged to 4.52 V, so the charger draws less than the limit '
                '(weak port or thin cable). It keeps charging; "/dpm" marks these readings.')
        if newest:
            mv, ma = newest[0], newest[1]
            if not announced and mv >= args.boot_safe and ma > 0:
                announced = True
                out('>>> %d mV: enough to boot. Stop here (Ctrl-C, then --stop) and charge on in an OS, '
                    'or let it run on.' % mv)
            if args.stop_at and mv >= args.stop_at:
                out('reached --stop-at %d mV, stopping the loop' % args.stop_at)
                stop_loop()
                return 'target'
        # telnet echoes the command line, so look for the marker with a real pid after it
        if not re.search(r'^LOOP_RUNNING \d+', o, re.M):
            out('the charge loop on the device has ended')
            return 'ended'
        time.sleep(args.interval)


def main():
    global args, logf
    ap = argparse.ArgumentParser(description='Charge an almost empty N950 battery from ubiboot maintenance mode.')
    ap.add_argument('--host', default='192.168.2.15', help="ubiboot's address (default 192.168.2.15; stock ubiboot.conf uses 192.168.0.15)")
    ap.add_argument('--interval', type=float, default=20, help='seconds between readings (default 20)')
    ap.add_argument('--boot-safe', type=int, default=3700, help='mV at which to say the battery can boot (default 3700)')
    ap.add_argument('--stop-at', type=int, help='stop the loop at this many mV')
    ap.add_argument('--input', type=int, choices=(500, 800), default=500,
                    help='mA to draw from the USB port: 500 (USB 2 spec, default) or 800 '
                         '(about twice the charge rate, above the USB 2 spec; see README)')
    ap.add_argument('--replace', action='store_true', help='replace a charge loop that is already running')
    ap.add_argument('--once', action='store_true', help='exit when the device goes away instead of waiting for the next boot')
    ap.add_argument('--stop', action='store_true', help='stop a running charge loop on the device and exit')
    ap.add_argument('--log', default='rescue-%s.log' % time.strftime('%Y%m%d-%H%M%S'), help='log file on the PC')
    args = ap.parse_args()

    for f in (I2CRW, LOOP):
        if not os.path.exists(f):
            sys.exit('missing %s' % f)

    if args.stop:
        if not reachable():
            sys.exit('%s not reachable' % args.host)
        print('stopped' if stop_loop() else 'no running loop, or it did not stop in time')
        return

    # one watcher per phone: two would race for the netcat ports and the files on the phone
    lock = open(os.path.join(tempfile.gettempdir(), 'n950-battery-rescue-%s.lock' % args.host), 'a+')
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        lock.seek(0)
        sys.exit('another rescue.py (pid %s) is already watching %s. Stop it first (Ctrl-C); '
                 'the loop on the phone keeps running.' % (lock.read().strip() or '?', args.host))
    lock.seek(0); lock.truncate(); lock.write('%d\n' % os.getpid()); lock.flush()

    logf = open(args.log, 'a')
    out('waiting for ubiboot telnet at %s:23 (insert the battery with the PC cable plugged in)' % args.host)
    try:
        while True:
            while not reachable():
                time.sleep(0.3)
            try:
                rel = re.search(r'^(\S*\d\S*)\s*$', telnet('uname -r', 1.0), re.M)
                rel = rel.group(1) if rel else '?'
                if 'ubiboot' not in rel:
                    # never push the loop into a running OS: it would fight bme or the kernel driver
                    out('%s answers, but runs kernel %s, not ubiboot: leaving it alone' % (args.host, rel))
                    while reachable():
                        time.sleep(5)
                    continue
                out('ubiboot is up (kernel %s)' % rel)
                pid = loop_pid()
                if pid and not args.replace:
                    out('a charge loop is already running (pid %s), following it '
                        '(--replace restarts it with the options given here)' % pid)
                else:
                    if pid:
                        out('replacing running loop (pid %s)' % pid)
                        stop_loop()
                    push_and_start()
            except OSError as e:
                out('setup failed: %r' % e)
            res = follow()
            if res != 'gone' or args.once:
                break
            out('waiting for the next boot')
    except KeyboardInterrupt:
        out('PC side stopped. The loop keeps charging on the device; stop it with: %s --stop' % sys.argv[0])


if __name__ == '__main__':
    main()
