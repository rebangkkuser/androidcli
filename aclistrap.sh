#!/system/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
DIR="${ACLI_ROOT:-/data/local/androcli}"
MODE="auto"
ACTION="install"
FORCE=0
SDK=""
ABI=""
QEMU_BIN=""
ANDROID_BIN_DIR="/data/local/bin"

GREEN="\033[32m"
BLUE="\033[34m"
RED="\033[31m"
RESET="\033[0m"

usage() {
    cat <<'EOF'
Usage: aclistrap.sh [options]

Options:
  --mode auto|android|pc   Force installation mode (default: auto)
  --uninstall              Remove the androidcli rootfs and launcher
  --force                  Reinstall over an existing rootfs
  -h, --help               Show this help

Android mode requires root (su) and Android 10+ (SDK 29).
PC/Linux mode requires adb with a connected device and qemu-user-static
for the device architecture.
EOF
}

log() {
    printf "${BLUE}[*]${RESET} %s\n" "$1"
}

ok() {
    printf "${GREEN}[+]${RESET} %s\n" "$1"
}

warn() {
    printf "${RED}[!]${RESET} %s\n" "$1" >&2
}

die() {
    warn "$1"
    exit 1
}

need_cmd() {
    command -v "$1" >/dev/null 2>&1 || die "Missing command: $1"
}

is_android() {
    [ -x /system/bin/getprop ] || [ "$(uname -s 2>/dev/null || true)" = "Android" ]
}

detect_mode() {
    if [ "$MODE" != "auto" ]; then
        return
    fi
    if is_android; then
        MODE="android"
    else
        MODE="pc"
    fi
}

require_root() {
    if [ "$(id -u)" -eq 0 ]; then
        return
    fi
    if [ "$MODE" = "android" ]; then
        need_cmd su
        exec su -c "sh '$0' $*"
    fi
    if command -v sudo >/dev/null 2>&1; then
        exec sudo sh "$0" "$@"
    fi
    die "Root is required. Run as root or install sudo."
}

resolve_props() {
    SBP="$SCRIPT_DIR/system/build.prop"
    VBP="$SCRIPT_DIR/vendor/build.prop"
    [ -f "$SBP" ] || die "Missing $SBP"
    [ -f "$VBP" ] || die "Missing $VBP"
}

install_props() {
    mkdir -p "$DIR/system" "$DIR/vendor"
    sed "s/@SDK@/$SDK/g" "$SBP" > "$DIR/system/build.prop"
    sed "s/@SDK@/$SDK/g" "$VBP" > "$DIR/vendor/build.prop"
}

make_dirs() {
    log "Creating filesystem"
    mkdir -p \
        "$DIR/apex" \
        "$DIR/system/bin" \
        "$DIR/system/lib64" \
        "$DIR/system/xbin" \
        "$DIR/vendor/bin" \
        "$DIR/vendor/lib64" \
        "$DIR/vendor/xbin" \
        "$DIR/linkerconfig" \
        "$DIR/root" \
        "$DIR/dev" \
        "$DIR/proc" \
        "$DIR/sys" \
        "$DIR/tmp" \
        "$DIR/var/lib/clim"

    ln -sfn /vendor "$DIR/system/vendor"
    ln -sfn /system/bin "$DIR/bin"
    ln -sfn /system/xbin "$DIR/xbin"
}

install_android_bins() {
    log "Installing binaries"
    for bin in sh toybox linker linker64; do
        if [ -f "/system/bin/$bin" ]; then
            cp -f "/system/bin/$bin" "$DIR/system/bin/$bin" || die "Failed to copy /system/bin/$bin"
        fi
    done
    [ -f "$DIR/system/bin/sh" ] || die "sh not found in $DIR/system/bin"
    [ -f "$DIR/system/bin/toybox" ] || die "toybox not found in $DIR/system/bin"
}

link_bionic() {
    log "Linking APEX bionic libraries"
    BIONIC="$DIR/apex/com.android.runtime/lib64/bionic"
    [ -d "$BIONIC" ] || die "Bionic libraries not found"

    for lib in libc.so libdl.so libm.so; do
        ln -sfn "/apex/com.android.runtime/lib64/bionic/$lib" "$DIR/system/lib64/$lib"
    done
}

install_system_libs() {
    log "Installing system libraries"
    for lib in \
        libc++.so \
        libz.so \
        liblog.so \
        libselinux.so \
        libcrypto.so \
        libcurl.so \
        libpcre2.so \
        libpackagelistparser.so
    do
        if [ -f "/system/lib64/$lib" ]; then
            cp -f "/system/lib64/$lib" "$DIR/system/lib64/$lib" || die "Failed to copy /system/lib64/$lib"
        fi
    done
}

install_vendor_libs() {
    log "Installing vendor libraries"
    for lib in libc++.so libz.so liblog.so libselinux.so libcrypto.so; do
        if [ -f "/vendor/lib64/$lib" ]; then
            cp -f "/vendor/lib64/$lib" "$DIR/vendor/lib64/$lib" || die "Failed to copy /vendor/lib64/$lib"
        fi
    done
}

link_toybox() {
    log "Installing toybox commands"
    [ -f "$DIR/system/bin/toybox" ] || return 0
    (
        cd "$DIR/system/bin"
        for cmd in $(./toybox 2>/dev/null || true); do
            case "$cmd" in
                ''|*/*|toybox) continue ;;
            esac
            ln -sf toybox "$cmd"
        done
    )
}

install_clim() {
    log "Installing clim"
    CLIM_SRC="$SCRIPT_DIR/vendor/bin/clim"
    [ -f "$CLIM_SRC" ] || die "Missing $CLIM_SRC"
    cp -f "$CLIM_SRC" "$DIR/vendor/bin/clim" || die "Failed to copy clim"
    chmod 755 "$DIR/vendor/bin/clim"
}

write_launcher() {
    log "Installing startacli"
    BIN_DIR="$ANDROID_BIN_DIR"
    [ "$MODE" = "android" ] || BIN_DIR="${ACLI_BIN_DIR:-/usr/local/bin}"
    mkdir -p "$BIN_DIR"

    if [ "$MODE" = "android" ]; then
        cat > "$BIN_DIR/startacli" <<EOF
#!/system/bin/sh
if [ "\$(id -u)" != "0" ]; then
    exec su -c "\$0" "\$@"
fi

exec env -i \\
HOME=/root \\
PATH=/system/bin:/system/xbin:/vendor/bin:/vendor/xbin \\
LD_LIBRARY_PATH=/system/lib64:/vendor/lib64:/apex/com.android.runtime/lib64/bionic \\
ACLI_VBP=/vendor/build.prop \\
ACLI_SBP=/system/build.prop \\
LOCALHOST=127.0.0.1 \\
PM=aclim \\
chroot "$DIR" /system/bin/sh
EOF
    else
        QEMU_NAME=$(basename "$QEMU_BIN")
        cat > "$BIN_DIR/startacli" <<EOF
#!/bin/sh
if [ "\$(id -u)" != "0" ]; then
    if command -v sudo >/dev/null 2>&1; then
        exec sudo "\$0" "\$@"
    fi
    echo "startacli requires root" >&2
    exit 1
fi

exec env -i \\
HOME=/root \\
PATH=/system/bin:/system/xbin:/vendor/bin:/vendor/xbin \\
LD_LIBRARY_PATH=/system/lib64:/vendor/lib64:/apex/com.android.runtime/lib64/bionic \\
ACLI_VBP=/vendor/build.prop \\
ACLI_SBP=/system/build.prop \\
LOCALHOST=127.0.0.1 \\
PM=aclim \\
chroot "$DIR" "/system/bin/$QEMU_NAME" /system/bin/sh
EOF
    fi
    chmod 755 "$BIN_DIR/startacli"
}

install_android() {
    need_cmd getprop
    SDK=$(getprop ro.build.version.sdk 2>/dev/null || true)
    [ -n "$SDK" ] || die "Could not read ro.build.version.sdk"
    [ "$SDK" -ge 29 ] 2>/dev/null || die "Android 10+ (SDK 29+) required (found SDK $SDK)"
    [ -d "/apex/com.android.runtime" ] || die "APEX runtime missing"

    ABI=$(getprop ro.product.cpu.abi 2>/dev/null || true)
    case "$ABI" in
        *64*) ;;
        *) die "Unsupported ABI '$ABI': only 64-bit devices are supported" ;;
    esac

    if [ -d "$DIR" ] && [ "$FORCE" -ne 1 ] && [ -n "$(ls -A "$DIR" 2>/dev/null || true)" ]; then
        die "$DIR already exists. Use --force to reinstall."
    fi
    [ "$FORCE" -eq 1 ] && rm -rf "$DIR"

    make_dirs

    log "Installing APEX runtime"
    cp -a /apex/com.android.runtime "$DIR/apex/" || die "Failed to copy APEX runtime"

    install_android_bins
    link_bionic
    install_system_libs
    install_vendor_libs
    link_toybox

    log "Installing linker config"
    if [ -d /linkerconfig ]; then
        cp -a /linkerconfig/. "$DIR/linkerconfig/" 2>/dev/null || true
    fi

    install_props
    install_clim
    write_launcher

    ok "AndroidCLI installed."
    ok "Run: startacli"
}

detect_pc_device() {
    need_cmd adb
    adb get-state >/dev/null 2>&1 || die "No Android device connected via adb."
    SDK=$(adb shell getprop ro.build.version.sdk 2>/dev/null | tr -d '\r') || true
    [ -n "$SDK" ] || die "Could not read device SDK via adb."
    [ "$SDK" -ge 29 ] 2>/dev/null || die "Android 10+ (SDK 29+) required on device (found SDK $SDK)"

    ABI=$(adb shell getprop ro.product.cpu.abi 2>/dev/null | tr -d '\r') || true
    case "$ABI" in
        arm64-v8a|arm64*) ARCH="aarch64" ;;
        armeabi-v7a|armeabi) die "Unsupported ABI '$ABI': only 64-bit devices are supported" ;;
        x86_64) ARCH="x86_64" ;;
        *) die "Unsupported ABI '$ABI'" ;;
    esac

    QEMU_BIN=""
    if command -v "qemu-${ARCH}-static" >/dev/null 2>&1; then
        QEMU_BIN=$(command -v "qemu-${ARCH}-static")
    fi
    if [ -z "$QEMU_BIN" ]; then
        die "qemu-${ARCH}-static not found. Install qemu-user-static (Debian/Ubuntu: apt install qemu-user-static; Arch: pacman -S qemu-user-static; Fedora: dnf install qemu-user-static)."
    fi
}

adb_tar() {
    adb exec-out "cd / && tar -cf - $*" 2>/dev/null
}

adb_exists() {
    [ "$(adb shell "[ -e '$1' ] && echo yes" 2>/dev/null | tr -d '\r')" = "yes" ]
}

pull_path() {
    adb_exists "$1" || return 1
    adb_tar "$1" | tar -xf - -C "$STAGE"
}

install_pc() {
    detect_pc_device

    if [ -d "$DIR" ] && [ "$FORCE" -ne 1 ] && [ -n "$(ls -A "$DIR" 2>/dev/null || true)" ]; then
        die "$DIR already exists. Use --force to reinstall."
    fi
    [ "$FORCE" -eq 1 ] && rm -rf "$DIR"

    make_dirs

    log "Pulling files from device via adb"
    STAGE=$(mktemp -d "${TMPDIR:-/tmp}/acli-stage.XXXXXX")
    trap 'rm -rf "$STAGE"' EXIT INT TERM

    pull_path apex/com.android.runtime || die "Failed to pull APEX runtime from device."
    for bin in sh toybox; do
        pull_path "system/bin/$bin" || die "Failed to pull /system/bin/$bin from device."
    done
    for bin in linker linker64; do
        pull_path "system/bin/$bin" 2>/dev/null || true
    done

    cp -a "$STAGE/apex/com.android.runtime" "$DIR/apex/" || die "Failed to install APEX runtime"
    for bin in sh toybox linker linker64; do
        if [ -e "$STAGE/system/bin/$bin" ] || [ -L "$STAGE/system/bin/$bin" ]; then
            cp -a "$STAGE/system/bin/$bin" "$DIR/system/bin/$bin" || die "Failed to copy $bin"
        fi
    done
    [ -f "$DIR/system/bin/sh" ] || die "sh not found on device"
    [ -f "$DIR/system/bin/toybox" ] || die "toybox not found on device"

    log "Pulling libraries"
    for lib in \
        libc++.so \
        libz.so \
        liblog.so \
        libselinux.so \
        libcrypto.so \
        libcurl.so \
        libpcre2.so \
        libpackagelistparser.so
    do
        pull_path "system/lib64/$lib" 2>/dev/null || true
    done
    for lib in libc++.so libz.so liblog.so libselinux.so libcrypto.so; do
        pull_path "vendor/lib64/$lib" 2>/dev/null || true
    done
    if [ -d "$STAGE/system/lib64" ]; then
        cp -a "$STAGE/system/lib64/." "$DIR/system/lib64/"
    fi
    if [ -d "$STAGE/vendor/lib64" ]; then
        cp -a "$STAGE/vendor/lib64/." "$DIR/vendor/lib64/"
    fi

    log "Pulling linker config"
    if pull_path linkerconfig 2>/dev/null; then
        if [ -d "$STAGE/linkerconfig" ]; then
            cp -a "$STAGE/linkerconfig/." "$DIR/linkerconfig/" 2>/dev/null || true
        fi
    fi

    link_bionic
    link_toybox

    log "Installing QEMU"
    cp -f "$QEMU_BIN" "$DIR/system/bin/$(basename "$QEMU_BIN")" || die "Failed to copy QEMU binary"
    chmod 755 "$DIR/system/bin/$(basename "$QEMU_BIN")"

    install_props
    install_clim
    write_launcher

    ok "AndroidCLI installed (PC/QEMU mode, arch $ARCH)."
    ok "Run: startacli"
}

uninstall() {
    if [ "$MODE" = "pc" ]; then
        BIN_DIR="${ACLI_BIN_DIR:-/usr/local/bin}"
    else
        BIN_DIR="$ANDROID_BIN_DIR"
    fi
    if [ -d "$DIR" ]; then
        log "Removing $DIR"
        rm -rf "$DIR"
    fi
    if [ -f "$BIN_DIR/startacli" ]; then
        log "Removing $BIN_DIR/startacli"
        rm -f "$BIN_DIR/startacli"
    fi
    ok "AndroidCLI removed."
}

while [ $# -gt 0 ]; do
    case "$1" in
        --help|-h)
            usage
            exit 0
            ;;
        --mode)
            [ $# -ge 2 ] || die "--mode requires a value"
            MODE="$2"
            shift 2
            ;;
        --mode=*)
            MODE="${1#--mode=}"
            shift
            ;;
        --uninstall)
            ACTION="uninstall"
            shift
            ;;
        --force)
            FORCE=1
            shift
            ;;
        *)
            die "Unknown option: $1 (use --help)"
            ;;
    esac
done

case "$MODE" in
    auto|android|pc) ;;
    *) die "Invalid mode: $MODE (use auto, android or pc)" ;;
esac

detect_mode
set -- --mode "$MODE"
if [ "$ACTION" = "uninstall" ]; then
    set -- "$@" --uninstall
fi
if [ "$FORCE" -eq 1 ]; then
    set -- "$@" --force
fi
require_root "$@"

if [ "$ACTION" = "uninstall" ]; then
    uninstall
    exit 0
fi

resolve_props

if [ "$MODE" = "android" ]; then
    install_android
else
    install_pc
fi
