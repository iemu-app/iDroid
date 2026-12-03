#!/system/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Moves a guest that started with an older release to the product's default for
# "Stay awake" while charging, once.
#
# The host keeps the device it runs on awake only while something keeps
# Android's screen on (an app's window or wake lock), and Android counts "Stay
# awake" (Settings.Global.stay_on_while_plugged_in) as keeping it on while the
# device charges. The product used to turn it on; its default is now off
# (SettingsProvider overlay). SettingsProvider writes a default when it first
# creates a guest's settings and never again, so a guest created earlier still
# holds it on.
#
# The script changes a stored value other than 0 to 0, once: the marker records
# that it has looked, so a person who turns the setting on afterwards keeps it
# on. A stored 0 or no value is already the default and is left alone. The
# setting has no history to tell the old default from a person's choice in the
# developer options, so a choice made before this release is turned off once
# too. It acts on the current user (the first boot after an update, user 0). A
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
    value=$(cmd settings get global stay_on_while_plugged_in 2>/dev/null)
    case "$value" in
        null) break ;;
        '' | *[!0-9]*) ;;
        *) break ;;
    esac
    tries=$((tries + 1))
    sleep 2
done

case "$value" in
    0 | null)
        note "stay awake while charging is already the product's default ($value)"
        ;;
    '' | *[!0-9]*)
        note "stay awake while charging is unreadable: keeping it"
        exit 1
        ;;
    *)
        cmd settings put global stay_on_while_plugged_in 0 >/dev/null 2>&1
        if [ "$(cmd settings get global stay_on_while_plugged_in 2>/dev/null)" != 0 ]; then
            note "could not turn off stay awake while charging: keeping $value"
            exit 1
        fi
        note "stay awake while charging is now off (was $value)"
        ;;
esac
setprop "$marker" 1
exit 0
