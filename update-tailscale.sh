#!/bin/sh
# shellcheck shell=ash
# shellcheck disable=SC3036
# Description: This script updates tailscale on GL.iNet routers
# Thread: https://forum.gl-inet.com/t/how-to-update-tailscale-on-arm64/37582
# Author: Admon
SCRIPT_VERSION="2026.12.01.02"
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
SKIP_CONFIG=0

# Runtime Variables
USER_WANTS_SSH=""
USER_WANTS_PERSISTENCE=""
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

    log "INFO" "Checking if prerequisites are met"
    if [ "$IS_GLINET" -eq 1 ] && [ "${FIRMWARE_VERSION}" -lt 4 ]; then
        log "ERROR" "This script only works on GL.iNet firmware version 4 or higher."
        PREFLIGHT=1
    elif [ "$IS_GLINET" -eq 1 ]; then
        log "SUCCESS" "GL.iNet firmware version: $FIRMWARE_VERSION"
    elif [ "$IS_GLKVM" -eq 1 ]; then
        log "SUCCESS" "GL.iNet KVM detected: model ${GLKVM_MODEL:-unknown}, firmware ${GLKVM_VERSION:-unknown}"
        log "INFO" "Tailscale binaries are managed in $TAILSCALE_BIN_DIR"
        if [ ! -f "$GLKVM_INIT_SCRIPT" ]; then
            log "ERROR" "$GLKVM_INIT_SCRIPT not found. Tailscale is not managed by this firmware, the script cannot restart it."
            PREFLIGHT=1
        fi
    else
        log "SUCCESS" "OpenWrt system detected"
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
        log "ERROR" "This script only works on arm64, armv7, x86_64, mips and mipsle"
        PREFLIGHT=1
    fi
    if [ "$AVAILABLE_SPACE" -lt 15 ]; then
        log "ERROR" "Not enough space available. Please free up some space and try again."
        log "ERROR" "The script needs at least 15 MB of free space. Available space: $AVAILABLE_SPACE MB"
        log "ERROR" "If you want to continue, you can use --ignore-free-space to ignore this check."
        if [ "$IGNORE_FREE_SPACE" -eq 1 ]; then
            log "WARNING" "--ignore-free-space flag is used. Continuing without enough space"
            log "WARNING" "Current available space: $AVAILABLE_SPACE MB"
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
        log "ERROR" "Neither curl nor wget is installed. Exiting"
        PREFLIGHT=1
    fi

    if [ "$PREFLIGHT" -eq "1" ]; then
        log "ERROR" "Prerequisites are not met. Exiting"
        exit 1
    else
        log "SUCCESS" "Prerequisites are met."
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
            log "WARNING" "No tailscale config found in ${GLKVM_CONFIG_FILE%/*}. Skipping backup."
            return 0
        fi
    else
        if [ ! -e "/etc/config/tailscale" ]; then
            log "WARNING" "/etc/config/tailscale not found. Skipping backup."
            return 0
        fi
        set -- "etc/config/tailscale"
    fi

    log "INFO" "Creating backup of tailscale config"
    timestamp=$(date +"%Y-%m-%d_%H-%M-%S")
    backup_dir="/root/tailscale_config_backup"
    BACKUP_PATH="$backup_dir/$timestamp.tar.gz"

    if ! mkdir -p "$backup_dir"; then
        log "ERROR" "Could not create tailscale backup directory: $backup_dir"
        BACKUP_PATH=""
        return 1
    fi

    if ! tar czf "$BACKUP_PATH" -C "/" "$@"; then
        log "ERROR" "Could not create tailscale config backup. Aborting update."
        rm -f "$BACKUP_PATH"
        BACKUP_PATH=""
        return 1
    fi

    log "SUCCESS" "Backup created: $BACKUP_PATH"
    if [ "${IS_GLKVM:-0}" -eq 1 ]; then
        log "INFO" "The binaries will not be backed up. Use --select-release to install a specific tailscale version."
    else
        log "INFO" "The binaries will not be backed up, you can restore them by using the --restore flag."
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
            log "INFO" "--no-upx flag is used. Installing the uncompressed tiny build"
        elif [ "$IGNORE_FREE_SPACE" -eq 1 ]; then
            TINY_VARIANT="noupx"
            log "WARNING" "--ignore-free-space flag is used. Trying the uncompressed tiny build with only $free_mb MB free"
        else
            log "WARNING" "The uncompressed tiny build needs about $NOUPX_MIN_FREE_MB MB free space in $TAILSCALE_BIN_DIR, available: $free_mb MB"
            log "WARNING" "Falling back to the UPX compressed tiny build"
        fi
    else
        mem_mb=$(mem_total_mb)
        if [ -n "$mem_mb" ] && [ "$mem_mb" -lt "$LOW_RAM_MB" ]; then
            log "INFO" "This device has only $mem_mb MB RAM. The UPX compressed build unpacks itself into RAM on every start."
            log "INFO" "With about $NOUPX_MIN_FREE_MB MB free space, --no-upx installs the uncompressed build and saves RAM."
        fi
    fi
    set_tiny_asset
}

get_latest_tailscale_version_tiny() {
    # Will attempt to download the latest version of tailscale from the updater repository
    # This is the default behavior
    local installed_variant
    select_tiny_variant
    log "INFO" "Detecting latest tiny tailscale version"
    TAILSCALE_VERSION_NEW=$(http_get "$TAILSCALE_TINY_URL/version.txt")
    if [ -z "$TAILSCALE_VERSION_NEW" ]; then
        log "ERROR" "Could not get latest tailscale version. Please check your internet connection."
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
            log "SUCCESS" "You already on the latest version: $TAILSCALE_VERSION_OLD"
            log "INFO" "You can force reinstall with the --force-upgrade flag."
            log "INFO" "If you encounter issues while using the tiny version, please use the normal version."
            log "INFO" "You can do this by using the --no-tiny flag."
            log "INFO" "Make sure to have enough space available. The normal version needs at least 50 MB."
            exit 0
        fi
        if [ "$TINY_VARIANT" = "noupx" ]; then
            log "INFO" "Version $TAILSCALE_VERSION_OLD is installed as UPX compressed build. Switching to the uncompressed build"
        else
            log "INFO" "Version $TAILSCALE_VERSION_OLD is installed as uncompressed build. Switching to the UPX compressed build"
        fi
    elif [ "$TAILSCALE_VERSION_NEW" = "$TAILSCALE_VERSION_OLD" ] && [ "$FORCE_UPGRADE" -eq 1 ]; then
        log "WARNING" "--force-upgrade flag is used. Continuing with reinstallation"
    fi
    log "INFO" "The latest tailscale version is: $TAILSCALE_VERSION_NEW"
    log "INFO" "Downloading latest tailscale version"
    if ! http_download "$TAILSCALE_TINY_URL/$TINY_ASSET" "$TINY_DOWNLOAD_PATH" && [ "$TINY_VARIANT" = "noupx" ]; then
        # Releases built before issue #95 have no uncompressed asset
        log "WARNING" "Could not download the uncompressed tiny build. Older releases do not provide it, or the flash ran full."
        log "WARNING" "Falling back to the UPX compressed tiny build"
        TINY_VARIANT="upx"
        set_tiny_asset
        http_download "$TAILSCALE_TINY_URL/$TINY_ASSET" "$TINY_DOWNLOAD_PATH"
    fi
    # Check if download was successful
    if [ ! -s "$TINY_DOWNLOAD_PATH" ]; then
        rm -f "$TINY_DOWNLOAD_PATH"
        log "ERROR" "Could not download tailscale. Exiting"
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
        log "INFO" "--no-download flag is used. Skipping download of tailscale"
        log "INFO" "Please download the tailscale archive manually and place it in /tmp/tailscale.tar.gz"
        TAILSCALE_VERSION_NEW="manually"
    else
        log "INFO" "Detecting latest official tailscale version on pkgs.tailscale.com"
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
            log "ERROR" "Could not get latest tailscale version. Please check your internet connection."
            exit 1
        fi
        TAILSCALE_VERSION_OLD="$("$(tailscale_bin tailscale)" --version | head -1)"
        if [ "$TAILSCALE_VERSION_NEW" = "$TAILSCALE_VERSION_OLD" ] && [ "$FORCE_UPGRADE" -eq 0 ]; then
            log "SUCCESS" "You already have the latest version."
            exit 0
        elif [ "$TAILSCALE_VERSION_NEW" = "$TAILSCALE_VERSION_OLD" ] && [ "$FORCE_UPGRADE" -eq 1 ]; then
            log "WARNING" "--force-upgrade flag is used. Continuing with reinstallation"
        fi
        log "INFO" "The latest tailscale version is: $TAILSCALE_VERSION_NEW"
        log "INFO" "Downloading latest tailscale version"
        http_download "https://pkgs.tailscale.com/stable/$TAILSCALE_VERSION_NEW" /tmp/tailscale.tar.gz
        # Check if download was successful
    fi
    if [ ! -f "/tmp/tailscale.tar.gz" ]; then
        log "ERROR" "Could not download tailscale. Exiting"
        log "ERROR" "File not found: /tmp/tailscale.tar.gz"
        exit 1
    fi

    log "INFO" "Finding tailscale binaries in archive"
    TAILSCALE_SUBDIR_IN_TAR=$(tar tzf /tmp/tailscale.tar.gz | grep /$ | head -n 1)
    TAILSCALE_SUBDIR_IN_TAR=${TAILSCALE_SUBDIR_IN_TAR%/}
    if [ -z "$TAILSCALE_SUBDIR_IN_TAR" ]; then
        log "ERROR" "Could not find tailscale binaries in archive. Exiting"
        exit 1
    fi
    log "SUCCESS" "Found tailscale binaries in: $TAILSCALE_SUBDIR_IN_TAR"
    log "INFO" "Extracting tailscale"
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
        log "WARNING" "--ignore-free-space flag is used. Full binaries need $((needed_kb / 1024)) MB, only $((free_kb / 1024)) MB available"
        return 0
    fi
    log "ERROR" "Not enough space for the full binaries: $((needed_kb / 1024)) MB needed, $((free_kb / 1024)) MB available in $TAILSCALE_BIN_DIR"
    log "ERROR" "Use the tiny version (run the script without --no-tiny) or free up some space."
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
        log "INFO" "Removing stale tailscale binaries from /usr/sbin left by an earlier run"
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
    log "INFO" "Moving tailscale to $TAILSCALE_BIN_DIR"
    # Check if tailscale binary is present
    if [ ! -f "/tmp/tailscale/$TAILSCALE_SUBDIR_IN_TAR/tailscale" ]; then
        log "ERROR" "Tailscale binary not found. Exiting"
        exit 1
    fi
    if [ ! -f "/tmp/tailscale/$TAILSCALE_SUBDIR_IN_TAR/tailscaled" ]; then
        log "ERROR" "Tailscaled binary not found. Exiting"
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
    log "INFO" "Moving tailscale to $TAILSCALE_BIN_DIR"
    # Check if tailscale binary is present
    if [ ! -f "$tiny_file" ]; then
        log "ERROR" "Tailscaled binary not found. Exiting"
        exit 1
    fi
    # /tmp is RAM, so for the UPX build this mv copies onto the flash and
    # fails when the flash runs full. Stop instead of starting a broken binary
    if ! mv "$tiny_file" "$TAILSCALE_BIN_DIR/tailscaled"; then
        rm -f "$tiny_file"
        log "ERROR" "Could not install tailscaled into $TAILSCALE_BIN_DIR (flash full?)"
        log "ERROR" "Free up some space and run the script again, or run it with --restore to go back to the firmware version"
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
# Configuration & Persistence
# ==============================================================================

upgrade_persistance() {
    if [ "$IS_GLINET" -eq 1 ]; then
        # Use the pre-collected user preference for persistence
        if [ "$USER_WANTS_PERSISTENCE" != "${USER_WANTS_PERSISTENCE#[y]}" ]; then
            log "INFO" "Making installation permanent"
            log "INFO" "Modifying /etc/sysupgrade.conf"
            # Stale backup entries are dropped even if no new backup was created,
            # otherwise a broken path from an earlier run stays in the file forever
            if grep -q "/root/tailscale_config_backup/" /etc/sysupgrade.conf; then
                sed -i '/\/root\/tailscale_config_backup\//d' /etc/sysupgrade.conf
            fi
            if [ -n "$BACKUP_PATH" ] && [ -f "$BACKUP_PATH" ]; then
                if ! grep -qF "$BACKUP_PATH" /etc/sysupgrade.conf; then
                    echo "$BACKUP_PATH" >>/etc/sysupgrade.conf
                fi
            fi
            if ! grep -q "/usr/sbin/tailscale" /etc/sysupgrade.conf; then
                echo "/usr/sbin/tailscale" >>/etc/sysupgrade.conf
            fi
            if ! grep -q "/usr/sbin/tailscaled" /etc/sysupgrade.conf; then
                echo "/usr/sbin/tailscaled" >>/etc/sysupgrade.conf
            fi
            if ! grep -q "/etc/config/tailscale" /etc/sysupgrade.conf; then
                echo "/etc/config/tailscale" >>/etc/sysupgrade.conf
            fi
            if ! grep -q "/usr/bin/gl_tailscale" /etc/sysupgrade.conf; then
                echo "/usr/bin/gl_tailscale" >>/etc/sysupgrade.conf
            fi
        fi
    elif [ "${IS_GLKVM:-0}" -eq 1 ]; then
        log "INFO" "GL.iNet KVM detected - the update lives in the root filesystem"
        log "WARNING" "A firmware upgrade may bring back the original tailscale binaries. Re-run this script afterwards."
    else
        log "INFO" "OpenWrt detected - installation is already persistent"
        log "INFO" "No additional steps needed for persistence on OpenWrt"
    fi
}

invoke_modify_script() {
    if [ "$IS_GLINET" -eq 1 ] && [ -f "/usr/bin/gl_tailscale" ]; then
        if [ "$SKIP_CONFIG" -eq 1 ]; then
            log "WARNING" "Skipping automatic modification of gl_tailscale script as requested."
            log "INFO" "Please manually apply the following changes:"
            echo ""
            echo "1. Edit /usr/bin/gl_tailscale and find the line starting with 'param=\"--advertise-routes=\$routes\"'"
            echo "   Change it to: param=\"--advertise-routes=\$routes --stateful-filtering=false\""
            echo ""
            if [ "$USER_WANTS_SSH" != "${USER_WANTS_SSH#[y]}" ]; then
                echo "2. To enable SSH, run the following commands:"
                echo "   uci set tailscale.settings.ssh_enabled=1"
                echo "   uci commit tailscale"
                echo ""
                echo "3. Add the following block to /usr/bin/gl_tailscale after the function 'add_guest_policy_route':"
                echo '        ssh_enabled=$(uci -q get tailscale.settings.ssh_enabled)'
                echo '        if [ "$ssh_enabled" = "1" ]; then'
                echo '            param="$param --ssh"'
                echo '        fi'
            fi
            return 0
        fi

        log "INFO" "Modifying gl_tailscale script to work with the new tailscale version"
        # Restore original gl_tailscale script from rom first
        if [ -f "/rom/usr/bin/gl_tailscale" ]; then
            cp /rom/usr/bin/gl_tailscale /usr/bin/gl_tailscale
            log "SUCCESS" "gl_tailscale script restored from /rom"
        else
            log "WARNING" "gl_tailscale script not found in /rom, proceeding with existing script"
        fi
        # Add the flag to the advertise-routes parameter even if the firmware has other arguments.
        sed -i '/^[[:space:]]*param[[:space:]]*=.*--advertise-routes=\$routes/ { /--stateful-filtering=false/! s/"[[:space:]]*$/ --stateful-filtering=false"/; }' /usr/bin/gl_tailscale
        if grep -q '^[[:space:]]*param[[:space:]]*=.*--advertise-routes=\$routes.*--stateful-filtering=false' /usr/bin/gl_tailscale; then
            log "SUCCESS" "Stateful filtering disabled in gl_tailscale"
        else
            log "ERROR" "Could not add --stateful-filtering=false to the advertise-routes parameter in gl_tailscale"
            log "INFO" "Check /usr/bin/gl_tailscale and add the flag manually if exit-node behavior requires it"
        fi

        # Use the pre-collected user preference for SSH
        if [ "$USER_WANTS_SSH" != "${USER_WANTS_SSH#[y]}" ]; then
            log "INFO" "Enabling Tailscale SSH support"
            # Check if the pattern to insert after exists
            if ! grep -q "add_guest_policy_route" /usr/bin/gl_tailscale; then
                log "ERROR" "Could not find 'add_guest_policy_route' in gl_tailscale script"
                log "ERROR" "SSH support cannot be enabled automatically"
                log "INFO" "You may need to add it manually"
            else
                # Set UCI config value
                uci set tailscale.settings.ssh_enabled=1
                uci commit tailscale
                # Insert SSH check snippet before the tailscale up command
                sed -i '/add_guest_policy_route/a\\n        ssh_enabled=$(uci -q get tailscale.settings.ssh_enabled)\n        if [ "$ssh_enabled" = "1" ]; then\n            param="$param --ssh"\n        fi' /usr/bin/gl_tailscale
                # Verify that the snippet was inserted successfully
                if grep -q "ssh_enabled=\$(uci -q get tailscale.settings.ssh_enabled)" /usr/bin/gl_tailscale; then
                    log "SUCCESS" "SSH support enabled in gl_tailscale script"
                else
                    log "ERROR" "Failed to insert SSH snippet into gl_tailscale script"
                    log "INFO" "You may need to add it manually"
                fi
            fi
        else
            log "INFO" "SSH support not enabled"
            uci set tailscale.settings.ssh_enabled=0
            uci commit tailscale
        fi

        log "INFO" "Finished applying gl_tailscale modifications; review any warnings above"
    else
        log "INFO" "Not a GL.iNet router or gl_tailscale script not found, skipping GL-specific modifications"
    fi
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
    log "INFO" "Starting tailscale"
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
            log "WARNING" "Tailscale is disabled in the KVM web UI. The daemon starts once you enable it there."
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
    log "INFO" "Stopping tailscale"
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
    printf "  \033[93m--ignore-free-space\033[0m  \033[97mIgnore free space check\033[0m\n"
    printf "  \033[93m--force\033[0m              \033[97mDo not ask for confirmation\033[0m\n"
    printf "  \033[93m--force-upgrade\033[0m      \033[97mForce upgrade even if already up to date\033[0m\n"
    printf "  \033[93m--restore\033[0m            \033[97mRestore tailscale to factory default\033[0m\n"
    printf "  \033[93m--no-upx\033[0m             \033[97mInstall the uncompressed tiny build (more flash, less RAM)\033[0m\n"
    printf "  \033[93m--no-download\033[0m        \033[97mUse /tmp/tailscale.tar.gz instead of downloading (only with --no-tiny)\033[0m\n"
    printf "  \033[93m--no-tiny\033[0m            \033[97mInstall the official full tailscale package from pkgs.tailscale.com\033[0m\n"
    printf "  \033[93m--select-release\033[0m     \033[97mSelect a specific release version\033[0m\n"
    printf "  \033[93m--ssh\033[0m                \033[97mEnable Tailscale SSH support automatically\033[0m\n"
    printf "  \033[93m--skip-config\033[0m        \033[97mSkip automatic configuration and show manual steps instead\033[0m\n"
    printf "  \033[93m--testing\033[0m            \033[97mUse testing/prerelease versions from testing branch\033[0m\n"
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
    printf " \033[1;31mSECURITY WARNING: GL.iNet devices may be compromised!\033[0m\n"
    printf " \033[1;31mCheck your device: https://gl-i.net/security/csa-2026-01/\033[0m\n"
    printf " \033[31m— Admon (maintainer of this script)\033[0m\n"
    echo ""
    echo "============================================================"
    echo ""
    printf " \033[36mTired of using SSH and manual scripts to manage Tailscale?\033[0m\n"
    printf " \033[36mTry the new Tailscale Web UI for GL routers by @remotetohome.io\033[0m\n"
    printf " \033[36mCheck https://link.admon.me/tailscale-ui\033[0m\n"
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
    log "INFO" "Collecting user preferences before starting the update process"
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
            log "INFO" "--ssh flag is used. Tailscale SSH will be enabled"
        elif [ "$FORCE" -eq 1 ]; then
            USER_WANTS_SSH="n"
            log "INFO" "--force flag is used. Tailscale SSH will be skipped"
        else
            echo "┌────────────────────────────────────────────────────────────────────────────────┐"
            echo "| Tailscale SSH                                                                  |"
            echo "| This enables SSH access to your router through Tailscale.                      |"
            echo "| You can then SSH to your router using the Tailscale web interface.             |"
            echo "| See https://tailscale.com/kb/1193/tailscale-ssh/ for more information.         |"
            echo "| This setting can be changed later via UCI config.                              |"
            echo "└────────────────────────────────────────────────────────────────────────────────┘"
            printf "> \033[36mDo you want to enable Tailscale SSH?\033[0m (y/N) "
            read -r USER_WANTS_SSH
            USER_WANTS_SSH=$(echo "$USER_WANTS_SSH" | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')
            echo ""
        fi
    fi

    # Ask about persistence (only for GL.iNet routers)
    if [ "$IS_GLINET" -eq 1 ]; then
        if [ "$FORCE" -eq 1 ]; then
            USER_WANTS_PERSISTENCE="y"
            log "INFO" "--force flag is used. Installation will be made permanent"
        else
            echo "┌────────────────────────────────────────────────────────────────────────────────┐"
            echo "| Make Installation Permanent                                                    |"
            echo "| This will make your tailscale installation persistent over firmware upgrades.  |"
            echo "| Please note that this is not officially supported by GL.iNet.                  |"
            echo "| It could lead to issues, even if not likely. Just keep that in mind.           |"
            echo "| In worst case, you might need to remove the config from /etc/sysupgrade.conf   |"
            echo "└────────────────────────────────────────────────────────────────────────────────┘"
            printf "> \033[36mDo you want to make the installation permanent?\033[0m (y/N) "
            read -r USER_WANTS_PERSISTENCE
            USER_WANTS_PERSISTENCE=$(echo "$USER_WANTS_PERSISTENCE" | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')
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
            log "INFO" "Starting update process..."
            echo ""
        else
            log "SUCCESS" "Ok, see you next time!"
            exit 0
        fi
    else
        log "WARNING" "--force flag is used. Continuing without final confirmation"
        echo ""
    fi
}

choose_release_label() {
    log "INFO" "Fetching available release labels..."
    available_labels=$(http_get "https://api.github.com/repos/admonstrator/glinet-tailscale-updater/releases" | grep '"tag_name"' | sed 's/.*": "\([^"]*\)".*/\1/')
    
    if [ -z "$available_labels" ]; then
        log "ERROR" "Could not retrieve release labels. Please check your internet connection."
        exit 1
    fi

    log "INFO" "Available release labels:"
    
    # Display labels with numbered options
    i=1
    for label in $available_labels; do
        printf "\033[93m %d) %s\033[0m\n" "$i" "$label"
        i=$((i + 1))
    done

    printf "\033[93m Select a release by entering the corresponding number: \033[0m"
    read -r label_choice
    selected_label=$(echo "$available_labels" | sed -n "${label_choice}p")
    
    if [ -z "$selected_label" ]; then
        log "ERROR" "Invalid choice. Exiting..."
        exit 1
    else
        log "INFO" "You selected release label: $selected_label"
        TAILSCALE_TINY_URL="https://github.com/admonstrator/glinet-tailscale-updater/releases/download/$selected_label"
        log "WARNING" "Downgrading is not officially supported by Tailscale!"
        log "WARNING" "It could lead to issues and unexpected behavior!"
        log "WARNING" "Do you want to continue? (y/N)"
        read -r answer
        answer_lower=$(echo "$answer" | tr 'ABCDEFGHIJKLMNOPQRSTUVWXYZ' 'abcdefghijklmnopqrstuvwxyz')
        if [ "$answer_lower" != "${answer_lower#[y]}" ]; then
            log "INFO" "Ok, continuing ..."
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
        log "INFO" "Testing mode: Using testing branch for script updates"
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
        log "WARNING" "The downloaded update does not look like this script. Continuing with the current version"
        rm -f "$new_script"
        return 0
    fi
    if [ "$SCRIPT_VERSION_NEW" != "$SCRIPT_VERSION" ]; then
        log "WARNING" "A new version of the script is available: $SCRIPT_VERSION_NEW"
        log "INFO" "Updating the script ..."
        if ! is_valid_script "$new_script"; then
            log "ERROR" "The downloaded script is incomplete or damaged. Continuing with the current one"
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
        log "INFO" "The script has been updated. It will now restart ..."
        sleep 3
        exec "$SCRIPT_PATH" "$@"
    else
        rm -f "$new_script"
        log "SUCCESS" "The script is up to date"
    fi
}

invoke_outro() {
    log "SUCCESS" "Script finished successfully. The current tailscale version (software, daemon) is:"
    "$(tailscale_bin tailscale)" version
    "$(tailscale_bin tailscaled)" --version
    echo ""
    echo ""
    echo "If you like this script, please consider supporting the project:"
    echo "  - GitHub: github.com/sponsors/admonstrator"
    echo "  - Ko-fi: ko-fi.com/admon"
    echo "  - Buy Me a Coffee: buymeacoffee.com/admon"
    
    # Show a warning that SSH will disconnect if you are conected via Tailscale SSH
    # Continue to enable Tailscale SSH if requested
    if [ "$USER_WANTS_SSH" != "${USER_WANTS_SSH#[y]}" ]; then
        log "INFO" "Enabling Tailscale SSH support as requested"
        log "WARNING" "If you are connected to your router via Tailscale SSH, you will be disconnected now."
        "$(tailscale_bin tailscale)" set --ssh --accept-risk=lose-ssh
        log "SUCCESS" "Tailscale SSH support enabled."
    fi

    # On GL.iNet KVM devices tailscale is controlled from the kvmd web UI
    if [ "${IS_GLKVM:-0}" -eq 1 ]; then
        log "INFO" "Tailscale on this device is enabled, disabled and logged in through the KVM web UI"
    fi

    # Check if Tailscale is enabled in GL.iNet GUI
    if [ "$IS_GLINET" -eq 1 ]; then
        TAILSCALE_ENABLED=$(uci -q get tailscale.settings.enabled)
        if [ "$TAILSCALE_ENABLED" = "0" ]; then
            echo ""
            echo ""
            log "WARNING" "Tailscale is not enabled in GL.iNet GUI"
            log "WARNING" "Make sure to enable it after the update"
            log "INFO" "See https://glinet.admon.me/tse for instructions"
        fi
    fi
}

restore() {
    # restore runs before preflight_check, so detect the platform here
    detect_platform
    if [ "$IS_GLKVM" -eq 1 ]; then
        log "ERROR" "Restore is not available on GL.iNet KVM devices: the firmware ships no /rom copy of the binaries"
        log "INFO" "Use --select-release to install a specific tailscale version instead."
        exit 1
    fi
    if [ ! -f "/rom/usr/sbin/tailscale" ] || [ ! -f "/rom/usr/sbin/tailscaled" ]; then
        log "ERROR" "Cannot restore to factory default!"
        log "ERROR" "tailscale binaries (tailscale, tailscaled) not found in /rom."
        log "ERROR" "This happens if you are not using GL.iNet firmware or running the script on a non-GL.iNet device."
        log "ERROR" "You might need to use --force --select-release to install a specific version."
        exit 1
    fi
    printf "\033[31mWARNING: This will restore the tailscale binary to factory default!\033[0m\n"
    printf "\033[31mDowngrading tailscale is not officially supported. It could lead to issues.\033[0m\n"
    printf "\033[93m┌──────────────────────────────────────────────────┐\033[0m\n"
    printf "\033[93m| Are you sure you want to continue? (y/N)         |\033[0m\n"
    printf "\033[93m└──────────────────────────────────────────────────┘\033[0m\n"
    if [ "$FORCE" -eq 1 ]; then
        log "WARNING" "--force flag is used. Continuing"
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
        log "INFO" "Restoring tailscale binary from rom"
        if [ -f "/rom/usr/sbin/tailscale" ]; then
            cp /rom/usr/sbin/tailscale /usr/sbin/tailscale
            log "SUCCESS" "tailscale binary restored"
        fi
        log "INFO" "Restoring tailscaled binary from rom"
        if [ -f "/rom/usr/sbin/tailscaled" ]; then
            cp /rom/usr/sbin/tailscaled /usr/sbin/tailscaled
            log "SUCCESS" "tailscaled binary restored"
        fi
        if [ -f "/rom/usr/bin/gl_tailscale" ]; then
            rm /usr/bin/gl_tailscale
            cp /rom/usr/bin/gl_tailscale /usr/bin/gl_tailscale
            log "SUCCESS" "gl_tailscale script restored"
        else
            log "WARNING" "gl_tailscale script not found in /rom"
        fi
        # Remove from /etc/sysupgrade.conf
        log "INFO" "Removing entries from /etc/sysupgrade.conf"
        sed -i '/\/usr\/sbin\/tailscale/d' /etc/sysupgrade.conf
        sed -i '/\/usr\/sbin\/tailscaled/d' /etc/sysupgrade.conf
        sed -i '/\/etc\/config\/tailscale/d' /etc/sysupgrade.conf
        sed -i '/\/root\/tailscale_config_backup\//d' /etc/sysupgrade.conf
        log "SUCCESS" "Tailscale restored to factory default."
        log "WARNING" "Restarting tailscale might or might not work"
        log "WARNING" "You might need to re-authenticate your device"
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
        log "INFO" "Testing mode enabled: Using prerelease versions"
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
        printf "\033[31m│ WARNING: --ignore-free-space flag is used. This might potentially harm │\033[0m\n"
        printf "\033[31m│ your router. Use it at your own risk.                                  │\033[0m\n"
        printf "\033[31m│ You might need to reset your router to factory settings if something   │\033[0m\n"
        printf "\033[31m│ goes wrong.                                                            │\033[0m\n"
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
        restart_tailscale
        upgrade_persistance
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
        restart_tailscale
        upgrade_persistance
        invoke_outro
        exit 0
    fi
}

# Execute Main
main "$@"
