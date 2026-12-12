#!/usr/bin/env bash
# shellcheck disable=SC2002,SC1090,SC2207,SC2001
#--------------------------------------------------------
# Show Synology Drive number, model and serial number etc
#
# Github: https://github.com/007revad/Synology_drive_info
#--------------------------------------------------------
# SMR drives
# https://www.truenas.com/community/resources/list-of-known-smr-drives.141/
# https://github.com/JoeSchmuck/truenas-smr-check_2025
#---------------------------------------------------------

# SRM only (bundled bash is musl): make api.cgi and drive_info.sh count and pad
# the non-ASCII degree sign the same way. Without a UTF-8 locale ${#var} and
# printf count bytes, but api.cgi slices the table by characters, so the Status
# column came out 2 characters out of place.
[[ "$BASH" == /var/packages/drive_info/target/ui/bin/bash ]] && export LC_ALL=C.UTF-8

# Check script is running as root
if [[ $( whoami ) != "root" ]]; then
    echo -e "\nERROR This script must be run as sudo or root!\n"
    exit 1  # Not running as root
fi

for arg in "$@"; do [[ $arg == "--debug" ]] && debug=yes; done

# Check if script is running in an interactive shell
if [[ -t 1 ]]; then  # Running in terminal
    echo "Running in an interactive shell (user terminal)."
fi

PKG_NAME="drive_info"
PKG_ROOT="/var/packages/${PKG_NAME}"
BIN_DIR="${PKG_ROOT}/target/ui/bin"
#MODULES_DIR="${PKG_ROOT}/target/ui/modules"

# Get DSM build number
build=$(/usr/syno/bin/synogetkeyvalue /etc.defaults/VERSION buildnumber)

# Get DSM major version
dsm=$(/usr/syno/bin/synogetkeyvalue /etc.defaults/VERSION majorversion)
if ! [[ "$dsm" =~ ^[0-9]+$ ]]; then
    echo '{"success":false,"message":"Unable to determine DSM version"}' >&2
    exit 2
fi
if [[ "$dsm" -ge 7 || "$build" -ge 101188 ]]; then
    VAR_DIR="${PKG_ROOT}/var"
else
    VAR_DIR="${PKG_ROOT}/etc"
fi

SCRIPT="${BIN_DIR}/drive_info.sh"
CONF_FILE="${VAR_DIR}/settings.conf"
LOG_FILE="${VAR_DIR}/drive_info.log"
API_LOG_FILE="${VAR_DIR}/api.log"


if [[ ! -f "$CONF_FILE" ]]; then
    touch "$CONF_FILE"
    if [[ "$dsm" -gt 6 || "$build" -ge 101188 ]]; then
        chown drive_info:drive_info "$CONF_FILE"
    fi
    chmod 660 "$CONF_FILE"
fi


# ---------------------------------------------------------------------
# Self-heal file ownership.
#
# bin/ and bin/modules/ are locked to 555 by postinst, which blocks
# create/delete/rename of files inside them - but postinst runs as
# drive_info, not root (confirmed 2026-08-15), so it can never chown
# anything. Every file under bin/ therefore starts out still owned by
# drive_info. An owner can always chmod u+w their own file regardless
# of the containing directory's permissions, then overwrite its
# content in place - confirmed exploitable against conf_lib.sh on
# DS218 2026-08-15 despite bin/ being 555.
#
# Since this script always runs as root (invoked only via
# driveinfo-helper's setuid), it closes that gap on every single
# invocation: chown root:root + re-lock any file that's still
# drive_info-owned. Cheap enough to run unconditionally rather than
# caching a "did we already do this" flag - a handful of stat calls.
#
# Targets are found by globbing bin/ directly. Since both directories 
# are 555 (no new files can be created), globbing what's actually on 
# disk covers every possible overwrite target without trusting content
# that could be the attack itself.
#
# LIMITATION: This cannot protect this script (drive_info.sh)
# itself if it's been replaced before this code runs, the replacement
# executes instead and this check never fires - self-heal logic in the
# original file doesn't help once the original file is gone. This is
# a narrow, accepted gap: the window between postinst completing and
# the first invocation of this script (which happens automatically on
# first page load via getstate). Everything this function iterates
# over is fully self-healing from that point forward; this file itself
# is the one exception.
self_heal() {
    local owner

    # settings.conf is data, not code - root still writes it on every
    # save. 600 rather than 555: no group/other bits at all, since
    # root bypasses the mode entirely and the only thing left to
    # control is whether drive_info can read config values (some are
    # worth keeping off a wider read path even though nothing currently 
    # depends on that confidentiality).
    if [[ -f "$CONF_FILE" ]]; then
        owner="$(stat -c '%U' "$CONF_FILE" 2>/dev/null)"
        #if [[ "$owner" != "root" ]]; then
        if [[ "$owner" != "drive_info" ]]; then
            #chown root:root "$CONF_FILE" 2>/dev/null
            chown drive_info:drive_info "$CONF_FILE" 2>/dev/null
            #chmod 600 "$CONF_FILE" 2>/dev/null
            chmod 660 "$CONF_FILE" 2>/dev/null
            #echo "[$(date '+%Y-%m-%d %H:%M:%S')] Drive_Info: self-heal secured $CONF_FILE (was owned by $owner)" \
            #    >> "${API_LOG_FILE}" 2>/dev/null
        fi
    fi

    # Remove leftover sudoers rule from the pre-setuid-helper design.
    # No longer independently exploitable once the scripts above are
    # root-owned 555 (a NOPASSWD entry pointing at a script the
    # invoking user can't write to isn't itself an escalation path),
    # but it's unnecessary attack surface left behind on an in-place
    # upgrade of an old install, and worth clearing rather than
    # leaving as an inert-but-present entry. Only root can delete
    # anything under /etc/sudoers.d/, so - same as the ownership
    # fixes above - this only works from here, whether invoked via
    # the helper (DSM7) or directly (DSM6).
    SUDOERS_FILE="/etc/sudoers.d/${PKG_NAME}"
    if [[ -f "$SUDOERS_FILE" ]]; then
        rm -f "$SUDOERS_FILE"
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Drive_Info: self-heal removed leftover sudoers file $SUDOERS_FILE" \
            >> "${API_LOG_FILE}" 2>/dev/null
    fi

    # Ensure api.log itself is drive_info-owned, not root-owned. If this
    # function's own writes above are what create api.log for the
    # first time (e.g. postinst's selfheal call on a fresh @appdata,
    # before api.cgi's own touch/chown ever runs), the file is created
    # as root:drive_info - and once that happens, api.cgi's unprivileged
    # chown can never fix it (EPERM: not the owner). Root can always
    # chown here, so fix it unconditionally rather than checking first.
    if [[ -f "$API_LOG_FILE" ]]; then
        chown "${PKG_NAME}:${PKG_NAME}" "$API_LOG_FILE" 2>/dev/null
        chmod 644 "$API_LOG_FILE" 2>/dev/null
    fi
}
if [[ "$dsm" -ge 7 || "$build" -ge 101188 ]]; then self_heal; fi

HELPER_PATH="$PKG_ROOT/target/bin/helper/driveinfo-helper"

lock_tree() {
    local root="$1" p
    [[ -d "$root" && ! -L "$root" ]] || return
    chown root:"${PKG_NAME}" "$root" && chmod 555 "$root" || return
    while IFS= read -r -d '' p; do
        # chown clears setuid/setgid, so the helper must be skipped BEFORE chown
        [[ "$p" == "$HELPER_PATH" ]] && continue
        if [[ -L "$p" ]]; then
            chown -h root:"${PKG_NAME}" "$p" 2>/dev/null
        elif [[ -d "$p" ]]; then
            chown root:"${PKG_NAME}" "$p" 2>/dev/null && chmod 555 "$p" 2>/dev/null
        elif [[ -f "$p" ]]; then
            chown root:"${PKG_NAME}" "$p" 2>/dev/null
            case "$p" in
                *.sh|*.py|*.cgi) chmod 555 "$p" 2>/dev/null ;;
                */smartctl7|*/smartctl-*-static) chmod 555 "$p" 2>/dev/null ;;
                *)               chmod 444 "$p" 2>/dev/null ;;
            esac
        fi
    done < <(find "$root" -xdev -mindepth 1 -print0 | sort -z)
}

if [[ "$dsm" -ge 7 || "$build" -ge 101188 ]]; then
    lock_tree "$PKG_ROOT/target/ui"
    lock_tree "$PKG_ROOT/target/bin"
    # Tripwire: log if the helper has lost its setuid bit
    if [[ -f "$HELPER_PATH" && ! -u "$HELPER_PATH" ]]; then
        echo "[$(date '+%Y-%m-%d %H:%M:%S')] Drive_Info: WARNING helper is not setuid after lock_tree" \
            >> "${API_LOG_FILE}" 2>/dev/null
    fi
fi

if [[ "$1" == "selfheal" ]]; then exit 0; fi


#--------------------------------------------------------
# get_ha_passive: return the passive node's own disk data (including
# system drives) via SYNO.SHA.Util/send_remote_webapi relaying
# SYNO.Storage.CGI.Storage/load_info, plus its hostname/IP/model/DSM
# version via SYNO.SHA.Panel.Overview - combined into one JSON blob for
# api.cgi to parse with jq. Runs early, before the normal (non-HA)
# drive-listing setup below, since none of that is needed here.
#--------------------------------------------------------
if [[ "$1" == "get_ha_passive" ]]; then
    if [[ "$dsm" -le "6" && "$build" -le 25556 ]]; then
        _overview_json=$(synowebapi --exec api=SYNO.SHA.Panel.Overview method=load version=1 2>/dev/null)
        _storage_json=$(synowebapi --exec api=SYNO.SHA.Util method=send_remote_webapi version=1 remote_api="\"SYNO.Storage.CGI.Storage\"" remote_method="\"load_info\"" remote_version=1 2>/dev/null)
        _local_storage_json=$(synowebapi --exec api=SYNO.Storage.CGI.Storage method=load_info version=1 2>/dev/null)
    else
        _overview_json=$(synowebapi -s --exec api=SYNO.SHA.Panel.Overview method=load version=1 2>/dev/null)
        _storage_json=$(synowebapi -s --exec api=SYNO.SHA.Util method=send_remote_webapi version=1 remote_api="\"SYNO.Storage.CGI.Storage\"" remote_method="\"load_info\"" remote_version=1 2>/dev/null)
        _local_storage_json=$(synowebapi -s --exec api=SYNO.Storage.CGI.Storage method=load_info version=1 2>/dev/null)
    fi

    [[ -z "$_overview_json" ]] && _overview_json='{"success":false,"error":"empty_overview_response"}'
    [[ -z "$_storage_json" ]] && _storage_json='{"success":false,"error":"empty_storage_response"}'
    [[ -z "$_local_storage_json" ]] && _local_storage_json='{"success":false,"error":"empty_local_storage_response"}'

    printf '%s\n%s\n%s\n' "$_overview_json" "$_storage_json" "$_local_storage_json" | \
        jq -s '{overview: .[0], storage: .[1], local_storage: .[2]}' 2>/dev/null
    exit 0
fi

# SynoCli Disk Tools links smartctl7 in /usr/local/bin, and the SRM package
# has smartctl7 in this script's own folder. Neither is in the PATH when
# run from the web page or task scheduler
_script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
for _d in /usr/local/bin "$_script_dir"; do
    [[ -n "$_d" ]] && case ":$PATH:" in *":$_d:"*) ;; *) PATH="$PATH:$_d" ;; esac
done
export PATH

# Get smartctl location and check if version 7
if which smartctl7 >/dev/null; then
    # smartmontools 7 from SynoCli Disk Tools is installed
    smartctl=$(which smartctl7)
    smartversion=7
else
    smartctl=$(which smartctl)
    smartversion=6
fi

# Get eunit model and port number
# Only device tree models have syno_slot_mapping so we use different method
# Ensure newly connected ebox has /tmp/eunitinfo_N files
# Create new /tmp/eunitinfo_N files
/usr/syno/sbin/eunit_info


# Check if 1st argument is a DSM language code
if [[ $1 =~ ^(chs|cht|csy|dan|enu|fre|ger|hun|ita|jpn|krn|nld|nor|plk|ptb|ptg|rus|spn|sve|tha|trk)$ ]]; then
    gui_lang="$1"
else
    gui_lang=""
fi

# Load translated strings if running from within the installed package.
# modules/get_text.sh and the texts/ folder won't exist if this script
# is run standalone (e.g. downloaded directly from GitHub), in which
# case fall back to printing the English defaults below.
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
get_text_module="$(dirname "${script_dir}")/modules/get_text.sh"
if [[ -f "${get_text_module}" ]]; then
    source "${get_text_module}" "$gui_lang"
else
    txt() { echo "${3}"; }  # txt SECTION KEY DEFAULT -> just print DEFAULT
fi

not_flash_drive(){ 
    # $1 is /sys/block/sata1 /sys/block/usb1 etc
    # Check if drive is flash drive (not supported by smartctl)
    removable=$(cat "${1}/removable")
    capability=$(cat "${1}/capability")
    if [[ $removable == "1" ]] && [[ $capability == "51" ]]; then
        return 1
    fi
}

# Replaces not_flash_drive(). Returns 0 if the drive is a flash drive.
is_flash_drive(){ 
    # $1 is /sys/block/sata1 /sys/block/usb1 etc
    # Only USB drives can be flash drives. Some internal SATA HDDs report
    # removable=1 and capability=51 (hotplug capable) so check it's USB first.
    is_usb "$1" || return 1
    [[ $(cat "${1}/removable") == "1" && $(cat "${1}/capability") == "51" ]]
}

is_usb(){ 
    # $1 is /dev/sda or /sys/block/sda etc
    if realpath /sys/block/"$(basename "$1")" | grep -q usb; then
        return 0
    else
        return 1
    fi
}

get_esata_title(){ 
    local dev_id="$1"
    # Don't run synowebapi for each eSATA drive
    if [[ -z "$esata_json" ]]; then
        if [[ "$dsm" -le "6" && "$build" -le 25556 ]]; then
            esata_json=$(synowebapi --exec api=SYNO.Core.ExternalDevice.Storage.eSATA method=list version=1 2>/dev/null)
        else
            esata_json=$(synowebapi -s --exec api=SYNO.Core.ExternalDevice.Storage.eSATA method=list version=1 2>/dev/null)
        fi
    fi
    echo "$esata_json" | jq -r --arg dev "$dev_id" '.data.devices[] | select(.dev_id == $dev) | .dev_title'
}

get_drive_num(){ 
    local drive_label usb_drive_label esata_drive_label system_drive_label
    drive_label="$(txt common drive "Drive")"
    usb_drive_label="$(txt common usb_drive "USB Drive")"
    system_drive_label="$(txt common system_drive "System Drive")"
    esata_drive_label="$(txt common esata_drive "eSATA Drive")"
    drive_num=""
    disk_id=""
    disk_cnr=""
    eunit=""
    eunit_num=""
    system_drive=0  # Set to 1 for HD6500 system drives
    location=""
    skip_unused=0  # Set to 1 for drives that are never storage pool members
    # Get Drive number
    # SRM's synodisk (DSM 5.2 based) has no --get_location_form
    if [[ "$dsm" -ge 6 || "$build" -ge 101188 ]]; then
        disk_id=$(synodisk --get_location_form "/dev/$drive" | grep 'Disk id:' | awk '{print $NF}')
        disk_cnr=$(synodisk --get_location_form "/dev/$drive" | grep 'Disk cnr:' | awk '{print $NF}')
    fi

    # Get eunit model and port number
    # Only device tree models have syno_slot_mapping so we use different method
    # /tmp/eunitinfo_2 example contents:
    #  EUnitModel=DX213-2
    #  EUnitDisks=/dev/sdja,/dev/sdjb
    for f in /tmp/eunitinfo_*; do
        if [[ -f "$f" ]]; then
            # Match the whole device name so /dev/sata1 doesn't match /dev/sata13
            if grep -Eq "/dev/${drive}([,[:space:]]|$)" "$f"; then
                eunit="$(get_key_value "$f" EUnitModel)"
                eunit_num="${f##*_}"  # N from /tmp/eunitinfo_N
            fi
        fi
    done

    if [[ $disk_cnr -eq "4" ]] || is_usb "$drive"; then
        # USB drives
        usb_num="$(synousbdisk -info "$drive" | grep '^Name:' | cut -d" " -f4)"
        drive_num="$usb_drive_label $usb_num"
        skip_unused=1
    elif [[ $disk_cnr -eq "8" ]]; then
        # eSATA drives
        #if [[ "$dsm" -le "6" ]]; then  # Might not just be DSM 6. It may be all models that don't have model.dtb
        if ! which syno_slot_mapping >/dev/null; then
            drive_title=$(get_esata_title "$(basename "$drive")")
            disk_id="$(echo "$drive_title" | cut -d" " -f3)"
            disk_id="${disk_id#Disk}"
        fi
        drive_num="$esata_drive_label $disk_id"
        skip_unused=1
    elif [[ $eunit ]]; then
        # Expansion unit drives
        #drive_num="$drive_label $disk_id ($eunit)"
        drive_num="$drive_label $disk_id"
        location="$eunit"
    elif synodisk --enum -t sys | grep -q "/dev/$drive"; then
        # HD6500 system drives
        #drive_num="$drive_label $disk_id"  # Shows 'Drive N' as drive id
        #location="$system_drive_label"     # Shows 'System Drive' as location
        drive_num="$system_drive_label $disk_id"  # Shows 'System Drive N' as drive id
        location=""                               # Empty location
        system_drive=1
        skip_unused=1
    else
        # All other drives
        drive_num="$drive_label $disk_id"
    fi

    # Get PCIe M.2 card model (if the drive is an M.2 SATA drive in a PCIe M.2 card)
    if [[ "$drive" =~ nvc ]]; then
        m2_card="$(synonvme --m2-card-model-get /dev/"$drive")"
        if ! echo "$m2_card" | grep -q 'Not M.2 adapter card'; then
            location="$m2_card"
        fi
    fi
}

get_nvme_num(){ 
    # Get M.2 Drive number
    local label
    label="$(txt common m2_drive "M.2 Drive")"
    pcislot=""
    cardslot=""
    location=""
    skip_unused=0
    if nvme=$(synonvme --get-location "/dev/$drive"); then
        if [[ ! $nvme =~ "PCI Slot: 0" ]]; then
            pcislot="$(echo "$nvme" | cut -d"," -f2 | awk '{print $NF}')-"
        fi
        cardslot="$(echo "$nvme" | awk '{print $NF}')"
    else
        pcislot="$(basename "$drive")"
        cardslot=""
    fi
    drive_num="$label $pcislot$cardslot"

    # Get PCIe M.2 card model (if the drive is in a PCIe M.2 card, not onboard)
    m2_card="$(synonvme --m2-card-model-get /dev/"$drive")"
    if ! echo "$m2_card" | grep -q 'Not M.2 adapter card'; then
        #drive_num="$drive_num ($m2_card)"
        location="$m2_card"
    fi
}

append_pool_hover(){ 
    # Appends "@@<pool label>" to drive_num when the drive is a storage pool
    # member, so api.cgi can turn it into a hover tooltip. Stripped when
    # running in a terminal (no hover there).
    # Drives DSM reports as not used by anything (used_by is empty) and that
    # are not in a pool or SSD cache get "Unused". Skipped for USB, eSATA and
    # system drives, which are never storage pool members.
    local pool_label="${disk_pool_map[$drive]}"
    if [[ -z "$pool_label" && "$skip_unused" != "1" && -n "${disk_unused_map[$drive]}" ]]; then
        pool_label="$(txt common unused "Unused")"
    fi
    [[ -n "$pool_label" ]] && drive_num="${drive_num}@@${pool_label}"
    if [[ -t 1 ]]; then  # Running in terminal
        drive_num="${drive_num%%@@*}"
    fi
}

# A drive being securely erased still has drive_status_key "normal", so the health
# lookups below would show it as Healthy. DSM's load_info instead has is_erasing
# and erase_progress (e.g. "10%") for it, collected into disk_erase_map up front.
# Sets status to "Erasing..N%" and returns 0 if the drive is being erased.
get_erase_status(){
    [[ -z "${disk_erase_map[$drive]+x}" ]] && return 1
    # processing:: shows in blue, like DSM's own Erasing status
    status="processing::$(txt common status_erasing "Erasing")...${disk_erase_map[$drive]}"
    if [[ -t 1 ]]; then         # Running in terminal
        status="${status#*::}"  # Remove 'processing::'
    fi
    return 0
}

get_drive_health(){ 
    local health_status
    status=""

    # Skips the slow per drive webapi call for a drive being erased
    if get_erase_status; then return; fi

    if [[ $1 == "usb" ]]; then
        health_status=$(synousbdisk -info "$drive" | grep '^Status:' | cut -d" " -f2)
    else
        if [[ "$dsm" -le "6" && "$build" -le 25556 ]]; then
            # This works in DSM 6 but takes 31 seconds for 8 drives!
            # The get_drive_health6 method only takes 4 seconds for 8 drives
            health_status=$(synowebapi --exec api="SYNO.Storage.CGI.Smart" method="get_health_info" version="1" device="\"/dev/$drive\"" 2>/dev/null \
                | jq -r '.data.healthInfo.overview.overview_status')
        else
            health_status=$(synowebapi -s --exec api="SYNO.Storage.CGI.Smart" method="get_health_info" version="1" device="\"/dev/$drive\"" 2>/dev/null \
                | jq -r '.data.healthInfo.overview.drive_status_key')
        fi

        # If webapi returned nothing, fall back to DSM 6.1 cache method
        if [[ -z "$health_status" ]] || [[ "$health_status" == "null" ]]; then
            get_drive_health6
            return
        fi
    fi

    case "$health_status" in
        normal|healthy|acceptable)
            # healthy:: shows in green
            status="healthy::$(txt common status_healthy "Healthy")"
            ;;
        unc)
            # warning:: shows in orange/yellow
            status="warning::$(txt common status_warning "Warning")"  # Uncorrectable read errors
            ;;
        warning)
            # warning:: shows in orange/yellow
            status="warning::$(txt common status_warning "Warning")"
            ;;
        critical)
            # critical:: shows in red
            status="critical::$(txt common status_critical "Critical")"
            ;;
        failing)
            # failing:: shows in red
            status="failing::$(txt common status_failing "Failing")"
            ;;
        # TODO: confirm what drive_status_key returns for access error
        # disk_status_access_err = "Access Error" exists in DSM strings
        # but the actual key value is unconfirmed
        #disk_status_access_err)
            # warning:: shows in orange/yellow
        #    status="warning::$(txt common status_access_error "Access Error")"
        #    ;;
        corrupt)
            # critical:: shows in red
            # synousbdisk reports a failed USB disk as "corrupt"; synusbdisk shows it as "USB Crashed disk"
            status="critical::$(txt common status_crashed "Crashed")"
            ;;
        data_detected)
            # critical:: shows in red
            status="critical::$(txt common status_data_detected "Detected")"
            ;;
        disknotsupported)
            # warning:: shows in orange/yellow
            status="warning::$(txt common status_unsupported "Not supported")"
            ;;
        disabled)
            status="$(txt common status_disabled "Disabled")"
            ;;
        unknown)
            status="$(txt common status_unknown "Unknown")"
            ;;
        *)
            status="Unknown ($health_status)"
            ;;
    esac
    if [[ -t 1 ]]; then         # Running in terminal
        status="${status#*::}"  # Remove 'healthy::' etc
    fi
}

# DSM 6's SYNO.Storage.CGI.Smart webapi is non-functional (returns error 104 unconditionally
# regardless of params/version/runner) and so the health status is instead read directly
# from synostoraged's live cache at /run/synostorage/disks/<dev>/{smart,adv_status}
get_drive_health6(){ 
    local cache_dir="/run/synostorage/disks/${drive}"
    local smart adv_status health_status
    status=""

    # Skips the slow per drive webapi call for a drive being erased
    if get_erase_status; then return; fi

    if [[ ! -d "$cache_dir" ]]; then
        #status="unknown::$(txt common status_unknown "Unknown")"
        status="$(txt common status_unknown "Unknown")"
    else
        smart=$(<"${cache_dir}/smart")
        adv_status=$(<"${cache_dir}/adv_status")

        if [[ "$adv_status" == "failing" ]]; then
            health_status="failing"
        elif [[ "$smart" == "fail" || "$adv_status" == "critical" ]]; then
            health_status="critical"
        elif [[ "$adv_status" == "warning" ]]; then
            health_status="warning"
        else
            health_status="healthy"
        fi

        case "$health_status" in
            healthy)
                status="healthy::$(txt common status_healthy "Healthy")"
                ;;
            warning)
                status="warning::$(txt common status_warning "Warning")"
                ;;
            critical)
                status="critical::$(txt common status_critical "Critical")"
                ;;
            failing)
                status="failing::$(txt common status_failing "Failing")"
                ;;
        esac
    fi

    if [[ -t 1 ]]; then         # Running in terminal
        status="${status#*::}"  # Remove 'healthy::' etc
    fi
}

sat_identifies(){ 
    # True if -d sat reads a real ATA identity (PATA drives have no "SATA Version is")
    "$smartctl" -d sat -i /dev/"$drive" 2>/dev/null |\
        grep -E '^(Device Model|Serial Number):' | grep -vq 'No Information Found'
}

detect_dtype(){ 
    # Usage: detect_dtype      Echoes the device type to use with smartctl -d
    #        detect_dtype log  Same, and with --debug shows on stderr which path was taken
    # Default to SAT
    local dtype="sat" info t is_usb_drive="no" show_log=""
    if [[ $1 == "log" && $debug == "yes" ]]; then show_log="yes"; fi

    # Log to stderr because stdout is the returned device type
    dt_log(){ 
        if [[ $show_log == "yes" ]]; then echo "detect_dtype $drive: $*" >&2; fi
    }

    info="$("$smartctl" -i /dev/"$drive" 2>/dev/null)"

    if [[ $show_log == "yes" ]]; then
        if [[ $drive == usb* ]] || is_usb "$drive"; then is_usb_drive="yes"; fi
        dt_log "smartctl: $smartctl (smartversion ${smartversion:-unknown}), USB drive: $is_usb_drive"
        dt_log "smartctl -i says: $("$smartctl" -i /dev/"$drive" 2>&1 |\
            grep -v -e '^smartctl ' -e '^Copyright' -e '^$' | head -n 3 | tr '\n' '|')"
    fi

    # If SAS appears at least once, treat as SCSI
    if grep -q SAS <<< "$info"; then
        dtype="scsi"
        dt_log "'SAS' found in smartctl -i output -> $dtype"
    # Else if SATA appears at least once, treat as SAT
    elif grep -q SATA <<< "$info"; then
        dtype="sat"
        dt_log "'SATA' found in smartctl -i output -> $dtype"
#    # Else if NVMe appears at least once, treat as NVMe
#    elif grep -q NVMe <<< "$info"; then
    # Else if NVMe Version: appears, treat as NVMe
    elif grep -q '^NVMe Version:' <<< "$info"; then
        dtype="nvme"
        dt_log "'NVMe' found in smartctl -i output -> $dtype"
    # Else if a USB drive that is not a real SATA drive, it may be a NVMe drive
    # in a USB enclosure (their bridge chips fake an ATA identity for -d sat).
    # smartctl 7 can read these if told the bridge chip type.
    elif [[ $drive == usb* ]] || is_usb "$drive"; then
        dt_log "no SAS, SATA or NVMe in smartctl -i output, checking USB bridge types"
        if sat_identifies; then
            dt_log "-d sat -i shows an ATA identity"
        else
            dt_log "-d sat -i shows no ATA identity, trying SATA bridge types"
            # SATA drive behind a bridge that needs a specific type
            for t in usbjmicron usbsunplus usbcypress; do
                if "$smartctl" -d "$t" -i /dev/"$drive" 2>/dev/null | grep -q 'SATA Version is'; then
                    dtype="$t"
                    dt_log "-d $t shows 'SATA Version is' -> $dtype"
                    break
                fi
                dt_log "-d $t: no 'SATA Version is'"
            done
        fi
        # Otherwise maybe an NVMe drive in a USB enclosure
        if [[ $dtype == sat ]]; then
            if "$smartctl" -d sat -i /dev/"$drive" 2>/dev/null | grep -q 'SATA Version is'; then
                dt_log "-d sat -i shows 'SATA Version is' -> $dtype"
            else
                dt_log "-d sat -i has no 'SATA Version is', trying NVMe bridge types"
                for t in sntrealtek sntjmicron sntasmedia; do
                    if "$smartctl" -d "$t" -i /dev/"$drive" 2>/dev/null | grep -q '^NVMe Version:'; then
                        dtype="$t"
                        dt_log "-d $t shows 'NVMe Version:' -> $dtype"
                        break
                    fi
                    dt_log "-d $t: no 'NVMe Version:'"
                done
                [[ $dtype == sat ]] && dt_log "no bridge type worked, using default $dtype"
            fi
        fi
    else
        dt_log "not a USB drive and no SAS, SATA or NVMe in smartctl -i output, using default $dtype"
    fi
    echo "$dtype"
}

c2f(){ 
    # Celsius to Fahrenheit 
    # F = (C x 9/5) + 32
    local a b d f

    a=$(echo "${1%.*}" | awk '{print ($1 * 1.8)}')
    #echo "a: $a"  # debug

    if [[ $1 == *.* ]]; then
        d="${1##*.}"
    fi
    if [[ ${#d} -eq 1 ]]; then
        b=$(echo "${1##*.}" | awk '{print (($1 * 1.8) / 10)}')
    elif [[ ${#d} -eq 2 ]]; then
        b=$(echo "${1##*.}" | awk '{print (($1 * 1.8) / 100)}')
    elif [[ ${#d} -eq 3 ]]; then
        b=$(echo "${1##*.}" | awk '{print (($1 * 1.8) / 1000)}')
    fi
    #echo "b: $b"  # debug

    if [[ -n $b ]]; then
        f=$(echo "$a" "$b" | awk '{print (($1 + $2) + 32)}')
    else
        f=$(echo "$a" | awk '{print ($1 + 32)}')
    fi
    #echo "f: $f"  # debug

    fahrenheit="$f"
}

get_drive_temp(){ 
    local raw celsius fahrenheit_rounded
    # Tempeture is a Synology typo in synodisk output
    raw=$(synodisk --info /dev/"$drive" | grep 'Tempeture' | cut -d" " -f3)
    celsius="${raw%.*}"  # Remove decimal places that are always .00
    if ! [[ "$celsius" =~ ^[0-9]+$ ]]; then
        # synodisk gave no temperature (e.g. USB drives on SRM), so use smartctl
        # ATA: attribute 190/194 raw value, NVMe: "Temperature: 35 Celsius",
        # SCSI: "Current Drive Temperature: 35 C"
        celsius=$("$smartctl" -A -d "${drive_type:-auto}" /dev/"$drive" 2>/dev/null | awk '
            $1 ~ /^(190|194)$/ && $2 ~ /Temperature/ {print $10; exit}
            /^Temperature:/ {print $2; exit}
            /^Current Drive Temperature:/ {print $4; exit}')
    fi
    if ! [[ "$celsius" =~ ^[0-9]+$ ]]; then
        temp="-"
        return
    fi
    c2f "$celsius"
    fahrenheit_rounded=$(printf '%.0f' "$fahrenheit")
    temp="${celsius}°C / ${fahrenheit_rounded}°F"
}

get_drive_size(){ 
    #local size_tb size_gb size_mb size_bytes sector_size
    local size_tb size_gb size_mb size_bytes size_sectors
    size_tb="$(txt common size_tb "TiB")"
    size_gb="$(txt common size_gb "GiB")"
    size_mb="$(txt common size_mb "MiB")"

    # Format total size (auto TiB/GiB/MiB)
    size_sectors="$(cat /sys/block/"$drive"/size)"
    # Linux's /sys/block/<disk>/size is always counted in 512-byte units,
    # even on native 4Kn drives where logical_block_size reports 4096
    #sector_size="$(cat "/sys/block/$drive/queue/logical_block_size")"
    #size_bytes=$(( size_sectors * sector_size ))
    size_bytes=$(( size_sectors * 512 ))
    size=$(awk -v b="$size_bytes" -v tib_u="$size_tb" -v gib_u="$size_gb" -v mib_u="$size_mb" 'BEGIN {
        tib = b / (1024^4)
        gib = b / (1024^3)
        mib = b / (1024^2)
        if (tib >= 1)      { printf "%.1f %s", tib, tib_u }
        else if (gib >= 1) { printf "%.1f %s", gib, gib_u }
        else               { printf "%.1f %s", mib, mib_u }
    }')
}

check_drive_smr(){ 
    # https://www.truenas.com/community/resources/list-of-known-smr-drives.141/
    local smr_type vendor model
    local smr_drive_list_file="/var/packages/drive_info/target/ui/bin/smr_drive_list.txt"
    local ha_smr_drive_list_file="/var/packages/drive_info/target/ui/bin/ha-smr_drive_list.txt"
    local hm_smr_drive_list_file="/var/packages/drive_info/target/ui/bin/hm-smr_drive_list.txt"

    model=$(cat "/sys/block/$drive/device/model" | xargs)
    vendor=$(cat "/sys/block/$drive/device/vendor" 2>/dev/null | xargs)
    smr_check="$($smartctl -d "$drive_type" --identify=wb /dev/"$drive" | grep Zoned | awk '{print $3}')"
    if [[ "$smr_check" == "0x1b" || "$smr_check" == "0x01b" ]]; then
        smr_type="HA-SMR"
    elif [[ "$smr_check" == "0x10b" ]]; then
        #smr_type="DM-SMR"
        smr_type="SMR"
    elif grep -qFf "$ha_smr_drive_list_file" <<< "$model" \
        || grep -qFf "$ha_smr_drive_list_file" <<< "$vendor$model"; then
        smr_type="HA-SMR"
    elif grep -qFf "$hm_smr_drive_list_file" <<< "$model" \
        || grep -qFf "$hm_smr_drive_list_file" <<< "$vendor$model"; then
        smr_type="HM-SMR"
    elif grep -qFf "$smr_drive_list_file" <<< "$model" \
        || grep -qFf "$smr_drive_list_file" <<< "$vendor$model"; then
        #smr_type="DM-SMR"
        smr_type="SMR"
    #else
    #    echo "may be HM-SMR... ???"
    fi
    
    echo "$smr_type"
}

fixdrivemodel(){ 
    local hdmodel="$1"

    # Remove " 00Y" from end of Samsung/Lenovo SSDs  # Github issue #13
    if [[ $hdmodel =~ MZ.*' 00Y' ]]; then
        hdmodel=$(printf "%s" "$hdmodel" | sed 's/ 00Y.*//')
    fi

    # Brands that return "BRAND <model>" and need "BRAND " removed.
    if [[ $hdmodel =~ ^[A-Za-z]{3,7}' '.* ]]; then
        # See  Smartmontools database in /var/lib/smartmontools/drivedb.db
        hdmodel=${hdmodel#"WDC "}       # Remove "WDC " from start of model name
        hdmodel=${hdmodel#"HGST "}      # Remove "HGST " from start of model name
        hdmodel=${hdmodel#"TOSHIBA "}   # Remove "TOSHIBA " from start of model name

        # Chinese brand?
        hdmodel=${hdmodel#"HCST "}      # Remove "HCST " from start of model name. Issue #389

        # Old drive brands
        hdmodel=${hdmodel#"Hitachi "}   # Remove "Hitachi " from start of model name
        hdmodel=${hdmodel#"SAMSUNG "}   # Remove "SAMSUNG " from start of model name
        hdmodel=${hdmodel#"FUJISTU "}   # Remove "FUJISTU " from start of model name
        
        # Remove any leading spaces
        hdmodel=$(echo "$hdmodel" | sed -e 's/^[[:space:]]*//')
    elif [[ $hdmodel =~ ^'APPLE HDD '.* ]]; then
        # Old drive brands
        hdmodel=${hdmodel#"APPLE HDD "} # Remove "APPLE HDD " from start of model name
        
        # Remove any leading spaces
        hdmodel=$(echo "$hdmodel" | sed -e 's/^[[:space:]]*//')
    fi

    echo "$hdmodel"
}

# Fetch storage pool info once, up front, so both the drive table (pool-membership
# hover) and get_volume_info() (member-disks hover) can reuse the same data
# instead of each calling synowebapi separately.
if [[ "$dsm" -le "6" && "$build" -le 25556 ]]; then
    storage_json=$(synowebapi --exec api=SYNO.Storage.CGI.Storage method=load_info version=1 2>/dev/null)
else
    storage_json=$(synowebapi -s --exec api=SYNO.Storage.CGI.Storage method=load_info version=1 2>/dev/null)
fi
if [[ -z "$storage_json" ]] || ! echo "$storage_json" | jq -e '.success' >/dev/null 2>&1; then
    storage_json=""
fi

# Pool number as Storage Manager shows it. Script-created pools (e.g. NVMe)
# can have a num_id that duplicates another pool's, so prefer the id's reuse_N suffix.
pool_number(){
    if [[ "$1" =~ _([0-9]+)$ ]]; then echo "${BASH_REMATCH[1]}"; else echo "$2"; fi
}

# Build disk id -> storage pool label (e.g. "sata1" -> "Storage Pool 1")
declare -A disk_pool_map
if [[ -n "$storage_json" ]]; then
    pool_label_prefix="$(txt common storage_pool "Storage Pool")"
    while IFS='|' read -r pool_id pool_num_id pool_disks_raw; do
        pool_num_id="$(pool_number "$pool_id" "$pool_num_id")"
        IFS=',' read -ra _pool_disk_ids <<< "$pool_disks_raw"
        for _did in "${_pool_disk_ids[@]}"; do
            [[ -z "$_did" ]] && continue
            disk_pool_map["$_did"]="$pool_label_prefix $pool_num_id"
        done
    done < <(echo "$storage_json" | jq -r '.data.storagePools[] | "\(.id)|\(.num_id)|\(.disks | join(","))"')
fi

# Also map hot spare disks to the pool they protect (e.g. "sata6" -> "Storage Pool 1 Hot Spare").
# A pool lists its hot spares in storagePools[].spares[] as {"id":"sata6","path":"/dev/sata6"}
# (checked on DSM 7; DSM 6 samples only had empty spares arrays).
if [[ -n "$storage_json" ]]; then
    hotspare_label="$(txt common hotspare "Hot Spare")"
    while IFS='|' read -r pool_id pool_num_id spare_ids_raw; do
        pool_num_id="$(pool_number "$pool_id" "$pool_num_id")"
        [[ -z "$spare_ids_raw" ]] && continue
        IFS=',' read -ra _spare_ids <<< "$spare_ids_raw"
        for _did in "${_spare_ids[@]}"; do
            [[ -z "$_did" ]] && continue
            disk_pool_map["$_did"]="$pool_label_prefix $pool_num_id $hotspare_label"
        done
    done < <(echo "$storage_json" | jq -r '.data.storagePools[]? | "\(.id)|\(.num_id)|\((.spares // []) | map(.id) | join(","))"')
fi

# Also map SSD cache disks to their volume (e.g. "nvme0n1" -> "Volume 1 Cache")
if [[ -n "$storage_json" ]]; then
    cache_label_prefix="$(txt common cache "Cache")"
    volume_label_prefix="$(txt common volume "Volume")"
    while IFS='|' read -r vol_num_id cache_disks_raw; do
        [[ -z "$cache_disks_raw" ]] && continue
        IFS=',' read -ra _cache_disk_ids <<< "$cache_disks_raw"
        for _did in "${_cache_disk_ids[@]}"; do
            [[ -z "$_did" ]] && continue
            disk_pool_map["$_did"]="$volume_label_prefix $vol_num_id $cache_label_prefix"
        done
    done < <(echo "$storage_json" | jq -r '
        ((.data.ssdCaches // []) | map({(.id): (.disks // [])}) | add // {}) as $cache_by_id |
        (.data.volumes // [])[] |
        select(.cache != null and .cache.id != null and .cache.id != "") |
        "\(.num_id)|\(($cache_by_id[.cache.id] // []) | join(","))"
    ')
fi

# Build the set of disks DSM reports as not used by anything (e.g. a drive
# freed by removing an SSD cache). DSM's disks[] entry has used_by set to the
# pool id for pool members and "" for an unused drive (checked on DSM 7 with a
# drive left over from a removed cache).
declare -A disk_unused_map
if [[ -n "$storage_json" ]]; then
    while IFS= read -r _did; do
        [[ -n "$_did" ]] && disk_unused_map["$_did"]=1
    done < <(echo "$storage_json" | jq -r '.data.disks[]? | select((.used_by // "") == "") | .id')
fi

# Build disk id -> erase progress for drives DSM is securely erasing (e.g.
# "sata3" -> "10%"). load_info has is_erasing true, action_status.action_name
# "erase" and erase_progress "10%" for such a drive, while its drive_status_key
# stays "normal". The progress is empty if DSM gives none.
declare -A disk_erase_map
if [[ -n "$storage_json" ]]; then
    while IFS='|' read -r _did _pct; do
        [[ -n "$_did" ]] && disk_erase_map["$_did"]="$_pct"
    done < <(echo "$storage_json" | jq -r '.data.disks[]? | select(.is_erasing == true or .action_status.action_name == "erase") | "\(.id)|\(.erase_progress // .action_status.action_progress // "")"')
fi

# Add drives to drives array
for d in /sys/block/*; do
    # $d is /sys/block/sata1 etc
    case "$(basename "${d}")" in
        sd*|hd*)
            if [[ $d =~ [hs]d[a-z][a-z]?$ ]]; then
                if is_usb "$d"; then
                    #if not_flash_drive "$d"; then  # Add USB drives except flash drives
                        usbs+=("$(basename "${d}")")
                    #fi
                else
                    drives+=("$(basename "${d}")")  # Add all other drives
                fi
            fi
        ;;
        sata*|sas*)
            if [[ $d =~ (sas|sata)[0-9][0-9]?[0-9]?$ ]]; then
                drives+=("$(basename "${d}")")
            fi
        ;;
        nvme*)
            if [[ $d =~ nvme[0-9][0-9]?n[0-9][0-9]?$ ]]; then
                nvmes+=("$(basename "${d}")")
            fi
        ;;
        nvc*)  # M.2 SATA drives (in PCIe card only?)
            if [[ $d =~ nvc[0-9][0-9]?$ ]]; then
                nvcs+=("$(basename "${d}")")
            fi
        ;;
        usb*)
            if [[ $d =~ usb[0-9]?[0-9]?$ ]]; then
                #if not_flash_drive "$d"; then  # Add USB drives except flash drives
                    usbs+=("$(basename "${d}")")
                #fi
            fi
        ;;
    esac
done

# Sort drives array numerically/version-aware
# SRM's BusyBox sort has no -V (version sort). Use it when it works, otherwise
# zero-pad every number in each line, sort, then remove the padding key.
# Reads lines on stdin, writes them sorted on stdout.
sort_v(){
    if echo | sort -V >/dev/null 2>&1; then
        sort -V
        return
    fi
    local line rest key
    while IFS= read -r line; do
        key=""
        rest="$line"
        while [[ $rest =~ ^([^0-9]*)([0-9]+)(.*)$ ]]; do
            key+="${BASH_REMATCH[1]}$(printf '%010d' "$((10#${BASH_REMATCH[2]}))")"
            rest="${BASH_REMATCH[3]}"
        done
        printf '%s\t%s\n' "${key}${rest}" "$line"
    done | sort | cut -f2-
}

IFS=$'\n' drives=($(printf '%s\n' "${drives[@]}" | sort_v))
IFS=$'\n' nvmes=($(printf '%s\n' "${nvmes[@]}" | sort_v))
IFS=$'\n' nvcs=($(printf '%s\n' "${nvcs[@]}" | sort_v))
IFS=$'\n' usbs=($(printf '%s\n' "${usbs[@]}" | sort_v))

# Pad $1 with spaces on the right to $2 characters. Result is in REPLY.
# printf's %-Ns pads by bytes, not characters, so a row containing a multibyte
# character (the degree sign in "28°C / 82°F") came out too short. api.cgi
# slices the columns by character, so the first letter of the Status column
# was cut off ("ealthy::Healthy") when the temperature column differed in width.
padr(){ 
    local _pad=$(( $2 - ${#1} )) _sp
    REPLY="$1"
    if (( _pad > 0 )); then
        printf -v _sp '%*s' "$_pad" ''
        REPLY+="$_sp"
    fi
}

# Print one table row. Arguments are width1 value1 width2 value2 ...
# Columns are separated by 2 spaces.
print_row(){ 
    local _out="" _sep=""
    while (( $# >= 2 )); do
        padr "$2" "$1"
        _out+="${_sep}${REPLY}"
        _sep="  "
        shift 2
    done
    printf '%s\n' "$_out"
}

# Row order in the drive table:
#   1 HDD/SSD with no location (internal drives, by drive id), then HD6500 system drives
#   2 HDD/SSD with a location (expansion units, by unit number then drive id)
#   3 M.2 with no location
#   4 M.2 with a location (M.2 in a PCIe card)
#   5 eSATA and USB
# Each row gets a key "<group> <unit> <drive id> <row index>" which sort_v sorts
# with the numbers compared as numbers. The row index is always the last word.
# $1 = group, $2 = expansion unit number (group 2) or 1 for a system drive (group 1).
# System drives are placed by this flag, not by comparing "System Drive N" with
# "Drive N", because the translated names don't sort the same in every language.
add_sort_key(){
    sortkeys+=("$1 ${2:-0} ${drive_num%%@@*} $(( ${#ids[@]} - 1 ))")
}

# HDDs, SSDs and NVMe drives combined into one table
if [[ "${#drives[@]}" -gt 0 ]] || [[ "${#nvmes[@]}" -gt 0 ]] ||\
        [[ "${#nvcs[@]}" -gt 0 ]] || [[ "${#usbs[@]}" -gt 0 ]]; then
    hdr_id="$(txt common id "ID")"
    hdr_num="$(txt common drive_id "Drive ID")"
    hdr_location="$(txt common location "Location")"
    hdr_model="$(txt common model "Model")"
    hdr_size="$(txt common size "Size")"
    hdr_smr="$(txt common smr "SMR")"
    hdr_fw="$(txt common firmware "Firmware")"
    hdr_serial="$(txt common serial_number "Serial Number")"
    hdr_temp="$(txt common temperature "Temperature")"
    #hdr_temp="$(txt common temperature "°C")"
    hdr_status="$(txt common status "Status")"

    w_id=${#hdr_id}
    w_num=${#hdr_num}
    w_location=${#hdr_location}
    w_model=${#hdr_model}
    w_size=${#hdr_size}
    w_smr=${#hdr_smr}
    w_fw=${#hdr_fw}
    w_serial=${#hdr_serial}
    w_temp=${#hdr_temp}
    w_status=${#hdr_status}

    for drive in "${drives[@]}"; do
        smr=""
        get_drive_num
        append_pool_hover
        if [[ "$dsm" -le "6" && "$build" -le 25556 ]]; then
            get_drive_health6
        else
            get_drive_health
        fi
        model=$(cat "/sys/block/$drive/device/model" | xargs)
        serial=$(cat "/sys/block/$drive/device/syno_disk_serial" | xargs)
        # Decide device type (sat/scsi) via detect_dtype()
        drive_type=$(detect_dtype log)
        if [[ -z "$serial" ]]; then
            serial=$("$smartctl" -i -d "$drive_type" /dev/"$drive" | grep Serial | cut -d":" -f2 | xargs)
        fi
        # SATA/NVMe report "Firmware Version:", SCSI/SAS report "Revision:"
        firmware=$("$smartctl" -i -d "$drive_type" /dev/"$drive" | awk -F: '/^(Firmware Version|Revision):/ {print $2; exit}' | xargs)

        get_drive_size
        smr=$(check_drive_smr)
        get_drive_temp

        ids+=("$drive"); nums+=("$drive_num"); locations+=("$location"); models+=("$model"); sizes+=("$size"); smrs+=("$smr"); fws+=("$firmware"); serials+=("$serial"); temps+=("$temp"); statuses+=("$status")
        if   [[ $disk_cnr == "8" ]]; then add_sort_key 5                  # eSATA
        elif [[ -n $location ]];     then add_sort_key 2 "$eunit_num"     # Expansion unit
        else                              add_sort_key 1 "$system_drive"  # Internal, then system
        fi
        (( ${#drive}     > w_id       )) && w_id=${#drive}
        (( ${#drive_num} > w_num      )) && w_num=${#drive_num}
        (( ${#location}  > w_location )) && w_location=${#location}
        (( ${#model}     > w_model    )) && w_model=${#model}
        (( ${#size}      > w_size     )) && w_size=${#size}
        (( ${#smr}       > w_smr      )) && w_smr=${#smr}
        (( ${#firmware}  > w_fw       )) && w_fw=${#firmware}
        (( ${#serial}    > w_serial   )) && w_serial=${#serial}
        (( ${#temp}      > w_temp     )) && w_temp=${#temp}
        (( ${#status}    > w_status   )) && w_status=${#status}
    done

    for drive in "${nvmes[@]}"; do
        smr=""
        get_nvme_num
        append_pool_hover
        if [[ "$dsm" -le "6" && "$build" -le 25556 ]]; then
            get_drive_health6
        else
            get_drive_health
        fi
        model=$(cat "/sys/block/$drive/device/model" | xargs)
        serial=$(cat "/sys/block/$drive/device/serial" | xargs)
        [[ -z "$serial" ]] && serial=$("$smartctl" -i -d sat /dev/"$drive" | grep Serial | cut -d":" -f2 | xargs)
        firmware=$("$smartctl" -i -d nvme /dev/"$drive" | grep Firmware | cut -d":" -f2 | xargs)

        get_drive_size
        get_drive_temp

        ids+=("$drive"); nums+=("$drive_num"); locations+=("$location"); models+=("$model"); sizes+=("$size"); smrs+=("$smr"); fws+=("$firmware"); serials+=("$serial"); temps+=("$temp"); statuses+=("$status")
        if [[ -n $location ]]; then add_sort_key 4; else add_sort_key 3; fi  # M.2
        (( ${#drive}     > w_id       )) && w_id=${#drive}
        (( ${#drive_num} > w_num      )) && w_num=${#drive_num}
        (( ${#location}  > w_location )) && w_location=${#location}
        (( ${#model}     > w_model    )) && w_model=${#model}
        (( ${#size}      > w_size     )) && w_size=${#size}
        (( ${#smr}       > w_smr      )) && w_smr=${#smr}
        (( ${#firmware}  > w_fw       )) && w_fw=${#firmware}
        (( ${#serial}    > w_serial   )) && w_serial=${#serial}
        (( ${#temp}      > w_temp     )) && w_temp=${#temp}
        (( ${#status}    > w_status   )) && w_status=${#status}
    done

    for drive in "${nvcs[@]}"; do
        smr=""
        get_drive_num
        append_pool_hover
        if [[ "$dsm" -le "6" && "$build" -le 25556 ]]; then
            get_drive_health6
        else
            get_drive_health
        fi
        model=$(cat "/sys/block/$drive/device/model" | xargs)
        serial=$(cat "/sys/block/$drive/device/syno_disk_serial" | xargs)
        [[ -z "$serial" ]] && serial=$("$smartctl" -i -d sat /dev/"$drive" | grep Serial | cut -d":" -f2 | xargs)
        firmware=$("$smartctl" -i -d sat /dev/"$drive" | grep Firmware | cut -d":" -f2 | xargs)

        get_drive_size
        get_drive_temp

        ids+=("$drive"); nums+=("$drive_num"); locations+=("$location"); models+=("$model"); sizes+=("$size"); smrs+=("$smr"); fws+=("$firmware"); serials+=("$serial"); temps+=("$temp"); statuses+=("$status")
        if [[ -n $location ]]; then add_sort_key 4; else add_sort_key 3; fi  # M.2 SATA
        (( ${#drive}     > w_id       )) && w_id=${#drive}
        (( ${#drive_num} > w_num      )) && w_num=${#drive_num}
        (( ${#location}  > w_location )) && w_location=${#location}
        (( ${#model}     > w_model    )) && w_model=${#model}
        (( ${#size}      > w_size     )) && w_size=${#size}
        (( ${#smr}       > w_smr      )) && w_smr=${#smr}
        (( ${#firmware}  > w_fw       )) && w_fw=${#firmware}
        (( ${#serial}    > w_serial   )) && w_serial=${#serial}
        (( ${#temp}      > w_temp     )) && w_temp=${#temp}
        (( ${#status}    > w_status   )) && w_status=${#status}
    done

    for drive in "${usbs[@]}"; do
        smr=""
        get_drive_num
        skip_unused=1  # USB drives are never storage pool members
        append_pool_hover
        get_drive_health usb

        flash=no
        is_flash_drive "/sys/block/$drive" && flash=yes

        if [[ $flash == yes ]]; then
            # smartctl can't read flash drives, so use sysfs and skip the probes
            model=$(cat "/sys/block/$drive/device/model" 2>/dev/null | xargs)
            firmware=$(cat "/sys/block/$drive/device/rev" 2>/dev/null | xargs)
            smr=""
            serial="-"
            temp="-"
        else
            # Decide device type (sat/scsi) via detect_dtype()
            drive_type=$(detect_dtype log)

            #model=$(cat "/sys/block/$drive/device/model" | xargs)
            model=$("$smartctl" -i -d "$drive_type" /dev/"$drive" | grep '^Device Model:' | cut -d":" -f2 | xargs)
            model=$(fixdrivemodel "$model")

            serial=$(cat "/sys/block/$drive/device/syno_disk_serial" | xargs)
            if [[ -z "$serial" ]]; then
                serial=$("$smartctl" -i -d "$drive_type" /dev/"$drive" | grep Serial | cut -d":" -f2 | xargs)
            fi
            # SATA/NVMe report "Firmware Version:", SCSI/SAS report "Revision:"
            firmware=$("$smartctl" -i -d "$drive_type" /dev/"$drive" | awk -F: '/^(Firmware Version|Revision):/ {print $2; exit}' | xargs)
            if [[ $drive_type == snt* ]]; then
                # NVMe drive in a USB enclosure. sysfs only has the bridge chip's fake serial
                nvme_info="$("$smartctl" -i -d "$drive_type" /dev/"$drive" 2>/dev/null)"
                nvme_model="$(awk -F: '/^Model Number:/ {print $2; exit}' <<< "$nvme_info" | xargs)"
                nvme_serial="$(awk -F: '/^Serial Number:/ {print $2; exit}' <<< "$nvme_info" | xargs)"
                nvme_fw="$(awk -F: '/^Firmware Version:/ {print $2; exit}' <<< "$nvme_info" | xargs)"
                [[ -n $nvme_model ]] && model="$(fixdrivemodel "$nvme_model")"
                [[ -n $nvme_serial ]] && serial="$nvme_serial"
                [[ -n $nvme_fw ]] && firmware="$nvme_fw"
            fi
            smr=$(check_drive_smr)
            get_drive_temp
        fi

        get_drive_size

        ids+=("$drive"); nums+=("$drive_num"); locations+=("$location"); models+=("$model"); sizes+=("$size"); smrs+=("$smr"); fws+=("$firmware"); serials+=("$serial"); temps+=("$temp"); statuses+=("$status")
        add_sort_key 5  # USB
        (( ${#drive}     > w_id       )) && w_id=${#drive}
        (( ${#drive_num} > w_num      )) && w_num=${#drive_num}
        (( ${#location}  > w_location )) && w_location=${#location}
        (( ${#model}     > w_model    )) && w_model=${#model}
        (( ${#size}      > w_size     )) && w_size=${#size}
        (( ${#smr}       > w_smr      )) && w_smr=${#smr}
        (( ${#firmware}  > w_fw       )) && w_fw=${#firmware}
        (( ${#serial}    > w_serial   )) && w_serial=${#serial}
        (( ${#temp}      > w_temp     )) && w_temp=${#temp}
        (( ${#status}    > w_status   )) && w_status=${#status}
    done

    sep_len=$(( w_id + 2 + w_num + 2 + w_location + 2 + w_model + 2 + w_size + 2 + w_smr + 2 + w_fw + 2 + w_serial + 2 + w_temp + 2 + w_status ))
    echo ""
    printf '%*s\n' "$sep_len" '' | tr ' ' '-'
    print_row "$w_id" "${hdr_id}" "$w_num" "${hdr_num}" "$w_location" "${hdr_location}" "$w_model" "${hdr_model}" \
        "$w_size" "${hdr_size}" "$w_smr" "${hdr_smr}" "$w_fw" "${hdr_fw}" "$w_serial" "${hdr_serial}" "$w_temp" "${hdr_temp}" "$w_status" "${hdr_status}"
    printf '%*s\n' "$sep_len" '' | tr ' ' '-'
    while IFS= read -r _key; do
        i="${_key##* }"  # Row index is the last word of the sort key
        print_row "$w_id" "${ids[$i]}" "$w_num" "${nums[$i]}" "$w_location" "${locations[$i]}" "$w_model" "${models[$i]}" \
            "$w_size" "${sizes[$i]}" "$w_smr" "${smrs[$i]}" "$w_fw" "${fws[$i]}" "$w_serial" "${serials[$i]}" "$w_temp" "${temps[$i]}" "$w_status" "${statuses[$i]}"
    done < <(printf '%s\n' "${sortkeys[@]}" | sort_v)
fi

echo ""

# Reads finish= (minutes) and speed= (KiB/s) from /proc/mdstat for the pool's
# own md devices. $1 = pool id. Prints "<seconds> <KiB/s>" for the first md
# device that is syncing, or nothing.
md_progress(){
    local pool_id="$1" md out
    while IFS= read -r md; do
        [[ -z "$md" ]] && continue
        out=$(awk -v md="$md" '
            $1 == md && $2 == ":" { inmd = 1; next }
            inmd && NF == 0       { exit }
            inmd && /finish=/     {
                f = $0; s = $0
                sub(/.*finish=/, "", f); sub(/min.*/, "", f)
                sub(/.*speed=/, "", s);  sub(/K\/sec.*/, "", s)
                printf "%d %d", f * 60, s
                exit
            }
        ' /proc/mdstat)
        if [[ -n "$out" ]]; then
            echo "$out"
            return
        fi
    done < <(echo "$storage_json" | jq -r --arg id "$1" \
        '.data.storagePools[] | select(.id == $id) | .raids[]?.raidPath // empty | ltrimstr("/dev/")')
}

# Volume information table
get_volume_info(){ 
    local storage_json="$storage_json"
    if [[ -z "$storage_json" ]] || ! echo "$storage_json" | jq -e '.success' >/dev/null 2>&1; then
        return 1
    fi

    # Build disk id -> friendly name lookup (e.g. "sata1" -> "Drive 3")
    declare -A disk_name_map
    while IFS='|' read -r disk_id disk_name; do
        disk_name_map["$disk_id"]="$disk_name"
    done < <(echo "$storage_json" | jq -r '.data.disks[]? | "\(.id)|\(.name)"')

    # Build pool lookup: pool id -> num_id, pool status, RAID device_type and member disks
    declare -A pool_num pool_status_map pool_pct_map pool_devtype_map pool_disks_map pool_remain_map pool_step_map
    while IFS='|' read -r pool_id pool_num_id pool_st pool_scrub pool_pct pool_devtype pool_remain pool_cur pool_total pool_disks_raw; do
        pool_num["$pool_id"]="$(pool_number "$pool_id" "$pool_num_id")"
        local scrub_suffix=""
        [[ "$pool_scrub" == "scrubbing" ]] && scrub_suffix=" - $(txt common status_data_scrubbing "Data Scrubbing")"
        pool_status_map["$pool_id"]="${pool_st}${scrub_suffix}"
        pool_pct_map["$pool_id"]="$pool_pct"
        pool_devtype_map["$pool_id"]="$pool_devtype"
        pool_remain_map["$pool_id"]="$pool_remain"
        pool_step_map["$pool_id"]="${pool_cur}/${pool_total}"

        # Translate raw disk ids (e.g. sata1) to friendly names (e.g. Drive 3)
        #local disk_ids=() disk_names=() did joined=""
        local disk_ids=() did joined=""
        IFS=',' read -ra disk_ids <<< "$pool_disks_raw"
        for did in "${disk_ids[@]}"; do
            [[ -z "$did" ]] && continue
            [[ -n "$joined" ]] && joined+=", "
            joined+="${disk_name_map[$did]:-$did}"
        done
        pool_disks_map["$pool_id"]="$joined"
    done < <(echo "$storage_json" | jq -r '.data.storagePools[] | "\(.id)|\(.num_id)|\(.status)|\(.scrubbingStatus // "")|\(.progress.percent // "-1")|\(.device_type // "")|\(.progress.remaining_time // 0)|\(.progress.cur_step // 0)|\(.progress.total_step // 0)|\(.disks | join(","))"')

    local hdr_vol hdr_fs hdr_pool hdr_raid hdr_size hdr_pct hdr_status hdr_pool_status
    hdr_vol="$(txt common volume "Volume")"
    hdr_fs="$(txt common file_system "File System")"
    hdr_pool="$(txt common storage_pool "Storage Pool")"
    hdr_raid="$(txt common raid_type "RAID")"
    hdr_size="$(txt common volume_size "Volume Size")"
    hdr_pct="$(txt common volume_used "Used")"
    hdr_status="$(txt common status "Status")"
    hdr_pool_status="$(txt common storage_status "Storage Status")"

    local w_vol w_fs w_pool w_raid w_size w_pct w_status w_pool_status
    w_vol=${#hdr_vol}
    w_fs=${#hdr_fs}
    w_pool=${#hdr_pool}
    w_raid=${#hdr_raid}
    w_size=${#hdr_size}
    w_pct=${#hdr_pct}
    w_status=${#hdr_status}
    w_pool_status=${#hdr_pool_status}

    local vol_nums=() vol_fss=() vol_pools=() vol_raids=() vol_sizes=() vol_pcts=() vol_statuses=() vol_pool_statuses=()

    local label_vol label_pool
    label_vol="$(txt common volume "Volume")"
    label_pool="$(txt common storage_pool "Storage Pool")"

    while IFS='|' read -r num_id pool_path total used vol_status vol_pct; do
        # Volume name
        vol_label="$label_vol $num_id"

        # File system type (btrfs, ext4 etc) from the volume's mount point.
        # A volume that is not mounted (e.g. crashed) has no entry, so show "-"
        local fs_str
        fs_str=$(awk -v m="/volume${num_id}" '$2 == m {print $3; exit}' /proc/mounts 2>/dev/null)
        [[ -z "$fs_str" ]] && fs_str="-"

        # Storage Pool label
        pool_label="$label_pool ${pool_num[$pool_path]}"

        # Format RAID type (from the storage pool's device_type)
        local pool_devtype raid_str
        pool_devtype="${pool_devtype_map[$pool_path]}"
        case "$pool_devtype" in
            basic)                    raid_str="$(txt common raid_basic "Basic")" ;;
            raid_linear)              raid_str="JBOD" ;;
            raid_0)                   raid_str="RAID 0" ;;
            raid_1)                   raid_str="RAID 1" ;;
            raid_5)                   raid_str="RAID 5" ;;
            raid_6)                   raid_str="RAID 6" ;;
            raid_10)                  raid_str="RAID 10" ;;
            raid_f1)                  raid_str="RAID F1" ;;
            shr_without_disk_protect) raid_str="SHR" ;;
            shr_with_1_disk_protect)  raid_str="SHR" ;;
            shr_with_2_disk_protect)  raid_str="SHR2" ;;
            *)                        raid_str="$pool_devtype" ;;
        esac

        # Append member disks after an @@ sentinel so api.cgi can turn it into
        # a hover tooltip. Stripped when running in a terminal (no hover there).
        # Show pool disks tooltip for RAID column
        local pool_disks
        pool_disks="${pool_disks_map[$pool_path]}"
        [[ -n "$pool_disks" ]] && raid_str="${raid_str}@@${pool_disks}"
        if [[ -t 1 ]]; then  # Running in terminal
            raid_str="${raid_str%%@@*}"
        fi

        # Append member disks after an @@ sentinel so api.cgi can turn it into
        # a hover tooltip. Stripped when running in a terminal (no hover there).
        # Show pool disks tooltip for Storage Pool column
        if [[ ! -t 1 ]]; then  # Not running in terminal
            [[ -n "$pool_disks" ]] && pool_label="${pool_label}@@${pool_disks}"
        fi

        # Format total size (auto TiB/GiB/MiB)
        local size_str size_gb size_tb size_mb
        size_tb="$(txt common size_tb "TiB")"
        size_gb="$(txt common size_gb "GiB")"
        size_mb="$(txt common size_mb "MiB")"
        size_str=$(awk -v b="$total" -v tib_u="$size_tb" -v gib_u="$size_gb" -v mib_u="$size_mb" 'BEGIN {
            tib = b / (1024^4)
            gib = b / (1024^3)
            mib = b / (1024^2)
            if (tib >= 1)      { printf "%.1f %s", tib, tib_u }
            else if (gib >= 1) { printf "%.1f %s", gib, gib_u }
            else               { printf "%.1f %s", mib, mib_u }
        }')

        # Percentage used
        local pct_str
        pct_str=$(awk -v u="$used" -v t="$total" 'BEGIN {
            if (t > 0) { printf "%d%%", (u / t * 100) }
            else       { print "0%" }
        }')

        # Volume status
        local status_str
        case "$vol_status" in
            normal)     status_str="healthy::$(txt common status_healthy "Healthy")" ;;
            degrade)    status_str="critical::$(txt common status_degraded "Degraded")" ;;
            crashed)    status_str="critical::$(txt common status_crashed "Crashed")" ;;
            repairing)  status_str="warning::$(txt common status_repairing "Repairing")" ;;
            rebuilding) status_str="warning::$(txt common status_rebuilding "Rebuilding")" ;;
            replacing)  status_str="warning::$(txt common status_replacing "Replacing")" ;;
            read_only)  status_str="warning::$(txt common status_read_only "Read-only")" ;;
            background|background_scrubbing) status_str="healthy::$(txt common status_healthy "Healthy")" ;;
            *)          status_str="$vol_status" ;;
        esac
        if [[ -t 1 ]]; then  # Running in terminal
            status_str="${status_str#*::}"
        fi

        if [[ "$vol_status" == "repairing" || "$vol_status" == "rebuilding" || "$vol_status" == "replacing" ]] \
            && [[ "$vol_pct" != "-1" && -n "$vol_pct" ]]; then
            local vol_pct_int
            vol_pct_int=$(awk -v p="$vol_pct" 'BEGIN{printf "%.2f", p}')
            status_str="${status_str} (${vol_pct_int}%)"
        fi

        # Pool status
        local pool_st pool_pct pool_status_str
        pool_st="${pool_status_map[$pool_path]}"
        pool_pct="${pool_pct_map[$pool_path]}"
        case "$pool_st" in
            normal)     pool_status_str="healthy::$(txt common status_healthy "Healthy")" ;;
            degrade)    pool_status_str="critical::$(txt common status_degraded "Degraded")" ;;
            crashed)    pool_status_str="critical::$(txt common status_crashed "Crashed")" ;;
            repairing)  pool_status_str="warning::$(txt common status_repairing "Repairing")" ;;
            rebuilding) pool_status_str="warning::$(txt common status_rebuilding "Rebuilding")" ;;
            replacing)  pool_status_str="warning::$(txt common status_replacing "Replacing")" ;;
            read_only)  pool_status_str="warning::$(txt common status_read_only "Read-only")" ;;
            background|background_scrubbing) pool_status_str="healthy::$(txt common status_healthy "Healthy") - $(txt common status_data_scrubbing "Data Scrubbing")" ;;
            *)          pool_status_str="$pool_st" ;;
        esac
        if [[ -t 1 ]]; then  # Running in terminal
            pool_status_str="${pool_status_str#*::}"
        fi

        if [[ "$pool_pct" != "-1" && -n "$pool_pct" ]] \
            && [[ "$pool_st" == "repairing" || "$pool_st" == "rebuilding" || "$pool_st" == "replacing" \
            || "$pool_st" == "background" || "$pool_st" == "background_scrubbing" ]]; then
            local pool_pct_int
            pool_pct_int=$(awk -v p="$pool_pct" 'BEGIN{printf "%.2f", p}')
            local remain_secs remain_txt step_txt total_min remain_h remain_m unit_h unit_m
            remain_secs="${pool_remain_map[$pool_path]:-0}"

            local md_secs md_speed speed_txt
            IFS=' ' read -r md_secs md_speed <<< "$(md_progress "$pool_path")"
            if [[ "$remain_secs" =~ ^[0-9]+$ ]] && (( remain_secs == 0 )) \
                && [[ "$dsm" -le 6 && "$build" -le 25556 ]]; then
                remain_secs="${md_secs:-0}"      # DSM 6 has no remaining_time in the JSON
            fi
            speed_txt=""
            if [[ "$md_speed" =~ ^[0-9]+$ ]] && (( md_speed > 0 )); then
                speed_txt="$(txt common speed "Speed"): $(( md_speed / 1024 )) MiB/s"
            fi

            remain_txt=""
            if [[ "$remain_secs" =~ ^[0-9]+$ ]] && (( remain_secs > 0 )); then
                total_min=$(( (remain_secs + 59) / 60 ))   # round up to whole minutes
                remain_h=$(( total_min / 60 ))
                remain_m=$(( total_min % 60 ))
                unit_h="$(txt common unit_hour "hr")"
                unit_m="$(txt common unit_minute "min")"
                if (( remain_h > 0 )); then
                    remain_txt="${remain_h} ${unit_h}"
                    (( remain_m > 0 )) && remain_txt+=" ${remain_m} ${unit_m}"
                else
                    remain_txt="${remain_m} ${unit_m}"
                fi
            fi

            local pool_total tip_txt _part
            step_txt=""
            pool_total="${pool_step_map[$pool_path]#*/}"
            if [[ "$pool_total" =~ ^[0-9]+$ ]] && (( pool_total > 1 )); then
                step_txt="$(txt common step "Step") ${pool_step_map[$pool_path]}"
            fi

            pool_status_str="${pool_status_str} (${pool_pct_int}%)"
            tip_txt=""
            for _part in "$step_txt" "$remain_txt" "$speed_txt"; do
                [[ -n "$_part" ]] && tip_txt+="${tip_txt:+. }${_part}"
            done
            if [[ -n "$tip_txt" ]]; then
                if [[ -t 1 ]]; then   # terminal: no hover, so show inline
                    pool_status_str="${pool_status_str} [${tip_txt}]"
                else                  # web UI: tooltip
                    pool_status_str="${pool_status_str}@@${tip_txt}"
                fi
            fi
        fi

        vol_nums+=("$vol_label")
        vol_fss+=("$fs_str")
        vol_pools+=("$pool_label")
        vol_raids+=("$raid_str")
        vol_sizes+=("$size_str")
        vol_pcts+=("$pct_str")
        vol_statuses+=("$status_str")
        vol_pool_statuses+=("$pool_status_str")

        (( ${#vol_label}        > w_vol         )) && w_vol=${#vol_label}
        (( ${#fs_str}           > w_fs          )) && w_fs=${#fs_str}
        (( ${#pool_label}       > w_pool        )) && w_pool=${#pool_label}
        (( ${#raid_str}         > w_raid        )) && w_raid=${#raid_str}
        (( ${#size_str}         > w_size        )) && w_size=${#size_str}
        (( ${#pct_str}          > w_pct         )) && w_pct=${#pct_str}
        (( ${#status_str}       > w_status      )) && w_status=${#status_str}
        (( ${#pool_status_str}  > w_pool_status )) && w_pool_status=${#pool_status_str}

    done < <(echo "$storage_json" | jq -r '[.data.volumes[]] | sort_by(.num_id) | .[] | "\(.num_id)|\(.pool_path)|\(.size.total)|\(.size.used)|\(.summary_status // .status)|\(.progress.percent // "-1")"')

    if [[ "${#vol_nums[@]}" -gt 0 ]]; then
        local sep_len
        sep_len=$(( w_vol + 2 + w_fs + 2 + w_pool + 2 + w_raid + 2 + w_size + 2 + w_pct + 2 + w_status + 2 + w_pool_status ))
        echo ""
        printf '%*s\n' "$sep_len" '' | tr ' ' '-'
        print_row "$w_vol" "$hdr_vol" "$w_fs" "$hdr_fs" "$w_pool" "$hdr_pool" "$w_raid" "$hdr_raid" "$w_size" "$hdr_size" \
            "$w_pct" "$hdr_pct" "$w_status" "$hdr_status" "$w_pool_status" "$hdr_pool_status"
        printf '%*s\n' "$sep_len" '' | tr ' ' '-'
        for i in "${!vol_nums[@]}"; do
            print_row "$w_vol" "${vol_nums[$i]}" "$w_fs" "${vol_fss[$i]}" "$w_pool" "${vol_pools[$i]}" "$w_raid" "${vol_raids[$i]}" "$w_size" "${vol_sizes[$i]}" \
                "$w_pct" "${vol_pcts[$i]}" "$w_status" "${vol_statuses[$i]}" "$w_pool_status" "${vol_pool_statuses[$i]}"
        done
    fi
}

get_volume_info

echo ""
