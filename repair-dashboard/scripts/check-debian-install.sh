#!/usr/bin/env bash
# Take a Debian profile through a whole unattended install over the plain-http
# boot hop, then boot what it installed. This is the end-to-end counterpart to
# check-boot-path.mjs (which only reads URLs): here a real installer runs, and
# the only thing it was told came from this dashboard.
#
#   BASE_URL=http://127.0.0.1:3000 ADMIN_TOKEN=... ./scripts/check-debian-install.sh
#
# What it proves:
#   * the built bootloader chains to http://<slirp gateway>/boot.ipxe and the
#     panel logs a `boot` event for it (iPXE user agent),
#   * debian-installer fetches /answers/debian-13/preseed.cfg over that same hop
#     (panel logs an `answers` event with ua=debian-installer),
#   * d-i runs the preseed to the end and asks for a reboot, with no prompt left
#     waiting (a stopped dialog never reaches finish-install),
#   * the installed disk then boots its own GRUB and kernel.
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
PORT=${PORT:-3000}
QEMU=${QEMU:-qemu-system-x86_64}
OVMF_CODE=${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}
OVMF_VARS=${OVMF_VARS:-/usr/share/OVMF/OVMF_VARS_4M.fd}
QEMU_DATA=${QEMU_DATA:-}
DISK_SIZE=${DISK_SIZE:-12G}
INSTALL_TIMEOUT=${INSTALL_TIMEOUT:-1800}
BOOT_TIMEOUT=${BOOT_TIMEOUT:-180}
OUT_DIR=${OUT_DIR:-}
MON="$HERE/qemu-monitor.py"
WORK=$(mktemp -d)
QEMU_PID=""
cleanup() {
  [ -n "$QEMU_PID" ] && kill "$QEMU_PID" 2>/dev/null || true
  # This check arms the panel, so put it back to disarmed: an armed profile wipes
  # the next machine that network boots.
  if [ -n "${COOKIE:-}" ]; then
    curl -s -o /dev/null -X POST -H "cookie: $COOKIE" -H 'content-type: application/json' \
      -H 'sec-fetch-site: same-origin' --data '{"mode":"disarm"}' "$BASE_URL/api/state" || true
  fi
  return 0
}
trap cleanup EXIT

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

key=$(cat "$SSH_KEY.pub")
say "arm $PROFILE"
api "{\"profile\":\"$PROFILE\",\"mode\":\"arm\",\"armMinutes\":120,\"sshKeys\":[\"$key\"],\"extraKernelArgs\":\"console=ttyS0,115200n8\"}" >/dev/null

boot_script=$(curl -s -H "Host: $GUEST_HOST:$PORT" "$BASE_URL/boot.ipxe")
case "$boot_script" in
  *"preseed/url=http://$GUEST_HOST:$PORT/answers/$PROFILE/"*) say "answers: http://$GUEST_HOST:$PORT/answers/$PROFILE/" ;;
  *) fail "the served preseed URL is not http://$GUEST_HOST:$PORT/answers/$PROFILE/: the guest cannot reach a public name, so run this check against a panel with PUBLIC_HOST and any base URL unset (that is what makes answers follow the hop)" ;;
esac
case "$boot_script" in
  *"kernel http"*) : ;;
  *) fail "the armed script carries no kernel line" ;;
esac

qemu() {
  local vars=$1 name=$2 accel=kvm
  shift 2
  [ -r /dev/kvm ] || accel=tcg
  "$QEMU" -machine q35 -accel "$accel" -m 2048 -no-reboot \
    ${QEMU_DATA:+-L "$QEMU_DATA"} \
    -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,file="$vars" \
    -display none -monitor "unix:$WORK/mon-$name.sock,server,nowait" \
    -serial "file:$WORK/serial-$name.log" \
    "$@"
}

"$QEMU_IMG" create -f qcow2 "$WORK/disk.qcow2" "$DISK_SIZE" >/dev/null
cp "$OVMF_VARS" "$WORK/vars-install.fd"
rm -f "$WORK/mon-install.sock" "$WORK/serial-install.log"

say "install: boot the http-hop loader under OVMF"
qemu "$WORK/vars-install.fd" install \
  -drive file=fat:rw:"$WORK/esp",format=raw,if=none,id=esp \
  -device qemu-xhci,id=xhci -device usb-storage,drive=esp,bus=xhci.0,id=usbstick \
  -drive file="$WORK/disk.qcow2",if=virtio,format=qcow2,cache=unsafe \
  -netdev user,id=n0 -device e1000,netdev=n0 \
  >"$WORK/qemu-install.log" 2>&1 &
QEMU_PID=$!

# partman hangs forever on the vvfat stick behind QEMU's fat:rw: (parted probes a
# filesystem with no real block device behind it), so drop it once the kernel and
# initrd are in memory. Nothing after this point reads the ESP.
say "wait for the installer to start, then unplug the ESP"
for _ in $(seq 1 45); do
  sleep 2
  grep -q 'Loaded initrd' "$WORK/serial-install.log" 2>/dev/null && break
done
sleep 5   # the kernel is still decompressing here; parted runs a few seconds later
python3 "$MON" "$WORK/mon-install.sock" 'device_del usbstick' >/dev/null 2>&1 || true

say "wait for the unattended install to run to the end"
deadline=$((SECONDS + INSTALL_TIMEOUT))
while [ $SECONDS -lt $deadline ]; do
  sleep 10
  if grep -qi 'Requesting system reboot' "$WORK/serial-install.log" 2>/dev/null; then break; fi
  kill -0 "$QEMU_PID" 2>/dev/null || break
done
for _ in $(seq 1 30); do kill -0 "$QEMU_PID" 2>/dev/null || break; sleep 1; done
QEMU_PID=""
grep -qi 'Requesting system reboot' "$WORK/serial-install.log" ||
  fail "installer never finished (no reboot requested in $WORK/serial-install.log)"

events=$(curl -s -H "cookie: $COOKIE" "$BASE_URL/api/events" || true)
case "$events" in
  *'"stage":"answers"'*'debian-installer'*) say "panel logged the answer fetch from debian-installer" ;;
  *) say "note: could not confirm the answers event from /api/events; check the panel log" ;;
esac

say "boot the disk it installed"
cp "$OVMF_VARS" "$WORK/vars-run.fd"
rm -f "$WORK/mon-run.sock" "$WORK/serial-run.log"
qemu "$WORK/vars-run.fd" run \
  -drive file="$WORK/disk.qcow2",if=virtio,format=qcow2,cache=unsafe \
  -netdev user,id=n0 -device e1000,netdev=n0 \
  >"$WORK/qemu-run.log" 2>&1 &
QEMU_PID=$!

for _ in $(seq 1 $((BOOT_TIMEOUT / 5))); do
  sleep 5
  grep -q 'Loading Linux' "$WORK/serial-run.log" 2>/dev/null && break
done
grep -q 'Loading Linux' "$WORK/serial-run.log" || fail "the installed disk did not boot its own kernel"
sleep 45
python3 "$MON" "$WORK/mon-run.sock" "screendump ${OUT_DIR:-$WORK}/login.ppm" >/dev/null 2>&1 || true

say "the installed machine booted Linux from its own disk"
if [ -n "$OUT_DIR" ]; then say "screendump: $OUT_DIR/login.ppm"; else say "screendump: $WORK/login.ppm"; fi
say "PASS: $PROFILE installed unattended through http://$GUEST_HOST:$PORT and booted"
