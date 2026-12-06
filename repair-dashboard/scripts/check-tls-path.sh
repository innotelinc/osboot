#!/usr/bin/env bash
# Prove the bootloader really does https: boot the binary build-ipxe.sh builds
# under UEFI (QEMU + OVMF) and make it fetch an iPXE script over TLS from a host
# whose certificate chains to a root baked into that binary. The fetched fixture
# reports back over http, so the verdict does not depend on reading a console.
#
#   ./scripts/check-tls-path.sh
#
# The built binary is compared against the same build pinned to an unrelated
# certificate: if both behaved alike, the pins would not be doing anything.
#
# Needs qemu-system-x86_64 with OVMF firmware, and the fixture at
# repair-dashboard/test/tls-probe.ipxe pushed to REF (default: this branch),
# because it is fetched from raw.githubusercontent.com over https.
set -euo pipefail

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=${REPO:-innotelinc/osboot}
REF=${REF:-$(git -C "$HERE" rev-parse --abbrev-ref HEAD 2>/dev/null || echo development)}
PROBE_URL=${PROBE_URL:-https://raw.githubusercontent.com/${REPO}/${REF}/repair-dashboard/test/tls-probe.ipxe}
# The fixture lives on a host the catalog never fetches from, so the probe build
# pins that host explicitly instead of relying on the media pins.
PROBE_HOST=${PROBE_HOST:-$(printf '%s' "$PROBE_URL" | sed -E 's|^https?://([^/:]+).*|\1|')}
QEMU=${QEMU:-qemu-system-x86_64}
OVMF_CODE=${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}
OVMF_VARS=${OVMF_VARS:-/usr/share/OVMF/OVMF_VARS_4M.fd}
PORT=${PORT:-8899}
BOOT_TIMEOUT=${BOOT_TIMEOUT:-150}
WORK=$(mktemp -d)
QEMU_PID=""
LISTENER_PID=""
cleanup() {
  [ -n "$QEMU_PID" ] && kill "$QEMU_PID" 2>/dev/null
  [ -n "$LISTENER_PID" ] && kill "$LISTENER_PID" 2>/dev/null
  rm -rf "$WORK"
  return 0
}
trap cleanup EXIT

say() { printf '  %s\n' "$*"; }
fail() {
  printf 'FAIL: %s\n' "$*" >&2
  for log in "$WORK"/serial-*.log; do
    [ -s "$log" ] || continue
    printf 'last lines of %s:\n' "$(basename "$log")" >&2
    tail -n 15 "$log" >&2 || true
  done
  exit 1
}

for firmware in "$OVMF_CODE" "$OVMF_VARS"; do
  [ -f "$firmware" ] || fail "OVMF firmware not found: $firmware (set OVMF_CODE and OVMF_VARS)"
done
command -v "$QEMU" >/dev/null 2>&1 || fail "$QEMU not found (set QEMU to a qemu-system-x86_64 binary)"

code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 20 "$PROBE_URL" || true)
[ "$code" = 200 ] || fail "$PROBE_URL answered $code; push repair-dashboard/test/tls-probe.ipxe to $REF first"
say "probe url: $PROBE_URL"

# Listener on the host, reachable from the guest as 10.0.2.2.
node - "$PORT" "$WORK/requests.log" <<'JS' &
const http = require('http');
const fs = require('fs');
const [port, log] = process.argv.slice(2);
const server = http.createServer((req, res) => {
  fs.appendFileSync(log, `${req.url}\n`);
  res.writeHead(204);
  res.end();
});
server.listen(Number(port), '127.0.0.1');
JS
LISTENER_PID=$!
ready=""
for _ in $(seq 1 50); do
  if curl -s -o /dev/null --max-time 1 "http://127.0.0.1:${PORT}/ready"; then ready=yes; break; fi
  sleep 0.1
done
kill -0 "$LISTENER_PID" 2>/dev/null || fail "could not listen on 127.0.0.1:${PORT}; another process is using it (set PORT)"
[ -n "$ready" ] || fail "the listener on port ${PORT} never answered"
: > "$WORK/requests.log"

cat > "$WORK/embed.ipxe" <<EOF
#!ipxe
dhcp || goto untrusted
chain ${PROBE_URL} || goto untrusted
echo TLS check: the fixture should have exited instead of returning
exit
:untrusted
chain http://10.0.2.2:${PORT}/tls-failed
EOF

say "building the probe bootloader (pinning ${PROBE_HOST}) ..."
TRUST_HOSTS="$PROBE_HOST" EMBED="$WORK/embed.ipxe" OUT="$WORK/probe.efi" "$HERE/build-ipxe.sh" ||
  fail "build-ipxe.sh failed for the probe bootloader"

# The control pins an unrelated certificate instead of the real ones. An empty
# trust store is not a usable control: iPXE then trusts nothing in particular and
# still validated in testing, which tells you nothing about whether pins matter.
openssl req -x509 -newkey rsa:2048 -nodes -keyout "$WORK/wrong.key" \
  -out "$WORK/wrong.pem" -days 1 -subj "/CN=not-a-real-ca" >/dev/null 2>&1 ||
  fail "could not generate the control certificate with openssl"
say "building the control bootloader (pins replaced by an unrelated certificate) ..."
EMBED="$WORK/embed.ipxe" TRUST="$WORK/wrong.pem" OUT="$WORK/control.efi" "$HERE/build-ipxe.sh" ||
  fail "build-ipxe.sh failed for the control bootloader"

# boot <label> <efi>: run one build under OVMF and report which way it ended.
RESULT=""
boot() {
  local label=$1 efi=$2
  local esp="$WORK/esp-$label"
  rm -rf "$esp"
  mkdir -p "$esp/EFI/BOOT"
  cp "$efi" "$esp/EFI/BOOT/BOOTX64.EFI"
  cp "$OVMF_VARS" "$WORK/vars-$label.fd"
  : > "$WORK/requests.log"
  local accel=kvm
  [ -r /dev/kvm ] || accel=tcg
  # vvfat turns the directory into a FAT volume, so no mkfs/mtools is needed;
  # usb-storage rejects a read-only backend, hence fat:rw (it writes back to $esp).
  "$QEMU" -machine q35 -accel "$accel" -m 1024 -no-reboot \
    ${QEMU_DATA:+-L "$QEMU_DATA"} \
    -drive if=pflash,format=raw,readonly=on,file="$OVMF_CODE" \
    -drive if=pflash,format=raw,file="$WORK/vars-$label.fd" \
    -drive file="fat:rw:$esp",format=raw,if=none,id=esp \
    -device qemu-xhci,id=xhci -device usb-storage,drive=esp,bus=xhci.0 \
    -netdev user,id=n0 -device e1000,netdev=n0 \
    -display none -serial "file:$WORK/serial-$label.log" \
    >/dev/null 2>&1 &
  QEMU_PID=$!
  RESULT=timeout
  local deadline=$((SECONDS + BOOT_TIMEOUT))
  while [ "$SECONDS" -lt "$deadline" ]; do
    if grep -qx '/tls-ok' "$WORK/requests.log" 2>/dev/null; then RESULT=accepted; break; fi
    if grep -qx '/tls-failed' "$WORK/requests.log" 2>/dev/null; then RESULT=rejected; break; fi
    sleep 1
  done
  kill "$QEMU_PID" 2>/dev/null
  wait "$QEMU_PID" 2>/dev/null || true
  QEMU_PID=""
  say "$label: $RESULT"
}

boot "host-pins" "$WORK/probe.efi"
[ "$RESULT" = accepted ] ||
  fail "the bootloader did not fetch ${PROBE_URL} over https with the host pins ($RESULT)"

boot "wrong-pin" "$WORK/control.efi"
[ "$RESULT" = rejected ] ||
  fail "the same build with an unrelated pin still passed the handshake ($RESULT), so the pins are not what is being tested"

printf 'PASS: the built bootloader fetched an iPXE script over https from a Let'"'"'s Encrypt host, accepting the certificate it presents\n'
printf 'PASS: the same build with an unrelated pin refused that handshake, so the handshake depends on the baked pins\n'
