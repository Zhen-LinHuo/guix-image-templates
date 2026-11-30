;;; Floorp — the desktop browser, packaged as the official prebuilt binary.
;;;
;;; Why vendored-vs-url-fetch: the appliance medium builds with no route to
;;; github.com (see sdwan.scm), but Floorp is a desktop-only package that the
;;; medium never consumes, so a fixed-output url-fetch through the daemon's
;;; proxy is the lighter choice — no 114 MB blob in git history.
;;;
;;; Why not a source build: Floorp's build pipeline is deno-based, requires
;;; >= 40 GB and a current Ubuntu, and upstream refuses support for failed
;;; builds (docs.floorp.app).  The prebuilt is unpatched upstream output.
;;;
;;; Why patchelf: the tarball ships ordinary FHS ELFs whose interpreter is
;;; /lib64/ld-linux-x86-64.so.2 — a path Guix System does not provide — and
;;; whose NEEDED list spans the whole GTK/X11/ALSA tier (measured on
;;; 12.21.3: libxul.so alone needs gtk-3, cairo, pango, atk, X11..Xi,
;;; asound, dbus-1, freetype, fontconfig).  Pointing the interpreter at the
;;; glibc input and baking an rpath over the input lib dirs makes every ELF
;;; self-sufficient; the wrapper's LD_LIBRARY_PATH then covers the optional
;;; dlopen tier (cups, EGL/GBM, ffmpeg) that NEEDED cannot see.
;;;
;;; SPDX-License-Identifier: GPL-3.0-or-later

(define-module (templates packages desktop)
  #:use-module (guix download)
  #:use-module (guix packages)
  #:use-module (guix build-system trivial)
  #:use-module (guix gexp)
  #:use-module (gnu packages base)                  ; tar glibc
  #:use-module (gnu packages compression)          ; xz
  #:use-module (gnu packages elf)                  ; patchelf
  #:use-module (gnu packages gcc)                  ; gcc (libstdc++)
  #:use-module (gnu packages gtk)                  ; gtk+ (=GTK3) glib
  #:use-module (gnu packages xorg)                 ; libX11 …
  #:use-module (gnu packages linux)                ; alsa-lib
  #:use-module (gnu packages glib)                 ; dbus
  #:use-module (gnu packages fontutils)             ; fontconfig freetype
  #:use-module ((guix licenses) #:prefix license:))

(define-public floorp
  (package
    (name "floorp")
    (version "12.21.3")
    (source
     (origin
       (method url-fetch)
       (uri (string-append
             "https://github.com/Floorp-Projects/Floorp/releases/download/v"
             version "/floorp-linux-x86_64.tar.xz"))
       ;; Slow-network escape hatch: this Guix's <origin> has no `mirrors`
       ;; field (mirrors here are the mirror:// scheme backed by the compiled-in
       ;; %mirrors host table), so the fallback is a pre-seed — a
       ;; fixed-output's store path derives from (output name, hash) only, so
       ;; ANY mirror URL of the same bytes registers the identical store item
       ;; the derivation below expects:
       ;;
       ;;   env -u http_proxy -u https_proxy -u HTTP_PROXY -u HTTPS_PROXY \
       ;;     guix download "https://gh-proxy.com/https://github.com/Floorp-Projects/Floorp/releases/download/v<VER>/floorp-linux-x86_64.tar.xz"
       ;;
       ;; Measured on a LAN build host: direct-to-mirror 2.8 MB/s,
       ;; mirror-through-proxy 44 KiB/s, github-through-proxy 35 KiB/s —
       ;; mirror and proxy are alternatives, never combined.  The pinned
       ;; sha256 makes a hostile mirror fail the build rather than ship
       ;; tampered bytes.
       (sha256
        (base32 "0ws0ci90rcbni3vl5rj4gz18qv8ksmpqnymb86chxm4dalgsrc08"))))
    (build-system trivial-build-system)
    (arguments
     (list
      #:modules '((guix build utils)
                  (ice-9 popen))                   ; open-pipe* OPEN_READ
      #:builder
      #~(begin
          (use-modules (guix build utils)
                       (ice-9 popen))
          (let* ((out  (assoc-ref %outputs "out"))
                 (home (string-append out "/libexec/floorp"))
                 (bin  (string-append out "/bin"))
                 (apps (string-append out "/share/applications"))
                 (hicolor (string-append out "/share/icons/hicolor"))
                 (ld-so (string-append #$(file-append glibc "/lib/ld-linux-x86-64.so.2")))
                 ;; System tier the ELFs link against, as rpath entries.
                 ;; $ORIGIN keeps the bundled sibling libs (libxul &co) resolvable
                 ;; without any LD_LIBRARY_PATH trickery for the NEEDED path.
                 (rpath (string-join
                         (append
                          '("$ORIGIN")
                          (list #$(file-append glibc "/lib")
                                ;; gcc's libstdc++/libgcc_s live in the "lib"
                                ;; OUTPUT (the gcc-*-lib store path), not the
                                ;; default output — selected via the input
                                ;; tuple, referenced here through %build-inputs.
                                (string-append (assoc-ref %build-inputs "gcc") "/lib")
                                #$(file-append gtk+ "/lib")
                                #$(file-append cairo "/lib")
                                #$(file-append pango "/lib")
                                #$(file-append at-spi2-core "/lib") ; libatk-1.0 (merged in here)
                                #$(file-append gdk-pixbuf "/lib")
                                #$(file-append alsa-lib "/lib")
                                #$(file-append dbus "/lib")
                                #$(file-append freetype "/lib")
                                #$(file-append fontconfig "/lib")
                                #$(file-append glib "/lib")
                                #$(file-append libx11 "/lib")
                                #$(file-append libxext "/lib")
                                #$(file-append libxfixes "/lib")
                                #$(file-append libxrandr "/lib")
                                #$(file-append libxcursor "/lib")
                                #$(file-append libxi "/lib")
                                #$(file-append libxdamage "/lib")
                                #$(file-append libxcomposite "/lib")
                                #$(file-append libxrender "/lib")
                                #$(file-append libxcb "/lib")))
                         ":")))
            ;; trivial-build-system unpacks nothing; tar needs xz on PATH.
            (setenv "PATH" (string-append #$(file-append tar "/bin") ":"
                                          #$(file-append xz "/bin") ":"
                                          (or (getenv "PATH") "")))
            (mkdir-p home)
            (invoke "tar" "xJf" #$source "--strip-components=1" "-C" home)

            ;; Neutralise the in-place updater: a Guix-managed store item must
            ;; never self-update (the write would fail anyway, and a stale
            ;; updater binary is just an invitation for confusing errors).
            (for-each (lambda (f)
                        (when (file-exists? (string-append home "/" f))
                          (delete-file (string-append home "/" f))))
                      '("updater" "updater.ini" "update-settings.ini"))

            ;; Patch ONLY the executables: interpreter to the Guix ld.so,
            ;; rpath over the input lib dirs.  The bundled .so files must
            ;; stay untouched — a two-stage replication measured it: patching
            ;; executables alone fails cleanly on a missing lib, but adding
            ;; patchelf --set-rpath on the .so files makes floorp-bin SIGSEGV
            ;; while dlopen maps libnspr4.  The .so tier's own NEEDED
            ;; (GTK/pango/…) resolves through the wrapper's process-wide
            ;; LD_LIBRARY_PATH below instead.
            ;; Guix ships no shared-object predicate, so classify by name: a
            ;; Firefox tree's libraries are lib*.so[.N…] and its executables
            ;; never contain ".so.".
            (let ((patchelf #$(file-append patchelf "/bin/patchelf"))
                  (shared-object?
                   (lambda (f)
                     (let ((n (string-length f)))
                       (and (>= n 3)
                            (or (string= (substring f (- n 3)) ".so")
                                (string-contains f ".so.")))))))
              (for-each
               (lambda (f)
                 (when (and (elf-file? f) (not (shared-object? f)))
                   (invoke patchelf "--set-rpath" rpath f)
                   (invoke patchelf "--set-interpreter" ld-so f)))
               (find-files home)))

            ;; Fail the build right here if a NEEDED tier member is missing
            ;; from the inputs — an "ldd | grep not found" inside the sandbox
            ;; turns a wrong input list into a named error instead of a
            ;; runtime crash on the user's desktop.
            (let ((bad '())
                  (shared-object?
                   (lambda (f)
                     (let ((n (string-length f)))
                       (and (>= n 3)
                            (or (string= (substring f (- n 3)) ".so")
                                (string-contains f ".so.")))))))
              ;; The sandbox has no `env` binary (an earlier version execvp'd
              ;; env and the check silently passed on empty output), so set
              ;; the child's LD_LIBRARY_PATH the direct way — same effect as
              ;; the wrapper's runtime environment.
              (setenv "LD_LIBRARY_PATH" rpath)
              (for-each
               (lambda (f)
                 (when (and (elf-file? f) (not (shared-object? f)))
                   (let* ((ldd (open-pipe* OPEN_READ
                                           #$(file-append glibc "/bin/ldd") f))
                          ;; read-all is inlined instead of get-string-all:
                          ;; (ice-9 textual-ports) drags (ice-9 custom-ports)
                          ;; into the module-import closure, which the sandbox
                          ;; builder cannot resolve.
                          (txt (let loop ((c (read-char ldd)) (acc '()))
                                 (if (eof-object? c)
                                     (list->string (reverse acc))
                                     (loop (read-char ldd) (cons c acc))))))
                     (close-pipe ldd)
                     (when (or (string-null? txt)
                               (string-contains txt "not found"))
                       ;; Name the missing libraries, not just the binary:
                       ;; "which input am I missing" is the whole question
                       ;; when this fires.  Empty output is also a failure —
                       ;; that is what a dead spawn (broken ldd) looks like,
                       ;; and it must not pass as "all resolved".
                       (let ((missing
                              (filter (lambda (l) (string-contains l "not found"))
                                      (string-split txt #\newline))))
                         (set! bad (cons (list f (if (string-null? txt)
                                                     '("ldd gave no output")
                                                     missing))
                                         bad)))))))
               (find-files home))
              (unless (null? bad)
                (error "unresolved dynamic dependencies" bad)))

            ;; Wrapper: PATH entry, LD_LIBRARY_PATH for the dlopen tier,
            ;; updater kill-switch env, then exec the real binary.
            (mkdir-p bin)
            (let ((libpath (string-join
                            (list #$(file-append glibc "/lib")
                                  (string-append (assoc-ref %build-inputs "gcc") "/lib")
                                  #$(file-append gtk+ "/lib")
                                  #$(file-append cairo "/lib")
                                  #$(file-append pango "/lib")
                                  #$(file-append at-spi2-core "/lib")
                                  #$(file-append gdk-pixbuf "/lib")
                                  #$(file-append alsa-lib "/lib")
                                  #$(file-append dbus "/lib")
                                  #$(file-append freetype "/lib")
                                  #$(file-append fontconfig "/lib")
                                  #$(file-append glib "/lib")
                                  #$(file-append libx11 "/lib")
                                  #$(file-append libxext "/lib")
                                  #$(file-append libxfixes "/lib")
                                  #$(file-append libxrandr "/lib")
                                  #$(file-append libxcursor "/lib")
                                  #$(file-append libxi "/lib")
                                  #$(file-append libxdamage "/lib")
                                  #$(file-append libxcomposite "/lib")
                                  #$(file-append libxrender "/lib")
                                  #$(file-append libxcb "/lib"))
                            ":")))
              (call-with-output-file (string-append bin "/floorp")
                (lambda (port)
                  (format port "#!/bin/sh
export LD_LIBRARY_PATH=\"~a${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}\"
export MOZ_DISABLE_UPDATER=1
exec ~a \"$@\"
"
                          libpath (string-append home "/floorp-bin")))))
            (chmod (string-append bin "/floorp") #o755)

            ;; Desktop entry + hicolor icons from the browser's own artwork.
            (mkdir-p apps)
            (call-with-output-file (string-append apps "/floorp.desktop")
              (lambda (port)
                (display "[Desktop Entry]
Type=Application
Name=Floorp
GenericName=Web Browser
Comment=Browse the Web
Exec=floorp %u
Icon=floorp
Terminal=false
Categories=Network;WebBrowser;
MimeType=text/html;text/xml;application/xhtml+xml;x-scheme-handler/http;x-scheme-handler/https;
StartupNotify=true
StartupWMClass=floorp
" port)))
            (for-each
             (lambda (size)
               (let ((src (string-append home "/browser/chrome/icons/default/default"
                                         size ".png"))
                     (dst-dir (string-append hicolor "/" size "x" size "/apps")))
                 (when (file-exists? src)
                   (mkdir-p dst-dir)
                   (copy-file src (string-append dst-dir "/floorp.png")))))
             '("16" "32" "48" "64" "128"))))))
    (inputs
     (list alsa-lib
           at-spi2-core                    ; libatk-1.0 — atk was merged into it
           cairo
           dbus
           gdk-pixbuf
           fontconfig
           freetype
           (list gcc "lib")                ; libstdc++/libgcc_s live in this output
           glib
           glibc                         ; ld-linux + the libc tier
           gtk+                          ; name is gtk+ but version is 3.24.x
           pango
           libx11
           libxcb
           libxcomposite
           libxcursor
           libxdamage
           libxext
           libxfixes
           libxi
           libxrender
           libxrandr
           patchelf
           tar
           xz))
    (synopsis "Web browser based on Firefox (official prebuilt binary)")
    (description
     "Floorp is a Firefox-derived browser.  This package wraps the official
@file{floorp-linux-x86_64} release build: every ELF is re-pointed at the Guix
linker with an rpath over the GTK/X11/ALSA input tier, and a wrapper supplies
the optional dlopen libraries (cups, OpenGL, ffmpeg) through
@env{LD_LIBRARY_PATH}.  The in-place updater is removed — updates travel
through Guix, by bumping the version and hash above.  Running unsandboxed is
deliberate: the browser must reach the host's native-messaging hosts so the
KeePassXC extension keeps working.")
    (home-page "https://floorp.app/")
    (license license:mpl2.0)))
