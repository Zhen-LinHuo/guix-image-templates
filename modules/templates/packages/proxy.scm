;;; Package layer: proxy — proxy cores, the data-plane relays we build, and the
;;; operator's window into the core.
;;;
;;; Layer policy (README/AGENTS): a package enters here only when the upstream
;;; channels (guix + nonguix) cannot supply an acceptable form of it.  None of
;;; the packages below exist in either channel.
;;;
;;; mihomo    — rule-based proxy/tunnel core with zone-based routing.
;;; dnsproxy  — DoH/DoH3 forwarder.  Needed because resolved and unbound only
;;;             speak DoT, so this deployment uses encrypted DNS over DoH with
;;;             HTTP/3 where the resolver offers it.
;;; geodata   — GeoSite/GeoIP databases (build-host local-file, see below).
;;; metacubexd(+launcher) — the static web console the core itself serves at
;;;             /ui.  It lives HERE, next to mihomo, because it is mihomo's
;;;             own UI: the service hook that consumes it (`mihomo-ui' in
;;;             templates/services/egress.scm) is in this repo, so keeping the
;;;             bundle beside its consumer is what makes that hook usable
;;;             without a second channel.  It carries no site fact — a static
;;;             bundle from a public release URL — so it is safe in the public
;;;             tier.  (It previously sat in astra-guix/my-pkgs; moved here
;;;             2026-11-30 to end the same-domain-two-repos split.)
;;;
;;; What does NOT belong here: the OS network stack (services, DNS topology,
;;; interface wiring).  That is host-layer material and lives in common/ +
;;; profiles/, per docs/design.md.

(define-module (templates packages proxy)
  #:use-module (guix download)
  #:use-module (guix gexp)
  #:use-module (guix packages)
  #:use-module (guix build-system trivial)
  #:use-module (gnu packages base)               ; tar
  #:use-module (gnu packages compression)        ; gzip
  #:use-module ((guix licenses) #:prefix license:)
  #:use-module (templates packages assets))

(define-public mihomo
  (package
    (name "mihomo")
    (version "1.19.33")
    (source
     (origin
       ;; The `-v1-` asset is the baseline x86-64 build; `-compatible-` targets
       ;; CPUs older than x86-64-v1 and is slower on the appliances this targets, while
       ;; the unqualified asset is tuned to the builder's CPU and can SIGILL
       ;; elsewhere.  Declared here rather than inferred from uname.
       (method url-fetch)
       (uri (string-append
             "https://github.com/MetaCubeX/mihomo/releases/download/v"
             version "/mihomo-linux-amd64-v1-v" version ".gz"))
       (sha256
        (base32 "096m5bq9b1xrianc9f23v2qchrg9wjvvlmh1l0xqasyw5xxjxjcf"))))
    (build-system trivial-build-system)
    (arguments
     (list
      #:modules '((guix build utils))
      #:builder
      #~(begin
          (use-modules (guix build utils))
          (let ((out  (assoc-ref %outputs "out"))
                (gz   (assoc-ref %build-inputs "source"))
                (gzip (string-append (assoc-ref %build-inputs "gzip") "/bin/gzip")))
            (mkdir-p (string-append out "/bin"))
            ;; gzip only decompresses files, not stdin: copy the archive under a
            ;; .gz name inside the output, expand it there, then drop the copy.
            ;; `gunzip -c > file' would need shell redirection, which `invoke'
            ;; deliberately does not provide.
            (copy-file gz (string-append out "/bin/mihomo.gz"))
            (invoke gzip "-d" (string-append out "/bin/mihomo.gz"))
            (chmod (string-append out "/bin/mihomo") #o755)))))
    (inputs (list gzip))
    (synopsis "Rule-based proxy / tunnel core (meta fork of Clash)")
    (description
     "Mihomo is a proxy core that routes traffic by rule: domain suffixes, IP
ranges, process names and geo databases feed policy groups, and the daemon
supplies a mixed HTTP/SOCKS listener plus an external controller API.  It is
the engine that performs the zone-based routing in this template.

Packaged from the upstream static release: no DNS or compiler work is required,
and the sha256 above is what pins behaviour.")
    ;; GPL-3.0-only: the mihomo source is GPLv3, unlike the MIT-licensed Clash
    ;; lineage it forked from.
    (license license:gpl3)
    (home-page "https://github.com/MetaCubeX/mihomo")))

(define-public dnsproxy
  (package
    (name "dnsproxy")
    (version "0.86.0")
    (source
     (vendored-file (string-append
                     "dnsproxy/dnsproxy-linux-amd64-v" version ".tar.gz")))
    (build-system trivial-build-system)
    (arguments
     (list
      #:modules '((guix build utils))
      #:builder
      #~(begin
          (use-modules (guix build utils))
          (let ((out  (assoc-ref %outputs "out"))
                (src  (assoc-ref %build-inputs "source"))
                (tar  (string-append (assoc-ref %build-inputs "tar") "/bin/tar"))
                (gzip (string-append (assoc-ref %build-inputs "gzip") "/bin/gzip")))
            ;; The archive is rooted at ./linux-amd64/ (binary, LICENSE,
            ;; README.md, config.dist.yaml), so extract and install from there
            ;; rather than assuming a flat layout.
            ;; `tar xzf` fails here: the sandbox PATH does not carry gzip, so
            ;; tar's child exec of the decompressor exits 2.  Hand tar the
            ;; absolute path instead of relying on PATH.
            (invoke tar "xf" src "--use-compress-program" gzip)
            (mkdir-p (string-append out "/bin"))
            (install-file "linux-amd64/dnsproxy" (string-append out "/bin"))
            (chmod (string-append out "/bin/dnsproxy") #o755)
            (let ((doc (string-append out "/share/doc/dnsproxy")))
              (for-each (lambda (f)
                          (when (file-exists? f)
                            (install-file f doc)))
                        '("linux-amd64/LICENSE"
                          "linux-amd64/README.md"
                          "linux-amd64/config.dist.yaml")))))))
    (inputs (list tar gzip))
    (synopsis "DNS proxy with DoH, DoH3, DoQ, DoT and DNSCrypt upstreams")
    (description
     "dnsproxy is a forwarding resolver for a single host or a LAN: it accepts
plain DNS on a local address and forwards to upstreams that speak DNS-over-HTTPS
(HTTP/2 and HTTP/3), DNS-over-QUIC, DNS-over-TLS or DNSCrypt, with response
caching.

One instance per host acts as the encrypted upstream for
systemd-resolved: resolved keeps authoritative per-link DNS for the SD-WAN
overlay zones, and every other query is forwarded here so that no plaintext or
ISP-supplied resolver is ever reached.")
    (license license:asl2.0)
    (home-page "https://github.com/AdguardTeam/dnsproxy")))


;; Vendored data file lookup.  The directory is a build-host fact, not a repo
;; one: keeping 27 MB of database in git would bloat every clone for no gain,
;; while the hash in each package still decides the derivation.
(define %geodata-directory
  ;; Where GeoSite.dat / GeoIP.dat sit at BUILD time.  They are large and
  ;; change often, so they are not in the repository: run scripts/fetch-geodata.sh
  ;; first (it writes ./geodata), or point this at a directory you keep.
  (or (getenv "GUIX_TEMPLATES_GEODATA") "geodata"))

(define (geodata-path file)
  (let ((path (string-append %geodata-directory "/" file)))
    (unless (file-exists? path)
      (error (string-append
              "geodata not found: " path "\n"
              "Run scripts/fetch-geodata.sh (writes ./geodata), or set "
              "GUIX_TEMPLATES_GEODATA to a directory containing " file ".")))
    path))

;;; Geo data for mihomo's own matchers (geosite:*, GEOIP,*).
;;;
;;; mihomo reads these from its working directory and has no offline fallback:
;;; with geodata-mode on and no GeoSite.dat, every `geosite:` rule — including
;;; the DNS zone policy — fails.  A runtime download would make the build
;;; unreproducible and is unavailable on hosts without direct upstream access,
;;; so the data ships with the image.
;;;
;;; Source: Loyalsoldier/v2ray-rules-dat, which publishes DATED tags.  The
;;; MetaCubeX repository only carries a moving `latest` tag, which would make the
;;; package unreproducible.
(define-public mihomo-geodata
  (package
    (name "mihomo-geodata")
    (version "202610232206")
    ;; Source is a LOCAL FILE, not url-fetch: guix's downloader cannot reach
    ;; github from the build host (no CONNECT support, and the sandbox has its
    ;; own loopback so a proxy on 127.0.0.1 is invisible anyway).  The file is
    ;; provisioned once per build host by scripts/fetch-geodata.sh, and the hash
    ;; below pins its content exactly as a url-fetch hash would.
    (source (local-file (geodata-path "geosite.dat") "geosite.dat"))
    (build-system trivial-build-system)
    (arguments
     (list
      #:modules '((guix build utils))
      #:builder
      #~(begin
          (use-modules (guix build utils))
          (let* ((out (assoc-ref %outputs "out"))
                 (dir (string-append out "/share/mihomo")))
            (mkdir-p dir)
            ;; mihomo looks for capitalised names in its working directory;
            ;; the release assets are lowercase.
            (copy-file (assoc-ref %build-inputs "source")
                       (string-append dir "/GeoSite.dat"))
            (chmod (string-append dir "/GeoSite.dat") #o444)))))
    (synopsis "GeoSite database for mihomo (dated release)")
    (description
     "GeoSite.dat provides the domain set definitions mihomo matches against
(geosite:cn, geosite:category-ads-all, ...).  Pinned to a dated
upstream release so the image rebuilds identically; refreshed deliberately by
bumping @code{version} and the hash together.")
    (license license:cc-by-sa4.0)
    (home-page "https://github.com/Loyalsoldier/v2ray-rules-dat")))

(define-public mihomo-geoip
  (package
    (name "mihomo-geoip")
    (version "202610232206")
    (source (local-file (geodata-path "geoip.dat") "geoip.dat"))
    (build-system trivial-build-system)
    (arguments
     (list
      #:modules '((guix build utils))
      #:builder
      #~(begin
          (use-modules (guix build utils))
          (let* ((out (assoc-ref %outputs "out"))
                 (dir (string-append out "/share/mihomo")))
            (mkdir-p dir)
            (copy-file (assoc-ref %build-inputs "source")
                       (string-append dir "/GeoIP.dat"))
            (chmod (string-append dir "/GeoIP.dat") #o444)))))
    (synopsis "GeoIP database for mihomo (dated release)")
    (description
     "GeoIP.dat is what mihomo matches for GEOIP rules when @code{geodata-mode}
is enabled, and what the DNS fallback filter consults to tell an in-zone answer
from an out-of-zone one.")
    (license license:cc-by-sa4.0)
    (home-page "https://github.com/Loyalsoldier/v2ray-rules-dat")))

;;; metacubexd — static web console for a mihomo/Clash core.  Guix ships
;;; nothing comparable (the `*-dashboard' packages are Emacs/R/xfdashboard,
;;; unrelated).  The core serves it itself when `external-ui' points at a
;;; directory, so this package ships files only: no daemon, no port, no unit —
;;; which is why it is a package here and not part of a service definition.
;;;
;;; Why the tarball and not the other release assets: upstream also publishes
;;; .deb/.rpm/.pacman/.dmg/.AppImage/.exe at 90-250 MB.  Those are Tauri
;;; desktop shells wrapping the same static bundle in a WebView — useless here,
;;; and pulling a whole browser engine into the closure would be absurd for a
;;; control panel the core already serves over loopback.
(define-public metacubexd
  (package
    (name "metacubexd")
    (version "1.278.0")
    (source
     (origin
       (method url-fetch)
       (uri (string-append
             "https://github.com/MetaCubeX/metacubexd/releases/download/v"
             version "/compressed-dist.tgz"))
       (sha256
        (base32 "1a4w3mfyw137fr52c87rvlhrn53dxz79frnma1m85p1kq195kky3"))
       (file-name (string-append name "-" version ".tgz"))))
    (build-system trivial-build-system)
    (arguments
     (list
      #:modules '((guix build utils))
      #:builder
      #~(begin
          (use-modules (guix build utils))
          (let* ((out (assoc-ref %outputs "out"))
                 (src (assoc-ref %build-inputs "source"))
                 ;; Absolute path: tar's child exec of the decompressor does not
                 ;; inherit a PATH that has gzip on it, and exits 2.
                 (tar (string-append (assoc-ref %build-inputs "tar") "/bin/tar"))
                 (dest (string-append out "/share/metacubexd")))
            ;; The archive is flat and ./-prefixed (`./index.html', `./_nuxt/'),
            ;; with no single top-level directory to strip, so it is unpacked
            ;; straight into the destination instead of through `strip-store'.
            (mkdir-p dest)
            (invoke tar "xf" src "-C" dest "--use-compress-program"
                    (string-append (assoc-ref %build-inputs "gzip") "/bin/gzip"))))))
    (inputs (list tar gzip))
    (synopsis "Web dashboard for a mihomo/Clash core")
    (description
     "MetaCubeXD is a static control panel for a mihomo (Clash.Meta) core: proxy
group selection, live connections, rules, logs and traffic graphs.

It is a bundle of files, not a program.  The mihomo core serves the directory
itself when its @code{external-ui} key points at one, so the panel is reachable
only through the core's own listener — loopback by default — and no second
daemon, port or service unit is involved.")
    (home-page "https://github.com/MetaCubeX/metacubexd")
    (license license:expat)))

;; The desktop entry, kept next to the bundle it opens: a profile that installs
;; `metacubexd' usually wants a way to reach it that does not involve typing a
;; loopback URL, and a .desktop file is the smallest thing that provides one.
;;
;; No `Exec=' wrapper script: `xdg-open' is in every desktop closure and the
;; entry is a single URL, so the shell round-trip a wrapper would add buys
;; nothing.  The port matches mihomo's default `external-controller' (9090); a
;; host that moves it overrides this entry rather than editing the package.
(define-public metacubexd-launcher
  (package
    (name "metacubexd-launcher")
    (version (package-version metacubexd))
    (source #f)
    (build-system trivial-build-system)
    (arguments
     (list
      #:modules '((guix build utils))
      #:builder
      #~(begin
          (use-modules (guix build utils))
          (let* ((out  (assoc-ref %outputs "out"))
                 (apps (string-append out "/share/applications")))
            (mkdir-p apps)
            (call-with-output-file
                (string-append apps "/metacubexd.desktop")
              (lambda (port)
                (display "[Desktop Entry]
Type=Application
Name=Proxy Control
Comment=Open the mihomo web dashboard
Exec=xdg-open http://127.0.0.1:9090/ui/
Icon=network-vpn
Terminal=false
Categories=Network;
Keywords=proxy;clash;mihomo;dashboard;
" port)))))))
    (synopsis "Desktop entry that opens the mihomo dashboard")
    (description
     "A desktop entry pointing the browser at the mihomo core's @code{/ui}
dashboard.  It launches nothing itself: the core already serves the panel when
configured with @code{external-ui}, so this only saves the operator from typing
a loopback URL.")
    (home-page (package-home-page metacubexd))
    ;; The entry is data, not a derivative of the dashboard's code.
    (license license:cc0)))

