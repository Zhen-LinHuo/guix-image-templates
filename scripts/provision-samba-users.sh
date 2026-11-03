#!/bin/bash
# provision-samba-users.sh — give existing local accounts a Samba password.
#
# Samba keeps its own account database (passdb).  The OS accounts are the single
# identity source, but the password hash in /etc/shadow is not what smbd checks:
# each user needs an entry written by `smbpasswd'.  That cannot be declarative —
# a plaintext password has no business in a Guix store path — so it happens here,
# at provisioning time, from a stream that never touches the filesystem.
#
#   printf '%s\n' "alice:s3cret" "bob:hunter2" | provision-samba-users.sh
#   provision-samba-users.sh --file /dev/stdin        # same, explicit
#
# Idempotent: an existing entry is updated in place.  Re-running with the same
# input changes nothing observable.
#
# SPDX-License-Identifier: GPL-3.0-or-later
set -euo pipefail

die() { printf 'provision-samba-users: %s\n' "$*" >&2; exit 1; }

SOURCE=/dev/stdin
if [ "${1:-}" = "--file" ]; then
  SOURCE=${2:?--file needs a path}
elif [ $# -gt 0 ]; then
  die "usage: $0 [--file PATH]   (default: read user:password lines from stdin)"
fi

command -v smbpasswd >/dev/null || die "smbpasswd not found (is samba installed?)"
[ -r /etc/samba/smb.conf ] || die "/etc/samba/smb.conf missing: the samba service is not configured"

ok=0; failed=0
while IFS=: read -r user password; do
  case "$user" in
    ''|'#'*) continue ;;
  esac
  [ -n "${password:-}" ] || { printf 'skip %s: empty password\n' "$user" >&2; failed=$((failed+1)); continue; }
  getent passwd "$user" >/dev/null || { printf 'skip %s: no such local account\n' "$user" >&2; failed=$((failed+1)); continue; }
  # -s: read the password from stdin (twice, as the interactive prompt would);
  # -a: add or update.  Nothing is echoed, nothing is written by us.
  if printf '%s\n%s\n' "$password" "$password" | smbpasswd -s -a "$user" >/dev/null 2>&1; then
    printf 'ok   %s\n' "$user"
    ok=$((ok+1))
  else
    printf 'FAIL %s: smbpasswd refused (weak password, or passdb unwritable)\n' "$user" >&2
    failed=$((failed+1))
  fi
done < "$SOURCE"

printf '\n%d updated, %d failed\n' "$ok" "$failed"
[ "$failed" -eq 0 ]
