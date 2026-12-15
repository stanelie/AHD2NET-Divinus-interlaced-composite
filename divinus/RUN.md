# Analog NTSC → 480 color over the AHD2NET (GK7205V200 + TP9950) — WORKING, PERSISTENT

Full-resolution (480-line) color H.264/RTSP from an NTSC composite camera through
the cheap AHD2NET converter, built on OpenIPC/divinus. Runs on the **stock
kernel** and **starts automatically at boot**.

Device: 10.8.1.31 (root). Stream: **rtsp://10.8.1.31:554/** , 640×480 H.264.

## How it works (the final architecture)

The GK7205V200 VI cannot hardware-weave an interlaced BT.656/YUV source (the
offline write path is raw-bayer only — see PROGRESS.md "VERDICT"). So the weave
is done in software, cheaply, with low latency:

1. **TP9950 → BT.656 progressive 240-line fields.** The VI captures each NTSC
   field as a 960×240 progressive frame (`scan_mode=VI_SCAN_PROGRESSIVE`). This
   is accepted by the **stock** kernel — no kernel patch needed.
2. **VI (online) → VPSS (960×240).** A small H.264 "pump" VENC channel is bound
   to the VPSS channel so the online VI→VPSS→VENC chain keeps flowing (its output
   is never served; VENC drops it when full). The weave thread taps the VPSS
   channel via `depth=3` + `HI_MPI_VI...VPSS_GetChnFrame`.
3. **Software weave + downscale.** The weave thread (`v4_image_thread`) grabs two
   consecutive fields, interleaves them line-by-line into a 960×480 frame, and
   horizontally downscales 960→640 (3:2 average for luma) → **640×480 square-pixel
   4:3**. The woven frame is written into a VB block.
   **Field order matters:** the parity (which field lands on even vs odd lines)
   was determined empirically — the second-grabbed field goes to even rows, the
   first to odd rows. The wrong order gives a 1-line zigzag = combing on *static*
   diagonals. (Verify by measuring vertical comb energy on a static scene; the
   correct order is the lower one.)
4. **VENC SendFrame → RTSP + web.** The woven 640×480 frame is pushed to BOTH the
   H.264 VENC channel and an MJPEG VENC channel with `HI_MPI_VENC_SendFrame`;
   divinus serves H.264 on RTSP + the web player, and MJPEG on `/mjpeg`.

### VENC channel budget (why no JPEG snapshot)
The GK7205V200 allows only **3 VENC channels**. They are all used: H.264 (woven,
served) + MJPEG (woven, served) + the pump (240, bound to VPSS to keep the online
chain flowing, output dropped). There is no 4th slot, so the standalone JPEG
snapshot endpoint (`/image.jpg`, which `jpeg.c` implements with its own VENC
channel) is left disabled. The live view works via H.264 and `/mjpeg`.

Gotchas when adding the MJPEG channel:
- MJPEG needs a **bigger output buffer** than H.264 — divinus sized `bufSize` as
  `w*h*3/4` (fine for compressed H.264); MJPEG rejects that with ERR_VENC_ILLEGAL_PARAM.
  Bumped to `w*h*2` for MJPG/JPG in `v4_video_create`.
- Each divinus channel also creates its own VPSS channel; the weave only taps VPSS
  chn0, so `v4_channel_bind` now **only enables VPSS chn0** in YUV mode — otherwise
  the extra (unused) VPSS channel backpressures the group and stalls everything.
- The weave thread records H.264 vs MJPEG channel indices by codec and SendFrames
  the same woven block to both; the pump takes the first free VENC slot.

Measured added latency vs single-field: ~one NTSC field period (16.6 ms) + a few
ms for the interleave/downscale copy ≈ **~22–25 ms**. (Accepted by the owner.)

The TP9950 NTSC registers (standard, 960H active, NTSC subcarrier, color killer,
burst gate) are applied automatically by the weave thread a couple seconds after
start — no external i2cset needed. The decoder's own `bt656_init` leaves it in
PAL; the thread re-pokes it to NTSC.

## Key source changes (vs stock OpenIPC/divinus, in src/hal/hisi/)
- **v4_hal.c** — the whole weave pipeline: `v4_image_thread` is the weave loop;
  `tp9950_apply_ntsc()`; a 240-field VPSS tap; VB-block dst frames fed to VENC;
  the pump channel; skip the main VPSS→VENC bind for YUV; record the 480 VENC
  channel; size the VB common pool for a 960×480 YUV block (via
  `v4_buffer_calculate_venc`, since `..._vi` is raw-bayer only and returns 0 for YUV).
- **v4_vi.h** — load `HI_MPI_VI_GetChnFrame` / `ReleaseChnFrame`.
- **v4_vpss.h** — load `HI_MPI_VPSS_GetChnFrame` / `ReleaseChnFrame`.
- **v4_venc.h** — load `HI_MPI_VENC_SendFrame`.
- **v4_sys.h** — load `HI_MPI_SYS_Mmap/Munmap` (u64 phys!) and
  `HI_MPI_VB_GetBlock/ReleaseBlock/Handle2PhysAddr`.
  The full buildable source (with all these changes) is vendored in the repo at
  `divinus-src/`; the files here in `divinus/` are a diff-reference copy.

Gen4 VIDEO_FRAME_S offsets used when hand-building frames: width@0, height@4,
field@8, pixfmt@12, stride@44, **virtual addr @96/@104/@112** (VENC null-checks
these — must point at the mapped VB block), **phys addr @120 (Y) / @128 (UV)**.

## Build
    # from the vendored source in this repo (see ../BUILD.md for the full recipe):
    cd divinus-src && ./build.sh hisi-v4   # auto-downloads the HiSi toolchain
    # -> divinus-src/divinus  (ARM, ~400 KB)

## What is installed on the device (persistent, survives reboot)
- `/usr/bin/divinus`            — the binary (jffs2 compresses it on the overlay)
- `/etc/divinus.yaml`           — config: single H.264 channel, 640×480, RTSP on,
                                  jpeg/mjpeg off (= divinus_live.yaml here)
- `/etc/bt656_ntsc.ini`         — sensor config, progressive 240 (= bt656_prog.ini here)
- `/etc/init.d/S96divinus`      — starts divinus at boot, **under a respawn
                                  supervisor** (see "Restart / shutdown" below)
- `/etc/init.d/S99bootok`       — boot-health check; **required**, see "Boot
                                  counter and FAILSAFE" below
- `/etc/init.d/S32macname`      — unique hostname from the MAC, see "Hostname"
- Login: `root` / `patatepatate` (SSH). Change with `passwd`.
- `S95majestic` is **whiteouted** in the overlay so majestic no longer autostarts
  (frees ports 80/554). Restore it by removing the overlay whiteout.
- The kernel module is the **stock /rom** `gk7205v200_vi.ko` (the earlier binary
  patch was removed — not needed for progressive capture + software weave).

Boot sequence: stock kernel loads VI → S96divinus runs `/usr/bin/divinus` →
weave thread applies NTSC regs and starts weaving → RTSP serves 640×480.

## Not done / notes
- **No web preview**: the browser UI needs MJPEG, which is disabled (single clean
  H.264 channel). Add a second weave-fed MJPEG VENC channel to restore it.
- The 960→640 luma downscale is a 3:2 box average; chroma is 3:2 nearest. Fine for
  NTSC's real horizontal resolution; could be a proper filter if wanted.
- PTZ (custom Panasonic protocol actuator) — deferred, separate task.

## Restart / shutdown

The weave thread (`v4_image_thread`) now honours `keepRunning`: on any graceful
signal it leaves its loop, releases the ring VB blocks, tears down the pump VENC
channel (unbind VPSS chn 0 → VENC chn *pump*, then destroy), and returns — so
`media_stop`'s `pthread_join(ispPid)` completes. **Before this it was `for(;;)`
and the join blocked forever**, which is why the web UI "restart" wedged the
service (half-torn-down: port 80 and streaming gone, 554/5054 lingering) and why
SIGTERM did nothing and needed `-9`.

The web UI "restart" button is **not** an OS reboot — it sends divinus `SIGHUP`,
which means "shut down and come back". divinus's built-in `execvp()` self-restart
**cannot work on HiSi**: exec keeps the `/dev/mpp` fds open, so the re-exec'd
image finds the VB pool still initialised and dies with `ERR_VB_BUSY`
(`0xa0018012`), plus `bind 5054 failed` on the inherited socket. So:
- `main.c` no longer calls `execvp` on graceful exit; it just exits cleanly.
- `S96divinus` runs divinus under a **respawn supervisor** (`while true; do
  divinus; sleep 2; done`). A clean exit (restart button) or a crash both respawn
  a **fresh** process — new fds, clean MPP init. Verified: SIGHUP → new PID, all
  three ports back, streaming resumes, no `ERR_VB_BUSY`.

Bonus: the supervisor also auto-recovers crashes, covering the gap where the
hardware watchdog did not actually reset the wedged process.

## Boot counter and FAILSAFE (why S99bootok is replaced)

OpenIPC guards against bad firmware with a boot counter in reserved RAM
(`/sys/firmware/devicetree/base/reserved-memory/bootcount@…`, cleared by
`bootcount-clear`, i.e. `devmem <addr> 32 0`). U-Boot has `bootlimit=2`: past
that, `altbootcmd` boots the kernel with `failsafe` on the command line and
`/etc/init.d/rcS` runs `failsafe-rescue` only — **network and SSH, nothing
else** (no MPP, no divinus, no video). The failsafe path clears the counter on
its way out, so one more reboot returns to normal.

The stock `S99bootok` clears the counter only when `/usr/bin/majestic` is
running (or absent). This image ships majestic but disables it, so the counter
was never cleared: boot 1 after flashing, boot 2 after a reboot, **boot 3 =
failsafe**. It looks like a mysteriously dead unit with SSH still working;
`cat /proc/cmdline` shows `failsafe`, and `logread` shows `bootok: majestic did
not stay up`. A power-cycle clears it too (RAM), which hides the problem.

`divinus/S99bootok` is a drop-in replacement (overlay file shadows the
squashfs one): healthy = divinus running **and** `/proc/umap/venc` present for 8
checks in a row (~16 s). A crash-looping divinus never gets 8 in a row, so a
genuinely broken image still escalates to failsafe. Verified by rebooting a
unit four times in a row (past the limit of 2): every boot normal, divinus up,
counter back to 0.

Recovery from a unit stuck in failsafe: `ssh` in, install `S99bootok`
(`install.sh` does), `reboot`.

## Hostname

OpenIPC's `S31hostname` names every unit `<soc>-<sensor>` (`gk7205v200-bt656`),
identical on all units built from one image — a clash in DHCP and in mDNS.
`divinus/S32macname` runs after it and **before `S40network`** (udhcpc announces
the hostname when it asks for a lease) and appends the last three MAC octets:
`gk7205v200-bt656-123456`. The name follows `ethaddr`; it records what it set in
`/etc/hostname.mac` and leaves a hostname you set by hand alone. It writes flash
only when the name actually changes.

## EpocCam on/off (Network page)

The ExMachino/EpocCam sender (TCP 5054 + the mDNS `_epoccam._tcp` advert) has its
own box on the web UI's **Network** page, next to RTSP and ONVIF: an Enabled
switch, the port, and a live status (`off` / `listening` / `viewer connected`).

- **Default ON.** The config gets an `epoccam:` section (`enable: true|false`); a
  config without it means ON, so existing units behave as before an upgrade.
- **Apply takes effect immediately and is saved immediately.** (The RTSP/ONVIF
  boxes only change the running config until you press Save.) OFF closes the
  listener, drops any connected viewer and removes the mDNS record, so the viewer
  stops listing the unit; ON reopens and re-advertises. RTSP, MJPEG and the web
  UI are not touched.
- **Layout.** The box sits on its own row under RTSP and ONVIF (with an empty half-width
  cell beside it) instead of squeezed in as a third column. The page lays that row out
  as a table, and three cells that each ask for 50% get shrunk by their content, so the
  box with the least in it became a sliver. On its own row it is always half the page
  (stacked full width below 50em), it has a 14em floor, and the status text never wraps.
  The page is compiled into the binary with `.incbin`, which `make` does not track:
  after editing `res/index.html`, `touch src/server.c` or the old page ships.
- **API:** `GET /api/epoccam` returns `{"enable":…,"port":5054,"status":"…","saved":…}`;
  `GET /api/epoccam?enable=false|true` switches it.
- **Why it commits the save.** `app_config_save()` leaves the previous config as
  `divinus.yaml.bak`, and `app_config_restore()` renames it back over the config
  on *any* exit except SIGHUP — including the SIGTERM that `S96divinus stop` and a
  reboot send. So a stock "Save" can be silently rolled back by the next reboot
  (seen on a unit: a saved OSD change reverted). `app_config_commit()` deletes the
  `.bak` after the EpocCam save so that cannot happen to this setting. Other
  settings saved with the stock Save button are still subject to it.
- **mDNS:** tinysvcmdns cannot unregister one service, so switching OFF stops and
  restarts the whole responder (it sends goodbye packets for what it advertised,
  then comes back with only the hostname record).
- **A viewer that stops reading must not stall the other streams.** The sender runs
  on the encoder thread, which also feeds RTSP and MJPEG; a blocking `send()` to a
  suspended viewer froze them all (measured: MJPEG fell from 4.1 MB to 0.4 MB over
  the same window). Sends now time out after 100 ms and the viewer is dropped; it
  can simply reconnect. The viewer's socket is also closed only by its own reader
  thread, so a dropped viewer can never close a newer one that reused the fd.

Verified on a unit: toggle on/off with a real viewer, the advert on the wire
(present → gone → back), the stalled-viewer case, rapid flapping, and the
setting surviving the web Restart (SIGHUP), `S96divinus restart` (SIGTERM) and a
full reboot — plus a control showing the stock rollback does revert a setting.

## mDNS could stay dead after a boot (unit undiscoverable)

Symptom: the ExMachino viewer cannot find the unit although TCP 5054 is open;
the divinus log says `[mdns] Failed to start mDNS server!` then `mDNS off; viewer
must connect by IP:5054`, and `netstat -lnup` shows UDP 5353 held by divinus with
a large Recv-Q (a socket nobody reads). A `S96divinus restart` made it come back.

Cause (stock tinysvcmdns): `create_recv_sock()` joined the multicast group with
`imr_interface = INADDR_ANY`, so the kernel must find a route to `224.0.0.251`;
when divinus starts before DHCP has installed the default route,
`IP_ADD_MEMBERSHIP` fails (ENODEV) — and the function returned **without closing
the socket**, with nothing to retry. Reproduced on a unit by deleting the default
route (`ip route del default`) and restarting divinus.

Fixes: the library now joins and sends on the unit's own interface address
(`mdnsd_set_interface()`, set from `netinfo` before `mdnsd_start()`), closes the
socket on every failure path, and `network.c` retries `mdns_start()` every 2 s for
two minutes if it still fails (then tells the EpocCam sender to advertise). Re-run
of the same no-default-route test: responder up, advert audible from a PC. The
retry loop itself could not be provoked on the unit (its BusyBox `nc` has no UDP
mode) and has only been reviewed, not exercised.

## The Mac viewer found the unit but never connected

Symptom: `dns-sd -B _epoccam._tcp` on the Mac lists the unit and `nc -vz <ip> 5054`
connects, yet the ExMachino viewer stays on "Searching for camera…", and the unit's log
never shows a connection from the Mac. Capture the viewer's own log from a clean launch:
`log stream --predicate 'eventMessage CONTAINS "EpocCam"'`.

**Cause: the macOS viewer app itself, not the unit.** The log's first dial goes straight
to the advertised IP and fails inside the app (so no name lookup is involved):

    EpocCam: connecting to <unit-ip>:5054
    EpocCam: conn state -> waiting(POSIXErrorCode 50: Network is down)
    tccd: IDENTITY_ATTRIBUTION: Failed to copy signing info ... #-67062
          accessor ... identifier=<ID of InvalidCode>

Error -67062 is `errSecCSUnsigned`: macOS's privacy daemon could not verify the app, so
it could not attach the Local Network permission to it, and connections to local
addresses were refused ("Network is down") even though the permission showed as granted
in System Settings — toggling it did nothing. Two build problems in the viewer repo
produced that:

- `viewer/build.sh` never runs `codesign`; `lipo` voids the linker's signature and
  Info.plist and resources are added afterwards, so the bundle has no valid seal.
- `build-all.sh` zips the release with `zip -qr`, which does not keep symlinks. Every
  symlink in `Syphon.framework` (`Syphon`, `Resources`, `Headers`, `Versions/Current`)
  became a copy, and `codesign` then refuses the bundle with "unsealed contents present
  in the root directory of an embedded framework".

Repair on the Mac (recreate the links, re-sign ad hoc, reset the privacy record, then
allow the Local Network prompt on the next launch):

    cd /Applications/EpocCamViewer.app/Contents/Frameworks/Syphon.framework
    rm -rf Versions/Current Headers Resources Syphon
    ln -s A Versions/Current
    ln -s Versions/Current/Syphon Syphon
    ln -s Versions/Current/Resources Resources
    ln -s Versions/Current/Headers Headers
    xattr -cr /Applications/EpocCamViewer.app
    codesign --force --deep --sign - /Applications/EpocCamViewer.app
    codesign --verify --deep --strict --verbose=2 /Applications/EpocCamViewer.app
    tccutil reset All ca.exmachina.epoccam-viewer

Confirmed on a MacBook: after this the viewer connected (the unit logged `viewer
connected from <mac>` and the API reported `viewer connected`). The durable fix is in
the viewer repo: add `codesign --force --deep --sign - "$APP"` to `build.sh` and package
with `ditto -c -k --keepParent` or `zip -qry` instead of `zip -qr`.

### Two responder bugs found on the way (real, but not this cause)

While chasing it, raw mDNS queries from a PC showed the vendored tinysvcmdns responder
mishandled two kinds of question. Both are fixed and checked at the protocol level; the
Mac failure above turned out to be independent of them, and it is **not known** whether
the viewer would have connected without these fixes once it was correctly signed.

- **QU questions** (class `0x8001`, "unicast reply requested"; macOS sets it on the first
  query of every resolution) were skipped by an explicit
  `// check if it's a unicast query - we ignore those`. They are now answered (by
  multicast, which RFC 6762 5.4 allows).
- **AAAA for a name that only has an A record** got no reply. RFC 6762 6.1 wants the NSEC
  as the answer; the library held it but only attached it as an extra to other answers.
  It now answers with the NSEC whenever it owns the name but has no record of the type
  asked, so a resolver that asks A and AAAA together does not wait out its own timer.

Test with raw queries for `<hostname>.local` types A and AAAA and the instance's SRV and
TXT, in the QM (class 1) and QU (class `0x8001`) forms: all now answer.

## Restarting while a start is still in progress

`S96divinus stop` used to send SIGTERM and return; `restart` then slept a fixed 2 s
and started a new instance. If the old one was still shutting down (it releases the
ports and the MPP buffers last) the new one raced it: RTSP and EpocCam failed to
bind, the video encoder could not initialise, and its stream thread then logged
`Querying the encoder channel 0 failed with 0xa0088010` in a tight loop. `stop` now
waits (up to 20 s) for divinus to exit before returning, and only then falls back to
KILL. Verified by restarting twice, 3 s into each start: 3 of 3 ports, 2 KB of log.

## Updating a unit in place (install.sh)

`divinus/install.sh` (in the `ahd2net-divinus-*.tar.gz` bundle) installs or updates the binary and
the overlay scripts on a unit that already runs OpenIPC. Things it has to get right, each found the
hard way:

- **Unpack with `gunzip -c bundle.tar.gz | tar xf -`.** The unit's BusyBox `tar` rejects both
  `xzf` and `xaf`; the instruction in the v1.0.0-v1.2.0 notes never worked.
- **Keep the unit's config.** The first version copied the release sample over
  `/etc/divinus.yaml` unconditionally, which silently reverted whatever had been set in the web UI
  (bitrate, OSD). The sample is now installed only when there is no config.
- **Commit the config before stopping divinus.** A stale `divinus.yaml.bak` is rolled back over the
  config on any exit but SIGHUP; the installer deletes it first (see "EpocCam on/off").
- **Stop, and wait, before touching the binary** — and do not trust the unit's old `S96divinus stop`,
  which returned at once. Every supervisor is killed first so nothing respawns divinus mid-swap.
- **Remove the old binary before copying the new one.** The jffs2 overlay is ~768 KB and the binary
  ~410 KB, so it cannot hold both; a copy over the running file can fail for lack of space. The
  old binary is kept in `/tmp` and put back if the new one does not land, so a failure never leaves
  the unit without divinus.
- **Clear the boot counter** (`devmem` on the `bootcount@` node). If earlier boots left it at the
  limit, the next reboot is FAILSAFE before the new `S99bootok` can run.
- Verify the bundle first (all files present, binary not truncated, scripts parse) so a damaged
  download changes nothing.

Tested on a unit with the real tarball: a broken bundle (truncated binary) is refused with
nothing touched and divinus undisturbed; an update in place keeps the config byte-identical and
ends with all three ports up and the boot counter clear; a fresh unit (config removed) gets the
sample. **Not exercised:** putting the old binary back after a failed write — that failure could
not be provoked safely, so that branch is reviewed, not run.

## Device-handling gotchas
- **`/tmp` is a 13 MB tmpfs and a runaway log can fill it** (the encoder-error loop
  above did, in about seven minutes). While it is full, files copied there arrive
  **empty** — and a `cp` of one over `/etc/init.d/S96divinus` blanked the boot
  script. After copying anything to a unit, check its size/md5 before installing it,
  and check `df /tmp` if a copy looks too quick.
- **Stop/restart via the init script**, not `kill`: `/etc/init.d/S96divinus stop`
  (kills the supervisor first, then divinus) and `... start`. A bare `kill` of
  divinus just triggers a respawn; a bare `-9` still risks wedging the TP9950 i2c
  bus. SIGTERM now exits cleanly, but the supervisor will respawn it.
- Deploy: `S96divinus stop` → replace `/usr/bin/divinus` → `S96divinus start`.
- `/tmp` is tmpfs (cleared on reboot) — hence the persistent copies in /usr/bin and /etc.
- The overlay (jffs2) is tiny (768 KB). jffs2 compresses on write, so the 406 KB
  binary takes ~240 KB on the overlay.

## ExMachino sender (EpocCam-compatible)

The device can act as a camera source for the ExMachino viewer
(github.com/stanelie/ExMachino). New module `src/exmachina.c` + hooks in
`network.c` (startup) and `media.c` (`save_video_stream`). Coexists with
RTSP + MJPEG (reads the same woven H.264 NALs) — no toggle, always listening;
it only does work when a viewer connects.

- **Discovery:** advertises mDNS `_epoccam._tcp` on port **5054**, instance
  `mobile-<id8>` (id derived from the eth0 MAC), TXT `id` and `ip`. Requires
  `mdns: enable: true` in divinus.yaml (set it true; the web UI can turn it off).
- **Wire protocol:** 28-byte little-endian header (magic 0xDEADC0DE ×2, type,
  totalSize=payload+12, flags, timestamp, payloadLen) + payload. On connect it
  sends a capability packet (0x00020005, announces 1280x720 + 640x480 H.264) then
  SPS+PPS **concatenated in one config packet**; then each H.264 NAL as its own
  message (type 0x00020002). SPS(7)/PPS(8) MUST share one config payload — the
  viewer's decoder holds them in locals and builds its CMVideoFormatDescription
  only when both arrive together; two separate config packets never decode.
  Config is flags=8, ts=0; slices/IDR go as
  video (flags=0, ts=0xFFFFFFFF = "display immediately", lowest latency). SEI/AUD
  are dropped. One viewer at a time; viewer control commands are read + ignored.
- **Latency:** TCP_NODELAY, 64 KB send buffer, no buffering, immediate-display
  timestamp. Adds only the TCP write to the existing ~22 ms capture latency.
- **Verified:** a test client parses the capability + config + video packets and
  ffmpeg decodes a clean 640x480 H.264 frame from the stream (OSD overlay intact).
