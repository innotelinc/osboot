'use strict';

/**
 * Repair targets.
 *
 * Every kernel/initrd pair below is taken from this repository's own netboot.xyz
 * menus (or the upstream mirror those menus point at) and was probed live before
 * being committed, so the URLs exist. Each family maps to an installer that can
 * run fully unattended, without a single prompt on the client:
 *
 *   ubuntu -> Subiquity autoinstall (cloud-init NoCloud user-data)
 *   debian -> debian-installer preseed
 *   rhel   -> Anaconda kickstart (Rocky, Alma, Fedora)
 *
 * RHEL-family profiles name the comps environment their tree actually ships, so
 * the kickstart never asks Anaconda for a group that does not exist.
 */

const PROFILES = [
  {
    id: 'ubuntu-24.04',
    family: 'ubuntu',
    name: 'Ubuntu Server 24.04 LTS',
    note: 'Subiquity autoinstall · Noble Numbat',
    release: '24.04.4',
    codename: 'noble',
    kernel: 'https://github.com/netbootxyz/ubuntu-squash/releases/download/24.04.4-494663bf/vmlinuz',
    initrd: 'https://github.com/netbootxyz/ubuntu-squash/releases/download/24.04.4-494663bf/initrd',
    iso: 'https://releases.ubuntu.com/noble/ubuntu-24.04.4-live-server-amd64.iso',
    aptMirror: 'http://archive.ubuntu.com/ubuntu',
    suite: 'noble',
  },
  {
    id: 'ubuntu-26.04',
    family: 'ubuntu',
    name: 'Ubuntu Server 26.04 LTS',
    note: 'Subiquity autoinstall · Resolute Raccoon',
    release: '26.04.1',
    codename: 'resolute',
    kernel: 'https://github.com/netbootxyz/ubuntu-squash/releases/download/26.04.1-c43af979/vmlinuz',
    initrd: 'https://github.com/netbootxyz/ubuntu-squash/releases/download/26.04.1-c43af979/initrd',
    iso: 'https://releases.ubuntu.com/resolute/ubuntu-26.04.1-live-server-amd64.iso',
    aptMirror: 'http://archive.ubuntu.com/ubuntu',
    suite: 'resolute',
  },
  {
    id: 'debian-13',
    family: 'debian',
    name: 'Debian 13 (trixie)',
    note: 'debian-installer preseed · amd64',
    codename: 'trixie',
    kernel: 'http://deb.debian.org/debian/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64/linux',
    initrd: 'http://deb.debian.org/debian/dists/trixie/main/installer-amd64/current/images/netboot/debian-installer/amd64/initrd.gz',
    aptMirror: 'http://deb.debian.org/debian',
    suite: 'trixie',
  },
  {
    id: 'rocky-9',
    family: 'rhel',
    name: 'Rocky Linux 9',
    note: 'Anaconda kickstart · x86_64',
    environment: 'minimal-environment',
    kernel: 'https://download.rockylinux.org/pub/rocky/9/BaseOS/x86_64/os/images/pxeboot/vmlinuz',
    initrd: 'https://download.rockylinux.org/pub/rocky/9/BaseOS/x86_64/os/images/pxeboot/initrd.img',
    repo: 'https://download.rockylinux.org/pub/rocky/9/BaseOS/x86_64/os',
    suite: '9',
  },
  {
    id: 'alma-9',
    family: 'rhel',
    name: 'AlmaLinux 9',
    note: 'Anaconda kickstart · x86_64',
    environment: 'minimal-environment',
    kernel: 'https://repo.almalinux.org/almalinux/9/BaseOS/x86_64/os/images/pxeboot/vmlinuz',
    initrd: 'https://repo.almalinux.org/almalinux/9/BaseOS/x86_64/os/images/pxeboot/initrd.img',
    repo: 'https://repo.almalinux.org/almalinux/9/BaseOS/x86_64/os',
    suite: '9',
  },
  {
    id: 'fedora-44',
    family: 'rhel',
    name: 'Fedora Server 44',
    note: 'Anaconda kickstart · x86_64',
    // Fedora's Server tree defines no minimal-environment; this is its product env.
    environment: 'server-product-environment',
    kernel: 'https://mirrors.kernel.org/fedora/releases/44/Server/x86_64/os/images/pxeboot/vmlinuz',
    initrd: 'https://mirrors.kernel.org/fedora/releases/44/Server/x86_64/os/images/pxeboot/initrd.img',
    repo: 'https://mirrors.kernel.org/fedora/releases/44/Server/x86_64/os',
    suite: '44',
  },
];

const BY_ID = new Map(PROFILES.map((profile) => [profile.id, profile]));

function findProfile(id) {
  return BY_ID.get(String(id || '')) || null;
}

function list() {
  return PROFILES.map(({ id, family, name, note }) => ({ id, family, name, note }));
}

module.exports = { profiles: PROFILES, findProfile, list };
