#!/bin/bash
# Exercise the unprivileged heredoc only. Never launch an uninstall or use sudo.
set -euo pipefail
cd "$(dirname "$0")/.."
uid="$(/usr/bin/id -u)"
[ "$uid" -gt 0 ] || { echo "Run the cleanup fixture as an ordinary user" >&2; exit 1; }
work="$(mktemp -d /private/tmp/siriremote-home.XXXXXX)"
trap '/bin/rm -rf "$work"' EXIT
script="$work/cleanup.sh"
/usr/bin/sed -n "/<<'USER_CLEANUP'/,/^USER_CLEANUP$/p" dist/do_uninstall.sh | /usr/bin/sed '1d;$d' > "$script"
[ -s "$script" ]
home="$work/Test User"
lib="$home/Library"
other="$work/Test/Library"
mkdir -p "$lib/Application Support/SiriRemote" "$lib/Preferences/ByHost" \
         "$other/Application Support/SiriRemote" "$other/SiriRemote"
touch "$lib/Preferences/ByHost/com.deanxi.siriremote.test.plist" \
      "$lib/Preferences/ByHost/other.plist" "$other/SiriRemote/keep"
ln -s "$other" "$lib/Logs"
if HOME="$home" /bin/bash "$script" 65534; then exit 1; fi
[ -d "$lib/Application Support/SiriRemote" ]
HOME="$home" /bin/bash "$script" "$uid"
[ ! -e "$lib/Application Support/SiriRemote" ]
[ ! -e "$lib/Preferences/ByHost/com.deanxi.siriremote.test.plist" ]
[ -e "$lib/Preferences/ByHost/other.plist" ]
[ -e "$other/SiriRemote/keep" ]
[ -d "$other/Application Support/SiriRemote" ]
echo 'PASS spaced home, wrong user, symlink and unrelated preferences'
