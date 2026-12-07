;;; modules/templates/appliances/nas.scm — the NAS appliance, parameterised by medium.
;;;
;;; One system definition, several media.  What varies between a VM image, a
;;; disk image written to hardware, and a system installed by the installer is
;;; only the DEVICE NAMING (and, for the installer, the bootloader target): the
;;; package set, the services, the resolver chain and the account model must be
;;; identical, or the VM you tested is not the machine you shipped.
;;;
;;; Usage from a media entry point:
;;;
;;;   (use-modules (templates appliances nas))
;;;   (nas-operating-system #:root-device "/dev/disk/by-label/nas-root"
;;;                         #:bootloader grub-efi-bootloader
;;;                         #:boot-targets '("/boot/efi"))
;;;
;;; SPDX-License-Identifier: GPL-3.0-or-later

(define-module (templates appliances nas)
  #:use-module (gnu)
  #:use-module (gnu services)
  #:use-module (gnu services shepherd)   ; shepherd-service for the data tree
  #:use-module (gnu services networking)
  #:use-module (gnu services ssh)
  #:use-module (gnu services samba)
  #:use-module (gnu services nfs)
  #:use-module (gnu bootloader)
  #:use-module (gnu bootloader grub)
  #:use-module (gnu system file-systems)
  #:use-module (nongnu packages linux)
  #:use-module (guix gexp)
  #:use-module (gnu services base)
  #:use-module (gnu packages base)      ; coreutils: chown by name at activation
  ;; Select, do not import wholesale: (nongnu packages linux) above also exports
  ;; `linux', and a bare (gnu packages linux) makes the name ambiguous — the
  ;; module then fails to compile and every export disappears, which surfaces as
  ;; "nas-target-os: unbound variable" at the entry point.
  #:use-module ((gnu packages linux) #:select (btrfs-progs))
  #:use-module (templates services substitutes)
  #:use-module (templates services egress)
  #:use-module (templates services storage)
  #:use-module (templates services sdwan)
  ;; The packages moved into the capsa channel, one package per file.
  #:use-module (capsa packages netbird)
  #:use-module (capsa packages easytier)
  #:use-module (capsa packages glibc-getent)
  #:use-module (capsa packages quota)          ; the VFS quota tools
  #:use-module (webmin-guix services webmin)
  #:export (nas-operating-system
            nas-target-os
            %root-fs
            %nas-packages
            %nas-data-root
            %nas-base-file-systems))

(define %nas-packages
  ;; Hardware and panel support that the appliance needs on every medium.
  ;; "zerotier" comes from the nonguix channel; netbird and easytier are
  ;; packaged by this channel.
  ;;
  ;; btrfs-progs is here whatever the root filesystem is: the panel's quota
  ;; module switches to btrfs qgroups the moment it finds the `btrfs' command,
  ;; and scrub/device-stats are how a btrfs data volume is maintained.  Nothing
  ;; in this appliance creates a btrfs *array*: mdadm owns redundancy, and a
  ;; btrfs filesystem is created on whatever device is handed to it.
  (append (map specification->package
               '("mdadm" "smartmontools" "curl" "psmisc" "net-tools"
                 "zerotier" "btrfs-progs" "nfs-utils" "xfsprogs"))
          ;; quota is ours, not the channel's: Guix carries no quota package, so
          ;; the VFS half of the panel's quota module would have nothing to call.
          (list quota)
          ;; nfs-utils is here even though the NFS *service* is opt-in: the
          ;; panel's `exports' module decides whether it is installed by looking
          ;; for `rpc.nfsd' on PATH, and Guix's nfs-service-type does not add
          ;; its package to the system profile.  Without the tools the module
          ;; hides itself; with them it can read /etc/exports and apply changes
          ;; once the service is enabled.
          ;; glibc-getent: `getent' is the only way to ask the running system
          ;; what a name resolves to, and Guix keeps glibc off PATH.  One
          ;; command, not the whole package.
          (list netbird easytier glibc-getent)
          %base-packages))

;; File systems every medium shares, minus the root entry (the part that
;; differs: /dev/vda1 on a VM, a label on an installed disk).
(define %nas-base-file-systems %base-file-systems)

;; Where user data lives.  T1 keeps it a directory on the root filesystem: the
;; array is attached later by declaring a file-system here, and nothing else in
;; the appliance has to change when it is.  Applications get subtrees, never
;; copies, so SMB, NFS and any future web front end see the same bytes.
(define %nas-data-root "/srv/data")

(define %nas-user-group-id 3000)     ; family
(define %nas-guest-group-id 3001)    ; guests: read-only access where offered

;; Shares are declared once, as data, and rendered into smb.conf.  Adding a
;; share means adding a line here, not editing three files.
(define %nas-shares
  (list (list "family"                    ; name
              (string-append %nas-data-root "/shares/family")
              "0660" "2770" "yes"         ; file mask, dir mask, writable
              "@family"                   ; valid users (group)
              "Family share")
        (list "public"
              (string-append %nas-data-root "/shares/public")
              "0644" "2755" "no"
              ""
              "Read-only drop box")))

(define (nas-smb-share->string share)
  (let ((name (list-ref share 0))
        (path (list-ref share 1))
        (fmask (list-ref share 2))
        (dmask (list-ref share 3))
        (writable (list-ref share 4))
        (users (list-ref share 5))
        (comment (list-ref share 6)))
    (string-append
     "[" name "]\n"
     "   comment = " comment "\n"
     "   path = " path "\n"
     "   browseable = yes\n"
     "   read only = " (if (string=? writable "yes") "no" "yes") "\n"
     (if (string-null? users)
         "   guest ok = yes\n"
         (string-append "   valid users = " users "\n"))
     "   create mask = " fmask "\n"
     "   directory mask = " dmask "\n"
     "\n")))

(define %nas-smb-conf
  (plain-file
   "smb.conf"
   (string-append
    "[global]\n"
    ;; Standalone server, local Unix accounts as the account source: the same
    ;; accounts that log in over SSH and own files in " %nas-data-root ".
    "   server role = standalone server\n"
    "   security = user\n"
    "   map to guest = bad user\n"
    "   workgroup = WORKGROUP\n"
    "   server string = NAS\n"
    "   dns proxy = no\n"
    "   unix extensions = no\n"
    "   # Provisioned accounts come from `smbpasswd -a'; the OS account list is\n"
    "   # the single source of identity, samba passwords are derived per user.\n"
    "\n"
    "[homes]\n"
    "   comment = Home directory\n"
    "   browseable = no\n"
    "   writable = yes\n"
    "   create mask = 0640\n"
    "   directory mask = 2750\n"
    "\n"
    (apply string-append (map nas-smb-share->string %nas-shares)))))

;; The data tree itself: created at activation, every boot, idempotently.
;; USERS is the list of account names whose homes live under the data root —
;; `[homes]` serves whatever /etc/passwd says, so the accounts must point here
;; and the directories must exist before the first login.
(define (data-home-account account)
  "Return ACCOUNT with home creation turned off when its home lives on the data
volume, so that the data-tree service is the only creator."
  (let ((home (user-account-home-directory account)))
    (if (and home (string-prefix? %nas-data-root home))
        (user-account (inherit account) (create-home-directory? #f))
        account)))

(define (nas-data-tree-service users)
  (simple-service
   'nas-data-tree shepherd-root-service-type
   (list
    (shepherd-service
     (documentation "Create the data tree on the mounted data volume.")
     (provision '(nas-data-tree))
     ;; Activation is the wrong place: it runs *before* file systems are
     ;; mounted, where /srv/data is still a directory on the root filesystem.
     ;; The tree was skipped by the guard and what the panel later showed were
     ;; the homes Guix's user-homes service had created: 0700, wrong group, no
     ;; subvolumes, and no shares at all.  This runs after both.
     (requirement '(nas-data-mount user-homes))
     (one-shot? #t)
     (start #~(lambda ()
                #$(with-imported-modules '((guix build utils))
                    #~(begin
                        (use-modules (guix build utils))
         (define btrfs #$(file-append btrfs-progs "/bin/btrfs"))
         ;; The data volume decides the layout: btrfs gets subvolumes, the
         ;; others get directories.  The root filesystem is irrelevant here.
         (define btrfs? #$(string=? %data-fs "btrfs"))
         ;; On btrfs every share and every home is its own subvolume, so a qgroup
         ;; limit and a snapshot can address one of them alone.  A directory that
         ;; already exists is left as it is: converting it would mean moving its
         ;; data, and doing that silently at boot is not ours to decide.
         ;; Is a data volume actually mounted?  If not, /srv/data is a plain
         ;; directory on the root filesystem, and this activation must not
         ;; fabricate a data tree there: that would contradict "the system disk
         ;; carries the system only" and hide the degraded state from the panel.
         (define data-mounted?
           (and (file-exists? #$%nas-data-root)
                (not (= (stat:dev (stat #$%nas-data-root))
                        (stat:dev (stat "/"))))))
         (define (dir path mode owner group)
           (when data-mounted?
             (mkdir-p (dirname path))
             (if (and btrfs? (not (file-exists? path)))
                 (system* btrfs "subvolume" "create" path)
                 (mkdir-p path))
             (chmod path mode)
             ;; numeric ids: activation runs before name services are trusted
             (chown path owner group)))
         ;; group-writable, so a family member can drop a file another member
         ;; can pick up without an admin in the loop
         (dir #$(string-append %nas-data-root "/home") #o2751 0 #$%nas-user-group-id)
         (for-each (lambda (share)
                     ;; each entry is (name path writable) — index 2, not the
                     ;; index the full share record uses; getting this wrong
                     ;; aborts activation *after* /home and leaves the shares
                     ;; missing while smbd happily starts on an empty export
                     (let ((name (car share))
                           (path (cadr share))
                           (mode (if (string=? (caddr share) "yes") #o2770 #o2755)))
                       (dir path mode 0 (if (string=? name "family")
                                            #$%nas-user-group-id
                                            0))))
                   '#$(map (lambda (s) (list (list-ref s 0) (list-ref s 1) (list-ref s 4)))
                           %nas-shares))
         ;; One directory per account, owned by that account and its family
         ;; group: [homes] serves exactly these paths.  chown by *name* rather
         ;; than by uid — activation runs while /etc/passwd is being built, and
         ;; the name lookup is what libc already understands.
         (when data-mounted?
           (for-each (lambda (user)
                       (let ((path (string-append #$%nas-data-root "/home/" user)))
                         ;; Same rule as the shares: on btrfs the home is a
                         ;; subvolume, because only a subvolume can carry the
                         ;; qgroup limit that is the user's capacity.  Guarded by
                         ;; data-mounted? so a system-only install never grows
                         ;; homes on the system disk.
                         (if (and btrfs? (not (file-exists? path)))
                             (system* btrfs "subvolume" "create" path)
                             (mkdir-p path))
                         (system* #$(file-append coreutils "/bin/chown")
                                  (string-append user ":family") path)
                         (system* #$(file-append coreutils "/bin/chmod") "2750" path)))
                     '#$users))
                        #t))))
     (stop #~(const #t))))))

(define (root-device* device)
  "ROOT-DEVICE as a device specification the initrd can wait for.

A plain \"/dev/disk/by-label/NAME\" string is taken literally: the boot-time
file-system check then opens that path before udev has created the symlink and
fails with \"possibly non-existent device\".  The label *record* makes Guix wait
for the device to appear and resolve it, which is what an installed disk needs.
Device paths such as /dev/sda2 are passed through unchanged."
  (let ((prefix "/dev/disk/by-label/"))
    (if (and (string? device) (string-prefix? prefix device))
        (file-system-label (substring device (string-length prefix)))
        device)))

(define* (nas-operating-system #:key
                               (host-name "nas")
                               (root-device "/dev/disk/by-label/nas-root")
                               (root-type "ext4")
                               (root-options "")
                               (bootloader grub-efi-bootloader)
                               (boot-targets '("/boot/efi"))
                               (extra-file-systems '())
                               (extra-users '())
                               (nfs-exports '())
                               (extra-services '())
                               (substitute-urls %appliance-substitute-urls)
                               (kernel-arguments '("quiet")))
  "Return the NAS operating system bound to the devices of one medium.

ROOT-DEVICE is how the booted system finds its root; on an installed disk that
is a filesystem label (stable across controller renames), on a VM image it is
the partition device the image type actually creates.  BOOTLOADER/BOOT-TARGETS
are the medium's boot story: GRUB in BIOS mode on /dev/vda for a throwaway VM,
GRUB-EFI on the ESP for hardware.

SUBSTITUTE-URLS defaults to the public list that carries the nonguix kernel; a
site with its own cache passes its URL first so installs do not depend on
github.com release assets."
  (operating-system
    (host-name host-name)
    (timezone "Asia/Shanghai")
    (locale "en_US.utf8")

    ;; linux-libre loses drivers that matter on assorted small-form-factor and
    ;; industrial boards (wired NICs, storage controllers); the standard kernel
    ;; from nonguix is the default here.
    (kernel linux)
    (kernel-arguments kernel-arguments)

    ;; The initrd must be able to mount what the installer created.  btrfs is a
    ;; module in this kernel, so it has to be listed explicitly; raid1/raid456
    ;; are there for arrays assembled below the filesystem.
    (initrd-modules (append (cond ((string=? root-type "btrfs") '("btrfs"))
                                  ;; XFS is a module in Guix's kernel: without it
                                  ;; the initrd cannot mount an XFS root.
                                  ((string=? root-type "xfs") '("xfs"))
                                  (else '()))
                            (list "raid456" "raid1")
                            (base-initrd-modules linux)))

    (bootloader (bootloader-configuration
                  (bootloader bootloader)
                  (targets boot-targets)))

    (file-systems (append (list (file-system
                                  (mount-point "/")
                                  (device (root-device* root-device))
                                  (type root-type)
                                  (options root-options)))
                          extra-file-systems
                          %nas-base-file-systems))

    (users (append (list (user-account
                           (name "admin")
                           (group "users")
                           (supplementary-groups '("wheel" "family"))
                           (home-directory (string-append %nas-data-root "/home/admin"))
                           ;; The data-tree service owns homes on the data
                           ;; volume.  Left to itself, Guix's user-homes service
                           ;; makes a plain directory first — and a plain
                           ;; directory can never turn into the btrfs subvolume
                           ;; a per-user qgroup needs.
                           (create-home-directory? #f)
                           ;; Hash only (crypt-6), replaced during provisioning.  A
                           ;; plaintext default would land in a world-readable store
                           ;; path; provisioning must change it before exposure.
                           (password "$6$CHANGEMEsalthex$REPLACE-with-openssl-passwd-6-output")))
                   (map data-home-account extra-users)
                   %base-user-accounts))

    ;; Local accounts are the single account source: Samba derives its password
    ;; database from them, Radicale authenticates against PAM, SSH and the panel
    ;; use them directly.  Groups carry the sharing policy.
    (groups (cons* (user-group (name "family") (id %nas-user-group-id))
                   (user-group (name "guests") (id %nas-guest-group-id))
                   %base-groups))

    (packages %nas-packages)

    (services
     ;; Binaries have to come from somewhere that carries the nonguix kernel.
     ;; Without this the installer builds Linux from source on the target.
     (modify-services
       (append
        extra-services
     (list
      ;; Mount first, then build the tree inside it: the shares below point
      ;; into the data volume, and no daemon may start against a missing one.
      (nas-data-mount-service)
      (nas-data-tree-service
       (cons "admin" (map user-account-name extra-users)))

      (service samba-service-type
               (samba-configuration
                (config-file %nas-smb-conf)))

      ;; Disk health: DEVICESCAN covers every disk the machine grows, and
      ;; warnings land in syslog where the panel already shows them.
      (service smartd-service-type)

      ;; NFS only when the site names its clients: an empty export list would
      ;; start daemons that serve nobody, on ports that then need firewalling.
      (service openssh-service-type
                (openssh-configuration
                 (permit-root-login 'prohibit-password)   ; keys only
                 (password-authentication? #t)))

       ;; dhcpcd would otherwise overwrite /etc/resolv.conf with the
       ;; DHCP-supplied resolvers — exactly what this design keeps out.
       (service dhcpcd-service-type
                (dhcpcd-configuration
                 (command-arguments '("-C" "resolv.conf"))))

       (simple-service 'nas-resolv-conf etc-service-type
                       (list `("resolv.conf"
                               ,(plain-file "resolv.conf"
                                            "nameserver 127.0.0.1\noptions edns0 trust-ad\n"))))

       ;; SD-WAN transports, strongest first.  Every unit idles until
       ;; scripts/sdwan-join.sh writes /etc/sdwan/*; nothing here carries a
       ;; membership credential, so the image stays tenant-neutral.
       (service zerotier-service-type)
       (service netbird-service-type)
       (service easytier-service-type)

       (service mihomo-service-type
                (mihomo-configuration
                 (config-directory "/var/lib/mihomo")))
       (service dnsproxy-service-type)          ; fuse behind mihomo

       ;; Overlay zones and gateway MACs are site facts: they belong in the
       ;; site layer that wraps this function, never as module defaults.
       (service split-dns-service-type
                (split-dns-configuration
                 (zones '())))
       (service egress-mode-switch-service-type
                (egress-mode-switch-configuration
                 (trusted-gateway-macs '())))
       (service geo-update-service-type)        ; 24 h, size-guarded

       (service webmin-service-type
                (webmin-configuration
                 ;; Hash is set at provisioning; TLS is expected to be
                 ;; terminated by a reverse proxy in front of Webmin.
                 (password-crypt "$6$CHANGEMEsalthex$REPLACE-with-openssl-passwd-6-output"))))
       ;; NFS is opt-in: exports are site facts (who may mount what), so the
       ;; template ships the wiring and the site supplies the list.
       (if (null? nfs-exports)
           '()
           (list (service nfs-service-type
                          (nfs-configuration (exports nfs-exports)))))
       %base-services)
       (guix-service-type config =>
         (guix-configuration
          (inherit config)
          (substitute-urls substitute-urls)
          (authorized-keys (authorised-substitute-keys))))))))

;; Filesystem the root partition is created with, chosen at build time.
;;
;; ext4 by default; btrfs on request.  The installer creates the same one from
;; the same setting, so a medium can never format a layout its target does not
;; expect.
;;
;; btrfs is used as a plain filesystem on whatever device it is given: one
;; subvolume, no RAID profile.  Redundancy is mdadm's job — build the array,
;; then put the filesystem on the resulting device — which keeps btrfs away
;; from parity RAID, where it is still the weaker choice.
(define %root-fs
  (let ((v (getenv "GUIX_TEMPLATES_ROOT_FS")))
    (cond ((not v) "ext4")
          ((member v '("ext4" "btrfs" "xfs")) v)
          (else (error "GUIX_TEMPLATES_ROOT_FS must be ext4, btrfs or xfs, got" v)))))

;; The root filesystem carries the system and nothing else, so it needs no quota
;; options at all.  This is not tidiness: quotas are kernel modules in a typical
;; build, the initrd does not carry them, and mounting root with usrquota fails
;; before any userland exists ("EXT4-fs: mount failed", straight to an initrd
;; REPL).  Keeping quota options off the root removes that whole class of boot
;; failure, and puts limits where the data actually is.
(define (nas-default-root-options fs)
  (cond ((string=? fs "btrfs") "subvol=@,compress=zstd")
        (else "")))

;; Filesystem of the data volume — a separate choice from the root's, because the
;; data volume has its own life: it may be an array's virtual disk, it may be
;; moved to another machine, grown, converted, or re-attached after a reinstall.
(define %data-fs
  (let ((v (getenv "GUIX_TEMPLATES_DATA_FS")))
    (cond ((not v) "btrfs")
          ((member v '("btrfs" "ext4" "xfs")) v)
          (else (error "GUIX_TEMPLATES_DATA_FS must be btrfs, ext4 or xfs, got" v)))))

;; Quotas are per user, so ext4 and XFS need only usrquota: the panel then has a
;; per-account handle.  btrfs has no quota mount option — each account's home is
;; its own subvolume, and a qgroup limit is what constrains it.
(define (nas-data-options fs)
  (cond ((string=? fs "btrfs")
         ;; Only options btrfs itself parses.  `noatime' is a VFS flag and
         ;; belongs in mount flags, not in the filesystem's data string: btrfs
         ;; rejects the whole mount with "Unknown parameter 'noatime'".
         "compress=zstd")
        ((string=? fs "xfs") "usrquota")
        (else "usrquota")))

;; The data volume is mounted by a service, not declared in `file-systems'.
;; A declaration cannot express the degraded state: `guix system init' insists
;; that a labelled device already exist at install time, so installing the
;; system alone — the supported single-disk case — would refuse to finish with
;; "file system with label 'nas-data' not found".  This resolves LABEL=nas-data
;; when the machine boots: mount it if it is there, say so if it is not, and
;; never block the boot either way.
(define (nas-data-mount-service)
  (simple-service
   'nas-data-mount shepherd-root-service-type
   (list (shepherd-service
        (documentation "Mount the NAS data volume when a nas-data device exists.")
        (provision '(nas-data-mount))
        (requirement '(file-systems))
        (one-shot? #t)
        ;; A gexp built at the meta level: `with-imported-modules' is called,
        ;; not unquoted — there is no enclosing gexp here to write #$ inside.
        (start (with-imported-modules '((guix build utils))
                 #~(lambda ()
                     (use-modules (guix build utils))
                     (mkdir-p #$%nas-data-root)
                     (let ((code (system* "mount" "-t" #$%data-fs
                                          "-o" #$(nas-data-options %data-fs)
                                          "LABEL=nas-data"
                                          #$%nas-data-root)))
                       (unless (zero? code)
                         (format #t "nas: no data volume (LABEL=nas-data); the NAS features stay degraded~%"))
                       #t))))
        (stop #~(lambda ()
                  (system* "umount" #$%nas-data-root)
                  #t))))))

(define* (nas-target-os #:key (host-name "nas")
                        (extra-users '())
                        (nfs-exports '()))
  "Return the system that is installed onto a disk.

Devices are named by filesystem label, not by kernel name: an installed machine
must survive controller renaming (/dev/sda becomes /dev/sdb when a stick is
plugged in), and the labels are the ones the installer creates.

EXTRA-USERS and NFS-EXPORTS are forwarded so a site can describe its accounts
and its clients here, in the one file it is meant to edit, instead of reaching
into the appliance module."
  (nas-operating-system
   #:host-name host-name
   #:root-device "/dev/disk/by-label/nas-root"
   #:root-type %root-fs
   ;; Only btrfs needs mount options to reach its layout: the installer makes a
   ;; single subvolume named @, so the booted system must be told to use it.
   ;; btrfs-specific options only.  The initrd hands this string to mount(2)
   ;; as the filesystem's data argument, and btrfs rejects anything it does not
   ;; parse itself: "noatime" there fails with "btrfs: Unknown parameter" and
   ;; the boot stops in an initrd REPL.  VFS-level flags belong in the mount
   ;; flags, not in this string.
   #:root-options (nas-default-root-options %root-fs)
   #:bootloader grub-efi-bootloader
   #:boot-targets '("/boot/efi")
   #:extra-file-systems
   (list (file-system
           (mount-point "/boot/efi")
           (device "/dev/disk/by-label/nas-esp")
           (type "vfat")))
   #:kernel-arguments '("quiet" "console=ttyS0")
   #:extra-users extra-users
   #:nfs-exports nfs-exports))
