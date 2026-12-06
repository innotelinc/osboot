# bootloader

Put the iPXE EFI binary you built from this repository here as `ipxe.efi`. The
dashboard serves it at `/ipxe.efi`, and DHCP hands that URL to UEFI HTTP Boot
clients.

Build it with `boot_domain` pointed at this dashboard:

```bash
# user_overrides.yml
boot_domain: boot.innotel.tech
boot_version: "3.x"
```

```bash
docker build -t localbuild --platform=linux/amd64 .
docker run --rm -it --platform=linux/amd64 -v "$(pwd)":/buildout localbuild
cp buildout/ipxe/netboot.xyz-snp.efi repair-dashboard/assets/ipxe.efi
```

The binary embeds `chain https://boot.innotel.tech/menu.ipxe`. The dashboard
answers `/menu.ipxe` by chaining straight to `/boot.ipxe`, so the client never
sees the netboot.xyz menu.

Commit `ipxe.efi` (about 1 MB) so the Coolify image build can serve it. If you
prefer not to commit it, bind-mount it at `/app/assets/ipxe.efi` in Coolify.
