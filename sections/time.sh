#!/bin/bash

sections_register_section "time" "Manages the LAST project time syncronization" "network"

module_include lib/message
module_include lib/macmap

#
# Same target as LAST_Ansible: one primary (NTP=) and one fallback (FallbackNTP=).
#  Two names on the NTP= line are NOT primary/secondary: timesyncd settles on
#  either one and never fails back to rpi-ntp.
#
export time_config_file="/etc/systemd/timesyncd.conf"
export time_config_dropin_dir="/etc/systemd/timesyncd.conf.d"
export time_ntp_server="rpi-ntp"
export time_fallback_ntp_server="ntp.weizmann.ac.il"

export time_service="systemd-timesyncd"

#
# Prints the desired [Time] settings, one KEY=VALUE per line.
#  last0 polls more often than the mounts and PAST.
#
function time_desired_settings() {
    echo "NTP=${time_ntp_server}"
    echo "FallbackNTP=${time_fallback_ntp_server}"
    if macmap_this_is_last0; then
        echo "PollIntervalMinSec=16"
        echo "PollIntervalMaxSec=120"
    else
        echo "PollIntervalMaxSec=256"
    fi
}

#
# Prints the value of KEY in the [Time] section of FILE (last assignment wins).
#  Prints nothing and fails if the key is not set (commented out lines don't count).
#
function time_get_key() {
    local file="${1}" key="${2}"

    [ -r "${file}" ] || return 1
    awk -v key="${key}" '
        /^[[:space:]]*\[/      { in_time = ($0 ~ /^[[:space:]]*\[Time\][[:space:]]*$/); next }
        in_time && index($0, key "=") == 1 { value = substr($0, length(key) + 2); found = 1 }
        END { if (found) { print value; exit 0 } exit 1 }
    ' "${file}"
}

#
# Prints the effective value of KEY: the main config file, overridden by the
#  drop-ins in ${time_config_dropin_dir}, in lexical order.
#
function time_effective_key() {
    local key="${1}" value file v

    value="$(time_get_key "${time_config_file}" "${key}")"
    for file in "${time_config_dropin_dir}"/*.conf; do
        [ -r "${file}" ] || continue
        if v="$(time_get_key "${file}" "${key}")"; then
            value="${v}"
        fi
    done
    echo "${value}"
}

#
# Sets KEY=VALUE in the [Time] section of FILE, printing the result on stdout.
#  - an existing (uncommented) KEY= line is replaced, later duplicates are dropped
#  - otherwise the first commented-out '#KEY=' line in [Time] is replaced
#  - otherwise the line is added at the end of [Time] (and [Time] is created if missing)
#  Everything else (comments, other keys, other sections) is kept as is.
#
function time_set_key() {
    local file="${1}" key="${2}" value="${3}"

    awk -v key="${key}" -v value="${value}" '
        function is_section(l)  { return l ~ /^[[:space:]]*\[/ }
        function is_time(l)     { return l ~ /^[[:space:]]*\[Time\][[:space:]]*$/ }
        function is_set(l)      { return index(l, key "=") == 1 }
        function is_comment(l)  { return l ~ ("^[#;][[:space:]]*" key "=") }
        function flush_pending() {
            if (in_time && !done) { print key "=" value; done = 1 }
        }

        # first pass: is there an uncommented KEY= in [Time]?
        FNR == NR {
            if (is_section($0)) { t = is_time($0); if (t) have_time = 1; next }
            if (t && is_set($0)) have_set = 1
            next
        }

        # second pass: rewrite
        is_section($0) {
            flush_pending()
            in_time = is_time($0)
            print
            next
        }
        in_time && is_set($0) {
            if (!done) { print key "=" value; done = 1 }
            next
        }
        in_time && !have_set && !done && is_comment($0) {
            print key "=" value; done = 1
            next
        }
        { print }
        END {
            flush_pending()
            if (!have_time) { print "[Time]"; print key "=" value }
        }
    ' "${file}" "${file}"
}

function time_enforce() {
    local tmp key value
    local changed=false

    if [ ! -e "${time_config_file}" ]; then
        message_failure "Missing \"${time_config_file}\" (is ${time_service} installed?)"
        return 1
    fi

    tmp="$(mktemp)"
    cp "${time_config_file}" "${tmp}"
    while IFS='=' read -r key value; do
        time_set_key "${tmp}" "${key}" "${value}" > "${tmp}.new" && mv "${tmp}.new" "${tmp}"
    done < <( time_desired_settings )

    if cmp -s "${tmp}" "${time_config_file}"; then
        message_success "\"${time_config_file}\" already has $(time_desired_settings | tr '\n' ' ')"
        rm -f "${tmp}"
    elif install -m 644 "${tmp}" "${time_config_file}"; then
        message_success "Set $(time_desired_settings | tr '\n' ' ')in \"${time_config_file}\"."
        changed=true
        rm -f "${tmp}"
    else
        message_failure "Failed to write \"${time_config_file}\"."
        rm -f "${tmp}"
        return 1
    fi

    # A drop-in would override what we just wrote
    while IFS='=' read -r key value; do
        if [ "$(time_effective_key "${key}")" != "${value}" ]; then
            message_warning "${key}= is overridden in ${time_config_dropin_dir}/ (effective: \"$(time_effective_key "${key}")\")"
        fi
    done < <( time_desired_settings )

    local tz
    tz="$(timedatectl show --value -p Timezone)"
    if [ "${tz}" = UTC ]; then
        message_success "The timezone is UTC"
    else
        timedatectl set-timezone UTC
        message_success "The timezone was set to UTC"
    fi

    if ${changed} || ! systemctl is-active --quiet ${time_service}; then
        systemctl restart ${time_service}
        message_success "Restarted ${time_service}"
    fi
}

function time_check() {
    local ret=0
    local key value effective

    while IFS='=' read -r key value; do
        effective="$(time_effective_key "${key}")"
        if [ "${effective}" = "${value}" ]; then
            message_success "timesyncd: ${key}=${effective}"
        else
            message_failure "timesyncd: ${key}=\"${effective}\", expected \"${value}\""
            (( ret++ ))
        fi
    done < <( time_desired_settings )

    if systemctl is-active --quiet ${time_service}; then
        message_success "The ${time_service} service is running"
    else
        message_failure "The ${time_service} service is NOT running"
        (( ret++ ))
    fi

	if [ "$(timedatectl show --value --property NTPSynchronized)" = yes ]; then
		message_success "NTP is synchronized"
	else
		message_warning "NTP is not synchronized"
	fi

    local tz
    tz="$(timedatectl show --value -p Timezone)"
    if [ "${tz}" = UTC ]; then
        message_success "The timezone is UTC"
    else
        message_failure "The timezone is \"${tz}\" instead of UTC"
        (( ret++ ))
    fi

    return $(( ret ))
}

function time_policy() {
    cat <<- EOF

    Time synchronization:

        LAST uses an on-site NTP server "${time_ntp_server}" as the primary server and the
        Weizmann Institute's ${time_fallback_ntp_server} as the fallback.

        - The [Time] section of ${time_config_file} should have:
            NTP=${time_ntp_server}
            FallbackNTP=${time_fallback_ntp_server}
            PollIntervalMaxSec=256                              (mounts and PAST)
            PollIntervalMinSec=16 and PollIntervalMaxSec=120    (last0)
          (two servers on the NTP= line are not primary/secondary: timesyncd would
           settle on either one and never fail back)
        - The ${time_service} service should be running

    Time zone:
        - UTC
    
EOF
}
