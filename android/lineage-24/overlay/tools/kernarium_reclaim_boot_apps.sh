#!/system/bin/sh
# SPDX-License-Identifier: Apache-2.0
#
# Gives back the memory of the system apps that sit cached. The ExtServices
# privacy sandbox, key provisioning, domain verification and Health Connect
# start from a boot receiver or a bind by the system; the SMS provider's process
# (named com.android.phone, not after its package) and the icon renderer's
# provider start from a query, the latter from the first listing of the launcher
# applications; Settings, the permission controller, the photo picker, the
# storage, contacts, media and print providers, KeyChain and LineageOS's device
# configuration start when something uses them. Each then sits cached, holding
# memory until the low memory killer wants it. Their receivers and bindings stay:
# this kills the processes of the listed packages that are cached, which is a
# death the system could have chosen itself. Alarms, jobs and bindings survive
# it, and the next use starts the app again. A package with a process that is
# not cached (a started service, the previous app, the home app, a renderer a
# listing holds) is logged and left alone; so is one the system keeps higher
# than cached.
#
# Started when boot completes, the script waits for the boot to settle, ends
# every listed package whose processes are all cached, and then looks again
# every interval: a package whose processes are still the same ones and have
# been cached at every look for at least the age is ended. Started with "now",
# when the host application leaves the foreground, it ends every listed package
# whose processes are all cached, once.
#
# Each line below is a package and the names of its processes. The list is
# reviewed: the target-files verifier requires exactly this one.

reclaim_list='
android.ext.services .adservices android.ext.services
com.stevesoltys.seedvault com.stevesoltys.seedvault
org.calyxos.backup.contacts org.calyxos.backup.contacts
com.android.localtransport com.android.localtransport
com.android.rkpdapp com.android.rkpdapp
com.android.statementservice com.android.statementservice
com.android.healthconnect.controller com.android.healthconnect.controller
com.android.providers.telephony com.android.phone
com.kernarium.icons com.kernarium.icons
com.android.settings com.android.settings
com.android.permissioncontroller com.android.permissioncontroller
com.android.photopicker com.android.photopicker
com.android.keychain com.android.keychain
org.protonaosp.deviceconfig org.protonaosp.deviceconfig
com.android.printspooler com.android.printspooler
com.android.externalstorage com.android.externalstorage
com.android.providers.contacts android.process.acore
com.android.providers.downloads android.process.media
'

tag=kernarium_reclaim_boot_apps
settle=120
interval=120
age=300

note() {
    log -t "$tag" -p i "$*"
}

# The shell's globbing and word splitting must not touch what the listing says.
set -f
nl='
'

# One row of the listing, for example
#   "#29: cch  + 5 CEM  --------- 1587:.adservices/u0a104" or
#   "# 9: cch  +15 CEM  --------- 1583:com.android.localtransport/1000".
# Sets label (the adjustment), pid, row_name (the complete process name, which may itself
# hold a colon: "<package>:<name>") and row_user0 (set for a process of user 0: a system uid
# is printed bare, an application as u0a<n> and an isolated process as u0i<n>).
parse_row() {
    row_name=""
    row_user0=""
    set -- $1
    if [ "$1" = "#" ]; then
        label=$3
    else
        label=$2
    fi
    for field in "$@"; do
        case "$field" in
            [0-9]*:*/*)
                pid=${field%%:*}
                case "$pid" in *[!0-9]*) continue ;; esac
                rest=${field#*:}
                row_name=${rest%/*}
                uid=${rest##*/}
                case "$uid" in
                    u0a*|u0i*) row_user0=1 ;;
                    ""|*[!0-9]*) ;;
                    *) row_user0=1 ;;
                esac
                return
                ;;
        esac
    done
}

# Reads the listing in $lru for the package $1 and its process names. Sets cached (the names
# every row of which, of user 0, is cached), pids (their process IDs, in the list's order),
# busy (the rows that are a service, the previous app or the home app) and kept (the other
# rows above cached). A name counts as cached only when every one of its rows is: a row of
# another uid that took the name must not stand for the process that is not cached.
classify() {
    cached=""
    pids=""
    busy=""
    kept=""
    shift
    for proc in "$@"; do
        is_cached=""
        not_cached=""
        proc_pids=""
        IFS=$nl
        for line in $lru; do
            unset IFS
            parse_row "$line"
            [ "$row_name" = "$proc" ] && [ -n "$row_user0" ] || continue
            case "$label" in
                cch*) is_cached=1; proc_pids="$proc_pids $pid" ;;
                svc|svcb|prev|home) busy="$busy $proc:$label"; not_cached=1 ;;
                *) kept="$kept $proc:$label"; not_cached=1 ;;
            esac
        done
        unset IFS
        if [ -n "$is_cached" ] && [ -z "$not_cached" ]; then
            cached="$cached $proc"
            pids="$pids$proc_pids"
        fi
    done
}

# Ends the cached processes of the package $1 (with its process names), deciding from a listing
# taken for it, not from the one the look took before the earlier packages were handled.
reap() {
    pkg=$1
    lru=$(dumpsys activity lru 2>/dev/null </dev/null)
    if [ -z "$lru" ]; then
        note "$pkg left alone: no process list"
        return
    fi
    classify "$@"
    if [ -n "$busy" ]; then
        note "$pkg left alone, not cached:$busy"
    elif [ -z "$cached" ]; then
        note "$pkg has no cached process (kept:${kept:- none})"
    else
        out=$(cmd activity kill --user 0 "$pkg" 2>&1 </dev/null)
        rc=$?
        # The command says nothing of whether a process ended. The activity manager leaves what
        # it keeps above service (persistent, visible, perceptible), but a process that turned
        # previous or service since the listing can still be ended: that window is accepted, as
        # a low memory kill would end it too.
        note "$pkg asked to end cached$cached (kept:${kept:- none}) rc=$rc $out"
    fi
}

# Looks at every listed package once. One whose processes are all cached is ended when $1 is
# 0, or when the same processes were cached at every look since one at least $1 seconds ago;
# otherwise the look is remembered in since. The clock is the host's, which moves on while the
# guest is held, so a package that sat cached across a pause is old enough at the next look.
# Returns 1 when there is no process list.
since=""
look() {
    minimum=$1
    now=$(date +%s)
    listing=$(dumpsys activity lru 2>/dev/null </dev/null)
    if [ -z "$listing" ]; then
        note "no process list"
        return 1
    fi
    seen=""
    IFS=$nl
    for entry in $reclaim_list; do
        unset IFS
        set -- $entry
        lru=$listing
        classify "$@"
        [ -n "$cached" ] && [ -z "$busy" ] || continue
        first=$now
        IFS=$nl
        for record in $since; do
            case "$record" in
                "$1:$pids:"*) first=${record##*:} ;;
            esac
        done
        unset IFS
        if [ "$minimum" -gt 0 ] && [ $((now - first)) -lt "$minimum" ]; then
            seen="$seen$1:$pids:$first$nl"
            continue
        fi
        reap "$@"
    done
    unset IFS
    since=$seen
}

case "$1" in
    now)
        look 0
        exit
        ;;
    "")
        ;;
    *)
        note "unknown mode: $1"
        exit 1
        ;;
esac

sleep "$settle"
look 0
while :; do
    sleep "$interval"
    look "$age"
done
