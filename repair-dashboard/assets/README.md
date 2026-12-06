# bootloader

The dashboard serves the binary in this directory at `/ipxe.efi`, and DHCP hands
that URL to UEFI HTTP Boot clients.

The Docker image builds it during the image build (`scripts/build-ipxe.sh`, with
`BOOT_DOMAIN` defaulting to `boot.innotel.tech`), so a deployed instance has it
from the first boot. Locally, build it yourself:

```bash
BOOT_DOMAIN=boot.innotel.tech ./scripts/build-ipxe.sh
```

That writes `assets/ipxe.efi` (about 1.1 MB, not committed). Without the file,
`/ipxe.efi` answers 404 and says exactly this. A bind-mount at
`/app/assets/ipxe.efi` overrides the built one when you need a custom binary.

The embedded script chains `https://boot.innotel.tech/boot.ipxe`, so a machine
goes straight to the armed OS and never sees the netboot.xyz menu.
