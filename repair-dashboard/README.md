# network repair dashboard

A small self-hosted service, built next to netboot.xyz, for repairing machines
over the network **without touching the console**. An admin picks one operating
system in the panel; every machine that network boots is then wiped, reinstalled and
reboots into the fresh system. Clients get no menu and no questions: connect, boot,
done.

```
firmware ──DHCP──▶ iPXE ──GET /boot.ipxe──▶ dashboard ──▶ kernel + initrd
                          │                                  │
                          └──GET /answers/<os>/…◀────────────┘ (unattended)
                                        │
                                  fresh OS, reboot
```

The dashboard is the only thing the clients talk to after DHCP. It generates the
iPXE script and the installer answer file for the OS the admin selected:

| family | installer | answer format |
|--------|-----------|---------------|
| Ubuntu 24.04 / 26.04 | Subiquity | autoinstall (cloud-init NoCloud `user-data` / `meta-data`) |
| Debian 13 (trixie) | debian-installer | `preseed.cfg` |
| Rocky Linux 9 | Anaconda | kickstart `ks.cfg` |
| AlmaLinux 9 | Anaconda | kickstart `ks.cfg` |
| Fedora Server 44 | Anaconda | kickstart `ks.cfg` |

Every kernel/initrd URL in `catalog.js` comes from this repository's own
netboot.xyz menus (or the upstream mirror those menus point at) and was probed
live before being committed.

## A repair run

1. Admin opens the panel, picks the OS, adds an SSH public key, presses
   **save & arm** for a window (or until disarmed).
2. The broken machine boots over the network (UEFI HTTP Boot or PXE, see below).
3. DHCP hands it `http://boot.innotel.tech/ipxe.efi`.
4. iPXE loads `/menu.ipxe`, which immediately chains `/boot.ipxe`.
5. `/boot.ipxe` fetches the selected kernel and initrd, with the autoinstall /
   preseed / kickstart arguments.
6. The installer pulls `/answers/<os>/…`, wipes the disk, installs, reboots.
7. The machine comes back with one sudo user, your SSH key, sshd enabled.

The panel's **boot activity** table shows each machine that hit the server: time,
stage (`boot`, then `answers`), OS, client IP, generated hostname and detail.
Hostnames are deterministic: `<prefix>-<last 4 MAC hex>`, else
`<prefix>-<3rd octet>-<4th octet>` of the IPv4 address.

## Run locally

No dependencies, no build step, Node 22+:

```bash
cd repair-dashboard
node server.js
# open http://localhost:3000 and sign in with the token it prints
```

On the first start the server generates the admin token, prints `admin token
<hex>` and keeps it in `data/admin-token` (mode 0600); later starts print that
path instead. Set `ADMIN_TOKEN` yourself to use your own value and skip the file.

State lives in `data/` (`config.json`, `boot-events.ndjson`) and is gitignored.

## Deploy on i4 with Coolify

The image is `repair-dashboard/Dockerfile` and the compose resource is
`repair-dashboard/docker-compose.yaml`; nothing else in this repository changes.
The image compiles its own bootloader with `https://boot.innotel.tech` baked in,
so `/ipxe.efi` works on the first deploy.

**Compose resource (what deploy.innotel.us runs)**

1. Coolify → **+ New** → **Docker Compose**, repository `innotelinc/osboot`,
   branch `development`, base directory `repair-dashboard`, compose location
   `repair-dashboard/docker-compose.yaml`.
2. **Domains** → *Add domain* → service `repair`, protocol `https`, hostname
   `boot.innotel.tech`, internal port `3000`.
3. **Environment** → `ADMIN_TOKEN` (32 random hex bytes); optional `SITE_NAME`.
4. Deploy.

**Dockerfile resource (one container, no compose)**

1. Add the repository as a resource, **Dockerfile** build pack.
2. Base directory `repair-dashboard`, Dockerfile `repair-dashboard/Dockerfile`.
3. Port `3000`, health check path `/healthz`.
4. Domain `https://boot.innotel.tech` (Coolify's proxy terminates TLS).
5. Persistent storage: mount a volume at `/app/data` so the armed profile, SSH
   keys and boot log survive redeploys.
6. Environment: `ADMIN_TOKEN` and `SITE_NAME`. Deploy.

The `BOOT_DOMAIN` build argument defaults to `boot.innotel.tech` and is baked
into the bootloader: serving the panel under another name means changing that
argument and redeploying, not just editing the domain.

Nothing is published to Coolify from this repository automatically; those steps
run on i4.

### The panel at deploy.innotel.us

`deploy.innotel.us` sits behind Authentik (`auth.innotel.us`): every path,
`/api/v1/*` included, answers `302` to the SSO login until you sign in. Creating
or editing the resource is therefore a browser job, and scripted deploys need a
Coolify API token *plus* an Authentik bypass for `/api/v1/*`, or the token is
redirected like any other request.

Coolify's proxy issues the `boot.innotel.tech` certificate itself (Let's
Encrypt), which the bootloader trusts. If you serve the panel with a certificate
from another CA, add that root to the trust list in `scripts/build-ipxe.sh`.

### DNS for `boot.innotel.tech`

At the DNS host for `innotel.tech`:

| type | name | value | notes |
|------|------|-------|-------|
| A | `boot` | i4 public IPv4 | required |
| AAAA | `boot` | i4 public IPv6 | optional, add if clients are IPv6 |

If the zone is on Cloudflare, keep this record **DNS only** (grey cloud). A
proxied record sits behind Cloudflare's edge, which adds nothing here and hides
the origin from LAN clients. Ports 80 and 443 must reach i4 so Coolify can issue
the certificate and serve the panel.

For a site that must work with no internet at all, override the name locally on
your DNS server instead of changing the public record:

```
boot.innotel.tech.  A  192.168.1.10
```

Then every machine on that LAN resolves the name to the repair server, including
when the uplink is down.

## DHCP: handing machines to the dashboard

The dashboard never speaks DHCP or TFTP; that stays on your router or a small
`dnsmasq` next to it. `dnsmasq.conf.example` in this directory has a working
example. Three options, in order of preference:

**UEFI HTTP Boot, no TFTP at all.** The firmware looks at DHCP option 60
(`HTTPClient`) and option 67 (a URL), downloads the iPXE binary over HTTP and
starts. On `dnsmasq`:

```
dhcp-vendorclass=set:httpclient,HTTPClient
dhcp-option=tag:httpclient,option:bootfile-name,http://boot.innotel.tech/ipxe.efi
```

**Classic PXE.** Serve `ipxe.efi` / `undionly.kpxe` over TFTP as `filename` and
set `next-server` to `boot.innotel.tech`; iPXE then chains `/menu.ipxe` itself
over HTTPS.

**Machines already running netboot.xyz iPXE.** Point them at the dashboard
instead of the netboot.xyz menu:

```
chain --autofree https://boot.innotel.tech/menu.ipxe
```

## Build the bootloader from this repository

`scripts/build-ipxe.sh` builds an iPXE UEFI binary whose embedded script chains
straight to this dashboard:

```bash
BOOT_DOMAIN=boot.innotel.tech ./scripts/build-ipxe.sh   # writes assets/ipxe.efi
```

It pins iPXE `v2.0.0`, bakes in `https://boot.innotel.tech/boot.ipxe`, and boots
the local disk when the dashboard cannot be reached. The Docker image runs the
same script at build time, so a deploy serves `/ipxe.efi` with no manual copy.

TLS needs a word, because it is not a root store. iPXE's `TRUST=` is a list of
SHA-256 fingerprints, and one only counts when a certificate carrying it appears
in the chain the server sends: a self-signed root the server omits validates
nothing. So the script connects to each host it has to trust (`BOOT_DOMAIN` plus
the catalog mirrors, override with `TRUST_HOSTS`) and pins the certificate that
host presents at the top of its chain. In practice: the Let's Encrypt hosts share
`ISRG Root YR`, `repo.almalinux.org` pins `Certainly Intermediate R1`, and
`github.com` pins `Sectigo Public Server Authentication Root E46`.

Two consequences:

- Pins are fetched at build time, so a rotated chain needs a rebuild. In
  particular `boot.innotel.tech` did not resolve when this was written, so the
  panel's own chain is not pinned yet: rebuild once the DNS record is live.
- `scripts/check-tls-path.sh` boots the built binary and proves a handshake
  actually goes through, rather than trusting that the pins were baked.

`assets/ipxe.efi` is not committed; locally, run the script above. Until you do,
`/ipxe.efi` answers 404 with these instructions.

The repository's Ansible build (`boot_domain` + `netboot.xyz-snp.efi`) still works
if you already build netboot.xyz binaries; that one chains `/menu.ipxe`, which
the dashboard forwards to `/boot.ipxe`.

## Air-gapped sites

Installs pull kernels, initrds and packages from the upstream mirrors unless you
override them. In the panel, section **4 · install media** has, per profile:

| field | used for |
|-------|----------|
| kernel URL, initrd URL | the boot files iPXE loads |
| live ISO URL | Ubuntu Subiquity (it boots the live ISO) |
| package repo URL | Rocky, Alma, Fedora `inst.repo` |
| APT mirror URL | Ubuntu `apt` source, Debian preseed mirror |

Copy the same files once to a local web server, paste its URLs there, and the
repair keeps working with the WAN down. Layouts that matter:

```
# Debian
http://mirror.local/debian/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64/linux
http://mirror.local/debian/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64/initrd.gz

# RHEL family (repo URL is inst.repo)
http://mirror.local/rocky/9/BaseOS/x86_64/os

# Ubuntu (kernel, initrd and the live ISO)
http://mirror.local/ubuntu/24.04/vmlinuz
http://mirror.local/ubuntu/24.04/initrd
http://mirror.local/ubuntu/24.04/ubuntu-24.04.4-live-server-amd64.iso
```

The netboot.xyz menus in this repository are still how you boot one-off live
systems by hand; the dashboard only automates the reinstall path.

## Endpoints

| method | path | who | purpose |
|--------|------|-----|---------|
| GET | `/healthz` | anyone | container health check |
| GET | `/boot.ipxe` | clients | the generated install script, or a local-disk boot when disarmed |
| GET | `/menu.ipxe` | clients | immediate chain to `/boot.ipxe` for netboot.xyz-built loaders |
| GET | `/ipxe.efi` | firmware | the iPXE binary from `assets/ipxe.efi` |
| GET | `/answers/<profile>/<file>` | installer | unattended answers, only while that profile is armed |
| GET | `/` | admin | panel or sign-in |
| POST | `/login`, `/logout` | admin | token sign-in |
| GET/POST | `/api/state` | admin | read and change the config, arm or disarm |
| GET | `/api/events` | admin | recent boot activity |

## Check the boot path without hardware

`scripts/check-boot-path.mjs` fetches exactly what a real machine would: it signs
in, arms each profile in turn, requests `/boot.ipxe` and every answer file **with
no cookie** (as iPXE and the installers do), validates them, then puts your
configuration back. A broken script or answer file fails here instead of on the
machine that is waiting to install.

```bash
cd repair-dashboard
node scripts/check-boot-path.mjs                     # against http://127.0.0.1:3000
BASE_URL=https://boot.innotel.tech ADMIN_TOKEN=… node scripts/check-boot-path.mjs
```

It exits non-zero on a finding, and when `ksvalidator` or `debconf-set-selections`
are installed it also validates each kickstart and the preseed with them. `PUBLIC_HOST`
(or a base URL set in the panel) adds a check that the script hands the installer
`https://` answer URLs behind the proxy. Point it at a staging instance: it arms
profiles, so a machine that network boots meanwhile would be wiped.

## Check the https path under QEMU

`scripts/check-tls-path.sh` does not take the pins on faith. It builds the
bootloader, boots it under UEFI (QEMU + OVMF) and has it fetch
`test/tls-probe.ipxe` over TLS from `raw.githubusercontent.com`. The fixture
reports back over http to a listener the script runs, so the verdict does not
depend on reading a console. The same build is then repeated with an unrelated
pin and has to fail: that is what shows the pins are doing the work.

```bash
cd repair-dashboard
QEMU=qemu-system-x86_64 \
OVMF_CODE=/usr/share/OVMF/OVMF_CODE_4M.fd \
OVMF_VARS=/usr/share/OVMF/OVMF_VARS_4M.fd \
./scripts/check-tls-path.sh
```

It needs `qemu-system-x86_64`, OVMF firmware and `/dev/kvm` (it falls back to
TCG), plus the probe fixture pushed to `REF` (default: the current branch),
since that is where the bootloader fetches it from. Real output:

```
  pin: repo.almalinux.org -> C = US, O = Certainly, CN = Certainly Intermediate R1
  pin: github.com -> C = GB, O = Sectigo Limited, CN = Sectigo Public Server Authentication Root E46
  pin: raw.githubusercontent.com shares C = US, O = ISRG, CN = Root YR
  host-pins: accepted
  wrong-pin: rejected
PASS: the built bootloader fetched an iPXE script over https from a Let's Encrypt host, accepting the certificate it presents
PASS: the same build with an unrelated pin refused that handshake, so the handshake depends on the baked pins
```

It is not part of CI: that runner has no firmware and no KVM, so a green workflow
would say nothing about the handshake.

## Safety

- Nothing is armed by default, and an armed window expires. A machine booting a
  disarmed server gets `sanboot --drive 0x80`: its own disk, untouched.
- While armed, **any** machine on that broadcast domain that network boots is
  wiped. Do not leave a repair profile armed on a production LAN.
- Answer files (which contain your SSH public keys) are served only while the
  profile is armed.
- The panel is behind `ADMIN_TOKEN` (constant-time compare, `HttpOnly` cookie,
  12 hours, eight sign-in attempts per IP per ten minutes). With `ADMIN_TOKEN`
  unset the server generates one on first start, keeps it in `data/admin-token`
  (mode 0600) and prints it, so a local run always has a token to sign in with.
- Behind TLS the cookie is `SameSite=None; Secure` and the panel also accepts a
  `Bearer` session token, so sign-in works inside a cross-site preview iframe.
  Where third-party cookies are blocked, a full reload asks for the token again.
- Use key-only access: the installer locks the account password and enables only
  the SSH keys you paste.
- Debian installs to the first disk it finds (`list-devices disk | head -n1`) and
  Ubuntu's layout picks the largest disk, so neither asks which disk to wipe.
- Debian needs roughly 10 GB: its EFI scheme reserves about 1 GB for the ESP,
  1 GB for /boot, at least 8 GB for / and room for swap. A smaller disk stops at
  "Unable to satisfy all constraints on the partition" and waits for a human.

## Limits

- DHCP and TFTP are not part of this service; `dnsmasq.conf.example` is a bridge,
  not a managed component.
- Clients must be able to reach `boot.innotel.tech` (or the LAN IP you put in local
  DNS), and the installers need the distro mirrors unless you override them.
- Each RHEL-family profile names the comps environment its tree ships
  (`minimal-environment` for Rocky/Alma, `server-product-environment` for Fedora).
  If a release renames it, the install aborts instead of producing a half system.
- The catalog covers the five unattended families above. Windows, Proxmox and the
  live/utility images stay in the netboot.xyz menus.
- Boot activity is an in-memory ring of the last 500 events, persisted to
  `data/boot-events.ndjson` (trimmed at 2000 lines).
