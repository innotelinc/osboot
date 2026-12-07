#!/usr/bin/env bash
# Build an iPXE UEFI bootloader whose first action is to fetch this dashboard's
# boot script, with the dashboard's own hostname baked in. A machine that network
# boots it needs no DHCP option 67 pointed at the panel: it lands on /boot.ipxe
# and gets whatever OS an admin armed.
#
#   ./scripts/build-ipxe.sh                                  # -> assets/ipxe.efi
#   SCHEME=https BOOT_DOMAIN=boot.innotel.tech ./scripts/build-ipxe.sh
#
# The Docker image runs this at build time, so /ipxe.efi is never a 404. Run it
# by hand only when you want a bootloader for a different hostname or scheme.
set -euo pipefail

# The boot hop is plain http to an internal name by default: DHCP and TFTP are
# unauthenticated anyway, /boot.ipxe carries no secret, and public-CA pinning
# breaks silently whenever a chain rotates. Opt into TLS with SCHEME=https
# BOOT_DOMAIN=boot.innotel.tech; the installer's answer files stay on https
# either way (the dashboard builds their URLs from PUBLIC_HOST).
BOOT_DOMAIN=${BOOT_DOMAIN:-pxe.innotel.tech}
SCHEME=${SCHEME:-http}
IPXE_REF=${IPXE_REF:-v2.0.0}
JOBS=${JOBS:-$(nproc 2>/dev/null || echo 2)}
HERE=$(cd "$(dirname "$0")" && pwd)
OUT=${OUT:-$HERE/../assets/ipxe.efi}
# EMBED: an iPXE script to embed instead of the generated one (check-tls-path.sh
# uses it to point the same build at a host that really serves a script).
EMBED=${EMBED:-}
# TRUST: a PEM file to pin instead of the fetched pins. The TLS check passes an
# unrelated certificate here to prove the pins are what let the handshake pass.
TRUST=${TRUST:-curated}
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT

say() { printf '  %s\n' "$*"; }

for tool in git make gcc perl openssl awk timeout; do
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

# iPXE has no root store. TRUST is a list of SHA-256 fingerprints, and one only
# counts if a certificate carrying it appears in the chain the server sends: a
# self-signed root a server never sends cannot validate anything. So the pins are
# taken from the certificate each host actually presents at the top of its chain.
# Rebuild the image to refresh them; check-tls-path.sh boots the result and
# proves a handshake really goes through.
#
# Pins are needed even for the http boot hop, because iPXE still loads the kernel
# and initrd, and the catalog points Rocky, Alma, Fedora and Ubuntu media at
# https. A build that pins nothing needs http media too (see the air-gapped
# section of the README); the TLS check uses TRUST=curated to prove pins work.
# Exactly the hosts the catalog fetches over https: Rocky, Alma, Ubuntu's ISO,
# Fedora's tree, and the GitHub release URLs for Ubuntu's kernel and initrd.
# deb.debian.org is deliberately absent: Debian's media URLs are http, so pinning
# it would only be a build-time network dependency.
MEDIA_HOSTS="download.rockylinux.org repo.almalinux.org releases.ubuntu.com github.com mirrors.kernel.org"
if [ "$SCHEME" = https ]; then
  HOSTS=${TRUST_HOSTS:-$BOOT_DOMAIN $MEDIA_HOSTS}
else
  HOSTS=${TRUST_HOSTS:-$MEDIA_HOSTS}
fi
trust_arg=""
case "$TRUST" in
  curated)
    pins=""
    seen=" "
    n=0
    for host in $HOSTS; do
      dir="$WORK/ch-$host"
      mkdir -p "$dir"
      echo | timeout 20 openssl s_client -showcerts -connect "$host:443" \
        -servername "$host" 2>/dev/null |
        awk -v d="$dir" '/BEGIN CERTIFICATE/{m++} {print > sprintf("%s/%02d.pem", d, m)}' || true
      top=""
      for cert in "$dir"/*.pem; do
        [ -e "$cert" ] && openssl x509 -in "$cert" -noout 2>/dev/null >/dev/null && top="$cert"
      done
      if [ -z "$top" ]; then
        say "pin: $host did not answer, skipped (rebuild once it is reachable)"
        continue
      fi
      fingerprint=$(openssl x509 -in "$top" -noout -sha256 -fingerprint 2>/dev/null | sed 's/.*=//')
      [ -n "$fingerprint" ] || { say "pin: $host sent no certificate, skipped"; continue; }
      subject=$(openssl x509 -in "$top" -noout -subject 2>/dev/null | sed 's/subject=//')
      case "$seen" in
        *" $fingerprint "*)
          say "pin: $host shares $subject"
          continue
          ;;
      esac
      seen="$seen$fingerprint "
      n=$((n + 1))
      cp "$top" "$WORK/pin-$n.pem"
      pins="${pins:+$pins,}$WORK/pin-$n.pem"
      say "pin: $host -> $subject"
    done
    [ -n "$pins" ] || { echo "could not fetch a single trust pin" >&2; exit 1; }
    trust_arg="TRUST=$pins"
    ;;
  *)
    [ -s "$TRUST" ] || { echo "TRUST file $TRUST is missing or empty" >&2; exit 1; }
    say "trust: $TRUST (as given)"
    trust_arg="TRUST=$TRUST"
    ;;
esac

# TRUST, EMBED and PROFILE are consumed here: left in the environment, make would
# treat them as its own (a certificate file by that name, and PROFILE as the
# profiling target, which turns into a broken compiler define).
unset TRUST EMBED PROFILE
say "building ipxe.efi (${JOBS} jobs) ..."
make -C "$WORK/ipxe/src" -j"$JOBS" bin-x86_64-efi/ipxe.efi \
  EMBED="$WORK/embed.ipxe" $trust_arg >/dev/null
install -m 0644 "$WORK/ipxe/src/bin-x86_64-efi/ipxe.efi" "$OUT"
say "wrote $OUT ($(wc -c < "$OUT") bytes)"
