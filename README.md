# guix-image-templates

<div align="center">

[![License](https://badgen.net/github/license/Zhen-LinHuo/guix-image-templates)](LICENSE)
[![GitHub stars](https://badgen.net/github/stars/Zhen-LinHuo/guix-image-templates)](https://github.com/Zhen-LinHuo/guix-image-templates)
[![Last commit](https://badgen.net/github/last-commit/Zhen-LinHuo/guix-image-templates)](https://github.com/Zhen-LinHuo/guix-image-templates)
[![Star history](https://api.star-history.com/svg?repos=Zhen-LinHuo/guix-image-templates&type=Date)](https://star-history.com/#Zhen-LinHuo/guix-image-templates&Date)

</div>

Declarative [Guix System](https://guix.gnu.org) image templates for different
specific types of machines, e.g. NAS and software routers.

Templates for appliances that are usually configured by hand: a NAS with a web
panel, and a software router with an overlay network and a policy-routed egress
plane.  Clone it, fill in the handful of values that are yours, build an image.

This repository is self-contained.  It has no dependency on any private
repository, internal host name or cache, and it ships no credentials — if a file
here needs a value that is specific to one deployment, that value is a
placeholder.

## Intended use

This is infrastructure configuration: it wires publicly available daemons
(`mihomo`, `dnsproxy`, `netbird`, `easytier`, `zerotier`) into a declarative
system.  It ships no service, no upstream nodes and no credentials — a built
image does nothing until an operator provisions a profile on it.

Whoever deploys it is responsible for how it is used and for complying with the
laws, contracts and network policies that apply to them.  The authors provide no
connectivity service and accept no liability for misuse or for any loss arising
from the use of this software, which is offered as-is without warranty, as set
out in the licence below.

## Repository layout

Two axes, because "which appliance" and "which medium" are separate decisions:

- `modules/templates/` — the channel: packages, services, and the appliance
  constructors.
- `modules/templates/appliances/nas.scm` — the NAS appliance itself,
  parameterised by medium (root device, bootloader, boot targets).
- `appliances/nas/target.scm` — the system that ends up on the disk: filesystem
  labels, ESP, GRUB EFI.
- `appliances/router/` — where the router appliance goes; empty on purpose.
- `media/installer-iso.scm` — **the deliverable**: an installation ISO that
  installs unattended when the kernel command line names a disk.
- `media/disk-qcow2.scm` — development medium: a throwaway VM of the same
  appliance, for testing before hardware exists.
- `media/disk-raw.scm` — a disk image for testing, not a deliverable: written
  directly, useful when you want the appliance on a disk without running the
  installer.
- `installer/` — what the ISO runs: partition, format, `guix system init`,
  bootloader.

Every medium builds the same appliance from the same constructor, so the system
you tested in a VM is the system the installer writes to hardware.

## What you get

| Piece | Module | What it does |
|:--|:--|:--|
| Routing core | `(templates packages proxy)` | `mihomo` and `dnsproxy` from pinned upstream releases, plus geodata |
| Overlay clients | `(templates packages sdwan)` | `netbird`, `easytier` (static releases); `zerotier` comes from nonguix |
| Egress plane | `(templates services egress)` | dnsmasq → mihomo → dnsproxy resolver chain, mode switch and geodata timers |
| Overlay services | `(templates services sdwan)` | shepherd units for the three overlay clients, idle until provisioned |
| Appliance | `(templates appliances nas)` | the whole NAS system, bound to one medium's devices |

Guix System has no systemd-resolved, so the DNS plane is spelled out with
shepherd services instead of per-link resolvers; no systemd unit files are
translated at runtime.

## Build a medium

Prerequisites: GNU Guix (with the `nonguix` channel for `zerotier` and the
standard kernel) and network access for the geodata fetch.

```sh
git clone <this-repo> guix-image-templates
cd guix-image-templates

# GeoSite/GeoIP are build inputs and are not committed
scripts/fetch-geodata.sh
```

> **geodata is resolved against your CWD, and its absence breaks
> `proxy.scm` halfway through — silently.** `%geodata-directory` is
> `(or (getenv "GUIX_TEMPLATES_GEODATA") "geodata")`, a *relative* path, so
> `guix build -L /path/to/modules mihomo` from anywhere other than the repo
> root fails to find it. What makes this nasty is where it fails:
> `mihomo-geodata` calls `geodata-path` at module-load time and it sits in
> the middle of `proxy.scm`, so every definition **after** it — `mihomo-geoip`,
> `metacubexd`, `metacubexd-launcher` — vanishes from the module. Measured:
> `mihomo` and `dnsproxy` (defined earlier) still resolve, everything later
> reports `unknown package`, and the only warning names a *different* module
> (`templates appliances nas`, the first importer to trip over it).
>
> Two fixes, pick per invocation: `cd` to the repo root (what
> `scripts/fetch-geodata.sh` assumes), or point `GUIX_TEMPLATES_GEODATA` at
> the directory holding `geosite.dat` — which is also how a build host keeps
> its copy somewhere other than the checkout.

```sh
# the deliverable: an installation ISO
guix system image -t iso9660 -L modules media/installer-iso.scm

# development: the same appliance as a VM
guix system image -t qcow2 -L modules media/disk-qcow2.scm

# a disk image for testing (not a deliverable)
guix system image -t efi-raw --image-size=8G -L modules media/disk-raw.scm
```

`-L modules` is what makes `(templates …)` importable without adding this
repository as a channel; to use it as a channel instead, add it to
`~/.config/guix/channels.scm` and `guix pull`.

### Installing

Boot the ISO and either let it install itself:

```
install.disk=/dev/sda          # kernel command line; add install.erase=1 to wipe
```

or run it by hand from the installer console:

```sh
bash /etc/install/install.sh /dev/sda
```

The installer refuses a disk that already holds partitions unless `--erase` (or
`install.erase=1`) says so, and it refuses the disk it booted from: a USB stick
is usually enumerated before the internal disk, so the medium is often
`/dev/sda`, and "install to sda" would erase the installer itself.

An unattended install ends by powering the machine off, after printing what the
operator has to do next: pull the medium, fit the storage disks, switch the
machine back on. Powering off rather than rebooting is deliberate — a machine
that reboots with the medium still attached boots the installer again, and the
second run would wipe the disk it just wrote. A *failed* install leaves the live
system up, shell and logs included, so the failure can be read at the rack.

The judgement is deliberately narrow — *is this the disk carrying the running
system?* — and not "is it removable".  Booting the system from an onboard USB
DOM while the SATA/SAS bays hold the data disks is a legitimate NAS layout, so
USB targets are allowed; what is refused is the medium itself, identified by the
parent of the device that carries the live root.  It creates a 512 MiB ESP
(`nas-esp`) and a root filesystem labelled `nas-root`, then runs
`guix system init` from the config and modules baked into the medium.

### Two volumes: system and data

The appliance keeps the system and the user data apart, because they have
different lifetimes: the data volume may be an array's virtual disk, it may be
moved, grown, converted to another filesystem, or re-attached after a system
reinstall.

| | system volume (`nas-root`) | data volume (`nas-data`) |
|:--|:--|:--|
| carries | `/`, `/boot/efi`, `/gnu/store`, `/etc`, empty `/home` | `/srv/data/{home,shares}` |
| quotas | none | per user (see below) |
| formatted | every install | **only when blank, or with `erase-data=1`** |
| filesystem | `GUIX_TEMPLATES_ROOT_FS` (ext4 default, btrfs, xfs) | `GUIX_TEMPLATES_DATA_FS` (btrfs default, ext4, xfs) |

```sh
GUIX_TEMPLATES_ROOT_FS=ext4 GUIX_TEMPLATES_DATA_FS=btrfs \
  guix system image -t iso9660 -L modules media/installer-iso.scm
```

The installer takes the system disk as its argument and the data volume from the
kernel command line:

```
install.disk=/dev/sda  install.erase=1          # system disk, wiped
install.data=/dev/sdb                            # data volume, kept as it is
install.data=/dev/sdb  install.erase-data=1      # data volume, reformatted
```

The data volume is mounted by a service that resolves `LABEL=nas-data` when the
machine boots, not by an entry in `/etc/fstab`: a declared file system would
have to exist at install time (`guix system init` checks every labelled device
before it writes anything), and that would make the single-disk install below
impossible — while a disk added later, after the system was installed, would not
be in the installed configuration at all.

With no `install.data=`, the system is installed alone and says so: the mount
service logs that there is no data volume, the data tree is not created on the
system disk, and the NAS features stay degraded until a disk labelled `nas-data`
is attached.  A `nas-data` disk that already carries a filesystem is **never**
formatted implicitly — that is what makes reinstalling the system safe.

A single-disk install is honest about what it lacks: the mount service logs
that no data volume was found, `/srv/data` stays an empty directory on the system
disk, and `admin`'s home — which lives on the data volume by design — does not
exist yet, so an interactive login prints one `Could not chdir to home directory`
warning.  The panel, SSH and the system services still work; the NAS features
arrive with the data disk.

Per-user quotas are what the panel manages, and the mechanism follows the data
volume's filesystem:

| data volume | per-user limit | tools |
|:--|:--|:--|
| btrfs | each home is a subvolume; a qgroup limit caps it | `btrfs` (qgroups; enable them once with `btrfs quota enable`) |
| ext4 | `usrquota` at mount, `setquota -u` | `quota` package (built here, absent from Guix) |
| xfs | `usrquota` at mount, `setquota -u` | `xfsprogs` |

A limit means slightly different things per filesystem, and the panel shows the
number the filesystem itself uses: btrfs qgroups count **referenced bytes after
compression**, so a compressible 1.2 GiB of zeros occupies about 32 MiB of a
1 GiB limit, while ext4 and XFS count blocks allocated on disk.  Quotas are set
per user, and quota enforcement needs no cooperation from the applications.

Quotas never touch the system volume: a quota module missing from the initrd
would otherwise make the root mount fail before any userland exists.

**btrfs is a filesystem here, not an array.**  Parity RAID (5/6) is still the
weaker option in btrfs, so redundancy stays with mdadm: build the array, then
put the filesystem on the device it presents.  The medium creates no btrfs RAID
profile, and `btrfs-progs` ships in the appliance either way — the panel's quota
module switches to btrfs qgroups when it finds the command, and scrub is how a
btrfs volume is maintained.

**btrfs is a filesystem here, not an array.**  Parity RAID (5/6) is still the
weaker option in btrfs, so redundancy stays with mdadm: build the array, then
put the filesystem on the device it presents.  The medium creates no btrfs RAID
profile, and `btrfs-progs` ships in the appliance either way — the panel's quota
module switches to btrfs qgroups when it finds the command, and scrub is how a
btrfs volume is maintained.

Values that are yours to fill, in the two files that own them:

1. `host-name`, `timezone`, `locale` — `modules/templates/appliances/nas.scm`.
2. The admin password hash (both the account and the Webmin `password-crypt`):

   ```sh
   openssl passwd -6 -salt "$(head -c8 /dev/urandom | od -An -tx1 | tr -d ' \n')" -stdin
   ```

   Hex-only salt: a `$` inside it breaks the `$6$salt$hash` layout and the hash
   can never match.
3. Overlay zones and the trusted-gateway MAC whitelist — pass them from your own
   site entry (`appliances/<name>/site.scm`, git-ignored), which wraps the
   constructor; never from the shared module.
4. Disk layout — `appliances/nas/target.scm` (labels) and `installer/install.sh`
   (partition sizes), if your hardware needs something other than 512 MiB ESP
   plus one root partition.

## Offline first install

The ISO is built to complete an install **without any network access**, which is
the situation on a fresh NAS: SD-WAN membership, proxy settings and mirrors are
all things you configure *after* the system exists.

Two properties make that work, and both must hold together:

- the target's store closure is baked into the medium (`GUIX_TEMPLATES_BAKE_TARGET=1`),
  so `guix system init` copies rather than downloads; the installer says
  `install: using the closure baked into this medium` when it reuses it, and
  `the baked closure will not be reused` when the request differs from the bake —
  the latter means the medium was built differently from the target it installs;
- the medium and `guix system init` both run with `--no-grafts`, and
  `GUIX_BUILD_OPTIONS=--no-grafts` is exported so that nested evaluation
  (`boot.cfg`, activation scripts) inherits it.  Deriving a grafted system needs
  the *ungrafted* packages built first, and their build outputs are in no runtime
  closure: offline, that derivation never materialises and the install starts
  compiling `coreutils` from source.

**The price is stated plainly rather than hidden:** the installed system carries
un-grafted packages until its first `guix system reconfigure` with network
access. Grafts are security patches applied to dependents; re-running reconfigure
on the target, once it has network, brings them in. Do this as part of bringing
the machine up, not "eventually".

Building the medium needs network (substitute servers, plus any source tarball
that no binary substitute covers). Binary releases the appliance depends on —
mihomo, dnsproxy, netbird, EasyTier — are vendored under
`modules/templates/assets/<tool>/` with a `PROVENANCE` file each, so a build
never depends on github.com being reachable. That is ~85 MB in the repository;
it buys a clone that builds without reaching any release page, which is the
failure mode this project kept hitting.

## Secure Boot

**Not supported. Disable Secure Boot in the firmware before installing.** This
is a statement about the artefacts, not a matter of configuration:

- the medium's EFI loader (`/EFI/BOOT/BOOTX64.EFI` on the ISO's El Torito image)
  carries **no signature** — firmware with Secure Boot on refuses to run it;
- the ESP binary the installer writes is produced locally by `grub-install` and
  is unsigned too;
- the kernel (`bzImage`) is unsigned, and Guix has no `shim` package, so there is
  no Microsoft-signed intermediate to chain to.

Check any artefact yourself with `sbverify --list <file>` from `sbsigntools`;
"No signature table present" is the expected output today.

### If you need a verified boot chain

The path is **your own keys**, not a vendor's: enrol a PK/KEK/db of your own
(`efitools`), then sign the bootloader and the kernel (`sbsigntools`), and re-sign
after every system rebuild — `grub-install` and the kernel are regenerated, so a
signature from last month proves nothing about this month's binary.

This repository describes that procedure and nothing more: **it ships no keys,
no certificates and no signing service**, because a signing key is site material,
not template material. Where the keys live, how they are protected, and what
signs what is documented in the site layer that consumes this repository, not
here.

## Bringing the machine down

Guix System has no `poweroff`: shepherd ships `halt`, `reboot` and `shutdown` in
`/run/current-system/profile/sbin`, and `halt` is what powers the box off. Use

```sh
sudo halt        # power off
sudo reboot      # restart
```

rather than `poweroff`, which simply does not exist on this system (and whose
absence looks like a missing package when it is only a different name.

## Accounts, storage and shares

One identity source: local accounts.  Samba derives its password database from
them, SSH and the panel authenticate against them, and a future web application
must do the same rather than grow a second user table.

- Group `family` (gid 3000) carries write access to shared storage; `guests`
  (gid 3001) is there for read-only access where a site offers it.
- `admin` is in `wheel` and `family`, and its home is `/srv/data/home/admin`.
  Additional accounts are passed as `#:extra-users`, each carrying
  `(home-directory "/srv/data/home/<name>")` — `[homes]` serves exactly what
  `/etc/passwd` says, so an account pointed at `/home` would silently escape the
  data tree.
- `/srv/data` is the single storage tree: `home/` (one directory per account,
  `owner:family`, 2750), `shares/family` (2770 — group-writable with setgid, so
  new files stay in the group) and `shares/public` (2755, read-only to guests).
  An activation service creates it on every boot, idempotently: nothing has to be
  restored from an image, and adding a disk later does not disturb it.
- Shares are data, not prose: `%nas-shares` renders `smb.conf`.  Adding a share
  means adding an entry, not editing a second file that must agree.
- Samba passwords cannot be declarative — a plaintext password must never reach
  a store path — so `scripts/provision-samba-users.sh` reads `user:password`
  lines from stdin and writes them with `smbpasswd -s -a`.  Idempotent.
- NFS stays off until a site names its clients: pass `#:nfs-exports` with
  `("path" "client(options)")` entries and the service is added.  With an empty
  list no NFS daemon starts and no port opens.

The array, when it arrives, is one more `file-system` entry: the tree above stays
where it is and the shares keep working.

## Provisioning at install time, not at build time

Nothing that identifies a tenant is baked into the image:

- `scripts/provision-mihomo.sh` merges a validated DNS/geodata fragment into the node config you bring, writes it `0600`, tests it with `mihomo -t` before replacing anything, and keeps a timestamped backup.  Subscription links are credentials; they never enter a layer.
- `scripts/sdwan-join.sh` writes overlay membership (`/etc/sdwan/*`, `0600`) and restarts the unit.  A fresh image reports `netbird status: NeedsLogin` and `zerotier-cli info` without a network — that is the expected, unprovisioned state, not a failure.
- `scripts/fetch-geodata.sh` and `scripts/guix-egress-check.sh` are operator tools: refresh geodata, and measure which mirrors are reachable through which path.  Every site-specific value they need is an environment variable.

## What is deliberately absent

- No internal host names, overlay addresses or substitute-cache URLs.
- No subscription link, setup key, network id or password hash.
- No gateway MAC addresses: the egress mode switch takes a whitelist of gateways
  you own, and that whitelist is empty here — it is a site fact, not a template
  default.
- No hardware pinning for one machine: `appliances/*/target.scm` is a starting
  point, not a machine inventory.

`git grep -nE 'internal|10\.[0-9]+\.|192\.168\.|([0-9a-f]{2}:){5}'` should stay
short and boring; if it grows, something site-specific has leaked in.

## Licence

GPL-3.0-or-later for everything in this repository.
