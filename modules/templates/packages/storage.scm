;;; templates/packages/storage.scm — quota tools, which Guix does not carry.
;;;
;;; SPDX-License-Identifier: GPL-3.0-or-later
;;;
;;; Why this package exists: Webmin's quota module drives VFS quotas through
;;; `repquota', `setquota', `edquota', `quotaon' and `quotacheck'.  None of
;;; those are in Guix (checked: `guix package -A '^quota'` is empty), so on an
;;; ext4 or XFS data volume the module has nothing to call.  Its btrfs path
;;; needs no such tools — it talks to btrfs-progs directly — which is why this
;;; package is only the VFS half of the story.
;;;
;;; Built from a vendored tarball: the medium must be able to build without a
;;; network, and a SourceForge URL is not something to depend on at install
;;; time.  PROVENANCE records where the bytes came from.
;;;
;;; ext2direct is on: ext4 supports quotas through a hidden inode that libext2fs
;;; manipulates directly, which removes the quota-file creation step
;;; (`quotacheck') from the ext4 path entirely.  XFS still uses the ordinary
;;; quota API, served by the kernel.

(define-module (templates packages storage)
  #:use-module (guix packages)
  #:use-module (guix download)
  #:use-module (guix gexp)
  #:use-module (guix utils)
  #:use-module (guix build-system gnu)
  #:use-module ((guix licenses) #:prefix license:)
  #:use-module (gnu packages linux)        ; e2fsprogs
  #:use-module (gnu packages onc-rpc)      ; libtirpc, rpcsvc-proto (rpcgen)
  #:use-module (gnu packages gettext)
  #:use-module (gnu packages pkg-config)
  #:export (quota))

;; Where this file lives.  `current-filename' is #f when the module is loaded
;; with `load' rather than compiled — and then (dirname #f) raises an internal
;; Guile type error that surfaces as "every export vanished" at the entry point,
;; with no mention of this file.  Fall back to the load path, which is how the
;; module was found in the first place.
(define %module-directory
  (or (and=> (current-filename) dirname)
      (and=> (search-path %load-path "templates/packages/storage.scm") dirname)))

(define-public quota
  (package
    (name "quota")
    (version "4.09")
    (source (local-file (string-append %module-directory
                                       "/../../../assets/quota/quota-"
                                       version ".tar.gz")
                        (string-append "quota-" version ".tar.gz")))
    (build-system gnu-build-system)
    (arguments
     (list
      #:configure-flags
      #~(list "--disable-ldap"          ; LDAP-backed quotas are not our case
              "--enable-ext2direct"     ; ext4 quotas via libext2fs, no quota files
              (string-append "CPPFLAGS=-I" #$(this-package-input "libtirpc")
                             "/include/tirpc")
              "LIBS=-ltirpc")
      #:phases
      #~(modify-phases %standard-phases
          ;; The RPC headers live under include/tirpc; configure's own header
          ;; probe does not look there, so the check has to be told.
          (add-before 'configure 'tirpc-headers
            (lambda _
              (setenv "CPPFLAGS"
                      (string-append "-I" #$(this-package-input "libtirpc")
                                     "/include/tirpc"))
              #t)))))
    (inputs (list e2fsprogs libtirpc))
    (native-inputs (list gettext-minimal pkg-config rpcsvc-proto))
    (synopsis "Tools for the Linux disk quota subsystem")
    (description
     "Provide the userland half of Linux VFS quotas: @command{repquota},
@command{setquota}, @command{edquota}, @command{quotaon}, @command{quotaoff}
and @command{quotacheck}.  Btrfs qgroups do not use these tools; ext4 and XFS
do.")
    (home-page "https://sourceforge.net/projects/linuxquota/")
    (license license:gpl2+)))
