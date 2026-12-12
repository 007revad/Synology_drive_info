#!/usr/bin/env bash
# shellcheck disable=SC2317,SC2091,SC2076,SC2207
#----------------------------------------------------------
# Show Synology smart health and attributes
#
# Github: https://github.com/007revad/Synology_drive_info
#----------------------------------------------------------

#scriptver="v1.4.40"
#script=Synology_SMART_info
scriptname=syno_smart_info
#repo="007revad/Synology_SMART_info"

# Get location of script
scriptpath="$(realpath "$0")"

detect_scheduler(){ 
    # SYNO.Core.TaskS is manually run scheduled task
    # synoschedtask is scheduled task run on a time schedule
    # SYNO.Core.Event is triggered scheduled task (boot-up, shutdown)
    local pid=$PPID
    local comm
    while [[ "$pid" != "1" && -n "$pid" ]]; do
        comm=$(ps -p "$pid" -o comm=)
        [[ "$comm" =~ (synoschedtask|SYNO.Core.TaskS|SYNO.Core.Event|crond) ]] && return 0
        pid=$(ps -p "$pid" -o ppid= | tr -d ' ')
    done
    return 1
}

# SRM has no python3 in PATH but does have python2.
# The python code below runs on both python 2.7 and python 3.
if ! command -v python3 >/dev/null 2>&1; then
    for _py in /bin/python3 /usr/bin/python3 /usr/local/bin/python3 /bin/python2 /usr/bin/python2 /usr/local/bin/python2 /bin/python /usr/bin/python; do
        if [[ -x "$_py" ]]; then
            python3() { "$_py" "$@"; }
            break
        fi
    done
fi

# Check if script is running in an interactive shell or from schedule
os_name="$(synogetkeyvalue /etc.defaults/synoinfo.conf os_name)"
# Skip if SRM as it has no task scheduler
if [[ ! "$os_name" == SRM ]]; then
    if [[ -t 1 ]]; then  # Running in terminal
        echo "Running in an interactive shell (user terminal)."
    else
        # Check if running via task scheduler
        if detect_scheduler; then
            sch_task="yes"
            color="no"
            #echo "DEBUG: Running via task scheduler"
        #else
        #    echo "DEBUG: Not running in terminal or via task scheduler"
        fi
    fi
fi

nas_model=$(synogetkeyvalue /etc.defaults/synoinfo.conf upnpmodelname 2>/dev/null)
# Fallback for systems where upnpmodelname is unavailable
if [[ -z "$nas_model" && -f /proc/sys/kernel/syno_hw_version ]]; then
    nas_model=$(cat /proc/sys/kernel/syno_hw_version 2>/dev/null || echo "")
    # Check for dodgy characters after model number
    if [[ ${nas_model,,} =~ 'pv10-j'$ ]]; then  # GitHub issue #10
        nas_model=${nas_model%??????}+             # replace last 6 chars with +
    elif [[ ${nas_model} =~ '-j'$ ]]; then  # GitHub issue #2
        nas_model=${nas_model%??}              # remove last 2 chars
    fi
fi
if [[ -z "$nas_model" ]]; then
    nas_model="Unknown_model"
fi

# Get DSM build number
build=$(/usr/syno/bin/synogetkeyvalue /etc.defaults/VERSION buildnumber)

# Get DSM major version
dsm=$(synogetkeyvalue /etc.defaults/VERSION majorversion)

# Set log path
# DSM 7: var/ exists and is writable by drive_info (run-as: package)
# DSM 6: var/ doesn't exist; use etc/ (chmod 666 set in postinst)
if [[ -d "/var/packages/drive_info/var" ]]; then
    logpath="/var/packages/drive_info/var/"
else
    logpath="/var/packages/drive_info/etc/"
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

debug() {
    [[ $debug == "yes" ]] && echo "DEBUG: $*"
}

not_flash_drive(){ 
    # $1 is /sys/block/sata1 /sys/block/usb1 etc
    # Check if drive is flash drive (not supported by smartctl)
    removable=$(cat "/sys/block/$(basename "$1")/removable")
    capability=$(cat "/sys/block/$(basename "$1")/capability")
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

# Check for flags with getopt
if options="$(getopt -o adei -l dev:,all,increased,debug -- "$@")"; then
    eval set -- "$options"
    while true; do
        case "${1,,}" in
            --dev)
                # Split "--dev=/dev/sda,ger" into device path and optional language code
                _lang=""
                _devarg="$2"
                if [[ "$_devarg" == *","* ]]; then
                    _lang="${_devarg#*,}"
                    _devarg="${_devarg%%,*}"
                fi

                # Validate language value
                if [[ $_lang =~ ^(chs|cht|csy|dan|enu|fre|ger|hun|ita|jpn|krn|nld|nor|plk|ptb|ptg|rus|spn|sve|tha|trk)$ ]]; then
                    gui_lang="$_lang"
                else
                    gui_lang="$(synogetkeyvalue /etc/synoinfo.conf maillang)"
                fi

                # Validate --dev arg value
                case "$(basename "$_devarg")" in
                    sd*|hd*)
                        if [[ $_devarg =~ [hs]d[a-z][a-z]?$ ]]; then
                            if is_usb "$_devarg"; then
                                #if not_flash_drive "$_devarg"; then  # Add USB drives except flash drives
                                    drives=("$(basename "$_devarg")")
                                #fi
                            else
                                drives=("$(basename "$_devarg")")  # Add all other drives
                            fi
                        fi
                    ;;
                    sata*|sas*)
                        if [[ $_devarg =~ (sas|sata)[0-9][0-9]?[0-9]?$ ]]; then
                            drives=("$(basename "$_devarg")")
                        fi
                    ;;
                    nvme*)
                        if [[ $_devarg =~ nvme[0-9][0-9]?n[0-9][0-9]?$ ]]; then
                            nvmes=("$(basename "$_devarg")")
                        fi
                    ;;
                    nvc*)  # M.2 SATA drives (in PCIe card only?)
                        if [[ $_devarg =~ nvc[0-9][0-9]?$ ]]; then
                            drives=("$(basename "$_devarg")")
                        fi
                    ;;
                    usb*)
                        if [[ $_devarg =~ usb[0-9]?[0-9]?$ ]]; then
                            #if not_flash_drive "$_devarg"; then  # Add USB drives except flash drives
                                drives=("$(basename "$_devarg")")
                            #fi
                        fi
                    ;;
                    *)
                        if [[ -t 1 ]]; then  # Running in terminal
                            echo -e "Invalid dev argument '$_devarg'\n"
                        else
                            echo "err::invalid_device"
                        fi
                        exit 4
                    ;;
                esac
                shift
                ;;
            -a|--all)           # Show all SMART attributes
                all=yes
                ;;
            -i|--increased)     # Only display increased attributes
                increased=yes
                ;;
            -d|--debug)         # Show SAS debug messages
                debug=yes
                ;;
            -e|--email)         # No coloured text for emails
                color=no
                ;;
            --)
                shift
                break
                ;;
            *)
                if [[ -t 1 ]]; then  # Running in terminal
                    echo -e "Invalid option '$1'\n"
                else
                    echo "err::invalid_option"
                fi
                exit 3
                ;;
        esac
        shift
    done
else
    if [[ -t 1 ]]; then  # Running in terminal
        echo -e "Invalid option '$1'\n"
    else
        echo "err::invalid_option"
    fi
    exit 2
fi

# Load translated strings if running from within the installed package.
# modules/get_text.sh and the texts/ folder won't exist if this script
# is run standalone (e.g. downloaded directly from GitHub), in which
# case fall back to printing the English defaults below.
script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" >/dev/null 2>&1 && pwd)"
get_text_module="$(dirname "${script_dir}")/modules/get_text.sh"
if [[ -f "${get_text_module}" ]]; then
    # shellcheck source=/dev/null
    source "${get_text_module}" "$gui_lang"
else
    txt() { echo "${3}"; }  # txt SECTION KEY DEFAULT -> just print DEFAULT
fi

# Shell Colors
if [[ $color != "no" ]]; then
    #Black='\e[0;30m'     # ${Black}
    #Red='\e[0;31m'       # ${Red}
    LiteRed='\e[1;31m'    # ${LiteRed}
    #Green='\e[0;32m'     # ${Green}
    LiteGreen='\e[1;32m'  # ${LiteGreen}
    Yellow='\e[0;33m'     # ${Yellow}
    #Blue='\e[0;34m'      # ${Blue}
    #Purple='\e[0;35m'    # ${Purple}
    Cyan='\e[0;36m'       # ${Cyan}
    #White='\e[0;37m'     # ${White}
    Error='\e[41m'        # ${Error}
    Off='\e[0m'           # ${Off}

    # For Synomartinfo package's white background
    if [[ $scriptpath =~ "/@appstore/Synosmartinfo/bin/$scriptname.sh" ]]; then
        #Yellow='\e[0;93m'      # ${Yellow}
        #Yellow='\e[1;33m'      # ${Yellow}
        Yellow='\e[0;34m'      # ${Yellow}  # Purple
        YellowPy='\033[0;34m'  # ${Yellow}  # Purple
        #Cyan='\e[0;96m'        # ${Cyan}
        Cyan='\e[1;36m'        # ${Cyan}
    fi
else
    echo ""  # For task scheduler email readability
fi

if [[ ! -t 1 && $color != "no" ]]; then
    # Not running in terminal or via task scheduler (running in Drive Info package)
    LiteRed="red::"
    LiteGreen="green::"
    Yellow="blue::"
    YellowPy="blue::"
    Cyan="cyan::"
    Error="red::"
    Off=""
fi

# Check script is running as root
if [[ $( whoami ) != "root" ]]; then
    echo -e "\n${Error}ERROR${Off} This script must be run as sudo or root!\n"
    exit 1  # Not running as root
fi

increased_txt="$(txt common smart_increased "Increased by")"
decreased_txt="$(txt common smart_decreased "Deccreased by")"

trim(){ printf '%s' "$*" | tr -s '[:space:]' ' ' | sed 's/^ //;s/ $//'; }  # trim leading and trailing white space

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
    drive_id=""
    disk_id=""
    disk_cnr=""
    #disk_cnridx=""
    #eunit_num=""
    #eunit_model=""
    eunit=""
    is_system_drive=""
    # Get Drive number
    # SRM's synodisk (DSM 5.2 based) has no --get_location_form
    if [[ "$dsm" -ge 6 || "$build" -ge 101188 ]]; then
        disk_id=$(synodisk --get_location_form "/dev/$drive" | grep 'Disk id:' | awk '{print $NF}')
        disk_cnr=$(synodisk --get_location_form "/dev/$drive" | grep 'Disk cnr:' | awk '{print $NF}')
    fi
    #disk_cnridx=$(synodisk --get_location_form "/dev/$drive" | grep 'Disk cnridx:' | awk '{print $NF}')

    # Get eunit model and port number
    # Only device tree models have syno_slot_mapping so we use different method
    # /tmp/eunitinfo_2 example contents:
    #  EUnitModel=DX213-2
    #  EUnitDisks=/dev/sdja,/dev/sdjb
    for f in /tmp/eunitinfo_*; do
        if [[ -f "$f" ]]; then
            if grep -q "/dev/$drive" "$f"; then
                eunit="$(synogetkeyvalue "$f" EUnitModel)"
            fi
        fi
    done

    if [[ $disk_cnr -eq "4" ]] || is_usb "$drive"; then
        # USB drives
        usb_num="$(synousbdisk -info "$drive" | grep '^Name:' | cut -d" " -f4)"
        drive_num="$usb_drive_label $usb_num"
        drive_id="$usb_num"
    elif [[ $disk_cnr -eq "8" ]]; then
        # eSATA drives
        #if [[ "$dsm" -le "6" ]]; then  # Might not just be DSM 6. It may be all models that don't have model.dtb
        if ! which syno_slot_mapping >/dev/null; then
            drive_title=$(get_esata_title "$(basename "$drive")")
            disk_id="$(echo "$drive_title" | cut -d" " -f3)"
            disk_id="${disk_id#Disk}"
        fi
        drive_num="$esata_drive_label $disk_id"
        drive_id="$disk_id"
    elif [[ $eunit ]]; then
        # Expansion unit drives
        drive_num="$drive_label $disk_id ($eunit)"
        drive_id="$disk_id"
    elif synodisk --enum -t sys | grep -q "/dev/$drive"; then
        # HD6500 system drives
        drive_num="$system_drive_label $disk_id"
        is_system_drive="yes"
        drive_id="$disk_id"
    else
        # All other drives
        drive_num="$drive_label $disk_id"
        drive_id="$disk_id"
    fi
}

get_nvme_num(){ 
    # Get M.2 Drive number
    local m2_drive
    m2_drive="$(txt common m2_drive "M.2 Drive")"
    drive_num=""
    pcislot=""
    cardslot=""
    if nvme=$(synonvme --get-location "/dev/$drive"); then
        if [[ ! $nvme =~ "PCI Slot: 0" ]]; then
            pcislot="$(echo "$nvme" | cut -d"," -f2 | awk '{print $NF}')-"
        fi
        cardslot="$(echo "$nvme" | awk '{print $NF}')"
    else
        pcislot="$(basename "$drive")"
        cardslot=""
    fi
    drive_num="$m2_drive $pcislot$cardslot  "
}

log_drive(){ 
    # SRM has get_section_key_value but not set_section_key_value, so the
    # "increased/decreased" logging can't be done there.
    if ! command -v set_section_key_value >/dev/null 2>&1; then
        show_increased=""
        first_run=""
        return
    fi
    # $1 is "$serial"
    # $2 is "$drive_num"
    # $3 is "$model"
    # $4 is "/dev/$drive"    

    # set_section_key_value has bugs
    # It cannot create a new section
    # It cannot write keys if no key/value pair exist below section
    # So we echo the section with a key/value pair

    first_run=""
    if ! grep '\['"$1"'\]' "$smart_log" >/dev/null; then
        echo -e "\n[${serial}]\ndrive_num=" >> "$smart_log"
        first_run="yes"
    fi
    set_section_key_value "$smart_log" "$1" drive_num "$2"
    set_section_key_value "$smart_log" "$1" model "$3"
    set_section_key_value "$smart_log" "$1" device "$4"
}

show_drive_model(){ 
    # Get drive model
    # $drive is sata1 or sda or usb1 etc
    ##vendor=$(cat "/sys/block/$drive/device/vendor")
    ##vendor=$(printf "%s" "$vendor" | xargs)  # trim leading and trailing white space
    #vendor="$(trim "$(cat "/sys/block/$drive/device/vendor")")"  # trim leading and trailing white space

    #model=$(cat "/sys/block/$drive/device/model")
    #model=$(printf "%s" "$model" | xargs)  # trim leading and trailing white space
    model="$(trim "$(cat "/sys/block/$drive/device/model")")"  # trim leading and trailing white space

    # Get drive serial number
    if echo "$drive" | grep nvme >/dev/null ; then
        #serial=$(cat "/sys/block/$drive/device/serial")
        serial="$(trim "$(cat "/sys/block/$drive/device/serial")")"  # trim leading and trailing white space
    else
        #serial=$(cat "/sys/block/$drive/device/syno_disk_serial")
        serial="$(trim "$(cat "/sys/block/$drive/device/syno_disk_serial")")"  # trim leading and trailing white space
    fi
    #serial=$(printf "%s" "$serial" | xargs)  # trim leading and trailing white space

    # NVMe drive in a USB enclosure. sysfs only has the bridge chip's model and a fake serial
    if [[ -n $nvme_dtype ]]; then
        local nvme_info nvme_model nvme_serial
        nvme_info="$("$smartctl" -i -d "$nvme_dtype" /dev/"$drive" 2>/dev/null)"
        #nvme_model="$(awk -F: '/^Model Number:/ {print $2; exit}' <<< "$nvme_info" | xargs)"
        nvme_model="$(trim "$(awk -F: '/^Model Number:/ {print $2; exit}' <<< "$nvme_info")")"  # trim leading and trailing white space
        #nvme_serial="$(awk -F: '/^Serial Number:/ {print $2; exit}' <<< "$nvme_info" | xargs)"
        nvme_serial="$(trim "$(awk -F: '/^Serial Number:/ {print $2; exit}' <<< "$nvme_info")")"  # trim leading and trailing white space
        [[ -n $nvme_model ]] && model="$nvme_model"
        [[ -n $nvme_serial ]] && serial="$nvme_serial"
    fi

    # Get drive serial number with smartctl for USB drives
    #[[ $serial =~ ^[A-Za-z0-9._-]+$ ]] || serial=""
    is_usb "$drive" && { [[ $serial =~ ^[A-Za-z0-9._-]+$ ]] || serial=""; }
#    if [[ -z "$serial" && "${drive:0:4}" != "nvme" ]]; then
    if [[ -z "$serial" ]]; then
        local dtype
        dtype=$(detect_dtype)
        #serial=$("$smartctl" -i -d "$dtype" /dev/"$drive" | grep Serial | cut -d":" -f2 | xargs)
        serial="$(trim "$("$smartctl" -i -d "$dtype" /dev/"$drive" 2>/dev/null | grep Serial | cut -d":" -f2)")"  # trim leading and trailing white space
    fi

    # Show drive model and serial
    if [[ $increased != "yes" ]]; then
        if [[ -t 1 ]]; then  # Running in terminal
            #echo -e "\n${Cyan}${drive_num}${Off}   $model  ${Yellow}$serial${Off}"
            echo -e "\n${Cyan}${drive_num}${Off}   $model  $serial  /dev/$drive"
            #echo -e "\n${Cyan}${drive_num}${Off}   $vendor $model  $serial"
        else
            echo -e "\n${Cyan}${drive_num}${Off}"
            #echo "${nas_model}"
        fi
    else
        if [[ -t 1 ]]; then  # Running in terminal
            show_drive_info="\n${Cyan}${drive_num}${Off}   $model  $serial  /dev/$drive"
        else
            show_drive_info="\n${Cyan}${drive_num}${Off}"
        fi
    fi

    # Log drive num, vendor and model to smart.log
    log_drive "$serial" "$drive_num" "$model" "/dev/$drive"
}

# Python-based SMART attribute formatting function using EOF method
print_colored_smart_attribute(){ 
    local line="$1"
    [[ -z "$line" ]] && return
    
    # Pass color disable option to Python
    local color_opt="1"
    if [[ $color == "no" ]]; then
        color_opt="0"
    fi
    
    # Execute Python script using HERE document
    echo "$line" | python3 -c "
import sys
import re

def format_smart_line():
    line = sys.stdin.read().strip()
    color_enabled = bool(int('$color_opt'))
    
    if not line:
        return
    
    script_path = '$scriptpath'
    script_name = '$scriptname'
    #if re.search(r'/@appstore/Synosmartinfo/bin/script_name\.sh', script_path):
    #    # For Synomartinfo package's white background
    YELLOW = '$YellowPy'
    #else:
    #    YELLOW = '\033[0;33m'
    #
    #OFF = '\033[0m'
    OFF = ''
    #COLOR_IDS = {5, 10, 187, 188, 196, 197, 198}
    COLOR_IDS = {1, 5, 7, 10, 187, 188, 196, 197, 198, 199, 200}
    
    fields = line.split()
    if len(fields) < 6:
        print(line)
        return
    
    try:
        id_field = fields[0]
        id_num = int(id_field)
    except ValueError:
        print(line)
        return
    
    flags_pattern = re.compile(r'^[POSRCK-]{6}$')
    flags_idx = -1
    
    for i, field in enumerate(fields[1:], 1):
        if flags_pattern.match(field):
            flags_idx = i
            break
    
    if flags_idx == -1 or len(fields) < flags_idx + 5:
        print(line)
        return
    
    attr_name = ' '.join(fields[1:flags_idx])
    flags = fields[flags_idx]
    value = fields[flags_idx + 1]
    worst = fields[flags_idx + 2] 
    thresh = fields[flags_idx + 3]
    fail = fields[flags_idx + 4]
    raw_value = ' '.join(fields[flags_idx + 5:]) if len(fields) > flags_idx + 5 else ''
    
    formatted_line = '{0:<4} {1:<32} {2:<8} {3:>6} {4:>6} {5:>7} {6:>6} {7}'.format(id_field, attr_name, flags, value, worst, thresh, fail, raw_value)
    
    if color_enabled and id_num in COLOR_IDS:
        print(YELLOW + formatted_line + OFF)
    else:
        print(formatted_line)

format_smart_line()
"
}

# SMART header output function
print_smart_header(){ 
    printf "%-4s %-32s %-8s %6s %6s %7s %6s %s\n" \
        "ID#" "ATTRIBUTE_NAME" "FLAGS" "VALUE" "WORST" "THRESH" "FAIL" "RAW_VALUE"
}

# SCSI SMART attribute formatting function (uses SCSI-only parsing)
format_scsi_smart(){ 
    local drive="$1"
    local output

    debug "format_scsi_smart called for drive: $drive"

    # Retrieve SCSI SMART output via wrapper; strip the leading header block
    output=$("$smartctl" -a "/dev/$drive" | tail -n +19)

    debug "SCSI output (first 20 lines):"
    debug "$(echo "$output" | head -20)"

    # Arrays to hold parsed items
    declare -a scsi_ids=()
    declare -a scsi_names=()
    declare -a scsi_values=()

    # Parse 5 patterns and map to standard IDs
    while IFS= read -r line; do
        debug "Processing line: '$line'"

        if [[ "$line" == *"Current Drive Temperature:"* ]]; then
            # Extract temperature number only
            temp_value=$(echo "$line" | grep -o '[0-9]\+' | head -1)
            debug "Found temperature: $temp_value"
            scsi_ids+=(194); scsi_names+=("Current Drive Temperature"); scsi_values+=("$temp_value")

        elif [[ "$line" == *"Accumulated power on time, hours:minutes"* ]]; then
            time_value=$(echo "$line" | awk -F'Accumulated power on time, hours:minutes ' '{print $2}' | xargs)
            debug "Found power on time: '$time_value'"
            scsi_ids+=(9); scsi_names+=("Accumulated power on time"); scsi_values+=("$time_value")

        elif [[ "$line" == *"Accumulated start-stop cycles:"* ]]; then
            cycle_value=$(echo "$line" | awk '{print $NF}')
            debug "Found start-stop cycles: $cycle_value"
            scsi_ids+=(4); scsi_names+=("Accumulated start-stop cycles"); scsi_values+=("$cycle_value")

        elif [[ "$line" == *"Accumulated load-unload cycles:"* ]]; then
            load_value=$(echo "$line" | awk '{print $NF}')
            debug "Found load-unload cycles: $load_value"
            scsi_ids+=(193); scsi_names+=("Accumulated load-unload cycles"); scsi_values+=("$load_value")

        elif [[ "$line" == *"Elements in grown defect list:"* ]]; then
            defect_value=$(echo "$line" | awk '{print $NF}')
            debug "Found defect list elements: $defect_value"
            scsi_ids+=(5); scsi_names+=("Elements in grown defect list"); scsi_values+=("$defect_value")
        fi
    done <<< "$output"

    debug "Found ${#scsi_ids[@]} attributes"
    for ((i=0; i<${#scsi_ids[@]}; i++)); do
        debug "ID=${scsi_ids[i]}, Name='${scsi_names[i]}', Value='${scsi_values[i]}'"
    done

    if [[ ${#scsi_ids[@]} -eq 0 ]]; then
        debug "No SCSI attributes found, showing raw output"
        echo "No SCSI attributes found in expected format"
        echo "$output"
        return
    fi

    # Sort by ID (bubble sort for simplicity)
    local n=${#scsi_ids[@]}
    for ((i=0; i<n-1; i++)); do
        for ((j=0; j<n-i-1; j++)); do
            if [[ ${scsi_ids[j]} -gt ${scsi_ids[j+1]} ]]; then
                # swap id
                tmp=${scsi_ids[j]}; scsi_ids[j]=${scsi_ids[j+1]}; scsi_ids[j+1]=$tmp
                # swap name
                tmp=${scsi_names[j]}; scsi_names[j]=${scsi_names[j+1]}; scsi_names[j+1]=$tmp
                # swap value
                tmp=${scsi_values[j]}; scsi_values[j]=${scsi_values[j+1]}; scsi_values[j+1]=$tmp
            fi
        done
    done

    # Output (SCSI-only summary header and rows)
    printf "%-4s %-40s %s\n" "ID#" "ATTRIBUTE_NAME" "RAW_VALUE"
    for ((i=0; i<${#scsi_ids[@]}; i++)); do
        local id=${scsi_ids[i]} name=${scsi_names[i]} val=${scsi_values[i]}
        if [[ $color != "no" && ( $id -eq 5 ) ]]; then
            printf "${Yellow}%-4s %-40s %s${Off}\n" "$id" "$name" "$val"
        else
            printf "%-4s %-40s %s\n" "$id" "$name" "$val"
        fi
    done
}

smart_all(){ 
    echo ""

    # Decide device type (sat/scsi) via detect_dtype()
    local drive_type
    drive_type=$(detect_dtype)

    if [[ "$drive_type" == "scsi" ]]; then
        # SCSI path: do not print SAT header or use SAT python formatter.
        # Let the dedicated SCSI formatter read and parse directly.
        format_scsi_smart "$drive"
        return
    fi

    # SAT / non-SCSI path

    # https://www.virten.net/2016/12/ssd-total-bytes-written-calculator/
    # (Total_LBAs_Written x Sector Size) = Total Bytes Written
    # (Total_LBAs_Read x Sector Size) = Total Bytes Read
    sector_size="$(cat "/sys/block/$drive/queue/logical_block_size")"

    if [[ $seagate == "yes" ]] && [[ $smartversion -gt "6" ]]; then
        # Get all attributes, skip built-in header (first 6 lines), then drop “ID#” header
        readarray -t att_array < <(
            "$smartctl" -A -f brief -d "$drive_type" -T permissive \
                -v 1,raw48:54 -v 7,raw48:54 -v 188,raw48:54 -v 195,raw48:54 \
                -v 240,msec24hour32 "/dev/$drive" 2>/dev/null \
            | tail -n +7 \
            | grep -v '^ID#' \
            | grep -v -e "SMART Status not supported" -e "Warning: This result is based on an Attribute check" \
            -e 'SMART support is: Ambiguous' -e 'SMART support is: Unknown' \
            -e 'Checking to be sure by trying SMART RETURN STATUS' -e 'A mandatory SMART command failed'
        )
    elif [[ $seagate == "yes" ]] && [[ $smartversion -lt "7" ]]; then
        # Get all attributes, skip built-in header (first 6 lines), then drop “ID#” header
        readarray -t att_array < <(
            "$smartctl" -A -f brief -d "$drive_type" -T permissive \
                -v 1,raw48:54,Raw_Read_Error_Rate -v 7,raw48:54,Seek_Error_Rate \
                -v 188,raw48:54,Command_Timeout_Count \
                -v 195,raw48:54,Hardware_ECC_Recovered \
                -v 240,msec24hour32,Head_Flying_Hours "/dev/$drive" 2>/dev/null \
            | tail -n +7 \
            | grep -v '^ID#' \
            | grep -v -e "SMART Status not supported" -e "Warning: This result is based on an Attribute check" \
            -e 'SMART support is: Ambiguous' -e 'SMART support is: Unknown' \
            -e 'Checking to be sure by trying SMART RETURN STATUS' -e 'A mandatory SMART command failed'
        )
    else
        # Same for non-Seagate drives
        readarray -t att_array < <(
            "$smartctl" -A -f brief -d "$drive_type" -T permissive "/dev/$drive" 2>/dev/null \
            | tail -n +7 \
            | grep -v '^ID#' \
            | grep -v -e "SMART Status not supported" -e "Warning: This result is based on an Attribute check" \
            -e 'SMART support is: Ambiguous' -e 'SMART support is: Unknown' \
            -e 'Checking to be sure by trying SMART RETURN STATUS' -e 'A mandatory SMART command failed'
        )
    fi

    if [[ ${#att_array[@]} -eq 0 ]]; then
        echo "SMART data not available for this device"
        return
    fi
    print_smart_header

    for strIn in "${att_array[@]}"; do
        # Remove lines containing ||||||_ to |______
        if ! echo "$strIn" | grep '|_' >/dev/null ; then
            # Use Python-based formatting instead of original string cutting
            print_colored_smart_attribute "$strIn"
        fi
    done
}

log_bad(){ 
    # SRM has get_section_key_value but not set_section_key_value, so the
    # "increased/decreased" logging can't be done there.
    if ! command -v set_section_key_value >/dev/null 2>&1; then
        show_increased=""
        first_run=""
        return
    fi
    # $1 is "197 Current_Pending_Sector  0x0032   200   200   000    Old_age   Always       -       52"
    # $1 for SAS is "Elements in grown defect list: 0"
    local var1
    local var1_trimmed
    local var2
    if [[ $drive_type == "scsi" ]]; then  # SAS drive
        # Get attribute name
        #var1=$(echo "$strIn" | awk -F':' '{printf $1}')
        var1=$(echo "$1" | awk -F':' '{printf $1}')
        # Get attribute value
        #var2=$(echo "$strIn" | awk -F':' '{printf $2}' | xargs)
        var2=$(echo "$1" | awk -F':' '{printf $2}' | xargs)
    elif [[ $1 == "SMART_Error_Counter_Log" ]]; then
        var1="$1"
        var2="$2"
    else
        # Get attribute name
        #var1=$(echo "$1" | awk '{printf "%-28s", $2}')
        var1=$(echo "$1" | awk '{printf $2}')
        # Get attribute value
        var2=$(echo "$1" | awk '{printf $10}' | awk -F"+" '{print $1}' | cut -d"h" -f1)
    fi
    var1_trimmed="$(echo "$var1" | xargs)"
    show_increased=""
    previous_att="$(get_section_key_value "$smart_log" "$serial" "$var1_trimmed")"
    if [[ -z $previous_att ]]; then
        # Create ini section if missing
        if ! grep "$serial" "$smart_log" > /dev/null; then
            echo -e "[${serial}]\ndrive_num=" >> "$smart_log"
        fi
        set_section_key_value "$smart_log" "$serial" "$var1_trimmed" "$var2"
    elif [[ $var2 -gt "$previous_att" ]]; then
        set_section_key_value "$smart_log" "$serial" "$var1_trimmed" "$var2"
        #show_increased=$'\\t'"$increased_txt $((var2 - previous_att))"
        _nbsp=$'\xc2\xa0'
        show_increased="${_nbsp}${increased_txt// /$_nbsp}${_nbsp}$((var2 - previous_att))"
    elif [[ $var2 -lt "$previous_att" ]]; then
        set_section_key_value "$smart_log" "$serial" "$var1_trimmed" "$var2"
        #show_increased=$'\\t'"$decreased_txt $((previous_att - var2))"
        _nbsp=$'\xc2\xa0'
        show_increased="${_nbsp}${decreased_txt// /$_nbsp}${_nbsp}$((previous_att - var2))"
    fi

    # Don't show "Increased by #" or " Decreased by #" if first time adding the drive to smart.log
    if [[ $first_run == "yes" ]]; then
        show_increased=""
    fi
}

log_bad_nvme(){ 
    # SRM has get_section_key_value but not set_section_key_value, so the
    # "increased/decreased" logging can't be done there.
    if ! command -v set_section_key_value >/dev/null 2>&1; then
        show_increased=""
        first_run=""
        return
    fi
    # $1 is smart attribute name
    # $2 is smart attribute value
    local var1_trimmed
    local var2
    var1_trimmed="$(echo "$1" | xargs)"
    var2="$2"
    show_increased=""
    previous_att="$(get_section_key_value "$smart_log" "$serial" "$var1_trimmed")"
    if [[ -z $previous_att ]]; then
        # Create ini section if missing
        if ! grep "$serial" "$smart_log" > /dev/null; then
            echo -e "[${serial}]\ndrive_num=" >> "$smart_log"
        fi
        set_section_key_value "$smart_log" "$serial" "$var1_trimmed" "$var2"
    elif [[ $var2 -gt "$previous_att" ]]; then
        set_section_key_value "$smart_log" "$serial" "$var1_trimmed" "$var2"
        #show_increased=$'\\t'"Increased by $((var2 - previous_att))"
        #show_increased=$'\\t'"$increased_txt $((var2 - previous_att))"
        _nbsp=$'\xc2\xa0'
        show_increased="${_nbsp}${increased_txt// /$_nbsp}${_nbsp}$((var2 - previous_att))"
    elif [[ $var2 -lt "$previous_att" ]]; then
        set_section_key_value "$smart_log" "$serial" "$var1_trimmed" "$var2"
        #show_increased=$'\\t'"Decreased by $((previous_att - var2))"
        #show_increased=$'\\t'"$decreased_txt $((previous_att - var2))"
        _nbsp=$'\xc2\xa0'
        show_increased="${_nbsp}${decreased_txt// /$_nbsp}${_nbsp}$((previous_att - var2))"
    fi

    # Don't show "Increased by #" or " Decreased by #" if first time adding the drive to smart.log
    if [[ $first_run == "yes" ]]; then
        show_increased=""
    fi
}

short_attibutes(){ 
    # $1 is space padded attribute number like "  5" or "199"
    # $2 is "zero" or "none"
    # $3 is SAS attribute name with padding like "Elements in grown defect list: "
    # $strIn is like "199 UDMA_CRC_Error_Count    0x003e   200   200   000    Old_age   Always       -       0"
    local num
    if [[ $1 == "_" ]]; then
        num=""
    else
        num="$1 "
    fi

    if [[ "$strIn" ]]; then
        if [[ $drive_type == "scsi" ]]; then  # SAS drive
            var1="$3"
            # Get attribute value
            var2=$(echo "$strIn" | awk -F':' '{printf $2}' | xargs)
        else
            # Get attribute name with padding like "UDMA_CRC_Error_Count        "
            var1=$(echo "$strIn" | awk '{printf "%-28s", $2}')
            # Get attribute value
            var2=$(echo "$strIn" | awk '{printf $10}' | awk -F"+" '{print $1}' | cut -d"h" -f1)
        fi

        # Remove % from Percentage_Used
        #var2="${var2//%/}"  # Currently not used

        if [[ $2 == "zero" && "${var2:0:1}" -gt "0" ]]; then
            # Log important attributes with raw value greater than 0
            if [[ $var2 -gt "0" ]]; then
                warn=$((warn +1))
                # Log important attributes that should be zero but have raw value greater than 0
                log_bad "$strIn"
            fi
            if [[ $increased != "yes" ]]; then
                echo -e "$num${Yellow}$var1${Off} ${LiteRed}$var2${Off}$show_increased"
            elif [[ $first_run == "yes" ]]; then
                new_atts+=("$num${Yellow}$var1${Off} ${LiteRed}$var2${Off}")
            else
                changed_atts+=("$num${Yellow}$var1${Off} ${LiteRed}$var2${Off}$show_increased")
            fi
        elif [[ $2 == "none" && "${var2:0:1}" -gt "0" ]]; then
            if [[ $increased != "yes" ]]; then
                echo -e "$num$var1 $var2"
            fi
        else
            if [[ $increased != "yes" ]]; then
                echo -e "$num${Yellow}$var1${Off} $var2"
            fi
        fi

        # Log important attributes with 0 raw value
        if [[ $2 == "zero" && $var2 -eq "0" ]]; then
            log_bad "$strIn"
            # Add to changed_atts if value decreased to 0 (show_increased set by log_bad)
            if [[ -n $show_increased ]]; then
                if [[ $increased == "yes" ]]; then
                    if [[ $first_run == "yes" ]]; then
                        new_atts+=("$num${Yellow}$var1${Off} $var2")
                    else
                        changed_atts+=("$num${Yellow}$var1${Off} $var2$show_increased")
                    fi
                fi
            fi
        fi
    fi
}

show_health(){ 
    # $drive is sata1 or sda or usb1 etc
    local att194

    # Decide device type (sat/scsi) via detect_dtype()
    local drive_type
    drive_type=$(detect_dtype)

    # Show drive overall health
    #readarray -t health_array < <("$smartctl" -H -d "$drive_type" -T permissive /dev/"$drive" 2>/dev/null | tail -n +5)
    readarray -t health_array < <("$smartctl" -H -d "$drive_type" -T permissive /dev/"$drive" 2>/dev/null | tail -n +5 | \
        grep -v -e "SMART Status not supported" -e "Warning: This result is based on an Attribute check" \
        -e 'SMART support is: Ambiguous' -e 'SMART support is: Unknown' \
        -e 'Checking to be sure by trying SMART RETURN STATUS' -e 'A mandatory SMART command failed')
    for strIn in "${health_array[@]}"; do
        if echo "$strIn" | awk '{print $1}' | grep -E '[0-9]' >/dev/null ||\
           echo "$strIn" | awk '{print $1}' | grep 'ID#' >/dev/null ; then

            # Remove columns 36 to 78
            strOut="${strIn:0:36}${strIn:78}"

            # Remove columns 65 to 74
            strOut="${strOut:0:65}${strOut:74}"

            # Remove columns after 77
            strOut="${strOut:0:77}"

            if [[ $increased != "yes" ]]; then
                echo "$strOut"
            fi
        else
            if [[ -n "$strIn" ]]; then  # Don't echo blank line
                if $(echo "$strIn" | grep -qi PASSED); then
                    if [[ $increased != "yes" ]]; then
                        #echo "${nas_model}"
                        echo -e "SMART overall-health self-assessment test result: ${LiteGreen}PASSED${Off}"
                    fi
                elif $(echo "$strIn" | grep -qi 'Health Status: OK'); then
                    if [[ $increased != "yes" ]]; then
                        echo -e "SMART Health Status:                ${LiteGreen}OK${Off}"
                    fi
                else
                    if [[ $increased != "yes" ]]; then
                        echo "$strIn"
                    fi
                fi
            fi
        fi
    done

    # Show error counter
    #"$smartctl" -l error /dev/"$drive" | grep -iE 'error.*logg'

    # Retrieve Error Log and show error count
    if [[ $drive_type != "scsi" ]]; then  # Not SAS drive
        errlog="$("$smartctl" -l error -d "$drive_type" -T permissive /dev/"$drive" 2>/dev/null | grep -iE 'error.*logg')"
        errcount="$(echo "$errlog" | awk '{print $3}')"
        if [[ -z $errlog ]]; then
            errlog="$("$smartctl" -l error -d "$drive_type" -T permissive /dev/"$drive" 2>/dev/null | grep -iE 'error count')"
            errcount="$(echo "$errlog" | awk '{print $4}')"
        fi


#errcount=5  # debug #################################################


        if [[ -z $errcount ]]; then
            if [[ $increased != "yes" ]]; then
                "$smartctl" -l error -d "$drive_type" -T permissive /dev/"$drive" 2>/dev/null | grep -iE 'not supported'
            fi
        elif [[ $errcount -gt "0" ]]; then
            errtotal=$((errtotal +errcount))
            log_bad "SMART_Error_Counter_Log" "$errcount"
            if [[ $increased != "yes" ]]; then
                echo -e "SMART Error Counter Log:         ${LiteRed}$errcount${Off}"
            elif [[ -n $show_increased ]]; then
                if [[ $first_run == "yes" ]]; then
                    new_atts+=(" ${Yellow}SMART_Error_Counter_Log${Off} ${LiteRed}$errcount${Off}")
                else
                    changed_atts+=("${Yellow}SMART_Error_Counter_Log${Off} ${LiteRed}$errcount${Off}$show_increased")
                fi
            fi
        else
            log_bad "SMART_Error_Counter_Log" "0"
#            #errcount="0"
            if [[ $increased != "yes" ]]; then
                echo -e "SMART Error Counter Log:         ${LiteGreen}No Errors Logged${Off}"
            elif [[ -n $show_increased ]]; then
                if [[ $first_run == "yes" ]]; then
                    new_atts+=(" ${Yellow}SMART_Error_Counter_Log${Off} $errcount")
                else
                    changed_atts+=("${Yellow}SMART_Error_Counter_Log${Off} $errcount$show_increased")
                fi
            fi
        fi
    else
        # SAS drive
        readarray -t sas_errlog_array < <("$smartctl" -d "$drive_type" --all /dev/"$drive")
        for e in "${sas_errlog_array[@]}"; do
            nameA=""
            nameB=""
            valA=""
            valB=""
            if echo "$e" | grep -E '^read:' >/dev/null; then
                nameA="${Yellow}Total uncorrected read errors:      ${Off}"
                valA=$(echo "$e" | awk '{printf $8}')
                nameB="Total corrected read errors:        "
                valB=$(echo "$e" | awk '{printf $5}')
            elif echo "$e" | grep -E '^write:' >/dev/null; then
                nameA="${Yellow}Total uncorrected write errors:     ${Off}"
                valA=$(echo "$e" | awk '{printf $8}')
                nameB="Total corrected write errors:       "
                valB=$(echo "$e" | awk '{printf $5}')
            elif echo "$e" | grep -E '^verify:' >/dev/null; then
                nameA="${Yellow}Total uncorrected verify errors:    ${Off}"
                valA=$(echo "$e" | awk '{printf $8}')
                nameB="Total corrected verify errors:      "
                valB=$(echo "$e" | awk '{printf $5}')
            fi

            # Total uncorrected read/write/verify errors
            if [[ -n $nameA ]] && [[ -n $valA ]]; then  # Don't echo blank line
                if [[ $valA -gt "0" ]]; then
                    if [[ $increased != "yes" ]]; then
                        echo -e "${nameA}${LiteRed}$valA${Off}"
                    fi
                else
                    if [[ $increased != "yes" ]]; then
                        echo -e "${nameA}${valA}"
                    fi
                fi
            fi

            # Total corrected read/write/verify errors
            if [[ -n $nameB ]] && [[ -n $valB ]]; then  # Don't echo blank line
                if [[ $valB -gt "0" ]]; then
                    if [[ $increased != "yes" ]]; then
                        echo -e "${nameB}${LiteRed}$valB${Off}"
                    fi
                else
                    if [[ $increased != "yes" ]]; then
                        echo -e "${nameB}${valB}"
                    fi
                fi
            fi
        done
    fi

    # Show SMART attributes
    health_bad=""
    if [[ $drive_type == "scsi" ]]; then  # SAS drive
        health=$("$smartctl" -H -d "$drive_type" -T permissive /dev/"$drive" 2>/dev/null | tail -n +5)
        #health=$("$smartctl" -H -d "$drive_type" -T permissive /dev/"$drive" 2>/dev/null | tail -n +5 | grep -v -e "SMART Status not supported" -e "Warning: This result is based on an Attribute check")
        if ! echo "$health" | grep -E 'SMART Health Status.*OK' >/dev/null; then
            if [[ $increased != "yes" ]]; then
                # Show all SMART attributes
                health_bad="yes"
            fi
        fi
    else  # SATA drive
        #health=$("$smartctl" -H -d "$drive_type" -T permissive /dev/"$drive" 2>/dev/null | tail -n +5)
        health=$("$smartctl" -H -d "$drive_type" -T permissive /dev/"$drive" 2>/dev/null | tail -n +5 | \
            grep -v -e "SMART Status not supported" -e "Warning: This result is based on an Attribute check" \
            -e 'SMART support is: Ambiguous' -e 'SMART support is: Unknown' \
            -e 'Checking to be sure by trying SMART RETURN STATUS' -e 'A mandatory SMART command failed')
        if ! echo "$health" | grep PASSED >/dev/null; then
            if [[ $increased != "yes" ]]; then
                # Show all SMART attributes
                health_bad="yes"
            fi
        fi
    fi

    # https://www.virten.net/2016/12/ssd-total-bytes-written-calculator/
    # (Total_LBAs_Written x Sector Size) = Total Bytes Written
    # (Total_LBAs_Read x Sector Size) = Total Bytes Read
    sector_size="$(cat "/sys/block/$drive/queue/logical_block_size")"

    if [[ $health_bad == "yes" ]] || [[ $all == "yes" ]]; then
        # Show all SMART attributes if health-bad == yes, or -a/--all option used
        smart_all
    else
        # Show only important SMART attributes
        if [[ $seagate == "yes" ]] && [[ $smartversion -gt "6" ]]; then
            readarray -t smart_atts < <("$smartctl" -A -d "$drive_type" -T permissive \
            -v 1,raw48:54 -v 7,raw48:54 -v 188,raw48:54 -v 195,raw48:54 /dev/"$drive" 2>/dev/null)
        elif [[ $seagate == "yes" ]] && [[ $smartversion -lt "7" ]]; then
            readarray -t smart_atts < <("$smartctl" -A -d "$drive_type" -T permissive \
            -v 1,raw48:54,Raw_Read_Error_Rate -v 7,raw48:54,Seek_Error_Rate \
            -v 188,raw48:54,Command_Timeout_Count \
            -v 195,raw48:54,Hardware_ECC_Recovered /dev/"$drive" 2>/dev/null)
        else
            readarray -t smart_atts < <("$smartctl" -A -d "$drive_type" -T permissive /dev/"$drive" 2>/dev/null)
        fi
        # Decide if show airflow temperature
        if echo "${smart_atts[*]}" | grep -c -E '194.*Temp' >/dev/null; then
            att194=yes
        elif echo "${smart_atts[*]}" | grep -c 'Current Drive Temp' >/dev/null; then
            att194=yes
        fi

        sas_attibutes=()
        for strIn in "${smart_atts[@]}"; do
            if [[ $drive_type == "scsi" ]]; then  # SAS drive
                if [[ $strIn =~ "Elements in grown defect list" ]]; then
                    # 5 Elements in grown defect list
                    #short_attibutes "  5" zero "Elements in grown defect list: "
                    sas_attibutes+=("  5,zero,Elements in grown defect list: ,$strIn")

                elif [[ $strIn =~ "Current Drive Temperature" ]]; then
                    # 194 Current Drive Temperature
                    #short_attibutes "194" none "Current Drive Temperature:     "
                    sas_attibutes+=("194,none,Current Drive Temperature:     ,$strIn")
                fi

            else  # SATA drive
                if [[ ${strIn:0:3} == "  1" ]]; then
                    # 1 Raw read error rate
                    #if [[ $seagate == "yes" ]]; then
                    #    if [[ $smartversion -gt "6" ]]; then
                    #        short_attibutes "  1" zero
                    #    else
                    #        short_attibutes "  1" none
                    #    fi
                    #else
                        short_attibutes "  1" zero
                    #fi
#                elif [[ ${strIn:0:3} == "  3" ]]; then
#                    # 3 Spin_Up_Time
#                    # https://claude.ai/chat/619bf207-7a00-4177-801d-91c8bbd2fcf3
#                    #short_attibutes "  3" zero
#                    short_attibutes "  3" none
                elif [[ ${strIn:0:3} == "  5" ]]; then
                    # 5 Reallocated sectors - scrutiny and BackBlaze
                    short_attibutes "  5" zero
                elif [[ ${strIn:0:3} == "  7" ]]; then
                    # 7 Seek_Error_Rate
                    #if [[ $seagate == "yes" ]]; then
                    #    if [[ $smartversion -gt "6" ]]; then
                    #        short_attibutes "  7" zero
                    #    else
                    #        short_attibutes "  7" none
                    #    fi
                    #else
                        short_attibutes "  7" zero
                    #fi
                elif [[ ${strIn:0:3} == "  9" ]]; then
                    # 9 Power on hours
                    short_attibutes "  9" none
                elif [[ ${strIn:0:3} == " 10" ]]; then
                    # 10 Spin_Retry_Count - scrutiny
                    short_attibutes " 10" zero
                elif [[ ${strIn:0:3} == "187" ]]; then
                    # 187 Current pending sectors - BackBlaze
                    short_attibutes "187" zero
                elif [[ ${strIn:0:3} == "188" ]]; then
                    # 188 Current pending sectors - BackBlaze
                    short_attibutes "188" zero
                elif [[ ${strIn:0:3} == "190" && -z $att194 ]]; then
                    # 190 Airflow_Temperature
                    short_attibutes "190" none
                elif [[ ${strIn:0:3} == "194" ]]; then
                    # 194 Temperature - scrutiny
                    short_attibutes "194" none
                elif [[ ${strIn:0:3} == "195" ]]; then
                    # 195 Hardware_ECC_Recovered aka ECC_On_the_Fly_Count
                    #if [[ $seagate == "yes" ]]; then
                    #    if [[ $smartversion -gt "6" ]]; then
                    #        short_attibutes "195" zero
                    #    else
                    #        short_attibutes "195" none
                    #    fi
                    #else
                        short_attibutes "195" zero
                    #fi
                elif [[ ${strIn:0:3} == "197" ]]; then
                    # 197 Current pending sectors - scrutiny and BackBlaze
                    short_attibutes "197" zero
                elif [[ ${strIn:0:3} == "198" ]]; then
                    # 198 Offline uncorrectable - scrutiny and BackBlaze
                    short_attibutes "198" zero
                elif [[ ${strIn:0:3} == "199" ]]; then
                    # 199 UDMA_CRC_Error_Count
                    short_attibutes "199" zero
                elif [[ ${strIn:0:3} == "200" ]]; then
                    # 200 Multi_Zone_Error_Rate - WD
                    short_attibutes "200" zero
                elif [[ ${strIn:0:3} == "252" ]]; then
                    # 252 Added_Bad_Flash_Blk_Ct - Samsung SSD
                    short_attibutes "252" zero
                fi
            fi
        done

        # Sort SAS smart attributes by ID number
        sas_attibutes_sorted=()
        IFS=$'\n'
        sas_attibutes_sorted=($(sort -g <<<"${sas_attibutes[*]}"))  # Sort array
        unset IFS

        # Show SAS smart attributes sorted by ID number
        for att in "${sas_attibutes_sorted[@]}"; do
            arg1="$(echo "$att" | cut -d',' -f1)"
            arg2="$(echo "$att" | cut -d',' -f2)"
            arg3="$(echo "$att" | cut -d',' -f3)"
            strIn="$(echo "$att" | cut -d',' -f4)"
            short_attibutes "$arg1" "$arg2" "$arg3"
        done
    fi
}

smart_nvme(){ 
    # $1 is log type: error-log, smart-log, smart-log-add or self-test-log
    # $drive is nvme0n1 etc


    # (data_units_written x (Sector Size x 1000)) = Total Bytes Written
    # (data_units_read x (Sector Size x 1000)) = Total Bytes Read
    sector_size="$(cat "/sys/block/$drive/queue/logical_block_size")"


    if [[ $1 == "error-log" ]]; then
        # Retrieve Error Log and show error count
        #errlog="$(nvme error-log "/dev/$drive" | grep error_count | uniq)"
        if [[ -n $nvme_dtype ]]; then
            # NVMe drive in a USB enclosure. The nvme command can't be used
            errcount="$("$smartctl" -A -d "$nvme_dtype" "/dev/$drive" 2>/dev/null |\
                awk -F: '/^Error Information Log Entries:/ {gsub(/[ ,]/,"",$2); print $2; exit}')"
        else
            errlog="$(nvme error-log "/dev/$drive" | grep error_count | head -1)"
            errcount="$(echo "$errlog" | awk '{print $3}')"
        fi

        if [[ $errcount =~ ^[0-9]+$ ]]; then
            log_bad_nvme "SMART_Error_Counter_Log" "$errcount"
        fi

        if [[ $errcount -gt "0" ]]; then
            errtotal=$((errtotal +errcount))
            if [[ $increased != "yes" ]]; then
                echo -e "SMART Error Counter Log:         ${LiteRed}$errcount${Off}"
            elif [[ -n $show_increased ]]; then
                if [[ $first_run == "yes" ]]; then
                    new_atts+=(" ${Yellow}SMART_Error_Counter_Log${Off} ${LiteRed}$errcount${Off}")
                else
                    changed_atts+=("${Yellow}SMART_Error_Counter_Log${Off} ${LiteRed}$errcount${Off}$show_increased")
                fi
            fi
        else
            if [[ $increased != "yes" ]]; then
                echo -e "SMART Error Counter Log:         ${LiteGreen}No Errors Logged${Off}"
            elif [[ -n $show_increased ]]; then
                if [[ $first_run == "yes" ]]; then
                    new_atts+=(" ${Yellow}SMART_Error_Counter_Log${Off} $errcount")
                else
                    changed_atts+=("${Yellow}SMART_Error_Counter_Log${Off} $errcount$show_increased")
                fi
            fi
        fi
    elif [[ $1 == "smart-log" ]]; then
        # Retrieve SMART Log
        echo ""
        if [[ $smartversion -gt "6" ]]; then
            # smartctl7 is installed
            #readarray -t nvme_health_array < <(smartctl7 -A /dev/"$drive" | awk '/=== START OF SMART DATA SECTION ===/{flag=1;next}flag')
            readarray -t nvme_health_array < <("$smartctl" -A ${nvme_dtype:+-d $nvme_dtype} /dev/"$drive" | awk '/Health Information/{flag=1;next}flag')
        else
            # smartctl is not v7 so we need to use nvme command
            readarray -t nvme_health_array < <(nvme smart-log "/dev/$drive" | awk '/Smart Log for NVME/{flag=1;next}flag')
        fi
        for strIn in "${nvme_health_array[@]}"; do
            if [[ $smartversion -gt "6" ]]; then
                # smartctl7 is installed
                if echo "$strIn" | grep 'Critical Warning:' >/dev/null; then
                    if [[ $increased != "yes" ]]; then
                        echo -e "${Yellow}$strIn${Off}"
                    fi
                elif echo "$strIn" | grep 'Temperature:' >/dev/null; then
                    if [[ $increased != "yes" ]]; then
                        echo -e "${Yellow}$strIn${Off}"
                    fi
                elif echo "$strIn" | grep 'Percentage Used:' >/dev/null; then
                    if [[ $increased != "yes" ]]; then
                        echo -e "${Yellow}$strIn${Off}"
                    fi
                elif echo "$strIn" | grep 'Power On Hours:' >/dev/null; then
                    if [[ $increased != "yes" ]]; then
                        echo -e "${Yellow}$strIn${Off}"
                    fi
                elif echo "$strIn" | grep 'Unsafe Shutdowns:' >/dev/null; then
                    if [[ $increased != "yes" ]]; then
                        echo -e "${Yellow}$strIn${Off}"
                    fi
                elif echo "$strIn" | grep 'Media and Data Integrity Errors:' >/dev/null; then
                    if [[ $increased != "yes" ]]; then
                        echo -e "${Yellow}$strIn${Off}"
                    fi
                else
                    if [[ $increased != "yes" ]]; then
                        echo "$strIn"
                    fi
                fi
            else
                # smartctl7 not installed
                if echo "$strIn" | grep 'data_units_' >/dev/null; then
                    # Get data_units read or written
                    units="$(echo "$strIn" | awk '{print $3}')"
                    # Remove commas and convert to TB/GB/MB
                    #units_show="$(echo "${units//,}" | numfmt --to=si --suffix=B)"
                    units_show="$(echo $(( ${units//,} * sector_size * 1000 )) | numfmt --to=si --suffix=B --format="%.2f")"
                    # Show data_units read or written
                    if [[ $increased != "yes" ]]; then
                        echo "$strIn  ($units_show)"
                    fi
                elif echo "$strIn" | grep 'critical_warning' >/dev/null; then
                    if [[ $increased != "yes" ]]; then
                        echo -e "${Yellow}$strIn${Off}"
                    fi
                elif echo "$strIn" | grep 'temperature' >/dev/null; then
                    if [[ $increased != "yes" ]]; then
                        echo -e "${Yellow}$strIn${Off}"
                    fi
                elif echo "$strIn" | grep 'percentage_used' >/dev/null; then
                    if [[ $increased != "yes" ]]; then
                        echo -e "${Yellow}$strIn${Off}"
                    fi
                elif echo "$strIn" | grep 'power_on_hours' >/dev/null; then
                    if [[ $increased != "yes" ]]; then
                        echo -e "${Yellow}$strIn${Off}"
                    fi
                elif echo "$strIn" | grep 'unsafe_shutdowns' >/dev/null; then
                    if [[ $increased != "yes" ]]; then
                        echo -e "${Yellow}$strIn${Off}"
                    fi
                elif echo "$strIn" | grep 'media_errors' >/dev/null; then
                    if [[ $increased != "yes" ]]; then
                        echo -e "${Yellow}$strIn${Off}"
                    fi
                else
                    if [[ $increased != "yes" ]]; then
                        echo "$strIn"
                    fi
                fi
            fi
        done
        if [[ $smartversion -lt "7" ]]; then
            echo ""
        fi
    elif [[ $1 == "smart-log-add" ]]; then
        # Retrieve additional SMART Log
        nvme smart-log-add "/dev/$drive"    # Does not work
    elif [[ $1 == "self-test-log" ]]; then
        # Retrieve the SELF-TEST Log
        nvme self-test-log "/dev/$drive"    # Not used
    fi
}

short_attibutes_nvme(){ 
    # $1 is like "critical_warning"
    # $2 is "zero" or "none"
    # $3 is space padded attribute number like "  5" or "199"
    # $4 is attribute name with padding like "Unsafe_Shutdowns            "
    # $strIn is like "critical_warning                    : 0"
    if [[ "$strIn" ]]; then
        var1="$4"                                       # display string
        var2=$(echo "$strIn" | cut -d":" -f2 | xargs)   # value
        var3=$(echo "$4" | awk '{print $1}')            # name
        var4="$3"                                       # attribute number

        # Remove % from Percentage_Used
        #var2="${var2//%/}"  # Currently not used

        if [[ $2 == "zero" && "${var2:0:1}" -gt "0" ]]; then
            log_bad_nvme "$var3" "$var2"
            if [[ $increased != "yes" ]]; then
                echo -e "$var4 ${Yellow}$var1${Off} ${LiteRed}$var2${Off}$show_increased"
            elif [[ $first_run == "yes" ]]; then
                new_atts+=("$var4 ${Yellow}$var1${Off} ${LiteRed}$var2${Off}")
            else
                changed_atts+=("$var4 ${Yellow}$var1${Off} ${LiteRed}$var2${Off}$show_increased")
            fi
        elif [[  $2 == "none" && "${var2:0:1}" -gt "0" ]]; then
            if [[ $increased != "yes" ]]; then
                echo -e "$var4 $var1 $var2"
            fi
        else
            if [[ $increased != "yes" ]]; then
                echo -e "$var4 ${Yellow}$var1${Off} $var2"
            fi
        fi

        if [[ $var2 =~ ^[0-9]+$ ]]; then
            if [[ $2 == "zero" && $var2 -eq "0" ]]; then
                log_bad_nvme "$var3" "$var2"
                # Add to changed_atts if value changed to 0 (show_increased set by log_bad_nvme)
                if [[ -n $show_increased ]]; then
                    if [[ $increased == "yes" ]]; then
                        if [[ $first_run == "yes" ]]; then
                            new_atts+=("$var4 ${Yellow}$var1${Off} $var2")
                        else
                            changed_atts+=("$var4 ${Yellow}$var1${Off} $var2$show_increased")
                        fi
                    fi
                fi
            fi
        fi
    fi
}

show_health_nvme(){ 
    # $drive is nvme0 etc

    # Show only important SMART attributes
    if [[ -n $nvme_dtype ]]; then
        # NVMe drive in a USB enclosure. The nvme command can't be used so convert
        # the smartctl output to the "name : value" lines that nvme smart-log gives
        local line key val
        smart_atts=()
        while IFS= read -r line; do
            key="${line%%:*}"
            val="$(echo "${line#*:}" | xargs)"
            val="${val//,/}"
            case "$key" in
                "Critical Warning")
                    if [[ $val =~ ^0x[0-9a-fA-F]+$ ]]; then val=$((16#${val#0x})); fi
                    smart_atts+=("critical_warning : $val") ;;
                "Temperature")                      smart_atts+=("temperature : $val") ;;
                "Percentage Used")                  smart_atts+=("percentage_used : $val") ;;
                "Power On Hours")                   smart_atts+=("power_on_hours : $val") ;;
                "Unsafe Shutdowns")                 smart_atts+=("unsafe_shutdowns : $val") ;;
                "Media and Data Integrity Errors")  smart_atts+=("media_errors : $val") ;;
            esac
        done < <("$smartctl" -A -d "$nvme_dtype" /dev/"$drive" 2>/dev/null)
    else
        readarray -t smart_atts < <(nvme smart-log /dev/"$drive")
    fi
    for strIn in "${smart_atts[@]}"; do
        nvme_att="$(echo "$strIn" | cut -d":" -f1 | xargs)"

        if [[ $nvme_att == "critical_warning" ]]; then
            # 1 Critical_Warning
            short_attibutes_nvme "critical_warning" zero "  1" "Critical_Warning            "
        elif [[ $nvme_att == "temperature" ]]; then
            # 2 Temperature - scrutiny
            short_attibutes_nvme "temperature" none "  2" "Temperature                 "
        elif [[ $nvme_att == "percentage_used" ]]; then
            # 5 Percentage Used
            short_attibutes_nvme "percentage_used" none "  5" "Percentage_Used             "
        elif [[ $nvme_att == "power_on_hours" ]]; then
            # 12 Power On Hours
            short_attibutes_nvme "power_on_hours" none " 12" "Power_On_Hours              "
        elif [[ $nvme_att == "unsafe_shutdowns" ]]; then
            # 13 Unsafe Shutdowns
            short_attibutes_nvme "unsafe_shutdowns" zero " 13" "Unsafe_Shutdowns            "
        elif [[ $nvme_att == "media_errors" ]]; then
            # 14 Media Errors
            short_attibutes_nvme "media_errors" zero " 14" "Media_Errors                "
        fi
    done
}

show_nvme_overall_health(){ 
    # Show SMART overall health if smartctl7 is installed
    # $nvme_dtype is set if it's a NVMe drive in a USB enclosure
    local strIn
    if [[ $smartversion -gt "6" ]]; then
        strIn=$("$smartctl" -H ${nvme_dtype:+-d $nvme_dtype} /dev/"$drive" 2>/dev/null | grep 'health')
        if $(echo "$strIn" | grep -qi PASSED); then
            if [[ $increased != "yes" ]]; then
                echo -e "SMART overall-health self-assessment test result: ${LiteGreen}PASSED${Off}"
            fi
        elif $(echo "$strIn" | grep -qi 'Health Status: OK'); then
            if [[ $increased != "yes" ]]; then
                echo -e "SMART Health Status: ${LiteGreen}OK${Off}"
            fi
        else
            if [[ $increased != "yes" ]]; then
                echo "$strIn"
            fi
        fi
    fi
}

show_usb_nvme_hint(){ 
    # Without smartctl 7 a NVMe drive in a USB enclosure can't be read, so show a hint
    # below the SMART errors. Real SATA drives show "SATA Version is" with -d sat.
    if { [[ $drive == usb* ]] || is_usb "$drive"; } && [[ $increased != "yes" && ${smartversion:-6} -lt 7 ]]; then
        if [[ $(detect_dtype) == sat ]]; then
            if ! "$smartctl" -d sat -i /dev/"$drive" 2>/dev/null | grep -q 'SATA Version is'; then
                echo ""
                txt common usb_nvme_hint "This may be an NVMe drive in a USB enclosure. Install SynoCli Disk Tools so Drive Info can read its S.M.A.R.T. data."
                #txt common usb_nvme_hint "S.M.A.R.T. data could not be read. If this an NVMe drive in a USB enclosure, install SynoCli Disk Tools so Drive Info can read it."
            fi
        fi
    fi
}

show_usb_nvme_health(){ 
    # NVMe drive in a USB enclosure
    # $drive is usb1 etc and $nvme_dtype is sntrealtek, sntjmicron or sntasmedia
    show_nvme_overall_health

    smart_nvme error-log
    if [[ $errcount -gt "0" ]]; then
        errtotal=$((errtotal +errcount))
    fi

    if [[ $errcount -gt "0" ]] || [[ $all == "yes" ]]; then
        smart_nvme smart-log
    else
        show_health_nvme
    fi
}

is_seagate(){ 
    # Check if drive is Seagate or Seagate based Synology HAT3300
    local dt
    dt=$(detect_dtype)
    # "Device Model:     Synology HAT3300-4T" -> "HAT3300-4T"
    DEVICE=$("$smartctl" -A -i -d "$dt" -T permissive /dev/"$drive" 2>/dev/null | awk -F: '/Device Model/{gsub(/^[ \t]+/,"",$2); print $2; exit}')
    DEVICE="${DEVICE#Synology }"
    if [[ -z $DEVICE ]]; then
        DEVICE=$("$smartctl" -A -i -d "$dt" -T permissive /dev/"$drive" 2>/dev/null | awk -F ' ' '/Product/{print $2}')
    fi
    if [[ "${DEVICE:0:2}" == "ST" ]] || [[ "${DEVICE:0:7}" == "HAT3300" ]]; then
        return 0
    else
        return 1
    fi
}

# Add drives to drives array if running from task scheduler
if [[ $sch_task == "yes" ]]; then
    for d in /sys/block/*; do
        # $d is /sys/block/sata1 etc
        case "$(basename "${d}")" in
            sd*|hd*)
                if [[ $d =~ [hs]d[a-z][a-z]?$ ]]; then
                    if is_usb "$d"; then  # Add USB drives except flash drives
                        if not_flash_drive "$d"; then  # Add USB drives except flash drives
                            drives+=("$(basename "${d}")")
                        fi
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
                    drives+=("$(basename "${d}")")
                fi
            ;;
            usb*)
                if [[ $d =~ usb[0-9]?[0-9]?$ ]]; then
                    if not_flash_drive "$d"; then  # Add USB drives except flash drives
                        drives+=("$(basename "${d}")")
                    fi
                fi
            ;;
        esac
    done
fi

if [[ -z "$errtotal" ]]; then errtotal=0 ; fi


# Create smart.log file if needed
smart_log="${logpath}"/smart.log
if [[ ! -f $smart_log ]]; then
    touch "$smart_log"
    if [[ "$dsm" -gt 6 || "$build" -ge 101188 ]]; then
        chown drive_info:drive_info "$smart_log"
    fi
    chmod 660 "$smart_log"
fi

# Fix owner:group from older versions
if [[ "$dsm" -gt 6 || "$build" -ge 101188 ]]; then
    chown drive_info:drive_info "$smart_log"
    chmod 660 "$smart_log"
fi

# Sort HDD and SSD devices by DSM drive name
for drive in "${drives[@]}"; do
    get_drive_num
    drive_number="$(echo "$drive_num" | xargs)"

    if [[ $sch_task == "yes" ]]; then
        #if echo "$drive_number" | grep -q -E '^System Drive'; then
        if [[ $is_system_drive == "yes" ]]; then
            sys_drives+=("${drive_number:?},${drive:?}")
        elif [[ ${#drive_id} == "1" ]]; then
            drives_1+=("${drive_number:?},${drive:?}")
        elif [[ ${#drive_id} == "2" ]]; then
            drives_2+=("${drive_number:?},${drive:?}")
        elif [[ ${#drive_id} == "3" ]]; then
            drives_3+=("${drive_number:?},${drive:?}")
        elif echo "$drive_number" | grep -q -E '\(DX|\(RX|\(FX'; then
            d_number="$(echo "$drive_num" | cut -d"(" -f1 | xargs)"
            if [[ ${#d_number} == "1" ]]; then
                eunit_drives_1+=("${drive_number:?},${drive:?}")
            elif [[ ${#d_number} == "2" ]]; then
                eunit_drives_2+=("${drive_number:?},${drive:?}")
            elif [[ ${#d_number} == "3" ]]; then
                eunit_drives_3+=("${drive_number:?},${drive:?}")
            fi
        fi
    else
        drives_sorted+=("${drive_number:?},${drive:?}")
    fi
done

if [[ $sch_task == "yes" ]]; then
    # Sort HDD/SSD drives_1 array
    IFS=$'\n'
    drives_sorted=($(sort <<<"${drives_1[*]}"))  # Sort array
    unset IFS

    # Sort HDD/SSD drives_2 array
    IFS=$'\n'
    drives_sorted_2=($(sort <<<"${drives_2[*]}"))  # Sort array
    unset IFS

    # Append drives_sorted_2 to drives_sorted
    for d in "${drives_sorted_2[@]}"; do
        drives_sorted+=("$d")
    done

    # Sort HDD/SSD drives_3 array
    IFS=$'\n'
    drives_sorted_3=($(sort <<<"${drives_3[*]}"))  # Sort array
    unset IFS

    # Append drives_sorted_3 to drives_sorted
    for d in "${drives_sorted_3[@]}"; do
        drives_sorted+=("$d")
    done


    # Sort HDD/SSD sys_drives array
    IFS=$'\n'
    sys_drives_sorted=($(sort <<<"${sys_drives[*]}"))  # Sort array
    unset IFS

    # Append sys_drives_sorted to drives_sorted
    for d in "${sys_drives_sorted[@]}"; do
        drives_sorted+=("$d")
    done


    # Get array of connected expansion units
    # Only device tree models have syno_slot_mapping so we use different method
    for f in /tmp/eunitinfo_*; do
        if [[ -f "$f" ]]; then
            eunits+=("$(synogetkeyvalue "$f" EUnitModel)")
        fi
    done

    # Sort eunit HDD/SSD eunit_drives_1 array
    IFS=$'\n'
    eunit_drives_sorted=($(sort <<<"${eunit_drives_1[*]}"))  # Sort array
    unset IFS

    # Sort eunit HDD/SSD eunit_drives_2 array
    IFS=$'\n'
    eunit_drives_sorted_2=($(sort <<<"${eunit_drives_2[*]}"))  # Sort array
    unset IFS

    # Append eunit_drives_sorted_2 to eunit_drives_sorted
    for d in "${eunit_drives_sorted_2[@]}"; do
        eunit_drives_sorted+=("$d")
    done

    # Sort eunit HDD/SSD eunit_drives_3 array
    IFS=$'\n'
    eunit_drives_sorted_3=($(sort <<<"${eunit_drives_3[*]}"))  # Sort array
    unset IFS

    # Append eunit_drives_sorted_3 to eunit_drives_sorted
    for d in "${eunit_drives_sorted_3[@]}"; do
        eunit_drives_sorted+=("$d")
    done

    # Append eunit drives to drives_sorted in eunit order then drive number order
    for e in "${eunits[@]}"; do
        for d in "${eunit_drives_sorted[@]}"; do
            if echo "$d" | grep -q "$e"; then
                drives_sorted+=("$d")
            fi
        done
    done
fi

# HDD and SSD
for d in "${drives_sorted[@]}"; do
    # Get drive from 'drive num,drive' in $d
    drive="${d#*,}"

    if is_flash_drive "/sys/block/$drive"; then
        [[ $increased == "yes" ]] && continue   # nothing to compare for flash drives
        get_drive_num
        model="$(trim "$(cat "/sys/block/$drive/device/model")")"
        if [[ -t 1 ]]; then  # Running in terminal
            echo -e "\n${Cyan}${drive_num}${Off}   $model  /dev/$drive"
        else
            echo -e "\n${Cyan}${drive_num}${Off}"
        fi
        txt common usb_flash_no_smart "S.M.A.R.T. is not supported on USB flash drives"
        [[ $sch_task == "yes" ]] && echo -e " \n"
        continue
    fi

    [[ $debug == "yes" ]] && detect_dtype log >/dev/null
  
    # Empty arrays
    changed_atts=()
    new_atts=()

    # Check if a NVMe drive in a USB enclosure
    nvme_dtype=""
    if [[ $drive == usb* ]] || is_usb "$drive"; then
        usb_dtype="$(detect_dtype)"
        if [[ $usb_dtype == snt* ]]; then
            nvme_dtype="$usb_dtype"
        fi
    fi

    # Show drive model and serial
    get_drive_num
    show_drive_model

    # Check if a Seagate drive
    if is_seagate "$drive"; then
        seagate="yes"
    else
        seagate=
    fi

    # Show SATA/SAS drive SMART info
    if [[ -n $nvme_dtype ]]; then
        # NVMe drive in a USB enclosure
        show_usb_nvme_health
    elif [[ "$dsm" -gt 6 || "$build" -ge 101188 ]]; then
        # DSM 7 or newer

        # Show SMART test status if SMART test running
        drive_type=$(detect_dtype)
        percentleft=$("$smartctl" -a -d "$drive_type" -T permissive /dev/"$drive" 2>/dev/null | grep "  Self-test routine in progress" | cut -d " " -f9-13)

        if [[ $percentleft ]]; then
            hourselapsed=$("$smartctl" -a -d "$drive_type" -T permissive /dev/"$drive" 2>/dev/null | grep "  Self-test routine in progress" | cut -d " " -f21)
            if [[ $increased != "yes" ]]; then
                echo "Drive $model $serial $percentleft remaining, $hourselapsed hours elapsed."
            fi
        else
            # Show drive health
            show_health
        fi
    else
        # DSM 6 or older

        # Show SMART test status if SMART test running
        drive_type=$(detect_dtype)
        percentdone=$("$smartctl" -a -d "$drive_type" -T permissive /dev/"$drive" 2>/dev/null | grep "ScanStatus" | cut -d " " -f3-4)
        if [[ $percentdone ]]; then
            hourselapsed=$("$smartctl" -a -d "$drive_type" -T permissive /dev/"$drive" 2>/dev/null | grep "  Self-test routine in progress" | cut -d " " -f21)
            if [[ $increased != "yes" ]]; then
                echo "Drive $model $serial ${percentdone}% done."
            fi
        else
            # Show drive health
            show_health
        fi
    fi

    show_usb_nvme_hint

    if [[ $increased == "yes" ]]; then
        if [[ ${#changed_atts[@]} -gt "0" ]]; then
            if echo "${changed_atts[*]}" | grep -q -E 'Increased|Decreased'; then
                increased_count=$((increased_count +1))
                echo -e "$show_drive_info"
                for i in "${changed_atts[@]}"; do
                    if echo "$i" | grep -q -E 'Increased|Decreased'; then
                        echo -e "$i"
                        change_count=$((change_count +1))
                    fi
                done
            fi
        fi
    fi

    if [[ $first_run == "yes" ]]; then
        if [[ ${#new_atts[@]} -gt "0" ]]; then
            increased_count=$((increased_count +1))
            echo -e "$show_drive_info"
            for i in "${new_atts[@]}"; do
                echo -e "$i"
            done
        fi
    fi

    if [[ $sch_task == "yes" ]]; then
        echo -e " \n"
    fi
done


# Sort NVMe devices by DSM drive number and PCIe M.2 Card model
for drive in "${nvmes[@]}"; do
    get_nvme_num
    drive_number="$(echo "$drive_num" | xargs)"

    m2_card="$(synonvme --m2-card-model-get /dev/"$drive")"
    if echo "$m2_card" | grep -q 'Not M.2 adapter card'; then
        m2_card=""
        nvmes_sorted+=("${drive_number:?},${drive:?}")
    else
        nvmes_sorted+=("${drive_number:?} (${m2_card}),${drive:?}")
    fi
done

# NVMe drives
for d in "${nvmes_sorted[@]}"; do
    # Get drive_num and drive from 'drive num,drive' in $d
    drive_num="${d%%,*}  "  # Get contents of variable before comma
    drive="${d#*,}"         # Get contents of variable after comma

    # Empty the arrays
    nvme_dtype=""
    changed_atts=()
    new_atts=()

    # Show drive model and serial
    #get_nvme_num  # Uncomment to hide PCIe M2 card model
    show_drive_model

    # Show SMART overall health if smartctl7 is installed
    nvme_dtype=""
    show_nvme_overall_health

    smart_nvme error-log
    if [[ $errcount -gt "0" ]]; then
        errtotal=$((errtotal +errcount))
    fi

    # Show SMART attributes
    if [[ $errcount -gt "0" ]] || [[ $all == "yes" ]]; then
        # Show all SMART attributes if health != passed, or -a/--all option used
        smart_nvme smart-log        
    else
        # Show only important SMART attributes
        show_health_nvme
    fi

    if [[ $increased == "yes" ]]; then
        if [[ ${#changed_atts[@]} -gt "0" ]]; then
            if echo "${changed_atts[*]}" | grep -q -E 'Increased|Decreased'; then
                increased_count=$((increased_count +1))
                echo -e "$show_drive_info"
                for i in "${changed_atts[@]}"; do
                    if echo "$i" | grep -q -E 'Increased|Decreased'; then
                        echo -e "$i"
                        change_count=$((change_count +1))
                    fi
                done
            fi
        fi
    fi

    if [[ $first_run == "yes" ]]; then
        if [[ ${#new_atts[@]} -gt "0" ]]; then
            increased_count=$((increased_count +1))
            echo -e "$show_drive_info"
            for i in "${new_atts[@]}"; do
                echo -e "$i"
            done
        fi
    fi

    if [[ $sch_task == "yes" ]]; then
        echo -e " \n"
    fi
done

if [[ $increased == "yes" ]]; then
    if [[ -z $increased_count ]]; then
        echo -e "\n${LiteGreen}No drives have increased important SMART attributes${Off}"
        warn=""
        errtotal="0"
    elif [[ $first_run == "yes" ]]; then
        echo -e "\nThe above drives have important SMART attributes greater than zero"
        warn=""
        errtotal="0"
    fi
fi

# Make smart.log readable by inserting new line above each section
awk 'NR>1 && /^\[/ && prev!="" {print ""} {print; prev=$0}' \
    "$smart_log" > /tmp/smart.tmp \
    && mv /tmp/smart.tmp "$smart_log"

#if [[ $sch_task == "yes" ]]; then
#    echo -e "\n \n "  # For task scheduler email readability
#fi

if [[ $warn -gt "0" ]]; then
    errtotal=$((errtotal +warn))
fi

if [[ $change_count -gt "0" ]]; then
    errtotal=$((errtotal +change_count))
fi

exit "$errtotal"
