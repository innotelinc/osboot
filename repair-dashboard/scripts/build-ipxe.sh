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
# EMBED: an iPXE script to embed instead of the generated one (check-tls-path.sh
# uses it to point the same build at a host that really serves a script).
EMBED=${EMBED:-}
# TRUST: `none` builds with an empty trust store, which is how the TLS check
# proves the roots are doing the work. Otherwise a PEM file, default curated.
TRUST=${TRUST:-curated}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

say() { printf '  %s\n' "$*"; }

for tool in git make gcc perl curl openssl awk; do
  command -v "$tool" >/dev/null 2>&1 || { echo "missing required tool: $tool" >&2; exit 1; }
done

say "ipxe: $IPXE_REF"
git clone --depth 1 --branch "$IPXE_REF" https://github.com/ipxe/ipxe.git "$WORK/ipxe" >/dev/null 2>&1 ||
  { echo "could not clone ipxe at ref $IPXE_REF" >&2; exit 1; }

if [ -n "$EMBED" ]; then
  [ -s "$EMBED" ] || { echo "EMBED file $EMBED is missing or empty" >&2; exit 1; }
  cp "$EMBED" "$WORK/embed.ipxe"
  say "embedded script: $EMBED (as given)"
else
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
fi

# iPXE ships an empty trust store, so every https download would fail. Each root
# here is one a catalog URL actually chains to, checked with openssl against the
# host's presented chain:
#   ISRG Root X1   the panel (Let's Encrypt via the Coolify proxy), deb.debian.org,
#                  releases.ubuntu.com, download.rockylinux.org, GitHub's raw host
#   USERTrust ECC  github.com: Sectigo DV E36 <- Sectigo Root E46 <- USERTrust ECC
#   Starfield G2   repo.almalinux.org: Certainly Intermediate R1 <- Starfield G2
# USERTrust RSA anchors no catalog host, so it stays out.
ROOTS="ISRG Root X1|USERTrust ECC Certification Authority|Starfield Root Certificate Authority - G2"
trust_arg=""
case "$TRUST" in
  none)
    say "trust: none (deliberately empty store)"
    ;;
  curated)
    curl -fsSL https://curl.se/ca/cacert.pem -o "$WORK/cacert.pem"
    awk -v dir="$WORK" '/BEGIN CERTIFICATE/{n++} {print > sprintf("%s/cert-%03d.pem", dir, n)}' "$WORK/cacert.pem"
    : > "$WORK/trust.pem"
    IFS='|' read -r -a wanted <<< "$ROOTS"
    for cert in "$WORK"/cert-*.pem; do
      subject=$(openssl x509 -noout -subject -in "$cert" 2>/dev/null || true)
      for want in "${wanted[@]}"; do
        case "$subject" in
          *"$want"*)
            cat "$cert" >> "$WORK/trust.pem"
            say "trust: $want"
            break
            ;;
        esac
      done
    done
    [ -s "$WORK/trust.pem" ] || { echo "no trust roots found in the Mozilla bundle" >&2; exit 1; }
    trust_arg="TRUST=$WORK/trust.pem"
    ;;
  *)
    [ -s "$TRUST" ] || { echo "TRUST file $TRUST is missing or empty" >&2; exit 1; }
    say "trust: $TRUST (as given)"
    trust_arg="TRUST=$TRUST"
    ;;
esac

say "building ipxe.efi (${JOBS} jobs) ..."
make -C "$WORK/ipxe/src" -j"$JOBS" bin-x86_64-efi/ipxe.efi \
  EMBED="$WORK/embed.ipxe" $trust_arg >/dev/null
install -m 0644 "$WORK/ipxe/src/bin-x86_64-efi/ipxe.efi" "$OUT"
say "wrote $OUT ($(wc -c < "$OUT") bytes)"
