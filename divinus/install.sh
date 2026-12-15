#!/bin/sh
# Install or update the AHD2NET interlaced-composite video pipeline (divinus) on an
# OpenIPC unit (Goke GK7205V200 + TP9950). Run as root ON THE UNIT:
#   gunzip -c ahd2net-divinus-*.tar.gz | tar xf - && cd ahd2net-divinus && ./install.sh
# (the unit's BusyBox tar has no -z, so "tar xzf" does not work there.)
#
# Safe to run again to update a unit that already runs it:
#  - your /etc/divinus.yaml is kept (the release sample is installed only on a fresh unit),
#  - the bundle is checked before anything on the unit is touched,
#  - if the new binary cannot be written, the old one is put back.
# It deliberately does not use `set -e`: stopping half-way, with divinus stopped, is worse
# than any single failure, so every step that can fail is checked and reported.

HERE=$(cd "$(dirname "$0")" && pwd)
SUPPID=/tmp/divinus_sup.pid
die() { echo "ERROR: $*" >&2; exit 1; }

# ---- 1. check the bundle before touching the unit
[ "$(id -u)" = 0 ] || die "run this as root"
for f in divinus divinus.yaml bt656_ntsc.ini S32macname S96divinus S99bootok; do
	[ -f "$HERE/$f" ] || die "$f is missing from the bundle in $HERE - nothing was changed"
done
[ "$(wc -c < "$HERE/divinus")" -gt 100000 ] || die "the divinus binary in the bundle looks truncated - nothing was changed"
for s in S32macname S96divinus S99bootok; do
	sh -n "$HERE/$s" || die "$s in the bundle has a syntax error - nothing was changed"
done

# ---- 2. keep a fallback of what is installed now (/tmp is RAM: the overlay cannot hold two binaries)
OLD=""
if [ -f /usr/bin/divinus ]; then
	cp /usr/bin/divinus /tmp/divinus.old && [ "$(wc -c < /tmp/divinus.old)" -gt 100000 ] \
		|| die "cannot keep a fallback copy of the current binary in /tmp (is it full?) - nothing was changed"
	OLD=/tmp/divinus.old
fi

# ---- 3. commit the saved config, then stop divinus and whatever would restart it.
# app_config_save() leaves divinus.yaml.bak, and divinus rolls the config back to it on any exit
# but SIGHUP (a SIGTERM stop or a reboot included), which would silently undo your last Save.
rm -f /etc/divinus.yaml.bak
for p in $(ps w | grep '[S]96divinus' | awk '{print $1}'); do kill "$p" 2>/dev/null; done
if [ -n "$(pidof divinus)" ]; then
	kill $(pidof divinus) 2>/dev/null
	i=0
	while [ -n "$(pidof divinus)" ] && [ $i -lt 20 ]; do sleep 1; i=$((i + 1)); done
	if [ -n "$(pidof divinus)" ]; then
		echo "divinus did not exit within 20 s; killing it"
		killall -9 divinus; sleep 2
	fi
fi
rm -f "$SUPPID"

# ---- 4. swap the binary. Remove the old one first: the ~768 KB overlay cannot hold both. If the
# new one then fails to land, put the old one back so the unit is not left without divinus.
rm -f /usr/bin/divinus; sync
if cp "$HERE/divinus" /usr/bin/divinus && chmod 0755 /usr/bin/divinus && cmp -s "$HERE/divinus" /usr/bin/divinus; then
	echo "divinus binary installed"
else
	echo "ERROR: the new binary could not be written (out of space?)" >&2
	rm -f /usr/bin/divinus; sync
	if [ -n "$OLD" ] && cp "$OLD" /usr/bin/divinus && chmod 0755 /usr/bin/divinus; then
		echo "the previous binary was put back" >&2
		[ -x /etc/init.d/S96divinus ] && /etc/init.d/S96divinus start
	fi
	exit 1
fi

# ---- 5. config: keep yours, install the sample only on a fresh unit
if [ -f /etc/divinus.yaml ]; then
	echo "kept your existing /etc/divinus.yaml (the release sample is $HERE/divinus.yaml)"
	grep -A1 '^mdns:' /etc/divinus.yaml | grep -q 'enable: true' \
		|| echo "note: mDNS is off in your config; the ExMachino viewer discovers the unit through it"
else
	cp "$HERE/divinus.yaml" /etc/divinus.yaml || die "could not install the sample config"
	echo "installed the sample config"
fi
cp "$HERE/bt656_ntsc.ini" /etc/bt656_ntsc.ini || die "could not install bt656_ntsc.ini"

# ---- 6. boot scripts
#  S32macname: unique hostname per unit (MAC suffix), before the network starts.
#  S96divinus: starts divinus under a respawn supervisor, and waits for it on stop.
#  S99bootok:  marks the boot healthy once divinus is up. Without it the stock script waits for
#              majestic, U-Boot's boot counter is never cleared, and the third consecutive
#              reboot lands in FAILSAFE (SSH only, no video).
for s in S32macname S96divinus S99bootok; do
	cp "$HERE/$s" "/etc/init.d/$s" && chmod 0755 "/etc/init.d/$s" || die "could not install /etc/init.d/$s"
done
# Stop majestic autostarting so it does not hold ports 80/554. On the jffs2 overlay this rm is
# a whiteout; remove the whiteout to restore majestic.
[ -e /etc/init.d/S95majestic ] && rm -f /etc/init.d/S95majestic
sync

# ---- 7. start it
/etc/init.d/S32macname start
# Clear U-Boot's boot counter now. If earlier boots left it at the limit, the very next reboot
# would be FAILSAFE before the new S99bootok ever gets to run.
n=$(ls -d /sys/firmware/devicetree/base/reserved-memory/bootcount@* 2>/dev/null | head -1)
[ -n "$n" ] && devmem "0x${n##*bootcount@}" 32 0
/etc/init.d/S96divinus start

i=0
until wget -qO- http://127.0.0.1/api/epoccam >/dev/null 2>&1 || [ $i -ge 60 ]; do sleep 2; i=$((i + 1)); done
echo
if wget -qO- http://127.0.0.1/api/epoccam >/dev/null 2>&1; then
	echo "divinus is up on $(hostname)."
else
	echo "WARNING: the web server has not answered after 2 minutes; see /tmp/divinus.log" >&2
fi
echo "  RTSP:      rtsp://<unit-ip>:554/   (use TCP transport in VLC)"
echo "  Web+MJPEG: http://<unit-ip>/"
echo "  ExMachino: <unit-ip>:5054  (also advertised via mDNS _epoccam._tcp)"
echo "  SSH:       root / patatepatate   (change it with: passwd)"
