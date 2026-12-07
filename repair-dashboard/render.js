'use strict';

const crypto = require('node:crypto');

const URL_PATTERN = /^https?:\/\/[^\s'"<>]+$/;

function cleanUrl(value) {
  if (typeof value !== 'string') return '';
  const trimmed = value.trim();
  return URL_PATTERN.test(trimmed) ? trimmed : '';
}

/**
 * Effective install media. Admin overrides win over the catalog, so an
 * air-gapped site can point these at a local mirror.
 */
function media(profile, config) {
  const override = (config.overrides && config.overrides[profile.id]) || {};
  return {
    kernel: cleanUrl(override.kernel) || profile.kernel,
    initrd: cleanUrl(override.initrd) || profile.initrd,
    iso: cleanUrl(override.iso) || profile.iso || '',
    repo: cleanUrl(override.repo) || profile.repo || '',
    apt: cleanUrl(override.mirror) || profile.aptMirror || '',
  };
}

/**
 * Deterministic, readable hostname per machine: the last two IPv4 octets, else the
 * tail of the address. The installer never sees the MAC (nothing here speaks DHCP).
 */
function hostnameFor(config, client) {
  const prefix = (config.hostnamePrefix || 'repair').toLowerCase().replace(/[^a-z0-9-]/g, '').slice(0, 31) || 'repair';
  const ip = String((client && client.ip) || '').replace(/^::ffff:/, '');
  const octets = ip.split('.');
  let suffix = '';
  if (octets.length === 4 && octets.every((part) => /^\d{1,3}$/.test(part))) {
    suffix = `${Number(octets[2])}-${Number(octets[3])}`;
  } else if (ip) {
    suffix = ip.replace(/[^a-zA-Z0-9]/g, '').slice(-4).toLowerCase();
  }
  if (!suffix) suffix = crypto.randomBytes(2).toString('hex');
  const hostname = `${prefix}-${suffix}`.toLowerCase().replace(/[^a-z0-9-]/g, '').slice(0, 63);
  return hostname || 'repair-0000';
}

function fallbacks() {
  return [
    '',
    ':no_network',
    'echo network repair: no DHCP lease, booting the local disk',
    'sanboot --no-describe --drive 0x80 || exit 0',
    '',
    ':no_media',
    'echo network repair: could not fetch the install media, booting the local disk',
    'imgfree',
    'sanboot --no-describe --drive 0x80 || exit 0',
    '',
  ];
}

function bootScript(profile, config, baseUrl, hostname) {
  const m = media(profile, config);
  const extraArgs = String(config.extraKernelArgs || '').trim();
  const extra = extraArgs ? ` ${extraArgs}` : '';
  const answerBase = `${baseUrl}/answers/${profile.id}`;
  const head = [
    '#!ipxe',
    '',
    `# network repair · ${profile.name}`,
    '# automatic: no menus and no prompts, install the selected OS and reboot into it',
    '',
    'isset ${ip} || dhcp || goto no_network',
    'imgfree',
  ];

  let body;
  if (profile.family === 'ubuntu') {
    const iso = m.iso ? ` url=${m.iso}` : '';
    body = [
      `kernel ${m.kernel} root=/dev/ram0 ramdisk_size=3500000 cloud-config-url=/dev/null ip=dhcp${iso} autoinstall ds=nocloud-net;s=${answerBase}/${extra} || goto no_media`,
      `initrd ${m.initrd} || goto no_media`,
      'boot',
    ];
  } else if (profile.family === 'debian') {
    body = [
      `kernel ${m.kernel} auto=true priority=critical preseed/url=${answerBase}/preseed.cfg interface=auto netcfg/dhcp_timeout=60 mirror/suite=${profile.suite}${extra} || goto no_media`,
      `initrd ${m.initrd} || goto no_media`,
      'boot',
    ];
  } else {
    body = [
      `kernel ${m.kernel} inst.repo=${m.repo} inst.ks=${answerBase}/ks.cfg inst.text inst.noninteractive ip=dhcp${extra} || goto no_media`,
      `initrd ${m.initrd} || goto no_media`,
      'boot',
    ];
  }

  return [...head, ...body, ...fallbacks()].join('\n');
}

function idleScript(reason) {
  return [
    '#!ipxe',
    '',
    '# network repair: nothing is armed right now',
    `echo network repair: ${String(reason || 'not armed').replace(/[^\x20-\x7e]/g, '')}`,
    'echo booting the local disk',
    'sanboot --no-describe --drive 0x80 || exit 0',
    '',
  ].join('\n');
}

function shellSingle(value) {
  return String(value).replace(/'/g, `'"'"'`);
}

function ubuntuUserData(profile, config, hostname) {
  const m = media(profile, config);
  const keys = config.sshKeys.map((key) => `      - "${String(key).replace(/"/g, '')}"`);
  const apt = m.apt
    ? [
        '  apt:',
        '    geoip: false',
        '    primary:',
        `      - uri: "${m.apt}"`,
      ]
    : [];
  return [
    '#cloud-config',
    `# network repair · ${profile.name}`,
    'autoinstall:',
    '  version: 1',
    `  locale: "${config.locale}"`,
    '  keyboard:',
    '    layout: us',
    `  timezone: "${config.timezone}"`,
    '  identity:',
    `    hostname: ${hostname}`,
    `    username: ${config.adminUser}`,
    '    password: "!"',
    '  ssh:',
    '    install-server: true',
    '    allow-pw: false',
    '    authorized-keys:',
    ...keys,
    '  storage:',
    '    layout:',
    `      name: ${config.layout}`,
    '      match:',
    '        size: largest',
    '      wipe: superblock-recursive',
    '  shutdown: reboot',
    ...apt,
    '',
  ].join('\n');
}

function ubuntuMetaData(hostname) {
  return [`instance-id: ${hostname}`, `local-hostname: ${hostname}`, ''].join('\n');
}

function debianPreseed(profile, config, hostname) {
  const m = media(profile, config);
  let mirrorHost = 'deb.debian.org';
  let mirrorDirectory = '/debian';
  try {
    const parsed = new URL(m.apt);
    mirrorHost = parsed.host;
    mirrorDirectory = parsed.pathname.replace(/\/+$/, '') || '/debian';
  } catch (_) {
    /* keep the defaults above */
  }
  const keyList = config.sshKeys.map((key) => `'${shellSingle(key)}'`).join(' ');
  const user = config.adminUser;
  const lateCommand = [
    // A preseed/url is fetched after netcfg has already run, so netcfg/* values in
    // this file are never read; name the installed machine here instead.
    `printf '%s\\n' '${hostname}' > /target/etc/hostname`,
    `sed -i 's/^127\\.0\\.1\\.1.*/127.0.1.1 ${hostname}/' /target/etc/hosts`,
    `mkdir -p /target/home/${user}/.ssh`,
    `printf '%s\\n' ${keyList} >> /target/home/${user}/.ssh/authorized_keys`,
    `in-target chown -R ${user}:${user} /home/${user}/.ssh`,
    `in-target chmod 700 /home/${user}/.ssh`,
    `in-target chmod 600 /home/${user}/.ssh/authorized_keys`,
    `in-target sh -c 'echo "${user} ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/90-repair; chmod 440 /etc/sudoers.d/90-repair'`,
  ].join('; ');

  return [
    `#### network repair · ${profile.name}`,
    `d-i debian-installer/locale string ${config.locale}`,
    'd-i debian-installer/language string en',
    'd-i debian-installer/country string US',
    'd-i keyboard-configuration/xkb-keymap select us',
    'd-i hw-detect/load_firmware boolean true',
    'd-i mirror/country string manual',
    'd-i mirror/protocol string http',
    `d-i mirror/http/hostname string ${mirrorHost}`,
    `d-i mirror/http/directory string ${mirrorDirectory}`,
    'd-i mirror/http/proxy string',
    `d-i mirror/suite string ${profile.suite}`,
    `d-i mirror/udeb/suite string ${profile.suite}`,
    'd-i clock-setup/utc boolean true',
    `d-i time/zone string ${config.timezone}`,
    'd-i clock-setup/ntp boolean true',
    // partman stops and asks which disk to use as soon as the machine has more
    // than one, and a repair run has nobody to answer that. Preselect the first
    // disk the kernel exposes, read straight from /sys: `list-devices disk`
    // exists to print a list for a human, and here the answer has to be one
    // predictable device name.
    'd-i partman/early_command string debconf-set partman-auto/disk "$(for d in /sys/block/vd* /sys/block/sd* /sys/block/nvme*n*; do [ -e "$d/device" ] || continue; echo /dev/${d##*/}; break; done)"',
    `d-i partman-auto/method string ${config.layout === 'lvm' ? 'lvm' : 'regular'}`,
    'd-i partman-lvm/device_remove_lvm boolean true',
    'd-i partman-md/device_remove_md boolean true',
    'd-i partman-lvm/confirm boolean true',
    'd-i partman-lvm/confirm_nooverwrite boolean true',
    'd-i partman-auto/choose_recipe select atomic',
    'd-i partman/confirm_write_new_label boolean true',
    'd-i partman/choose_partition select finish',
    'd-i partman/confirm boolean true',
    'd-i partman/confirm_nooverwrite boolean true',
    'd-i partman-partitioning/confirm_write_new_label boolean true',
    'd-i passwd/root-login boolean false',
    'd-i passwd/user-fullname string repair',
    `d-i passwd/username string ${user}`,
    'd-i passwd/user-password-crypted password *',
    'd-i passwd/user-uid string 1000',
    'd-i user-setup/allow-password-weak boolean true',
    'd-i user-setup/encrypt-home boolean false',
    // Without this the installer picks the desktop task and spends gigabytes on a
    // GUI login that a headless repair machine never uses.
    'tasksel tasksel/first multiselect standard, ssh-server',
    'd-i pkgsel/include string openssh-server sudo ca-certificates',
    'd-i pkgsel/update-policy select none',
    'd-i pkgsel/upgrade select none',
    'popularity-contest popularity-contest/participate boolean false',
    'd-i grub-installer/only_debian boolean true',
    'd-i grub-installer/with_other_os boolean false',
    'd-i grub-installer/bootdev string default',
    'd-i finish-install/reboot_in_progress note',
    `d-i preseed/late_command string ${lateCommand}`,
    '',
  ].join('\n');
}

function kickstart(profile, config, hostname) {
  const user = config.adminUser;
  const storage = config.layout === 'lvm' ? 'lvm' : 'plain';
  const environment = profile.environment || 'minimal-environment';
  // Anaconda does not carry the installer's console= into the installed system
  // the way debian-installer does, so a machine installed on a serial console
  // would come back with no console at all. Pass the operator's own console
  // arguments through to the bootloader.
  const consoles = String(config.extraKernelArgs || '')
    .split(/\s+/)
    .filter((arg) => /^console=[A-Za-z0-9,:]+$/.test(arg));
  return [
    '#version=RHEL9',
    `# network repair · ${profile.name}`,
    'text',
    'lang en_US.UTF-8',
    'keyboard us',
    `timezone ${config.timezone} --utc`,
    `network --bootproto=dhcp --device=link --activate --hostname=${hostname}`,
    'rootpw --lock',
    `user --name=${user} --groups=wheel --shell=/bin/bash --uid=1000`,
    ...(consoles.length ? [`bootloader --append="${consoles.join(' ')}"`] : []),
    'zerombr',
    'clearpart --all --initlabel --disklabel=gpt',
    `autopart --type=${storage}`,
    'firstboot --disabled',
    'reboot --eject',
    'firewall --enabled --service=ssh',
    'services --enabled=sshd',
    'selinux --enforcing',
    '',
    '%packages',
    `@^${environment}`,
    'openssh-server',
    'sudo',
    '%end',
    '',
    '%post --erroronfail',
    `install -d -m 0700 -o 1000 -g 1000 /home/${user}/.ssh`,
    `cat >> /home/${user}/.ssh/authorized_keys <<'REPAIR_SSH_KEYS'`,
    ...config.sshKeys,
    'REPAIR_SSH_KEYS',
    `chown -R 1000:1000 /home/${user}/.ssh`,
    `chmod 600 /home/${user}/.ssh/authorized_keys`,
    `echo '${user} ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/90-repair`,
    'chmod 440 /etc/sudoers.d/90-repair',
    '%end',
    '',
  ].join('\n');
}

function answerFiles(profile, config, hostname) {
  if (profile.family === 'ubuntu') {
    return [
      { name: 'user-data', type: 'text/yaml; charset=utf-8', body: ubuntuUserData(profile, config, hostname) },
      { name: 'meta-data', type: 'text/yaml; charset=utf-8', body: ubuntuMetaData(hostname) },
    ];
  }
  if (profile.family === 'debian') {
    return [{ name: 'preseed.cfg', type: 'text/plain; charset=utf-8', body: debianPreseed(profile, config, hostname) }];
  }
  return [{ name: 'ks.cfg', type: 'text/plain; charset=utf-8', body: kickstart(profile, config, hostname) }];
}

module.exports = {
  bootScript,
  idleScript,
  answerFiles,
  hostnameFor,
};
