#!/usr/bin/env bash
# Take a catalog profile through a whole unattended install over the plain-http
# boot hop, then boot what it installed. This is the end-to-end counterpart to
# check-boot-path.mjs (which only reads URLs): here a real installer runs, and
# the only thing it was told came from this dashboard.
#
#   BASE_URL=http://127.0.0.1:3000 ADMIN_TOKEN=... ./scripts/check-install.sh
#   PROFILE=rocky-9 ./scripts/check-install.sh
#
# What it proves:
#   * the built bootloader chains to http://<slirp gateway>/boot.ipxe (plain http),
#   * the installer fetches /answers/<profile>/ over that same hop (preseed,
#     autoinstall or kickstart, depending on the family),
#   * the installer runs that answer file to the end with no prompt left waiting,
#     and reboots on its own,
#   * the installed disk then boots its own bootloader and kernel.
#
# The installed system is left running for a screendump in $OUT_DIR; the login
# prompt is checked by eye, not by OCR.
#
# Needs qemu-system-x86_64 with OVMF firmware. It arms the panel while it runs,
# so point it at a staging instance, never at one a machine is repairing from.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
BASE_URL=${BASE_URL:-http://127.0.0.1:3000}
ADMIN_TOKEN=${ADMIN_TOKEN:-}
PROFILE=${PROFILE:-debian-13}
FAMILY=${FAMILY:-}
PORT=${PORT:-3000}
# Anaconda downloads its whole stage2 (install.img, 1.21 GB for Rocky 9) into a
# tmpfs in the initrd, which dracut sizes at about half of guest RAM: below ~3.5
# GiB the fetch dies with "No space left on device". So the RHEL family needs
# about 4 GiB of guest RAM; d-i and Subiquity stream from media and are fine with
# 2 GiB. STAGE2_DISK (below) is the way out when the host cannot give 4 GiB.
MEM=${MEM:-4096}
QEMU=${QEMU:-qemu-system-x86_64}
OVMF_CODE=${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}
OVMF_VARS=${OVMF_VARS:-/usr/share/OVMF/OVMF_VARS_4M.fd}
QEMU_DATA=${QEMU_DATA:-}
DISK_SIZE=${DISK_SIZE:-12G}
START_TIMEOUT=${START_TIMEOUT:-600}
INSTALL_TIMEOUT=${INSTALL_TIMEOUT:-1800}
BOOT_TIMEOUT=${BOOT_TIMEOUT:-180}
OUT_DIR=${OUT_DIR:-}
# SECOND_DISK attaches another (GB) disk to the install. With more than one disk
# every installer stops to ask which one to wipe, so this is what a run needs to
# show that the answer files make that choice on their own.
SECOND_DISK=${SECOND_DISK:-0}
# STAGE2_DISK attaches Anaconda's stage2 (install.img) on a read-only disk and
# points inst.stage2= at it, instead of letting dracut download the image into an
# initrd tmpfs. From a disk, Anaconda mounts the squashfs where it lies, so the
# guest never has to hold 1.21 GB in RAM and the run fits a host that cannot spare
# 4 GiB. 1 fetches <repo>/images/install.img from the profile's catalog repo;
# STAGE2_IMG overrides that with a URL or an existing file, which also saves
# re-downloading the same image on every run.
STAGE2_DISK=${STAGE2_DISK:-0}
STAGE2_IMG=${STAGE2_IMG:-}
STAGE2_LABEL=${STAGE2_LABEL:-OSBOOT-STAGE2}
MON="$HERE/qemu-monitor.py"
WORK=$(mktemp -d)
# Every QEMU this check starts is recorded here, so that no failure can leave one
# behind: a half-finished installer still holds the disk image and burns a core,
# and the next run then dies of a full disk or a busy file for reasons that have
# nothing to do with the change under test. There are two QEMUs (install, then
# boot), so this is a list rather than one pid.
QEMU_PIDS=()
QEMU_PID=""

# Stop one QEMU and reap it. SIGTERM first, because QEMU shuts down cleanly on it;
# SIGKILL after, because a guest wedged in a panic or on a partitioner prompt will
# not be looking at the polite one.
stop_qemu() {
  local pid=$1 i
  [ -n "$pid" ] || return 0
  kill -0 "$pid" 2>/dev/null || { wait "$pid" 2>/dev/null || true; return 0; }
  kill "$pid" 2>/dev/null || true
  for i in $(seq 1 25); do
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.2
  done
  if kill -0 "$pid" 2>/dev/null; then kill -9 "$pid" 2>/dev/null || true; fi
  wait "$pid" 2>/dev/null || true
  return 0
}

# Stop tracking a QEMU that is confirmed gone and reaped, so that a pid the kernel
# later recycles is never signalled by the cleanup.
forget_qemu() {
  local keep=() pid
  for pid in ${QEMU_PIDS[@]+"${QEMU_PIDS[@]}"}; do
    [ "$pid" = "$QEMU_PID" ] || keep+=("$pid")
  done
  if [ ${#keep[@]} -gt 0 ]; then QEMU_PIDS=("${keep[@]}"); else QEMU_PIDS=(); fi
  QEMU_PID=""
}

cleanup() {
  local pid
  for pid in ${QEMU_PIDS[@]+"${QEMU_PIDS[@]}"}; do stop_qemu "$pid"; done
  QEMU_PIDS=()
  QEMU_PID=""
  # This check arms the panel, so put it back to disarmed: an armed profile wipes
  # the next machine that network boots.
  if [ -n "${COOKIE:-}" ]; then
    curl -s -o /dev/null -X POST -H "cookie: $COOKIE" -H 'content-type: application/json' \
      -H 'sec-fetch-site: same-origin' --data '{"mode":"disarm"}' "$BASE_URL/api/state" || true
  fi
  return 0
}
# EXIT covers fail(), set -e and the normal end of the run; the signals cover a
# Ctrl-C or a harness timeout, which would otherwise leave the installer running.
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

say() { printf '  %s\n' "$*"; }
fail() {
  printf 'FAIL: %s\n' "$*" >&2
  for log in "$WORK"/*.log; do
    [ -s "$log" ] || continue
    printf 'last lines of %s:\n' "$(basename "$log")" >&2
    tail -n 12 "$log" >&2 || true
  done
  exit 1
}

if [ -z "$FAMILY" ]; then
  case "$PROFILE" in
    debian-*) FAMILY=debian ;;
    ubuntu-*) FAMILY=ubuntu ;;
    *) FAMILY=rhel ;;
  esac
fi

# Each family reports the end of its install differently, and only d-i leaves a
# message behind for it: Anaconda and Subiquity reboot as their last act, so the
# guest's reboot (-no-reboot ends QEMU) is what says they finished.
case "$FAMILY" in
  debian)
    ANSWER_FILE=preseed.cfg
    ANSWER_ARG=preseed/url
    INSTALL_DONE='Requesting system reboot'
    # grub-installer puts the installer's console= into the installed GRUB too.
    BOOT_DONE='Loading Linux'
    ;;
  ubuntu)
    ANSWER_FILE=user-data
    ANSWER_ARG=ds=nocloud-net
    INSTALL_DONE=''
    BOOT_DONE='Linux version'
    ;;
  rhel)
    ANSWER_FILE=ks.cfg
    ANSWER_ARG=inst.ks=
    INSTALL_DONE=''
    BOOT_DONE='Linux version'
    ;;
  *)
    printf 'FAIL: unknown family: %s\n' "$FAMILY" >&2
    exit 1
    ;;
esac

if [ "$STAGE2_DISK" != 0 ] && [ "$FAMILY" != rhel ]; then
  fail "STAGE2_DISK=1 only applies to the rhel family: $PROFILE boots $FAMILY, whose installer streams from media instead of buffering a stage2 image"
fi

for firmware in "$OVMF_CODE" "$OVMF_VARS"; do
  [ -f "$firmware" ] || fail "OVMF firmware not found: $firmware (set OVMF_CODE and OVMF_VARS)"
done
command -v "$QEMU" >/dev/null 2>&1 || fail "$QEMU not found (set QEMU to a qemu-system-x86_64 binary)"
# A qemu built into its own prefix keeps qemu-img next to qemu-system-x86_64.
QEMU_IMG=${QEMU_IMG:-$(dirname "$QEMU")/qemu-img}
[ -x "$QEMU_IMG" ] || QEMU_IMG=$(command -v qemu-img || true)
[ -n "$QEMU_IMG" ] && [ -x "$QEMU_IMG" ] || fail "qemu-img not found (set QEMU_IMG)"
command -v python3 >/dev/null 2>&1 || fail "python3 not found (used for the QEMU monitor socket)"
[ -x "$MON" ] || [ -f "$MON" ] || fail "$MON is missing"
[ -n "$OUT_DIR" ] && mkdir -p "$OUT_DIR"

# A machine with no keyboard still needs a key to be let in with, so the check
# generates a throwaway pair and hands the public half to the panel.
ssh-keygen -q -t ed25519 -N '' -f "$WORK/key" >/dev/null
SSH_KEY="$WORK/key"

login() {
  local cookie
  cookie=$(curl -s -D - -o /dev/null -X POST \
    -H 'content-type: application/x-www-form-urlencoded' -H 'sec-fetch-site: same-origin' \
    --data-urlencode "token=$ADMIN_TOKEN" "$BASE_URL/login" |
    awk 'BEGIN{IGNORECASE=1}/^set-cookie:/{print $2}' | cut -d';' -f1 | tr '\n' ';' | sed 's/;$//')
  [ -n "$cookie" ] || fail "could not sign in to $BASE_URL (set ADMIN_TOKEN)"
  printf '%s' "$cookie"
}
COOKIE=$(login)

api() {
  curl -s -X POST -H "cookie: $COOKIE" -H 'content-type: application/json' \
    -H 'sec-fetch-site: same-origin' --data "$1" "$BASE_URL/api/state"
}

# The answers URL follows the request host, so a request carrying the slirp
# gateway as Host is what a guest on that address gets. The chain target is baked
# into the loader instead, so it is checked against the build, not against the
# served script.
GUEST_HOST=10.0.2.2

say "build the bootloader for $GUEST_HOST:$PORT"
SCHEME=http BOOT_DOMAIN="$GUEST_HOST:$PORT" OUT="$WORK/ipxe.efi" "$HERE/build-ipxe.sh" >"$WORK/build.log" 2>&1 ||
  fail "bootloader build failed"
grep -q "chain url: http://$GUEST_HOST:$PORT/boot.ipxe" "$WORK/build.log" ||
  fail "the built loader does not chain to http://$GUEST_HOST:$PORT/boot.ipxe"
say "boot hop: http://$GUEST_HOST:$PORT (plain http, baked into the loader)"

mkdir -p "$WORK/esp/EFI/BOOT"
cp "$WORK/ipxe.efi" "$WORK/esp/EFI/BOOT/BOOTX64.EFI"

kernel_args="console=ttyS0,115200n8"
stage2_disk=()
if [ "$STAGE2_DISK" != 0 ]; then
  stage2_url=$STAGE2_IMG
  if [ -z "$stage2_url" ]; then
    repo=$(node -e 'const { findProfile } = require(process.argv[1]); const p = findProfile(process.argv[2]); process.stdout.write((p && p.repo) || "");' "$HERE/../catalog.js" "$PROFILE" 2>/dev/null || true)
    [ -n "$repo" ] || fail "catalog.js has no repo for $PROFILE, so there is no install.img to fetch (set STAGE2_IMG)"
    stage2_url="$repo/images/install.img"
  fi
  case "$stage2_url" in
    http://*|https://*)
      say "stage2: fetch $stage2_url"
      curl -fL --retry 2 -o "$WORK/install.img" "$stage2_url" >"$WORK/stage2-fetch.log" 2>&1 ||
        fail "could not download $stage2_url (see $WORK/stage2-fetch.log)"
      stage2_img="$WORK/install.img"
      ;;
    *)
      [ -f "$stage2_url" ] || fail "STAGE2_IMG is neither an http(s) URL nor a file: $stage2_url"
      stage2_img=$stage2_url
      ;;
  esac
  MKFS=${MKFS:-$(command -v mkfs.ext4 || echo /usr/sbin/mkfs.ext4)}
  [ -x "$MKFS" ] || fail "mkfs.ext4 not found, and it is what builds the stage2 disk (set MKFS)"
  mkdir -p "$WORK/stage2fs/images"
  # Hard-link when the image already sits on this filesystem: the disk is then
  # built from the same bytes without a second 1.2 GB copy.
  ln -f "$stage2_img" "$WORK/stage2fs/images/install.img" 2>/dev/null ||
    cp "$stage2_img" "$WORK/stage2fs/images/install.img"
  stage2_bytes=$(stat -c %s "$WORK/stage2fs/images/install.img")
  truncate -s $((stage2_bytes + 128 * 1024 * 1024)) "$WORK/stage2.img" ||
    fail "could not create the stage2 disk image at $WORK/stage2.img"
  # mkfs.ext4 -d fills the filesystem from a directory, so no root and no mount is
  # needed. -q keeps the progress table out of the log.
  "$MKFS" -q -F -L "$STAGE2_LABEL" -d "$WORK/stage2fs" "$WORK/stage2.img" >"$WORK/mkfs.log" 2>&1 ||
    fail "could not build the stage2 disk (see $WORK/mkfs.log)"
  rm -rf "$WORK/stage2fs"
  # An explicit device id, so the monitor's blockstats name this drive and the run
  # can show the image was read through it.
  stage2_disk=(-drive "file=$WORK/stage2.img,if=none,id=stage2,format=raw,readonly=on"
               -device virtio-blk-pci,drive=stage2,id=stage2disk)
  kernel_args="$kernel_args inst.stage2=hd:LABEL=$STAGE2_LABEL"
  say "stage2: install.img ($((stage2_bytes / 1024 / 1024))M) on a read-only disk labelled $STAGE2_LABEL"
fi

key=$(cat "$SSH_KEY.pub")
say "arm $PROFILE ($FAMILY)"
api "{\"profile\":\"$PROFILE\",\"mode\":\"arm\",\"armMinutes\":120,\"sshKeys\":[\"$key\"],\"extraKernelArgs\":\"$kernel_args\"}" >/dev/null

boot_script=$(curl -s -H "Host: $GUEST_HOST:$PORT" "$BASE_URL/boot.ipxe")
answers_url="http://$GUEST_HOST:$PORT/answers/$PROFILE"
case "$boot_script" in
  *"$answers_url/"*) say "answers: $answers_url/" ;;
  *) fail "the served answer URL is not $answers_url/: the guest cannot reach a public name, so run this check against a panel with PUBLIC_HOST and any base URL unset (that is what makes answers follow the hop)" ;;
esac
case "$boot_script" in
  *"$ANSWER_ARG"*) : ;;
  *) fail "the $PROFILE boot script carries no $ANSWER_ARG (so the installer would never fetch $ANSWER_FILE)" ;;
esac
case "$boot_script" in
  *"kernel http"*) : ;;
  *) fail "the armed script carries no kernel line" ;;
esac
if [ "$STAGE2_DISK" != 0 ]; then
  case "$boot_script" in
    *"inst.stage2=hd:LABEL=$STAGE2_LABEL"*) : ;;
    *) fail "the armed script carries no inst.stage2=hd:LABEL=$STAGE2_LABEL, so Anaconda would still fetch its stage2 into RAM" ;;
  esac
fi

qemu() {
  local vars=$1 name=$2 accel=kvm cpu=host
  shift 2
  # Without KVM the emulated default CPU lacks the x86-64-v2 instructions every
  # RHEL 9 userland needs (glibc dies in init with "CPU does not support
  # x86-64-v2"), so ask for the fullest model TCG can emulate.
  [ -r /dev/kvm ] || { accel=tcg; cpu=max; }
  # exec, so that $! is QEMU itself and not a wrapper shell: this function is only
  # ever called in the background, and a pid that is a shell would let the real
  # QEMU outlive the kill that is meant to stop it. Never call it in the foreground.
  exec "$QEMU" -machine q35 -accel "$accel" -cpu "$cpu" -m "$MEM" -no-reboot \
    ${QEMU_DATA:+-L "$QEMU_DATA"} \
    -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,file="$vars" \
    -display none -monitor "unix:$WORK/mon-$name.sock,server,nowait" \
    -serial "file:$WORK/serial-$name.log" \
    "$@"
}

"$QEMU_IMG" create -f qcow2 "$WORK/disk.qcow2" "$DISK_SIZE" >/dev/null
second_disk=()
if [ "$SECOND_DISK" != 0 ]; then
  "$QEMU_IMG" create -f qcow2 "$WORK/disk2.qcow2" "${SECOND_DISK}G" >/dev/null
  second_disk=(-drive "file=$WORK/disk2.qcow2,if=virtio,format=qcow2,cache=unsafe")
  say "second disk attached: ${SECOND_DISK}G (disk choice must not need a human)"
fi
cp "$OVMF_VARS" "$WORK/vars-install.fd"
rm -f "$WORK/mon-install.sock" "$WORK/serial-install.log"

say "install: boot the http-hop loader under OVMF"
qemu "$WORK/vars-install.fd" install \
  -drive file=fat:rw:"$WORK/esp",format=raw,if=none,id=esp \
  -device qemu-xhci,id=xhci -device usb-storage,drive=esp,bus=xhci.0,id=usbstick \
  -drive file="$WORK/disk.qcow2",if=virtio,format=qcow2,cache=unsafe \
  "${stage2_disk[@]}" \
  "${second_disk[@]}" \
  -netdev user,id=n0 -device e1000,netdev=n0 \
  >"$WORK/qemu-install.log" 2>&1 &
QEMU_PID=$!
QEMU_PIDS+=("$QEMU_PID")

# The FS drivers of every family probe a QEMU fat:rw: stick and never get an
# answer, so partitioning would sit there forever. Drop the ESP once the kernel
# and initrd are in memory; nothing after this point reads it.
say "wait for the installer kernel, then unplug the ESP"
started=no
for _ in $(seq 1 $((START_TIMEOUT / 2))); do
  sleep 2
  if grep -qE 'Linux version|Loaded initrd' "$WORK/serial-install.log" 2>/dev/null; then started=yes; break; fi
  kill -0 "$QEMU_PID" 2>/dev/null || break
done
[ "$started" = yes ] || fail "the installer kernel never started (see $WORK/serial-install.log)"
sleep 5   # the kernel is still decompressing here; partitioning runs a few seconds later
python3 "$MON" "$WORK/mon-install.sock" 'device_del usbstick' >/dev/null 2>&1 || true

say "wait for the unattended install to run to the end"
# Bytes the guest pulled through the stage2 disk, sampled while the installer runs:
# QEMU exits when the install reboots, so there is no reading to take afterwards.
stage2_read=0
deadline=$((SECONDS + INSTALL_TIMEOUT))
while [ $SECONDS -lt $deadline ]; do
  sleep 10
  if [ "$STAGE2_DISK" != 0 ]; then
    read_now=$(python3 "$MON" "$WORK/mon-install.sock" 'info blockstats' 2>/dev/null | tr -d '\r' |
      awk '$1 == "stage2:" { for (i = 2; i <= NF; i++) if ($i ~ /^rd_bytes=/) { sub(/^rd_bytes=/, "", $i); print $i; exit } }' || true)
    if [ -n "$read_now" ] && [ "$read_now" -gt "$stage2_read" ]; then stage2_read=$read_now; fi
  fi
  if [ -n "$INSTALL_DONE" ] && grep -qi "$INSTALL_DONE" "$WORK/serial-install.log" 2>/dev/null; then break; fi
  kill -0 "$QEMU_PID" 2>/dev/null || break
done
for _ in $(seq 1 60); do
  kill -0 "$QEMU_PID" 2>/dev/null || break
  sleep 2
done
# -no-reboot makes the guest's own reboot a normal exit. A QEMU that was killed
# instead reports 128+signal, and that must not pass for a finished install.
rebooted=no
if ! kill -0 "$QEMU_PID" 2>/dev/null; then
  status=0
  wait "$QEMU_PID" 2>/dev/null || status=$?
  [ "$status" = 0 ] && rebooted=yes
  forget_qemu
fi
# A halted or panicked installer also ends QEMU, so rule the aborts out before
# reading that exit as "the install finished and rebooted".
if grep -qiE 'Traceback \(most recent call last\)|Kernel panic|dracut: FATAL:|An unknown error has occurred' "$WORK/serial-install.log" 2>/dev/null; then
  fail "the installer aborted before it finished"
fi
# An installer still alive past its deadline never reboots on its own, so booting
# the disk underneath it would read a filesystem another guest still holds. The
# cleanup stops it; this just names the failure instead of blaming the disk.
if [ -n "$QEMU_PID" ]; then
  fail "the installer was still running after ${INSTALL_TIMEOUT}s and never rebooted (see $WORK/serial-install.log)"
fi
if [ -n "$INSTALL_DONE" ]; then
  grep -qi "$INSTALL_DONE" "$WORK/serial-install.log" ||
    fail "installer never finished (no '$INSTALL_DONE' in $WORK/serial-install.log)"
else
  [ "$rebooted" = yes ] ||
    fail "the installer never rebooted cleanly, so it did not finish (see $WORK/serial-install.log)"
fi
# "hd:" stage2 is only worth anything if the image really came off the disk, and
# dracut's own note about it is inside the guest's journal. What the host can see
# is the drive: the guest cannot load a 1.2 GB squashfs without reading through it.
if [ "$STAGE2_DISK" != 0 ]; then
  if [ "$stage2_read" -lt 1048576 ]; then
    fail "the guest read only ${stage2_read} bytes through the stage2 disk, so the stage2 came from somewhere else (see $WORK/serial-install.log)"
  fi
  say "stage2: the guest read $((stage2_read / 1024 / 1024))M through the attached disk, so install.img never sat in an initrd tmpfs"
fi

events=$(curl -s -H "cookie: $COOKIE" "$BASE_URL/api/events" || true)
answer_ua=$(printf '%s' "$events" | node -e '
let raw = "";
process.stdin.on("data", (d) => (raw += d)).on("end", () => {
  let rows = [];
  try { rows = JSON.parse(raw).events || []; } catch (_) {}
  const hit = rows.find((row) => row.stage === "answers" && row.detail === process.argv[1]);
  process.stdout.write(hit ? hit.ua : "");
});' "$ANSWER_FILE" 2>/dev/null || true)
if [ -n "$answer_ua" ]; then
  say "panel served $ANSWER_FILE to the installer ($answer_ua)"
else
  say "note: no answers event for $ANSWER_FILE in /api/events; check the panel log"
fi

say "boot the disk it installed"
# Keep the NVRAM the installer wrote: that is the boot entry a real machine keeps.
cp "$WORK/vars-install.fd" "$WORK/vars-run.fd"
rm -f "$WORK/mon-run.sock" "$WORK/serial-run.log"
qemu "$WORK/vars-run.fd" run \
  -drive file="$WORK/disk.qcow2",if=virtio,format=qcow2,cache=unsafe \
  -netdev user,id=n0 -device e1000,netdev=n0 \
  >"$WORK/qemu-run.log" 2>&1 &
QEMU_PID=$!
QEMU_PIDS+=("$QEMU_PID")

for _ in $(seq 1 $((BOOT_TIMEOUT / 5))); do
  sleep 5
  if grep -q "$BOOT_DONE" "$WORK/serial-run.log" 2>/dev/null; then break; fi
  kill -0 "$QEMU_PID" 2>/dev/null || break
done
grep -q "$BOOT_DONE" "$WORK/serial-run.log" || fail "the installed disk did not boot its own kernel"
sleep 45
python3 "$MON" "$WORK/mon-run.sock" "screendump ${OUT_DIR:-$WORK}/login.ppm" >/dev/null 2>&1 || true

say "the installed machine booted Linux from its own disk"
if [ -n "$OUT_DIR" ]; then say "screendump: $OUT_DIR/login.ppm"; else say "screendump: $WORK/login.ppm"; fi
say "PASS: $PROFILE installed unattended through http://$GUEST_HOST:$PORT and booted"
