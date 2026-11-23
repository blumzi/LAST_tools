#!/bin/bash

module_include lib/message
module_include lib/sections

sections_register_section "desktop" "Keeps the desktop from suspending, locking or nagging (the machines are operated over SSH)"

#
# The LAST machines run Ubuntu Desktop so that someone at the rack can read the screen,
#  but they are operated over SSH.  GNOME's defaults suspend on idle, and a suspended
#  machine is indistinguishable from a dead one: Wake-on-LAN cannot bring these hosts
#  back, so it becomes a site visit.
#
# Same target as LAST_Ansible's desktop-tuning.  Files are compared by their effective
#  content (comments and blank lines ignored), so a file Ansible wrote, with its own
#  comment header, is left alone.
#

export -a desktop_sleep_targets=( sleep.target suspend.target hibernate.target hybrid-sleep.target )

export desktop_dconf=/usr/bin/dconf
export desktop_dconf_profile=/etc/dconf/profile/user
export desktop_dconf_keyfile=/etc/dconf/db/local.d/00-last-remote
export desktop_dconf_locks_dir=/etc/dconf/db/local.d/locks
export desktop_dconf_lockfile=${desktop_dconf_locks_dir}/00-last-remote
export desktop_dconf_db=/etc/dconf/db/local
export desktop_autostart=/etc/xdg/autostart/update-notifier.desktop
export desktop_apport=/etc/default/apport
export desktop_snap=/usr/bin/snap

#
# key => expected value, as printed by 'dconf read'.  Must agree with
#  files/root${desktop_dconf_keyfile} and files/root${desktop_dconf_lockfile}
#
export -A desktop_dconf_keys=(
    [/org/gnome/settings-daemon/plugins/power/sleep-inactive-ac-type]="'nothing'"
    [/org/gnome/settings-daemon/plugins/power/sleep-inactive-battery-type]="'nothing'"
    [/org/gnome/settings-daemon/plugins/power/sleep-inactive-ac-timeout]="0"
    [/org/gnome/settings-daemon/plugins/power/sleep-inactive-battery-timeout]="0"
    [/org/gnome/settings-daemon/plugins/power/power-button-action]="'nothing'"
    [/org/gnome/settings-daemon/plugins/power/idle-dim]="false"
    [/org/gnome/desktop/session/idle-delay]="uint32 0"
    [/org/gnome/desktop/screensaver/lock-enabled]="false"
    [/org/gnome/desktop/screensaver/idle-activation-enabled]="false"
)

#
# Prints the effective content of a file: no comment lines, no blank lines,
#  no trailing blanks.  Lines matching the optional extended regex are dropped too.
#
function desktop_effective_content() {
    local file="${1}" ignore="${2}"

    [ -r "${file}" ] || return 1
    sed -e 's/[[:space:]]*$//' -e 's/\r$//' "${file}" |
        grep -Ev '^[[:space:]]*(#|$)' |
        { if [ "${ignore}" ]; then grep -Ev "${ignore}"; else cat; fi; }
}

#
# Succeeds if the installed file has the same effective content as the delivered one
#
function desktop_same_content() {
    local delivered="${1}" installed="${2}" ignore="${3}"

    [ -r "${installed}" ] || return 1
    [ "$(desktop_effective_content "${delivered}" "${ignore}")" = "$(desktop_effective_content "${installed}" "${ignore}")" ]
}

#
# Installs a delivered file (files/root/<path>) at <path> unless it is already there,
#  in effect.  Returns 0 if it was installed, 1 if it was already there, 2 on error.
#
function desktop_install_file() {
    local path="${1}" ignore="${2}"
    local delivered
    delivered="$(module_locate "files/root${path}")"

    if [ ! -r "${delivered}" ]; then
        message_failure "Missing delivered file \"files/root${path}\""
        return 2
    fi

    if desktop_same_content "${delivered}" "${path}" "${ignore}"; then
        message_success "\"${path}\" is up to date"
        return 1
    fi

    if mkdir -p "$(dirname "${path}")" && install -m 644 "${delivered}" "${path}"; then
        message_success "Installed \"${path}\""
        return 0
    fi
    message_failure "Could not install \"${path}\""
    return 2
}

# The autostart override is in effect whatever its Name= says
export desktop_autostart_ignore='^Name='

function desktop_enforce() {
    local target state ret=0

    # 1. Sleep targets: always, even without a desktop
    for target in "${desktop_sleep_targets[@]}"; do
        state="$(systemctl is-enabled "${target}" 2>/dev/null)"
        if [ "${state}" = masked ]; then
            message_success "\"${target}\" is already masked"
        elif systemctl stop "${target}" >/dev/null 2>&1; systemctl mask "${target}" >/dev/null 2>&1; then
            message_success "Stopped and masked \"${target}\""
        else
            message_failure "Could not mask \"${target}\""
            (( ret++ ))
        fi
    done

    if [ ! -x "${desktop_dconf}" ]; then
        message_info "No ${desktop_dconf}: no desktop, skipping the dconf, autostart and apport settings"
    else
        # 2. dconf system defaults and locks
        local changed=false path rc
        for path in "${desktop_dconf_profile}" "${desktop_dconf_keyfile}" "${desktop_dconf_lockfile}"; do
            desktop_install_file "${path}"; rc=$?
            case ${rc} in
                0) changed=true ;;
                2) (( ret++ )) ;;
            esac
        done

        local stale=false
        if [ ! -e "${desktop_dconf_db}" ] ||
            [ -n "$(find "$(dirname "${desktop_dconf_keyfile}")" -newer "${desktop_dconf_db}" -print -quit 2>/dev/null)" ]; then
            stale=true
        fi

        if ${changed} || ${stale}; then
            if dconf update; then
                message_success "Ran 'dconf update'"
            else
                message_failure "'dconf update' failed"
                (( ret++ ))
            fi
        else
            message_success "The dconf database is up to date"
        fi

        # 3. update-notifier autostart override
        desktop_install_file "${desktop_autostart}" "${desktop_autostart_ignore}"
        [ $? -eq 2 ] && (( ret++ ))

        # 4. apport
        if [ "$(desktop_apport_enabled)" = 0 ]; then
            message_success "apport is disabled (${desktop_apport})"
        elif desktop_apport_disable; then
            message_success "Disabled apport (enabled=0 in ${desktop_apport})"
        else
            message_failure "Could not disable apport in ${desktop_apport}"
            (( ret++ ))
        fi
    fi

    # 5. snap refreshes
    if [ ! -x "${desktop_snap}" ]; then
        message_info "No ${desktop_snap}: skipping the snap refresh hold"
    else
        if [ "$(snap get system refresh.hold 2>/dev/null)" = forever ]; then
            message_success "snap: refresh.hold is already \"forever\""
        elif snap set system refresh.hold=forever; then
            message_success "snap: set refresh.hold=forever"
        else
            message_failure "snap: could not set refresh.hold=forever"
            (( ret++ ))
        fi

        if [ "$(snap get system refresh.timer 2>/dev/null)" ]; then
            if snap unset system refresh.timer; then
                message_success "snap: unset refresh.timer"
            else
                message_failure "snap: could not unset refresh.timer"
                (( ret++ ))
            fi
        fi
    fi

    return $(( ret ))
}

#
# Prints the effective value of 'enabled' in ${desktop_apport} (the last assignment)
#
function desktop_apport_enabled() {
    sed -n -E 's/^[[:space:]]*enabled[[:space:]]*=[[:space:]]*([^[:space:]#]*).*/\1/p' "${desktop_apport}" 2>/dev/null | tail -1
}

#
# Sets enabled=0 in ${desktop_apport}: replaces existing enabled= lines,
#  or appends one, or creates the file.
#
function desktop_apport_disable() {
    if [ ! -e "${desktop_apport}" ]; then
        mkdir -p "$(dirname "${desktop_apport}")" &&
            echo "enabled=0" > "${desktop_apport}" &&
            chmod 644 "${desktop_apport}"
    elif grep -Eq '^[[:space:]]*enabled[[:space:]]*=' "${desktop_apport}"; then
        sed -i -E 's/^[[:space:]]*enabled[[:space:]]*=.*/enabled=0/' "${desktop_apport}"
    else
        echo "enabled=0" >> "${desktop_apport}"
    fi
}

function desktop_check() {
    local target state ret=0

    for target in "${desktop_sleep_targets[@]}"; do
        state="$(systemctl is-enabled "${target}" 2>/dev/null)"
        if [ "${state}" = masked ]; then
            message_success "\"${target}\" is masked"
        else
            message_failure "\"${target}\" is ${state:-unknown}, not masked"
            (( ret++ ))
        fi
    done

    if [ ! -x "${desktop_dconf}" ]; then
        message_info "No ${desktop_dconf}: no desktop, skipping the dconf, autostart and apport checks"
    else
        # the profile must stack the system db under the user db
        if desktop_same_content "$(module_locate "files/root${desktop_dconf_profile}")" "${desktop_dconf_profile}"; then
            message_success "dconf: \"${desktop_dconf_profile}\" has user-db:user and system-db:local"
        else
            message_failure "dconf: \"${desktop_dconf_profile}\" is not \"user-db:user, system-db:local\""
            (( ret++ ))
        fi

        # the values, as compiled in the system db
        local tmp_profile key value
        local -a bad=() unlocked=()
        tmp_profile="$(mktemp)"
        echo "system-db:local" > "${tmp_profile}"
        for key in "${!desktop_dconf_keys[@]}"; do
            value="$(DCONF_PROFILE="${tmp_profile}" dconf read "${key}" 2>/dev/null)"
            if [ "${value}" != "${desktop_dconf_keys[${key}]}" ]; then
                bad+=( "${key}=${value:-<unset>}" )
            fi
            if ! cat "${desktop_dconf_locks_dir}"/* 2>/dev/null | sed -e 's/[[:space:]]*$//' | grep -qxF "${key}"; then
                unlocked+=( "${key}" )
            fi
        done
        rm -f "${tmp_profile}"

        if (( ${#bad[*]} == 0 )); then
            message_success "dconf: all ${#desktop_dconf_keys[*]} power/session/screensaver keys are set in the system db"
        else
            message_failure "dconf: wrong value(s) in the system db: ${bad[*]}"
            (( ret++ ))
        fi
        if (( ${#unlocked[*]} == 0 )); then
            message_success "dconf: all ${#desktop_dconf_keys[*]} keys are locked (${desktop_dconf_locks_dir})"
        else
            message_failure "dconf: key(s) not locked: ${unlocked[*]}"
            (( ret++ ))
        fi
        if [ -e "${desktop_dconf_db}" ] &&
            [ -n "$(find "$(dirname "${desktop_dconf_keyfile}")" -newer "${desktop_dconf_db}" -print -quit 2>/dev/null)" ]; then
            message_warning "dconf: files in $(dirname "${desktop_dconf_keyfile}") are newer than ${desktop_dconf_db} (run: dconf update)"
        fi

        if desktop_same_content "$(module_locate "files/root${desktop_autostart}")" "${desktop_autostart}" "${desktop_autostart_ignore}"; then
            message_success "update-notifier autostart is disabled (${desktop_autostart})"
        else
            message_failure "update-notifier autostart is NOT disabled (${desktop_autostart})"
            (( ret++ ))
        fi

        value="$(desktop_apport_enabled)"
        if [ "${value}" = 0 ]; then
            message_success "apport is disabled (enabled=0 in ${desktop_apport})"
        else
            message_failure "apport is NOT disabled (enabled=${value:-<unset>} in ${desktop_apport})"
            (( ret++ ))
        fi
    fi

    if [ ! -x "${desktop_snap}" ]; then
        message_info "No ${desktop_snap}: skipping the snap refresh hold check"
    else
        value="$(snap get system refresh.hold 2>/dev/null)"
        if [ "${value}" = forever ]; then
            message_success "snap: refresh.hold is \"forever\""
        else
            message_failure "snap: refresh.hold is \"${value}\", not \"forever\""
            (( ret++ ))
        fi
        value="$(snap get system refresh.timer 2>/dev/null)"
        if [ "${value}" ]; then
            message_warning "snap: refresh.timer is set (\"${value}\")"
        fi
    fi

    return $(( ret ))
}

function desktop_policy() {
    cat <<- EOF

    The LAST machines run Ubuntu Desktop so that someone at the rack can read the screen,
     but they are operated over SSH.  A suspended machine looks dead and Wake-on-LAN
     cannot bring it back, so:

    - ${desktop_sleep_targets[*]} are stopped and masked (even without a desktop)
    - If dconf is installed:
      - ${desktop_dconf_profile} stacks the system db (system-db:local) under the user db
      - ${desktop_dconf_keyfile}: never suspend (AC or battery), the power button does
         nothing, no dimming, no idle (idle-delay=0), no screen lock, no screensaver
      - ${desktop_dconf_lockfile} locks these keys, so GNOME Settings cannot undo them
      - ${desktop_autostart} hides the update-notifier
      - apport is disabled (enabled=0 in ${desktop_apport})
    - If snap is installed: refresh.hold=forever and no refresh.timer

    X11 and GDM autologin are not touched.
EOF
}
