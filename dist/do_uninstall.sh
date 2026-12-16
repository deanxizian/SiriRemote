#!/bin/bash
set -Eeuo pipefail

[ "$(id -u)" -eq 0 ] || { echo "SiriRemote uninstaller must run as root" >&2; exit 1; }
script_dir="$(cd "$(dirname "$0")" && pwd)"
source "$script_dir/capture-service.sh"

APP="/Applications/SiriRemote.app"
DRIVER="/Library/Audio/Plug-Ins/HAL/SiriRemoteAudio.driver"
SUPPORT="/Library/Application Support/SiriRemote"
PLIST="/Library/LaunchDaemons/com.deanxi.siriremote.capture.plist"
LOG_DIR="/Library/Logs/SiriRemote"
RUNTIME_DIR="/private/var/run/com.deanxi.siriremote"
INSTALL_STATE="/private/var/run/com.deanxi.siriremote-installer"
DEBUG_DOMAIN="/Library/Preferences/com.apple.MobileBluetooth.debug"
DEBUG_PLIST="${DEBUG_DOMAIN}.plist"
DEBUG_BACKUP="$SUPPORT/preinstall-HCITraces.plist"
DEBUG_ABSENT="$SUPPORT/preinstall-HCITraces.absent"

/usr/bin/killall SiriRemote 2>/dev/null || true
capture_stop --unregister-capture

if [ -f "$DEBUG_BACKUP" ]; then
    /usr/bin/defaults delete "$DEBUG_DOMAIN" HCITraces 2>/dev/null || true
    [ -f "$DEBUG_PLIST" ] || /usr/bin/plutil -create binary1 "$DEBUG_PLIST"
    hci_xml="$(/bin/cat "$DEBUG_BACKUP")"
    /usr/bin/plutil -insert HCITraces -xml "$hci_xml" "$DEBUG_PLIST"
elif [ -f "$DEBUG_ABSENT" ]; then
    /usr/bin/defaults delete "$DEBUG_DOMAIN" HCITraces 2>/dev/null || true
fi

/bin/rm -f "$PLIST"
/bin/rm -rf "$APP" "$DRIVER" "$SUPPORT" "$LOG_DIR" "$RUNTIME_DIR" "$INSTALL_STATE"

# Resolve the console user's home through the account database via sudo -H.
# Run only this user-data step as that UID. Never parse a space-delimited path
# or perform recursive, user-controlled directory traversal as root.
console_uid="$(/usr/bin/stat -f %u /dev/console 2>/dev/null || true)"
if [[ "$console_uid" =~ ^[1-9][0-9]*$ ]] && [ "$console_uid" -ne 65534 ]; then
    if ! /usr/bin/sudo -H -u "#$console_uid" -- /bin/bash -s -- "$console_uid" <<'USER_CLEANUP'
set -eu
uid="$1"
[ "$(/usr/bin/id -u)" = "$uid" ] && [ "$uid" -gt 0 ] || exit 1
case "$HOME" in /*) ;; *) exit 1 ;; esac
[ "$HOME" != / ] && [ ! -L "$HOME" ] && [ "$(/usr/bin/stat -f %u "$HOME")" = "$uid" ] || exit 1
[ -d "$HOME/Library" ] || exit 0
cd -P "$HOME/Library"
[ "$PWD" = "$HOME/Library" ] && [ "$(/usr/bin/stat -f %u .)" = "$uid" ] || exit 1
for target in "Application Support/SiriRemote" "Logs/SiriRemote" \
              "Caches/com.deanxi.siriremote" \
              "Saved Application State/com.deanxi.siriremote.savedState" \
              "Preferences/com.deanxi.siriremote.plist"; do
    [ ! -L "${target%/*}" ] || continue
    /bin/rm -rf "./$target"
done
if [ ! -L Preferences ] && [ ! -L Preferences/ByHost ] && [ -d Preferences/ByHost ]; then
    /usr/bin/find Preferences/ByHost -maxdepth 1 -type f -name 'com.deanxi.siriremote.*.plist' -delete
fi
USER_CLEANUP
    then
        echo "Warning: user data cleanup skipped or incomplete for UID $console_uid" >&2
    fi
fi

[ ! -x "$script_dir/SiriRemoteShmCleanup" ] || "$script_dir/SiriRemoteShmCleanup" || true
/usr/bin/killall coreaudiod 2>/dev/null || true
/usr/bin/killall -30 bluetoothd 2>/dev/null || true
/usr/sbin/pkgutil --forget com.deanxi.siriremote.full >/dev/null 2>&1 || true

echo "SiriRemote 已完整卸载；PacketLogger 和其他项目组件未被修改。"
exit 0
