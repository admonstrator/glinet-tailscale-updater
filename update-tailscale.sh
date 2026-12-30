#!/bin/sh
# shellcheck shell=ash
# shellcheck disable=SC3036
# Description: This script updates tailscale on GL.iNet routers
# Thread: https://forum.gl-inet.com/t/how-to-update-tailscale-on-arm64/37582
# Author: Admon
SCRIPT_VERSION="2026.12.30.01"
SCRIPT_NAME="update-tailscale.sh"
UPDATE_URL="https://app.gl-i.net/tailscale"
TAILSCALE_TINY_URL="https://app.gl-i.net/tailscale/releases/latest"

# ==============================================================================
# Variables & Constants
# ==============================================================================

# User Preferences (Defaults)
IGNORE_FREE_SPACE=0
FORCE=0
FORCE_UPGRADE=0
RESTORE=0
NO_UPX=0
NO_DOWNLOAD=0
NO_TINY=0
SELECT_RELEASE=0
SHOW_LOG=0
TESTING=0
ENABLE_SSH=0
ENABLE_NAT=0
SKIP_CONFIG=0

# Runtime Variables
USER_WANTS_SSH=""
USER_WANTS_NAT=""
BACKUP_PATH=""
IS_GLINET=0
IS_GLKVM=0
FIRMWARE_VERSION=0
GLKVM_MODEL=""
GLKVM_VERSION=""
TAILSCALE_BIN_DIR="/usr/sbin"
TINY_VARIANT="upx"
TINY_ASSET=""
TINY_DOWNLOAD_PATH=""

# Constants - Tiny build variants (issue #95)
# The uncompressed tiny build is about 27-30 MB. It is downloaded straight
# into the binary directory, next to the old binary, so it needs this much
# free space there. Devices below LOW_RAM_MB get a hint about --no-upx.
NOUPX_MIN_FREE_MB=35
LOW_RAM_MB=200

# Constants - Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
INFO='\033[0m' # No Color

# Constants - GL.iNet KVM devices (Comet GL-RM1, Comet Pro GL-RM10)
# These devices are not OpenWrt: tailscale is managed by a BusyBox init
# script and the binaries live where its DAEMON= line points to (/usr/bin).
GLKVM_VERSION_FILE="/etc/version"
GLKVM_INIT_SCRIPT="/etc/init.d/S99tailscale"
GLKVM_CONFIG_FILE="/etc/kvmd/user/tailscale.json"
GLKVM_STATE_DIR="/etc/kvmd/user/tailscale"
GLKVM_DEFAULT_BIN_DIR="/usr/bin"

# Constants - GL.iNet router service files (issue #92)
TS_INIT_SCRIPT="/etc/init.d/tailscale"
TS_FIREWALL_SCRIPT="/etc/firewall.tailscale.sh"

# ==============================================================================
# Helper Functions
# ==============================================================================

log() {
    local level=$1
    local message=$2
    local timestamp
    timestamp=$(date +"%Y-%m-%d %H:%M:%S")
    local color=$INFO # Default to no color
    local symbol=""

    # Assign color and symbol based on level
    case "$level" in
    ERROR)
        color=$RED
        symbol="[X] "
        ;;
    WARNING)
        color=$YELLOW
        symbol="[!] "
        ;;
    SUCCESS)
        color=$GREEN
        symbol="[OK] "
        ;;
    INFO)
        symbol="[->] "
        ;;
    esac

    # Build output with or without timestamp
    if [ "$SHOW_LOG" -eq 1 ]; then
        printf "${color}[$timestamp] $symbol$message${INFO}\n"
    else
        printf "${color}$symbol$message${INFO}\n"
    fi
}

tailscale_bin() {
    # Prints the path of the installed binary ($1 is tailscale or tailscaled)
    # so version checks never pick up a stale copy earlier in PATH.
    # Falls back to the bare command name when it is not installed there.
    if [ -x "$TAILSCALE_BIN_DIR/$1" ]; then
        printf '%s\n' "$TAILSCALE_BIN_DIR/$1"
    else
        printf '%s\n' "$1"
    fi
}

# Downloads work with curl or wget, whichever is installed (some firmwares
# ship only one of them). curl is preferred: on OpenWrt 25.x uclient-fetch
# (wget) stalls until timeout on github.com responses with very large headers.
http_download() {
    # Saves URL $1 to file $2. Tries curl first, then wget.
    # Removes partial files on failure so callers can test with -f
    local rc
    rm -f "$2"
    if command -v curl >/dev/null; then
        curl -fsSL --connect-timeout 15 --speed-limit 1 --speed-time 30 -o "$2" "$1"
        rc=$?
        if [ "$rc" -eq 0 ]; then
            return 0
        fi
        rm -f "$2"
        # 22: the server answered with an HTTP error (404, 403, ...). wget
        # would get the same answer, so only retry when curl got no answer
        if [ "$rc" -eq 22 ]; then
            return 1
        fi
        command -v wget >/dev/null && log "WARNING" "curl failed for $1, retrying with wget" >&2
    fi
    if command -v wget >/dev/null; then
        if wget -q -T 30 -O "$2" "$1"; then
            return 0
        fi
        rm -f "$2"
        command -v curl >/dev/null || log "WARNING" "wget failed for $1 (installing curl may help)" >&2
    fi
    return 1
}

http_get() {
    # Prints the body of URL $1 to stdout. Buffered through a temp file so a
    # failed curl attempt never leaves partial output before the wget retry
    local tmp="/tmp/.http_get.$$"
    if http_download "$1" "$tmp"; then
        cat "$tmp"
        rm -f "$tmp"
        return 0
    fi
    return 1
}

free_space_mb() {
    # Prints the free space in MB of the file system that holds directory $1
    df -P -k "$1" 2>/dev/null | awk 'NR == 2 { printf "%d\n", $4 / 1024 }'
}

mem_total_mb() {
    # Prints the total RAM of the device in MB
    awk '/^MemTotal:/ { printf "%d\n", $2 / 1024 }' /proc/meminfo 2>/dev/null
}

is_upx_packed() {
    # Returns 0 if file $1 is a UPX packed executable. UPX writes the magic
    # "UPX!" into every packed file, a plain Go binary does not contain it.
    [ -f "$1" ] && grep -q 'UPX!' "$1" 2>/dev/null
}

reclaimable_kb() {
    # Prints how many KB are freed when file $1 is replaced. On OpenWrt
    # overlay systems only files in the upper layer free space, files from
    # the read-only firmware image (squashfs) keep using it.
    if [ ! -f "$1" ] || [ -L "$1" ]; then
        echo 0
        return 0
    fi
    if [ -d "/overlay/upper" ] && [ ! -f "/overlay/upper$1" ]; then
        echo 0
        return 0
    fi
    du -k "$1" | awk '{ print $1 }'
}

# ==============================================================================
# System Checks & Pre-flight
# ==============================================================================

detect_platform() {
    # Sets IS_GLINET, FIRMWARE_VERSION, IS_GLKVM, GLKVM_MODEL, GLKVM_VERSION
    # and TAILSCALE_BIN_DIR. Every other function reads these variables
    # instead of probing the file system itself.
    local daemon_path
    IS_GLINET=0
    IS_GLKVM=0
    FIRMWARE_VERSION=0
    GLKVM_MODEL=""
    GLKVM_VERSION=""
    TAILSCALE_BIN_DIR="/usr/sbin"

    # GL.iNet router firmware (OpenWrt based) ships /etc/glversion
    if [ -f "/etc/glversion" ]; then
        FIRMWARE_VERSION=$(cut -c1 </etc/glversion)
        IS_GLINET=1
        return 0
    fi

    # GL.iNet KVM devices carry RK_MODEL=... in /etc/version and manage
    # tailscale through a plain BusyBox init script (issue #89)
    if grep -qs '^RK_MODEL=' "$GLKVM_VERSION_FILE" || [ -f "$GLKVM_INIT_SCRIPT" ]; then
        IS_GLKVM=1
        GLKVM_MODEL=$(sed -n 's/^RK_MODEL=//p' "$GLKVM_VERSION_FILE" 2>/dev/null | head -n 1)
        GLKVM_VERSION=$(sed -n 's/^RK_VERSION=//p' "$GLKVM_VERSION_FILE" 2>/dev/null | head -n 1)
        TAILSCALE_BIN_DIR="$GLKVM_DEFAULT_BIN_DIR"
        # Follow the DAEMON= line of the init script so the binaries land
        # where the service actually starts them from
        if [ -f "$GLKVM_INIT_SCRIPT" ]; then
            daemon_path=$(sed -n 's/^DAEMON=\([^[:space:]]*\).*$/\1/p' "$GLKVM_INIT_SCRIPT" | head -n 1)
            daemon_path=${daemon_path#\"}
            daemon_path=${daemon_path%\"}
            daemon_path=${daemon_path#\'}
            daemon_path=${daemon_path%\'}
            case "$daemon_path" in
            /*/tailscaled)
                TAILSCALE_BIN_DIR="${daemon_path%/tailscaled}"
                ;;
            esac
        fi
        return 0
    fi

    # Anything else is treated as plain OpenWrt
    return 0
}

preflight_check() {
    AVAILABLE_SPACE=$(df -P -k / | tail -n 1 | awk '{print $4/1024}')
    AVAILABLE_SPACE=$(printf "%.0f" "$AVAILABLE_SPACE")
    ARCH=$(uname -m)
    # Detect the platform: GL.iNet router, GL.iNet KVM or plain OpenWrt
    detect_platform
    PREFLIGHT=0
    TINY_ARCH=""

    log "INFO" "Checking the prerequisites"
    if [ "$IS_GLINET" -eq 1 ] && [ "${FIRMWARE_VERSION}" -lt 4 ]; then
        log "ERROR" "This script needs GL.iNet firmware version 4 or higher."
        PREFLIGHT=1
    elif [ "$IS_GLINET" -eq 1 ]; then
        log "SUCCESS" "GL.iNet firmware version: $FIRMWARE_VERSION"
    elif [ "$IS_GLKVM" -eq 1 ]; then
        log "SUCCESS" "GL.iNet KVM detected: model ${GLKVM_MODEL:-unknown}, firmware ${GLKVM_VERSION:-unknown}"
        log "INFO" "The Tailscale binaries are in $TAILSCALE_BIN_DIR"
        if [ ! -f "$GLKVM_INIT_SCRIPT" ]; then
            log "ERROR" "$GLKVM_INIT_SCRIPT not found. This firmware does not manage Tailscale, so the script cannot restart it."
            PREFLIGHT=1
        fi
    else
        log "SUCCESS" "OpenWrt detected"
    fi
    if [ "$ARCH" = "aarch64" ]; then
        TINY_ARCH="arm64"
        log "SUCCESS" "Architecture: arm64"
    elif [ "$ARCH" = "armv7l" ]; then
        TINY_ARCH="arm"
        log "SUCCESS" "Architecture: armv7"
    elif [ "$ARCH" = "x86_64" ]; then
        TINY_ARCH="amd64"
        log "SUCCESS" "Architecture: x86_64"
    elif [ "$ARCH" = "mips" ]; then
        # Determine from OpenWrt release info if devices uses mipsle architecture
        MIPS_ARCH=$(sed -n "s/^DISTRIB_ARCH='\(.*\)_.*'$/\1/p" /etc/openwrt_release)
        case "$MIPS_ARCH" in
            "mipsel" | "mips_24kc")
                TINY_ARCH="mipsle"
                log "SUCCESS" "Architecture: mipsle"
                ;;
            *)
                TINY_ARCH="mips"
                log "SUCCESS" "Architecture: mips"
                ;;
        esac
    else
        log "ERROR" "This script only supports arm64, armv7, x86_64, mips and mipsle"
        PREFLIGHT=1
    fi
    if [ "$AVAILABLE_SPACE" -lt 15 ]; then
        log "ERROR" "Not enough space. Free up some space and try again."
        log "ERROR" "The script needs at least 15 MB of free space, but only $AVAILABLE_SPACE MB is available."
        log "ERROR" "To skip this check, use --ignore-free-space."
        if [ "$IGNORE_FREE_SPACE" -eq 1 ]; then
            log "WARNING" "Continuing without enough space because of --ignore-free-space"
            log "WARNING" "Available space: $AVAILABLE_SPACE MB"
        else
            PREFLIGHT=1
        fi
    else
        log "SUCCESS" "Available space: $AVAILABLE_SPACE MB"
    fi
    # Check if curl or wget is present (one of them is enough)
    if command -v curl >/dev/null; then
        log "SUCCESS" "curl is installed."
    elif command -v wget >/dev/null; then
        log "SUCCESS" "wget is installed."
    else
        log "ERROR" "The script needs curl or wget, but neither is installed."
        PREFLIGHT=1
    fi

    if [ "$PREFLIGHT" -eq "1" ]; then
        log "ERROR" "Your device does not meet the prerequisites. Exiting"
        exit 1
    else
        log "SUCCESS" "Your device meets the prerequisites."
    fi
}

backup() {
    local timestamp
    local backup_dir

    BACKUP_PATH=""

    # The positional parameters collect the paths to archive, relative to /
    set --
    if [ "${IS_GLKVM:-0}" -eq 1 ]; then
        # GL.iNet KVM: JSON config plus the state dir with the node identity
        if [ -e "$GLKVM_CONFIG_FILE" ]; then
            set -- "$@" "${GLKVM_CONFIG_FILE#/}"
        fi
        if [ -e "$GLKVM_STATE_DIR" ]; then
            set -- "$@" "${GLKVM_STATE_DIR#/}"
        fi
        if [ "$#" -eq 0 ]; then
            log "WARNING" "No Tailscale config found in ${GLKVM_CONFIG_FILE%/*}. Skipping the backup."
            return 0
        fi
    else
        if [ ! -e "/etc/config/tailscale" ]; then
            log "WARNING" "/etc/config/tailscale not found. Skipping the backup."
            return 0
        fi
        set -- "etc/config/tailscale"
    fi

    log "INFO" "Backing up the Tailscale config"
    timestamp=$(date +"%Y-%m-%d_%H-%M-%S")
    backup_dir="/root/tailscale_config_backup"
    BACKUP_PATH="$backup_dir/$timestamp.tar.gz"

    if ! mkdir -p "$backup_dir"; then
        log "ERROR" "Could not create the backup directory: $backup_dir"
        BACKUP_PATH=""
        return 1
    fi

    if ! tar czf "$BACKUP_PATH" -C "/" "$@"; then
        log "ERROR" "Could not back up the Tailscale config. Cancelling the update."
        rm -f "$BACKUP_PATH"
        BACKUP_PATH=""
        return 1
    fi

    log "SUCCESS" "Backup created: $BACKUP_PATH"
    if [ "${IS_GLKVM:-0}" -eq 1 ]; then
        log "INFO" "The backup does not include the binaries. Use --select-release to install a specific Tailscale version."
    else
        log "INFO" "The backup does not include the binaries. Use --restore to get the firmware's own back."
    fi
    return 0
}

# ==============================================================================
# Update Logic (Download, Install)
# ==============================================================================

set_tiny_asset() {
    # Sets TINY_ASSET and TINY_DOWNLOAD_PATH for the variant in TINY_VARIANT.
    # The uncompressed build goes straight into the binary directory, so the
    # ~27 MB never sit in /tmp, which is RAM on OpenWrt.
    if [ "$TINY_VARIANT" = "noupx" ]; then
        TINY_ASSET="tailscaled-noupx-linux-$TINY_ARCH"
        TINY_DOWNLOAD_PATH="$TAILSCALE_BIN_DIR/tailscaled.new"
    else
        TINY_ASSET="tailscaled-linux-$TINY_ARCH"
        TINY_DOWNLOAD_PATH="/tmp/tailscaled-linux-$TINY_ARCH"
    fi
}

select_tiny_variant() {
    # The UPX compressed build stays the default. --no-upx selects the
    # uncompressed build: it needs much more flash, but it does not unpack
    # itself into RAM on every start (issue #95).
    local free_mb
    local mem_mb
    TINY_VARIANT="upx"
    if [ "$NO_UPX" -eq 1 ]; then
        free_mb=$(free_space_mb "$TAILSCALE_BIN_DIR")
        free_mb=${free_mb:-0}
        if [ "$free_mb" -ge "$NOUPX_MIN_FREE_MB" ]; then
            TINY_VARIANT="noupx"
            log "INFO" "Installing the uncompressed tiny build because of --no-upx"
        elif [ "$IGNORE_FREE_SPACE" -eq 1 ]; then
            TINY_VARIANT="noupx"
            log "WARNING" "Trying the uncompressed tiny build with only $free_mb MB free because of --ignore-free-space"
        else
            log "WARNING" "The uncompressed tiny build needs about $NOUPX_MIN_FREE_MB MB in $TAILSCALE_BIN_DIR, but only $free_mb MB is free"
            log "WARNING" "Falling back to the UPX compressed tiny build"
        fi
    else
        mem_mb=$(mem_total_mb)
        if [ -n "$mem_mb" ] && [ "$mem_mb" -lt "$LOW_RAM_MB" ]; then
            log "INFO" "This device has only $mem_mb MB RAM. The UPX compressed build unpacks itself into RAM on every start."
            log "INFO" "If you have about $NOUPX_MIN_FREE_MB MB of free space, use --no-upx to save RAM."
        fi
    fi
    set_tiny_asset
}

get_latest_tailscale_version_tiny() {
    # Will attempt to download the latest version of tailscale from the updater repository
    # This is the default behavior
    local installed_variant
    select_tiny_variant
    log "INFO" "Looking for the latest tiny Tailscale version"
    TAILSCALE_VERSION_NEW=$(http_get "$TAILSCALE_TINY_URL/version.txt")
    if [ -z "$TAILSCALE_VERSION_NEW" ]; then
        log "ERROR" "Could not find the latest Tailscale version. Check your internet connection."
        exit 1
    fi
    TAILSCALE_VERSION_OLD="$("$(tailscale_bin tailscale)" --version | head -1)"
    if [ "$TAILSCALE_VERSION_NEW" = "$TAILSCALE_VERSION_OLD" ] && [ "$FORCE_UPGRADE" -eq 0 ]; then
        # Both builds carry the same version, so switching between them
        # must not stop here
        if is_upx_packed "$TAILSCALE_BIN_DIR/tailscaled"; then
            installed_variant="upx"
        else
            installed_variant="noupx"
        fi
        if [ "$installed_variant" = "$TINY_VARIANT" ]; then
            log "SUCCESS" "You are already on the latest version: $TAILSCALE_VERSION_OLD"
            log "INFO" "To reinstall it, use --force-upgrade."
            log "INFO" "If the tiny version causes problems, try the full version with --no-tiny."
            log "INFO" "The full version needs at least 50 MB of free space."
            exit 0
        fi
        if [ "$TINY_VARIANT" = "noupx" ]; then
            log "INFO" "The UPX compressed build of $TAILSCALE_VERSION_OLD is installed. Switching to the uncompressed build"
        else
            log "INFO" "The uncompressed build of $TAILSCALE_VERSION_OLD is installed. Switching to the UPX compressed build"
        fi
    elif [ "$TAILSCALE_VERSION_NEW" = "$TAILSCALE_VERSION_OLD" ] && [ "$FORCE_UPGRADE" -eq 1 ]; then
        log "WARNING" "Reinstalling because of --force-upgrade"
    fi
    log "INFO" "The latest Tailscale version is $TAILSCALE_VERSION_NEW"
    log "INFO" "Downloading Tailscale"
    if ! http_download "$TAILSCALE_TINY_URL/$TINY_ASSET" "$TINY_DOWNLOAD_PATH" && [ "$TINY_VARIANT" = "noupx" ]; then
        # Releases built before issue #95 have no uncompressed asset
        log "WARNING" "Could not download the uncompressed tiny build. Older releases do not provide it, or the flash is full."
        log "WARNING" "Falling back to the UPX compressed tiny build"
        TINY_VARIANT="upx"
        set_tiny_asset
        http_download "$TAILSCALE_TINY_URL/$TINY_ASSET" "$TINY_DOWNLOAD_PATH"
    fi
    # Check if download was successful
    if [ ! -s "$TINY_DOWNLOAD_PATH" ]; then
        rm -f "$TINY_DOWNLOAD_PATH"
        log "ERROR" "Could not download Tailscale. Exiting"
        log "ERROR" "File not found: $TINY_DOWNLOAD_PATH"
        exit 1
    fi
}

get_latest_tailscale_version() {
    if [ -d "/tmp/tailscale" ]; then
        rm -rf /tmp/tailscale
    fi
    mkdir /tmp/tailscale
    if [ "$NO_DOWNLOAD" -eq 1 ]; then
        log "INFO" "Skipping the download because of --no-download"
        log "INFO" "Download the Tailscale archive yourself and save it as /tmp/tailscale.tar.gz"
        TAILSCALE_VERSION_NEW="manually"
    else
        log "INFO" "Looking for the latest official Tailscale version on pkgs.tailscale.com"
        if [ "$ARCH" = "aarch64" ]; then
            TAILSCALE_VERSION_NEW=$(http_get https://pkgs.tailscale.com/stable/ | grep -o 'tailscale_[0-9]*\.[0-9]*\.[0-9]*_arm64\.tgz' | head -n 1)
        elif [ "$ARCH" = "armv7l" ]; then
            TAILSCALE_VERSION_NEW=$(http_get https://pkgs.tailscale.com/stable/ | grep -o 'tailscale_[0-9]*\.[0-9]*\.[0-9]*_arm\.tgz' | head -n 1)
        elif [ "$ARCH" = "x86_64" ]; then
            TAILSCALE_VERSION_NEW=$(http_get https://pkgs.tailscale.com/stable/ | grep -o 'tailscale_[0-9]*\.[0-9]*\.[0-9]*_amd64\.tgz' | head -n 1)
        elif [ "$ARCH" = "mips" ]; then
            MIPS_ARCH=$(sed -n "s/^DISTRIB_ARCH='\(.*\)_.*'$/\1/p" /etc/openwrt_release)
            case "$MIPS_ARCH" in
                "mipsel" | "mips_24kc")
                    TAILSCALE_VERSION_NEW=$(http_get https://pkgs.tailscale.com/stable/ | grep -o 'tailscale_[0-9]*\.[0-9]*\.[0-9]*_mipsle\.tgz' | head -n 1)
                    ;;
                *)
                    TAILSCALE_VERSION_NEW=$(http_get https://pkgs.tailscale.com/stable/ | grep -o 'tailscale_[0-9]*\.[0-9]*\.[0-9]*_mips\.tgz' | head -n 1)
                    ;;
            esac
        fi
        if [ -z "$TAILSCALE_VERSION_NEW" ]; then
            log "ERROR" "Could not find the latest Tailscale version. Check your internet connection."
            exit 1
        fi
        TAILSCALE_VERSION_OLD="$("$(tailscale_bin tailscale)" --version | head -1)"
        if [ "$TAILSCALE_VERSION_NEW" = "$TAILSCALE_VERSION_OLD" ] && [ "$FORCE_UPGRADE" -eq 0 ]; then
            log "SUCCESS" "You are already on the latest version."
            exit 0
        elif [ "$TAILSCALE_VERSION_NEW" = "$TAILSCALE_VERSION_OLD" ] && [ "$FORCE_UPGRADE" -eq 1 ]; then
            log "WARNING" "Reinstalling because of --force-upgrade"
        fi
        log "INFO" "The latest Tailscale version is $TAILSCALE_VERSION_NEW"
        log "INFO" "Downloading Tailscale"
        http_download "https://pkgs.tailscale.com/stable/$TAILSCALE_VERSION_NEW" /tmp/tailscale.tar.gz
        # Check if download was successful
    fi
    if [ ! -f "/tmp/tailscale.tar.gz" ]; then
        log "ERROR" "Could not download Tailscale. Exiting"
        log "ERROR" "File not found: /tmp/tailscale.tar.gz"
        exit 1
    fi

    log "INFO" "Looking for the Tailscale binaries in the archive"
    TAILSCALE_SUBDIR_IN_TAR=$(tar tzf /tmp/tailscale.tar.gz | grep /$ | head -n 1)
    TAILSCALE_SUBDIR_IN_TAR=${TAILSCALE_SUBDIR_IN_TAR%/}
    if [ -z "$TAILSCALE_SUBDIR_IN_TAR" ]; then
        log "ERROR" "The archive does not contain the Tailscale binaries. Exiting"
        exit 1
    fi
    log "SUCCESS" "Found the Tailscale binaries in $TAILSCALE_SUBDIR_IN_TAR"
    log "INFO" "Extracting Tailscale"
    tar xzf /tmp/tailscale.tar.gz -C /tmp/tailscale

    # Removing archive
    rm /tmp/tailscale.tar.gz

    check_space_for_full_binaries
}

check_space_for_full_binaries() {
    # The full binaries are no longer UPX compressed on the device, so make
    # sure they fit before tailscale is stopped and anything is replaced
    local new_kb
    local free_kb
    local needed_kb
    local name
    new_kb=0
    for name in tailscale tailscaled; do
        if [ -f "/tmp/tailscale/$TAILSCALE_SUBDIR_IN_TAR/$name" ]; then
            new_kb=$((new_kb + $(du -k "/tmp/tailscale/$TAILSCALE_SUBDIR_IN_TAR/$name" | awk '{ print $1 }')))
            new_kb=$((new_kb - $(reclaimable_kb "$TAILSCALE_BIN_DIR/$name")))
        fi
    done
    # Keep 1 MB headroom for the config and the backup archive
    needed_kb=$((new_kb + 1024))
    free_kb=$(df -P -k "$TAILSCALE_BIN_DIR" 2>/dev/null | awk 'NR == 2 { print $4 }')
    free_kb=${free_kb:-0}
    if [ "$free_kb" -ge "$needed_kb" ]; then
        log "SUCCESS" "Enough space for the full binaries: $((needed_kb / 1024)) MB needed, $((free_kb / 1024)) MB available"
        return 0
    fi
    if [ "$IGNORE_FREE_SPACE" -eq 1 ]; then
        log "WARNING" "Continuing because of --ignore-free-space. The full binaries need $((needed_kb / 1024)) MB, but only $((free_kb / 1024)) MB is available"
        return 0
    fi
    log "ERROR" "Not enough space for the full binaries: $((needed_kb / 1024)) MB needed, $((free_kb / 1024)) MB available in $TAILSCALE_BIN_DIR"
    log "ERROR" "Free up some space, or run the script without --no-tiny to install the tiny version."
    rm -rf /tmp/tailscale
    exit 1
}

cleanup_stale_binaries() {
    # GL.iNet KVM only: earlier runs of this script installed the tiny build
    # into /usr/sbin, where the firmware never looks (issue #89). Remove that
    # leftover only on its exact fingerprint - /usr/sbin/tailscale is a
    # symlink to tailscaled and /usr/sbin/tailscaled is a regular file.
    # In every other case do nothing and print nothing.
    local link_target
    if [ "${IS_GLKVM:-0}" -ne 1 ] || [ "$TAILSCALE_BIN_DIR" = "/usr/sbin" ]; then
        return 0
    fi
    # Never touch the directory the binaries are installed into
    if [ "$(readlink -f "$TAILSCALE_BIN_DIR" 2>/dev/null)" = "$(readlink -f /usr/sbin 2>/dev/null)" ]; then
        return 0
    fi
    if [ ! -L "/usr/sbin/tailscale" ] || [ -L "/usr/sbin/tailscaled" ] || [ ! -f "/usr/sbin/tailscaled" ]; then
        return 0
    fi
    link_target=$(readlink "/usr/sbin/tailscale" 2>/dev/null)
    case "$link_target" in
    /usr/sbin/tailscaled | tailscaled)
        log "INFO" "Removing old Tailscale binaries that an earlier run left in /usr/sbin"
        rm -f "/usr/sbin/tailscale" "/usr/sbin/tailscaled"
        ;;
    esac
    return 0
}

install_tailscale() {
    # Stop tailscale
    stop_tailscale
    cleanup_stale_binaries
    # Moving tailscale to the directory the service starts it from
    log "INFO" "Installing Tailscale in $TAILSCALE_BIN_DIR"
    # Check if tailscale binary is present
    if [ ! -f "/tmp/tailscale/$TAILSCALE_SUBDIR_IN_TAR/tailscale" ]; then
        log "ERROR" "tailscale binary not found. Exiting"
        exit 1
    fi
    if [ ! -f "/tmp/tailscale/$TAILSCALE_SUBDIR_IN_TAR/tailscaled" ]; then
        log "ERROR" "tailscaled binary not found. Exiting"
        exit 1
    fi
    mv "/tmp/tailscale/$TAILSCALE_SUBDIR_IN_TAR/tailscale" "$TAILSCALE_BIN_DIR/tailscale"
    mv "/tmp/tailscale/$TAILSCALE_SUBDIR_IN_TAR/tailscaled" "$TAILSCALE_BIN_DIR/tailscaled"
    # Remove temporary files
    log "INFO" "Removing temporary files"
    rm -rf /tmp/tailscale
}

install_tiny_tailscale() {
    # The download path comes from set_tiny_asset, the default keeps the
    # behaviour from before issue #95
    local tiny_file="${TINY_DOWNLOAD_PATH:-/tmp/tailscaled-linux-$TINY_ARCH}"
    # Stop tailscale
    stop_tailscale
    cleanup_stale_binaries
    # Moving tailscale to the directory the service starts it from
    log "INFO" "Installing Tailscale in $TAILSCALE_BIN_DIR"
    # Check if tailscale binary is present
    if [ ! -f "$tiny_file" ]; then
        log "ERROR" "tailscaled binary not found. Exiting"
        exit 1
    fi
    # /tmp is RAM, so for the UPX build this mv copies onto the flash and
    # fails when the flash runs full. Stop instead of starting a broken binary
    if ! mv "$tiny_file" "$TAILSCALE_BIN_DIR/tailscaled"; then
        rm -f "$tiny_file"
        log "ERROR" "Could not install tailscaled into $TAILSCALE_BIN_DIR (flash full?)"
        log "ERROR" "Free up some space and run the script again, or use --restore to go back to the firmware version"
        exit 1
    fi
    # Create symlink for tailscale (replaces a separate firmware binary)
    ln -sf "$TAILSCALE_BIN_DIR/tailscaled" "$TAILSCALE_BIN_DIR/tailscale"
    # Make the binary executable
    chmod +x "$TAILSCALE_BIN_DIR/tailscaled"
    # Remove temporary files
    log "INFO" "Removing temporary files"
    rm -f "$tiny_file"
    # Restart tailscale
    start_tailscale
}

# ==============================================================================
# Configuration
# ==============================================================================

cleanup_sysupgrade_conf() {
    # Earlier versions could add the installation to /etc/sysupgrade.conf to keep
    # it over firmware upgrades. That put old files into the new firmware, where
    # they do not match the GL.iNet scripts (issue #92). Only remove the entries
    # this script has written, everything else in the file belongs to the user.
    local conf="/etc/sysupgrade.conf"
    local pattern='^/usr/sbin/tailscaled\{0,1\}$\|^/etc/config/tailscale$\|^/root/tailscale_config_backup/'
    [ "$IS_GLINET" -eq 1 ] && [ -f "$conf" ] || return 0
    # With --skip-config the user maintains gl_tailscale, so its entry stays
    if [ "${SKIP_CONFIG:-0}" -eq 0 ]; then
        pattern="$pattern"'\|^/usr/bin/gl_tailscale$'
    fi
    if grep -q "$pattern" "$conf"; then
        sed -i "\\#$pattern#d" "$conf"
        log "INFO" "Removed the old Tailscale entries from $conf. This script no longer keeps Tailscale over firmware upgrades"
    fi
    return 0
}

invoke_modify_script() {
    if [ "$IS_GLINET" -eq 1 ] && [ -f "/usr/bin/gl_tailscale" ]; then
        if [ "$SKIP_CONFIG" -eq 1 ]; then
            log "WARNING" "Leaving the gl_tailscale script unchanged because of --skip-config"
            log "INFO" "Make these changes yourself:"
            echo ""
            echo "1. In /usr/bin/gl_tailscale, find the line that starts with 'param=\"--advertise-routes=\$routes\"'"
            echo "   Change it to: param=\"--advertise-routes=\$routes --stateful-filtering=false\""
            echo ""
            if [ "$USER_WANTS_SSH" != "${USER_WANTS_SSH#[y]}" ]; then
                echo "2. To enable SSH, run these commands:"
                echo "   uci set tailscale.settings.ssh_enabled=1"
                echo "   uci commit tailscale"
                echo ""
                echo "3. In /usr/bin/gl_tailscale, add this block after the 'add_guest_policy_route' call:"
                echo '        ssh_enabled=$(uci -q get tailscale.settings.ssh_enabled)'
                echo '        if [ "$ssh_enabled" = "1" ]; then'
                echo '            param="$param --ssh"'
                echo '        fi'
            fi
            return 0
        fi

        log "INFO" "Adapting the gl_tailscale script to the new Tailscale version"
        # Restore original gl_tailscale script from rom first
        if [ -f "/rom/usr/bin/gl_tailscale" ]; then
            cp /rom/usr/bin/gl_tailscale /usr/bin/gl_tailscale
            log "SUCCESS" "Restored the original gl_tailscale script from /rom"
        else
            log "WARNING" "No gl_tailscale script in /rom. Using the existing one"
        fi
        # Search for param="--advertise-routes=$routes" and add --stateful-filtering=false 
        sed -i 's|param="--advertise-routes=$routes"|param="--advertise-routes=$routes --stateful-filtering=false"|g' /usr/bin/gl_tailscale

        # Use the pre-collected user preference for SSH
        if [ "$USER_WANTS_SSH" != "${USER_WANTS_SSH#[y]}" ]; then
            log "INFO" "Enabling Tailscale SSH support"
            # Check if the pattern to insert after exists
            if ! grep -q "add_guest_policy_route" /usr/bin/gl_tailscale; then
                log "ERROR" "Could not find 'add_guest_policy_route' in the gl_tailscale script"
                log "ERROR" "The script cannot enable SSH support for you"
                log "INFO" "You may have to add it yourself"
            else
                # Set UCI config value
                uci set tailscale.settings.ssh_enabled=1
                uci commit tailscale
                # Insert SSH check snippet before the tailscale up command
                sed -i '/add_guest_policy_route/a\\n        ssh_enabled=$(uci -q get tailscale.settings.ssh_enabled)\n        if [ "$ssh_enabled" = "1" ]; then\n            param="$param --ssh"\n        fi' /usr/bin/gl_tailscale
                # Verify that the snippet was inserted successfully
                if grep -q "ssh_enabled=\$(uci -q get tailscale.settings.ssh_enabled)" /usr/bin/gl_tailscale; then
                    log "SUCCESS" "Added SSH support to the gl_tailscale script"
                else
                    log "ERROR" "Could not add SSH support to the gl_tailscale script"
                    log "INFO" "You may have to add it yourself"
                fi
            fi
        else
            log "INFO" "Tailscale SSH stays off"
            uci set tailscale.settings.ssh_enabled=0
            uci commit tailscale
        fi

        log "SUCCESS" "The gl_tailscale script is ready"
    else
        log "INFO" "No GL.iNet router or no gl_tailscale script found. Skipping the GL.iNet changes"
    fi
}

fix_init_cleanup() {
    # Issue #92: the GL.iNet init script runs "tailscaled --cleanup" on every
    # start, even if the daemon is already running. Newer tailscale versions
    # remove the address of tailscale0 during the cleanup and the kernel drops
    # all its routes with it. procd keeps the running daemon, so the routes stay
    # lost until the next restart. tailscaled cleans up on its own when it
    # starts, so skipping the call for a running daemon is safe.
    [ "$IS_GLINET" -eq 1 ] && [ -f "$TS_INIT_SCRIPT" ] || return 0
    if grep -q 'pidof tailscaled .*tailscaled --cleanup' "$TS_INIT_SCRIPT"; then
        return 0
    fi
    if [ "$SKIP_CONFIG" -eq 1 ]; then
        log "INFO" "To keep the exit node working after a reboot, change this line in start_service in $TS_INIT_SCRIPT:"
        echo "   /usr/sbin/tailscaled --cleanup 2>/dev/null"
        echo "   Change it to: pidof tailscaled >/dev/null || /usr/sbin/tailscaled --cleanup 2>/dev/null"
        echo ""
        return 0
    fi
    # Only touch start_service, the cleanup in stop_service has to stay
    sed -i '/^start_service()/,/^}/s#^\( *\)\(/usr/sbin/tailscaled --cleanup.*\)$#\1pidof tailscaled >/dev/null || \2#' "$TS_INIT_SCRIPT"
    if grep -q 'pidof tailscaled .*tailscaled --cleanup' "$TS_INIT_SCRIPT"; then
        log "SUCCESS" "Fixed the Tailscale init script. The exit node now keeps working after a reboot"
    else
        log "WARNING" "Could not find the cleanup call in $TS_INIT_SCRIPT, so the file was not changed"
    fi
    return 0
}

enable_exit_node_nat() {
    # Issue #92: GL.iNet creates the tailscale0 firewall zone without
    # masquerading. LAN clients then enter the tunnel with their private address
    # and most exit nodes drop that traffic. Newer firmware has its own switch
    # for this (tailscale.settings.masq), older firmware gets it added here.
    [ "$IS_GLINET" -eq 1 ] || return 0
    [ "$USER_WANTS_NAT" != "${USER_WANTS_NAT#[y]}" ] || return 0
    if [ "$SKIP_CONFIG" -eq 1 ]; then
        log "INFO" "To enable NAT for LAN clients, run these commands:"
        if grep -qs 'tailscale\.settings\.masq' /usr/bin/gl_tailscale "$TS_FIREWALL_SCRIPT"; then
            echo "   uci set tailscale.settings.masq=1"
            echo "   uci commit tailscale"
            echo "   /usr/bin/gl_tailscale restart"
        else
            echo "   uci set firewall.tailscale0.masq=1"
            echo "   uci commit firewall"
            echo "   /etc/init.d/firewall reload"
        fi
        echo ""
        return 0
    fi
    if ! grep -qs 'tailscale\.settings\.masq' /usr/bin/gl_tailscale "$TS_FIREWALL_SCRIPT"; then
        if ! grep -qs '^    uci commit firewall$' "$TS_FIREWALL_SCRIPT"; then
            log "ERROR" "Could not enable NAT for LAN clients: $TS_FIREWALL_SCRIPT is missing or has an unknown layout"
            return 0
        fi
        # The zone is deleted and created again when tailscale is toggled in the
        # web UI, so the option has to be applied by this script every time
        sed -i '/^    uci commit firewall$/i\
    # Added by update-tailscale.sh\
    masq=$(uci -q get tailscale.settings.masq)\
    if [ "$enabled" = "1" ] \&\& [ "${masq:-0}" != "$(uci -q get firewall.$TS_ZONE.masq || echo 0)" ]; then\
        uci set firewall.$TS_ZONE.masq="${masq:-0}"\
        let need_reload+=1\
    fi\
' "$TS_FIREWALL_SCRIPT"
    fi
    if [ "$(uci -q get tailscale.settings.masq)" != "1" ]; then
        uci set tailscale.settings.masq=1
        # Remember who enabled it, so --restore only reverts our own change
        uci set tailscale.settings.masq_by_updater=1
        uci commit tailscale
    fi
    log "SUCCESS" "NAT for LAN clients enabled"
    return 0
}

restore_glinet_scripts() {
    # Reverts fix_init_cleanup and enable_exit_node_nat
    if grep -qs 'pidof tailscaled .*tailscaled --cleanup' "$TS_INIT_SCRIPT" && [ -f "/rom$TS_INIT_SCRIPT" ]; then
        cp "/rom$TS_INIT_SCRIPT" "$TS_INIT_SCRIPT"
        log "SUCCESS" "Restored the Tailscale init script"
    fi
    if grep -qs 'Added by update-tailscale.sh' "$TS_FIREWALL_SCRIPT" && [ -f "/rom$TS_FIREWALL_SCRIPT" ]; then
        cp "/rom$TS_FIREWALL_SCRIPT" "$TS_FIREWALL_SCRIPT"
        log "SUCCESS" "Restored the Tailscale firewall script"
    fi
    if [ "$(uci -q get tailscale.settings.masq_by_updater)" = "1" ]; then
        uci -q delete tailscale.settings.masq
        uci -q delete tailscale.settings.masq_by_updater
        uci commit tailscale
        if uci -q get firewall.tailscale0.masq >/dev/null; then
            uci -q delete firewall.tailscale0.masq
            uci commit firewall
            /etc/init.d/firewall reload 2>/dev/null
        fi
        log "SUCCESS" "NAT for LAN clients disabled"
    fi
    return 0
}

# ==============================================================================
# Service Management
# ==============================================================================

restart_tailscale() {
    stop_tailscale
    start_tailscale
}

start_tailscale() {
    local rc
    log "INFO" "Starting Tailscale"
    # Only on GL.iNet routers, use gl_tailscale to start
    if [ -f "/usr/bin/gl_tailscale" ]; then
        /usr/bin/gl_tailscale restart 2>/dev/null
        sleep 3
        return
    elif [ "${IS_GLKVM:-0}" -eq 1 ]; then
        # Keep the init script output visible, hiding it kept issue #89 unnoticed
        if "$GLKVM_INIT_SCRIPT" start; then
            rc=0
        else
            rc=$?
        fi
        if [ "$rc" -ne 0 ]; then
            log "WARNING" "$GLKVM_INIT_SCRIPT start returned $rc"
        fi
        sleep 3
        # The init script only prints DISABLED when tailscale is switched off
        # in the KVM web UI. Check its config like it does, without jq:
        # strip all whitespace, then look for "enable":true
        if [ ! -f "$GLKVM_CONFIG_FILE" ] ||
            ! tr -d ' \t\r\n' <"$GLKVM_CONFIG_FILE" | grep -q '"enable":true'; then
            log "WARNING" "Tailscale is turned off in the KVM web UI. It starts once you turn it on there."
        fi
        return
    else
        /etc/init.d/tailscale start 2>/dev/null
        sleep 3
        return
    fi
}

stop_tailscale() {
    local rc
    log "INFO" "Stopping Tailscale"
    # Only on GL.iNet routers, use gl_tailscale to stop
    if [ -f "/usr/bin/gl_tailscale" ]; then
        /usr/bin/gl_tailscale stop 2>/dev/null
        sleep 3
        return
    elif [ "${IS_GLKVM:-0}" -eq 1 ]; then
        # Keep the init script output visible, hiding it kept issue #89 unnoticed
        if "$GLKVM_INIT_SCRIPT" stop; then
            rc=0
        else
            rc=$?
        fi
        if [ "$rc" -ne 0 ]; then
            log "WARNING" "$GLKVM_INIT_SCRIPT stop returned $rc"
        fi
        sleep 3
        return
    else
        /etc/init.d/tailscale stop 2>/dev/null
        sleep 3
        return
    fi
}

# ==============================================================================
# User Interaction & Special Modes
# ==============================================================================

invoke_help() {
    printf "\033[1mUsage:\033[0m \033[92m./update-tailscale.sh\033[0m [\033[93mOPTIONS\033[0m]\n"
    printf "\033[1mOptions:\033[0m\n"
    printf "  \033[93m--ignore-free-space\033[0m  \033[97mSkip the free space check\033[0m\n"
    printf "  \033[93m--force\033[0m              \033[97mDo not ask for confirmation\033[0m\n"
    printf "  \033[93m--force-upgrade\033[0m      \033[97mReinstall even if you have the latest version\033[0m\n"
    printf "  \033[93m--restore\033[0m            \033[97mGo back to the firmware's own Tailscale version\033[0m\n"
    printf "  \033[93m--no-upx\033[0m             \033[97mInstall the uncompressed tiny build (more flash, less RAM)\033[0m\n"
    printf "  \033[93m--no-download\033[0m        \033[97mUse /tmp/tailscale.tar.gz, do not download (only with --no-tiny)\033[0m\n"
    printf "  \033[93m--no-tiny\033[0m            \033[97mInstall the full official package from pkgs.tailscale.com\033[0m\n"
    printf "  \033[93m--select-release\033[0m     \033[97mChoose which release to install\033[0m\n"
    printf "  \033[93m--ssh\033[0m                \033[97mEnable Tailscale SSH\033[0m\n"
    printf "  \033[93m--exit-node-nat\033[0m      \033[97mGive LAN clients internet access through an exit node (NAT)\033[0m\n"
    printf "  \033[93m--skip-config\033[0m        \033[97mLeave the GL.iNet scripts unchanged and show manual steps\033[0m\n"
    printf "  \033[93m--testing\033[0m            \033[97mUse prerelease versions from the testing branch\033[0m\n"
    printf "  \033[93m--log\033[0m                \033[97mShow timestamps in log messages\033[0m\n"
    printf "  \033[93m--help\033[0m               \033[97mShow this help\033[0m\n"
}

invoke_intro() {
    echo "============================================================"
    echo ""
    echo "  OpenWrt/GL.iNet Tailscale Updater by Admon"
    echo "  Version: $SCRIPT_VERSION"
    echo ""
    echo "============================================================"
    echo ""
    printf " \033[36mTired of using SSH and manual scripts to manage Tailscale?\033[0m\n"
    printf " \033[36mTry the new Tailscale web UI for GL routers by @remotetohome.io\033[0m\n"
    printf " \033[36mSee https://link.admon.me/tailscale-ui\033[0m\n"
    echo ""
    echo "============================================================"
    echo ""
    echo "  Support this project:"
    echo "    - GitHub: github.com/sponsors/admonstrator"
    echo "    - Ko-fi: ko-fi.com/admon"
    echo "    - Buy Me a Coffee: buymeacoffee.com/admon"
    echo ""
    echo "============================================================"
    echo ""
}

collect_user_preferences() {
    log "INFO" "Checking your settings before the update starts"
    echo ""

    # The full binaries are no longer UPX compressed on the device
    if [ "$NO_TINY" -eq 1 ] && [ "$NO_UPX" -eq 1 ]; then
        log "INFO" "--no-upx has no effect together with --no-tiny. The full binaries are never compressed"
    fi
    # --no-download only applies to the full binaries from /tmp/tailscale.tar.gz
    if [ "$NO_TINY" -eq 0 ] && [ "$NO_DOWNLOAD" -eq 1 ]; then
        log "INFO" "--no-download only works together with --no-tiny. The tiny build is always downloaded"
    fi

    # Ask about SSH (only for GL.iNet routers)
    if [ "$IS_GLINET" -eq 1 ] && [ -f "/usr/bin/gl_tailscale" ]; then
        if [ "$ENABLE_SSH" -eq 1 ]; then
            USER_WANTS_SSH="y"
            log "INFO" "Enabling Tailscale SSH because of --ssh"
        elif [ "$FORCE" -eq 1 ]; then
            USER_WANTS_SSH="n"
            log "INFO" "Skipping Tailscale SSH because of --force"
        else
            echo "┌────────────────────────────────────────────────────────────────────────────────┐"
            echo "| Tailscale SSH                                                                  |"
            echo "| Lets you connect to your router with SSH over Tailscale,                       |"
            echo "| for example from the Tailscale web interface.                                  |"
            echo "| More information: https://tailscale.com/kb/1193/tailscale-ssh/                 |"
            echo "| You can change this later in the UCI config.                                   |"
            echo "└────────────────────────────────────────────────────────────────────────────────┘"
            printf "> \033[36mDo you want to enable Tailscale SSH?\033[0m (y/N) "
            read -r USER_WANTS_SSH
            USER_WANTS_SSH=$(echo "$USER_WANTS_SSH" | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')
            echo ""
        fi
    fi

    # Ask about NAT for LAN clients (only for GL.iNet routers)
    if [ "$IS_GLINET" -eq 1 ] && [ -f "/usr/bin/gl_tailscale" ]; then
        if [ "$(uci -q get tailscale.settings.masq)" = "1" ]; then
            # Keep it, a firmware upgrade may have reverted the firewall script
            USER_WANTS_NAT="y"
            log "INFO" "NAT for LAN clients is already on and stays on"
        elif [ "$ENABLE_NAT" -eq 1 ]; then
            USER_WANTS_NAT="y"
            log "INFO" "Enabling NAT for LAN clients because of --exit-node-nat"
        elif [ "$FORCE" -eq 1 ]; then
            USER_WANTS_NAT="n"
            log "INFO" "Skipping NAT for LAN clients because of --force"
        else
            echo "┌────────────────────────────────────────────────────────────────────────────────┐"
            echo "| NAT for LAN Clients (Exit Node)                                                |"
            echo "| Say yes if your LAN clients lose internet access when you select an exit node. |"
            echo "| Other Tailscale devices then see this router's address for all LAN clients.    |"
            echo "| You do not need this if you do not use an exit node.                           |"
            echo "└────────────────────────────────────────────────────────────────────────────────┘"
            printf "> \033[36mDo you want to enable NAT for LAN clients?\033[0m (y/N) "
            read -r USER_WANTS_NAT
            USER_WANTS_NAT=$(echo "$USER_WANTS_NAT" | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')
            echo ""
        fi
    fi

    # Final confirmation unless --force is used
    if [ "$FORCE" -eq 0 ]; then
        printf "\033[93m┌──────────────────────────────────────────────────┐\033[0m\n"
        printf "\033[93m| Are you sure you want to continue? (y/N)         |\033[0m\n"
        printf "\033[93m└──────────────────────────────────────────────────┘\033[0m\n"
        read -r answer
        answer_lower=$(echo "$answer" | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')
        if [ "$answer_lower" != "${answer_lower#[y]}" ]; then
            log "INFO" "Starting the update"
            echo ""
        else
            log "SUCCESS" "Ok, see you next time!"
            exit 0
        fi
    else
        log "WARNING" "Continuing without confirmation because of --force"
        echo ""
    fi
}

choose_release_label() {
    log "INFO" "Getting the list of releases"
    available_labels=$(http_get "https://api.github.com/repos/admonstrator/glinet-tailscale-updater/releases" | grep '"tag_name"' | sed 's/.*": "\([^"]*\)".*/\1/')
    
    if [ -z "$available_labels" ]; then
        log "ERROR" "Could not get the list of releases. Check your internet connection."
        exit 1
    fi

    log "INFO" "Available releases:"
    
    # Display labels with numbered options
    i=1
    for label in $available_labels; do
        printf "\033[93m %d) %s\033[0m\n" "$i" "$label"
        i=$((i + 1))
    done

    printf "\033[93m Enter the number of the release you want: \033[0m"
    read -r label_choice
    selected_label=$(echo "$available_labels" | sed -n "${label_choice}p")
    
    if [ -z "$selected_label" ]; then
        log "ERROR" "Invalid choice. Exiting"
        exit 1
    else
        log "INFO" "You chose $selected_label"
        TAILSCALE_TINY_URL="https://github.com/admonstrator/glinet-tailscale-updater/releases/download/$selected_label"
        log "WARNING" "Tailscale does not officially support downgrades."
        log "WARNING" "A downgrade can cause problems."
        log "WARNING" "Do you want to continue? (y/N)"
        read -r answer
        answer_lower=$(echo "$answer" | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')
        if [ "$answer_lower" != "${answer_lower#[y]}" ]; then
            log "INFO" "OK, continuing"
        else
            log "ERROR" "Ok, see you next time!"
            exit 0
        fi
    fi
}

is_valid_script() {
    # Rejects truncated downloads and error pages before they replace the
    # running script: shebang, entry point at the end, and valid sh syntax
    [ -s "$1" ] || return 1
    [ "$(head -n 1 "$1")" = "#!/bin/sh" ] || return 1
    grep -q '^main "\$@"' "$1" || return 1
    sh -n "$1" 2>/dev/null || return 1
    return 0
}

invoke_update() {
    log "INFO" "Checking for script updates"
    local update_url="$UPDATE_URL"
    if [ "$TESTING" -eq 1 ]; then
        update_url="https://raw.githubusercontent.com/admonstrator/glinet-tailscale-updater/testing/update-tailscale.sh"
        log "INFO" "Testing mode: getting script updates from the testing branch"
    fi
    # Download once and take the version from the very file that gets
    # installed, so the check and the install can never see different files
    local new_script="/tmp/$SCRIPT_NAME"
    if ! http_download "$update_url" "$new_script"; then
        log "WARNING" "Could not check for script updates. Continuing with the current version"
        return 0
    fi
    SCRIPT_VERSION_NEW=$(grep -o 'SCRIPT_VERSION="[0-9]\{4\}\.[0-9]\{2\}\.[0-9]\{2\}\.[0-9]\{2\}"' "$new_script" | head -n 1 | cut -d '"' -f 2)
    if [ -z "$SCRIPT_VERSION_NEW" ]; then
        log "WARNING" "The downloaded file does not look like this script. Continuing with the current version"
        rm -f "$new_script"
        return 0
    fi
    if [ "$SCRIPT_VERSION_NEW" != "$SCRIPT_VERSION" ]; then
        log "WARNING" "There is a new version of this script: $SCRIPT_VERSION_NEW"
        log "INFO" "Updating the script"
        if ! is_valid_script "$new_script"; then
            log "ERROR" "The downloaded script is incomplete or damaged. Continuing with the current version"
            rm -f "$new_script"
            return 0
        fi
        # Get current script path
        SCRIPT_PATH=$(readlink -f "$0")
        # Copy next to the current script first. /tmp is RAM and the script
        # lives on flash, so a full flash must fail here, while the old script
        # is still in place. The final mv is a rename on the same filesystem.
        if ! cp "$new_script" "$SCRIPT_PATH.new" || ! chmod +x "$SCRIPT_PATH.new" ||
            ! mv -f "$SCRIPT_PATH.new" "$SCRIPT_PATH"; then
            log "ERROR" "Could not replace $SCRIPT_PATH (flash full?). Continuing with the current version"
            rm -f "$SCRIPT_PATH.new" "$new_script"
            return 0
        fi
        rm -f "$new_script"
        log "INFO" "The script is updated and will now restart"
        sleep 3
        exec "$SCRIPT_PATH" "$@"
    else
        rm -f "$new_script"
        log "SUCCESS" "The script is up to date"
    fi
}

invoke_outro() {
    log "SUCCESS" "Done. Installed Tailscale version (client, daemon):"
    "$(tailscale_bin tailscale)" version
    "$(tailscale_bin tailscaled)" --version
    echo ""
    echo ""
    echo "If you like this script, you can support the project:"
    echo "  - GitHub: github.com/sponsors/admonstrator"
    echo "  - Ko-fi: ko-fi.com/admon"
    echo "  - Buy Me a Coffee: buymeacoffee.com/admon"
    
    # Show a warning that SSH will disconnect if you are conected via Tailscale SSH
    # Continue to enable Tailscale SSH if requested
    if [ "$USER_WANTS_SSH" != "${USER_WANTS_SSH#[y]}" ]; then
        log "INFO" "Enabling Tailscale SSH"
        log "WARNING" "If you are connected to your router through Tailscale SSH, you will lose the connection now."
        "$(tailscale_bin tailscale)" set --ssh --accept-risk=lose-ssh
        log "SUCCESS" "Tailscale SSH is on."
    fi

    if [ "$RESTORE" -eq 0 ]; then
        log "WARNING" "This installation survives reboots, but not firmware upgrades. Run this script again after you upgrade the firmware."
    fi

    # On GL.iNet KVM devices tailscale is controlled from the kvmd web UI
    if [ "${IS_GLKVM:-0}" -eq 1 ]; then
        log "INFO" "Use the KVM web UI to turn Tailscale on or off and to log in"
    fi

    # Check if Tailscale is enabled in GL.iNet GUI
    if [ "$IS_GLINET" -eq 1 ]; then
        TAILSCALE_ENABLED=$(uci -q get tailscale.settings.enabled)
        if [ "$TAILSCALE_ENABLED" = "0" ]; then
            echo ""
            echo ""
            log "WARNING" "Tailscale is turned off in the GL.iNet web UI"
            log "WARNING" "Turn it on there to use it"
            log "INFO" "See https://glinet.admon.me/tse for instructions"
        fi
    fi
}

restore() {
    # restore runs before preflight_check, so detect the platform here
    detect_platform
    if [ "$IS_GLKVM" -eq 1 ]; then
        log "ERROR" "--restore does not work on GL.iNet KVM devices, because their firmware has no copy of the binaries in /rom"
        log "INFO" "Use --select-release to install a specific Tailscale version instead."
        exit 1
    fi
    if [ ! -f "/rom/usr/sbin/tailscale" ] || [ ! -f "/rom/usr/sbin/tailscaled" ]; then
        log "ERROR" "Could not restore the firmware's own Tailscale version."
        log "ERROR" "The binaries (tailscale, tailscaled) are not in /rom."
        log "ERROR" "This happens on devices without GL.iNet firmware."
        log "ERROR" "You can try --force --select-release to install a specific version."
        exit 1
    fi
    printf "\033[31mWARNING: This brings back the Tailscale version that came with the firmware.\033[0m\n"
    printf "\033[31mTailscale does not officially support downgrades. This can cause problems.\033[0m\n"
    printf "\033[93m┌──────────────────────────────────────────────────┐\033[0m\n"
    printf "\033[93m| Are you sure you want to continue? (y/N)         |\033[0m\n"
    printf "\033[93m└──────────────────────────────────────────────────┘\033[0m\n"
    if [ "$FORCE" -eq 1 ]; then
        log "WARNING" "Continuing because of --force"
        answer_restore="y"
    else
        read -r answer_restore
    fi
    answer_restore_lower=$(echo "$answer_restore" | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')
    if [ "$answer_restore_lower" != "${answer_restore_lower#[y]}" ]; then
        stop_tailscale
        sleep 5
        if [ -f "/usr/sbin/tailscale" ]; then
            rm /usr/sbin/tailscale
        fi
        if [ -f "/usr/sbin/tailscaled" ]; then
            rm /usr/sbin/tailscaled
        fi
        log "INFO" "Restoring the tailscale binary from /rom"
        if [ -f "/rom/usr/sbin/tailscale" ]; then
            cp /rom/usr/sbin/tailscale /usr/sbin/tailscale
            log "SUCCESS" "Restored the tailscale binary"
        fi
        log "INFO" "Restoring the tailscaled binary from /rom"
        if [ -f "/rom/usr/sbin/tailscaled" ]; then
            cp /rom/usr/sbin/tailscaled /usr/sbin/tailscaled
            log "SUCCESS" "Restored the tailscaled binary"
        fi
        if [ -f "/rom/usr/bin/gl_tailscale" ]; then
            rm /usr/bin/gl_tailscale
            cp /rom/usr/bin/gl_tailscale /usr/bin/gl_tailscale
            log "SUCCESS" "Restored the gl_tailscale script"
        else
            log "WARNING" "No gl_tailscale script found in /rom"
        fi
        restore_glinet_scripts
        cleanup_sysupgrade_conf
        log "SUCCESS" "The Tailscale version that came with the firmware is back."
        log "WARNING" "Tailscale may not start after this"
        log "WARNING" "You may have to log in again"
        start_tailscale
        invoke_outro
    else
        log "SUCCESS" "Ok, see you next time!"
        exit 1
    fi
}

# ==============================================================================
# Main Execution Flow
# ==============================================================================

parse_arguments() {
    for arg in "$@"; do
        case $arg in
        --help)
            invoke_help
            exit 0
            ;;
        --force)
            FORCE=1
            ;;
        --ignore-free-space)
            IGNORE_FREE_SPACE=1
            ;;
        --restore)
            RESTORE=1
            ;;
        --no-upx)
            NO_UPX=1
            ;;
        --no-download)
            NO_DOWNLOAD=1
            ;;
        --no-tiny)
            NO_TINY=1
            ;;
        --select-release)
            SELECT_RELEASE=1
            ;;
        --testing)
            TESTING=1
            ;;
        --log)
            SHOW_LOG=1
            ;;
        --force-upgrade)
            FORCE_UPGRADE=1
            ;;
        --ssh)
            ENABLE_SSH=1
            ;;
        --exit-node-nat)
            ENABLE_NAT=1
            ;;
        --skip-config)
            SKIP_CONFIG=1
            ;;
        *)
            echo "Unknown argument: $arg"
            invoke_help
            exit 1
            ;;
        esac
    done
}

main() {
    parse_arguments "$@"

    # Check if --restore flag is used, if yes, restore tailscale
    if [ "$RESTORE" -eq 1 ]; then
        restore
        exit 0
    fi

    # Set URLs based on --testing flag
    if [ "$TESTING" -eq 1 ]; then
        log "INFO" "Testing mode: using prerelease versions"
        TAILSCALE_TINY_URL="https://github.com/Admonstrator/glinet-tailscale-updater/releases/download/prerelease/"
        UPDATE_URL="https://raw.githubusercontent.com/Admonstrator/glinet-tailscale-updater/testing/update-tailscale.sh"
    fi

    # Check if the script is up to date
    invoke_update "$@"
    
    # Start the script
    invoke_intro
    preflight_check

    # Check if user wants to select a specific release
    if [ "$SELECT_RELEASE" -eq 1 ]; then
        choose_release_label
    fi

    # Show warning if ignore-free-space is used
    if [ "$IGNORE_FREE_SPACE" -eq 1 ]; then
        printf "\033[31m┌────────────────────────────────────────────────────────────────────────┐\033[0m\n"
        printf "\033[31m│ WARNING: You are using --ignore-free-space. This can harm your router. │\033[0m\n"
        printf "\033[31m│ Use it at your own risk. If something goes wrong, you may have to      │\033[0m\n"
        printf "\033[31m│ reset your router to factory settings.                                 │\033[0m\n"
        printf "\033[31m└────────────────────────────────────────────────────────────────────────┘\033[0m\n"
        echo ""
    fi

    # Collect all user preferences before starting the update
    collect_user_preferences

    if [ "$NO_TINY" -eq 1 ]; then
        # Load the original tailscale
        get_latest_tailscale_version
        backup || exit 1
        install_tailscale
        invoke_modify_script
        fix_init_cleanup
        enable_exit_node_nat
        restart_tailscale
        cleanup_sysupgrade_conf
        invoke_outro
        exit 0
    else
        # Load the tiny tailscale
        get_latest_tailscale_version_tiny
        if ! backup; then
            rm -f "$TINY_DOWNLOAD_PATH"
            exit 1
        fi
        install_tiny_tailscale
        invoke_modify_script
        fix_init_cleanup
        enable_exit_node_nat
        restart_tailscale
        cleanup_sysupgrade_conf
        invoke_outro
        exit 0
    fi
}

# Execute Main
main "$@"
