#!/usr/bin/env bash
# Build an iPXE UEFI bootloader whose first action is to fetch this dashboard's
# boot script, with the dashboard's own hostname baked in. A machine that network
# boots it needs no DHCP option 67 pointed at the panel: it lands on /boot.ipxe
# and gets whatever OS an admin armed.
#
#   BOOT_DOMAIN=boot.innotel.tech ./scripts/build-ipxe.sh    # -> assets/ipxe.efi
#
# The Docker image runs this at build time, so /ipxe.efi is never a 404. Run it
# by hand only when you want a bootloader for a different hostname or scheme.
set -euo pipefail

BOOT_DOMAIN=${BOOT_DOMAIN:-boot.innotel.tech}
SCHEME=${SCHEME:-https}
IPXE_REF=${IPXE_REF:-v2.0.0}
JOBS=${JOBS:-$(nproc 2>/dev/null || echo 2)}
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${OUT:-$HERE/../assets/ipxe.efi}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

say() { printf '  %s\n' "$*"; }

for tool in git make gcc perl curl openssl; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing required tool: $tool" >&2; exit 1; }
done

say "ipxe: $IPXE_REF"
git clone --depth 1 --branch "$IPXE_REF" https://github.com/ipxe/ipxe.git "$WORK/ipxe" >/dev/null 2>&1 ||
  { echo "could not clone ipxe at ref $IPXE_REF" >&2; exit 1; }

# Keep this script free of anything the bootloader cannot do: no menus, no
# prompts, and a local-disk boot when the dashboard cannot be reached.
cat > "$WORK/embed.ipxe" <<EOF
#!ipxe
echo network repair bootloader
dhcp || goto offline
chain ${SCHEME}://${BOOT_DOMAIN}/boot.ipxe || goto offline
:offline
echo network repair: ${BOOT_DOMAIN} unreachable, booting the local disk
sanboot --no-describe --drive 0x80 || exit 0
EOF
say "chain url: ${SCHEME}://${BOOT_DOMAIN}/boot.ipxe"

# iPXE ships an empty trust store, so every https download would fail. These
# roots cover the dashboard (Let's Encrypt via the Coolify proxy), Debian's
# mirrors (Let's Encrypt) and the GitHub release URLs (Sectigo, then Let's
# Encrypt for the redirect target).
curl -fsSL https://curl.se/ca/cacert.pem -o "$WORK/cacert.pem"
awk -v dir="$WORK" '/BEGIN CERTIFICATE/{n++} {print > sprintf("%s/cert-%03d.pem", dir, n)}' "$WORK/cacert.pem"
: > "$WORK/trust.pem"
for cert in "$WORK"/cert-*.pem; do
  subject=$(openssl x509 -noout -subject -in "$cert" 2>/dev/null || true)
  case "$subject" in
    *"ISRG Root X1"* | *"Sectigo Public Server Authentication Root R46"* | *"USERTrust RSA"*)
      cat "$cert" >> "$WORK/trust.pem"
      say "trust: $subject"
      ;;
  esac
done
[ -s "$WORK/trust.pem" ] || { echo "no trust roots found in the Mozilla bundle" >&2; exit 1; }

say "building ipxe.efi (${JOBS} jobs) ..."
make -C "$WORK/ipxe/src" -j"$JOBS" bin-x86_64-efi/ipxe.efi \
  EMBED="$WORK/embed.ipxe" TRUST="$WORK/trust.pem" >/dev/null
install -m 0644 "$WORK/ipxe/src/bin-x86_64-efi/ipxe.efi" "$OUT"
say "wrote $OUT ($(wc -c < "$OUT") bytes)"
