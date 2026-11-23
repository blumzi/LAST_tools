#!/bin/bash

module_include lib/message
module_include lib/sections
module_include lib/wget

export apt_config_file=/etc/apt/apt.conf
export apt_google_source_list="/etc/apt/sources.list.d/google.list"

sections_register_section "apt" "Configures Apt" "profile network"

function apt_enforce() {
    
    if [ ! -f "${apt_config_file}" ]; then
        mkdir -p "$(dirname "${apt_config_file}")"
        {
            echo 'Acquire::http::Proxy "http://bcproxy.weizmann.ac.il:8080";'
            echo 'Acquire::https::Proxy "http://bcproxy.weizmann.ac.il:8080";'
        } > ${apt_config_file}
        chmod 644 ${apt_config_file}
		message_success "Generated config file ${apt_config_file}"

		message_info "Updating apt ..."
		apt update
    elif [[ "$(grep -s '^Acquire::http::Proxy' "${apt_config_file}")" == *http://bcproxy.weizmann.ac.il:8080* ]] &&
			[[ "$(grep -s '^Acquire::https::Proxy' "${apt_config_file}")" == *http://bcproxy.weizmann.ac.il:8080* ]]; then
			message_success "Config file ${apt_config_file} contains the Weizmann Inst. proxies."
	else
        local tmp
        tmp=$(mktemp)
        {
            grep -Ev '(Acquire::http::Proxy|Acquire::https::Proxy)' "${apt_config_file}"
            echo 'Acquire::http::Proxy "http://bcproxy.weizmann.ac.il:8080";'
            echo 'Acquire::https::Proxy "http://bcproxy.weizmann.ac.il:8080";'
        } > "${tmp}"
        mv "${tmp}" "${apt_config_file}"
        chmod 644 "${apt_config_file}"

		message_success "Fixed config file ${apt_config_file}"

	fi

	local google_keys
	google_keys="$(apt-key list google 2>/dev/null)"

	if [ "${google_keys}" ]; then
		message_success "We have Google's \"Linux Package Signing Keys\" installed"
	else
		if [ "$(wget -o /dev/null -q -O - "https://dl.google.com/linux/linux_signing_key.pub" | apt-key add -)" = OK ]; then
			message_success "Installed Google's \"Linux Package Signing Keys\"."
		else
			message_failure "Failed to install Google's \"Linux Package Signing Keys\"."
		fi
	fi

	if [ -r "${apt_google_source_list}" ]; then
		message_success "We have Google's apt sources list (${apt_google_source_list})"
	else
		echo "deb [arch=amd64] http://dl.google.com/linux/chrome/deb/ stable main" >> "${apt_google_source_list}" 
		message_success "Added Google's apt sources list (${apt_google_source_list})"
	fi

    apt_enforce_vscode

	message_info "Updating apt ..."
	apt update

    apt_enforce_no_auto_upgrades
    apt_enforce_unattended_upgrades
}

function apt_check() {
    local success=false
    
    if [[ "$(grep -s '^Acquire::http::Proxy' ${apt_config_file})" == *http://bcproxy.weizmann.ac.il:8080* ]] &&
        [[ "$(grep -s '^Acquire::https::Proxy' ${apt_config_file})" == *http://bcproxy.weizmann.ac.il:8080* ]]; then
        success=true
    fi

    if ${success}; then
        message_success "Apt proxy is well defined"
    else
        message_failure "Apt proxy is not well defined"
    fi

    local google_keys
    google_keys="$(apt-key list google 2>/dev/null)"

    if [ "${google_keys}" ]; then
        message_success "We have Google's \"Linux Package Signing Keys\" installed"
    else
        message_failure "Missing Google's \"Linux Package Signing Keys\""
    fi

    if [ -r "${apt_google_source_list}" ]; then
        message_success "We have Google's apt source list (${apt_google_source_list})"
    else
        message_failure "Missing Google's apt source list (${apt_google_source_list})"
    fi

    apt_check_vscode

    apt_check_no_auto_upgrades
    apt_check_unattended_upgrades
}

#
# Automatic upgrades are off on the whole fleet (same target as LAST_Ansible
#  roles/last_apt): all four APT::Periodic keys are "0", in 20auto-upgrades and
#  again in 99-last-no-auto-upgrades.  The 99- file is needed because apt.conf.d
#  is read in lexical order and the distro's 10periodic sets
#  Update-Package-Lists back to "1".
#
export -a apt_periodic_keys=( Update-Package-Lists Download-Upgradeable-Packages Unattended-Upgrade AutocleanInterval )
export -a apt_no_auto_upgrades_files=( /etc/apt/apt.conf.d/20auto-upgrades /etc/apt/apt.conf.d/99-last-no-auto-upgrades )
export -a apt_auto_upgrade_timers=( apt-daily.timer apt-daily-upgrade.timer )

#
# Prints the value of APT::Periodic::<key> in apt.conf syntax read from a file
#  (or from 'apt-config dump' via a process substitution).  The last assignment wins.
#
function apt_periodic_value() {
    local file="${1}" key="${2}"

    sed -n -E "s|^[[:space:]]*APT::Periodic::${key}[[:space:]]+\"([^\"]*)\"[[:space:]]*;.*|\1|p" "${file}" 2>/dev/null | tail -1
}

#
# Succeeds if the file sets all the APT::Periodic keys to "0".
#  Comments and the order of the keys do not matter.
#
function apt_periodic_all_zero() {
    local file="${1}" key

    for key in "${apt_periodic_keys[@]}"; do
        [ "$(apt_periodic_value "${file}" "${key}")" = 0 ] || return 1
    done
    return 0
}

function apt_enforce_no_auto_upgrades() {
    local config delivered_config
    delivered_config="$(module_locate files/root/etc/apt/apt.conf.d/20auto-upgrades)"

    for config in "${apt_no_auto_upgrades_files[@]}"; do
        if apt_periodic_all_zero "${config}"; then
            message_success "auto-update: Already disabled (${config})"
        elif install -m 644 "${delivered_config}" "${config}"; then
            message_success "auto-update: Disabled (${config})"
        else
            message_failure "auto-update: Failed to write ${config}"
        fi
    done

    # The timers are masked by the ubuntu-services section (files/ubuntu-services)
}

function apt_check_no_auto_upgrades() {
    local key value ret=0
    local -a bad=()

    for key in "${apt_periodic_keys[@]}"; do
        value="$(apt_periodic_value <(apt-config dump) "${key}")"
        if [ "${value}" != 0 ]; then
            bad+=( "APT::Periodic::${key}=\"${value}\"" )
        fi
    done
    if (( ${#bad[*]} == 0 )); then
        message_success "auto-update: disabled (apt-config: all ${#apt_periodic_keys[*]} APT::Periodic keys are \"0\")"
    else
        message_failure "auto-update: NOT disabled (apt-config: ${bad[*]})"
        (( ret++ ))
    fi

    local timer state
    for timer in "${apt_auto_upgrade_timers[@]}"; do
        state="$(systemctl is-enabled "${timer}" 2>/dev/null)"
        if [ "${state}" = masked ]; then
            message_success "auto-update: \"${timer}\" is masked"
        else
            message_failure "auto-update: \"${timer}\" is ${state:-unknown}, not masked (run: last-tool enforce ubuntu-services)"
            (( ret++ ))
        fi
    done

    return $(( ret ))
}

function dummy_apt_arg_parser() {
	case "${ARGV[0]}" in

	-h|--help)
		apt_helper
		shiftARGV 1
		;;
	esac
}

function dummy_apt_helper() {
    cat <<- EOF

    This is a dummy helper

    Arguments:
     -a|--aaa: The -a arg (with value)
     -b|--bbb: A boolean argument
     -c|--ccc: The -c arg with value

EOF
}

function apt_enforce_vscode() {
    local label=vscode
    local list_file="/etc/apt/sources.list.d/vscode.list"

    if apt-key list 2>/dev/null | grep -q Microsoft; then
        message_success "${label}: We already have the Microsoft key"
    else
        wget ${WGET_OPTIONS} https://packages.microsoft.com/keys/microsoft.asc -O- | apt-key add - >/dev/null 2>&1
        message_success "${label}: Fetched key"
    fi

    if [ -e ${list_file} ]; then
        message_success "${label}: We already have the source list"
    else
        echo "deb [arch=amd64] https://packages.microsoft.com/repos/vscode stable main" > "${list_file}"
        message_success "${label}: Added repository"
    fi
}

function apt_check_vscode() {
    local label=vscode
    local list_file="/etc/apt/sources.list.d/vscode.list"

    if apt-key list 2>/dev/null | grep -q Microsoft; then
        message_success "${label}: We have the Microsoft key"
    else
        message_failure "${label}: We DON'T have the Microsoft key"
    fi

    if [ -e ${list_file} ]; then
        message_success "${label}: We have the source list"
    else
        message_failure "${label}: We DON'T have the source list"
    fi
}


function apt_check_unattended_upgrades() {
    local service="unattended-upgrades"

    local state
    state="$(systemctl is-enabled ${service} 2>/dev/null)"
    case "${state}" in
        masked|disabled)
            message_success "The \"${service}\" service is ${state}."
            ;;
        *)
            message_failure "The \"${service}\" service is NOT disabled (${state:-unknown})"
            return 1
            ;;
    esac
}

function apt_enforce_unattended_upgrades() {
    local service="unattended-upgrades"

    if systemctl stop ${service} && systemctl mask ${service} >/dev/null 2>&1; then
        message_success "Stopped and masked the \"${service}\" service."
        return 0
    else
        message_failure "Failed to stop and mask the \"${service}\" service."
        return 1
    fi
}

function apt_policy() {
    cat <<- EOF

    - We use the Weizmann Institute's apt proxies, both for http and https.  The apt 
       configuration file ${apt_config_file} should reflect this.
    - We need Google's "Linux Package Signing Keys" in order to 'apt install' google packages.
    - We need Google's apt sources list (${apt_google_source_list})
    - We stop and mask the unattended-upgrades service.  The apt-daily and
       apt-daily-upgrade timers are masked by the ubuntu-services section.
    - All four APT::Periodic keys (Update-Package-Lists, Download-Upgradeable-Packages,
       Unattended-Upgrade, AutocleanInterval) are "0", in ${apt_no_auto_upgrades_files[0]}
       and in ${apt_no_auto_upgrades_files[1]} (the latter overrides the distro's 10periodic).

    Automatic updates are $(ansi_underline disabled)
EOF
}
