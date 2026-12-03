#!/system/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Moves a guest that started with an older release to the product's screen
# timeout, once.
#
# The product used to keep the screen on for good (screen_off_timeout at
# INT_MAX), so the host kept the device it runs on awake as well. Its default is
# now Android's minute (SettingsProvider overlay): the screen goes off when
# nothing keeps it on, the system may suspend, and the host lets the device lock.
# SettingsProvider writes a default when it first creates a guest's settings and
# never again, so a guest created earlier still holds INT_MAX.
#
# The script changes a stored INT_MAX to 60000, once: the marker records that it
# has looked. Android's own settings offer no timeout above thirty minutes, so
# INT_MAX is the old default and never a person's choice; any other value is left
# alone. It acts on the current user (the first boot after an update, user 0). A
# boot that cannot read or change the setting leaves the marker unset and the
# next boot tries again. Nothing here can fail a boot.

tag=kernarium_screen_default
marker=persist.sys.kernarium.screen_default

note() {
    log -t "$tag" -p i "$*"
}

[ "$(getprop $marker)" = 1 ] && exit 0

# The services start before boot completes; a retry covers a slow one.
value=
tries=0
while [ "$tries" -lt 30 ]; do
    value=$(cmd settings get system screen_off_timeout 2>/dev/null)
    case "$value" in
        null) break ;;
        '' | *[!0-9]*) ;;
        *) break ;;
    esac
    tries=$((tries + 1))
    sleep 2
done

case "$value" in
    2147483647)
        cmd settings put system screen_off_timeout 60000 >/dev/null 2>&1
        if [ "$(cmd settings get system screen_off_timeout 2>/dev/null)" != 60000 ]; then
            note "could not set the screen timeout to a minute: keeping it"
            exit 1
        fi
        note "the screen now goes off after a minute (it stayed on)"
        ;;
    null)
        note "no screen timeout is stored: Android's own applies"
        ;;
    '' | *[!0-9]*)
        note "the screen timeout is unreadable: keeping it"
        exit 1
        ;;
    *)
        note "the screen timeout is already a person's or the product's ($value)"
        ;;
esac
setprop "$marker" 1
exit 0
