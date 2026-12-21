#!/bin/sh
# @raycast.schemaVersion 1
# @raycast.title Toggle DisplayLink
# @raycast.mode silent
# @raycast.packageName zanvil

# Turns DisplayLink screens off/on so DRM streams (Netflix, Prime Video) play.
# Quitting DisplayLink Manager alone is not enough: its root helper relaunches it
# within 3s, so the helper is disabled while off. Needs a NOPASSWD sudoers rule for
# the four launchctl commands below (sudo -n: fail fast, Raycast has no terminal).
# Raycast shows the last output line as a HUD.
svc=system/com.displaylink.DisplayLinkManager.PrivilegedHelper
app="DisplayLink Manager"
lc() { sudo -n /bin/launchctl "$@" || { echo "sudo rule missing for launchctl $1"; exit 1; }; }

if pgrep -xq DisplayLinkUserAgent; then
    lc disable "$svc"
    lc kill SIGTERM "$svc"
    osascript -e "quit app \"$app\"" >/dev/null && echo "DisplayLink off"
else
    lc enable "$svc"
    lc kickstart "$svc"
    open -a "$app" && echo "DisplayLink on"
fi
