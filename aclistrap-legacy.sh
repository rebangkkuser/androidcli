#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
SELF_PATH="$SCRIPT_DIR/$(basename "$0")"
DIR="${ACLI_ROOT:-/data/local/androcli}"
MODE="auto"
ACTION="install"
FORCE=0
SDK=""
ABI=""
ARCH=""
HOST_ARCH=""
QEMU_BIN=""
QEMU_NAME=""
CHROOT_BIN=""
LIBDIR="lib64"
LINKER="linker64"
ANDROID_BIN_DIR="/data/local/bin"

GREEN="\033[32m"
BLUE="\033[34m"
RED="\033[31m"
RESET="\033[0m"

LEGACY_LIBS="libc.so libm.so libdl.so libdl_android.so ld-android.so liblog.so libcutils.so libutils.so libbase.so libbinder.so libselinux.so libz.so libcrypto.so libssl.so libc++.so libstdc++.so libandroidicu.so libnetd_client.so libpackagelistparser.so libprocessgroup.so libcgrouprc.so libnativehelper.so libhardware.so libhidlbase.so libvndksupport.so libsync.so libpcre2.so libcurl.so"

FALLBACK_APPLETS="sh ls cat cp mv rm mkdir rmdir ln chmod chown id whoami echo printf env pwd true false sleep date dmesg df du grep egrep fgrep sed awk find xargs tar gzip gunzip touch head tail cut tr sort uniq wc stat readlink realpath basename dirname mktemp which uname ps kill killall mount umount sync expr seq tee clear more less vi getprop setprop"

TOOLBOX_APPLETS="cat chmod chown cmp cp date dd df dmesg echo expr false getprop grep hd id ifconfig kill ln log ls lsmod md5sum mkdir mknod mount mv printenv ps renice rm rmdir route setprop sleep sort stat sync touch umount uptime vmstat watchprops"

usage() {
    cat <<'EOF'
Usage: aclistrap-legacy.sh [options]

Legacy installer for any Android version, including devices without APEX
(Android 9 and older, kernel older than 4.4, or 32-bit devices).

Options:
  --mode auto|android|pc   Force installation mode (default: auto)
  --uninstall              Remove the androidcli rootfs and launcher
  --force                  Reinstall over an existing rootfs
  -h, --help               Show this help

Android mode requires root (su).
PC/Linux mode requires adb with a connected device. QEMU user static is
only required when the host architecture differs from the device
architecture.

For Android 10+ devices with APEX and kernel 4.4+, use aclistrap.sh.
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
        exec su -c "sh '$SELF_PATH' $*"
    fi
    if command -v sudo >/dev/null 2>&1; then
        exec sudo sh "$SELF_PATH" "$@"
    fi
    die "Root is required. Run as root or install sudo."
}

detect_host_arch() {
    case "$(uname -m 2>/dev/null || echo unknown)" in
        x86_64|amd64) HOST_ARCH="x86_64" ;;
        aarch64|arm64) HOST_ARCH="aarch64" ;;
        armv*|arm) HOST_ARCH="arm" ;;
        i386|i486|i586|i686) HOST_ARCH="i386" ;;
        *) HOST_ARCH=$(uname -m 2>/dev/null || echo unknown) ;;
    esac
}

map_abi() {
    case "$1" in
        arm64-v8a|arm64*|aarch64)
            LIBDIR="lib64"
            LINKER="linker64"
            ARCH="aarch64"
            ;;
        armeabi-v7a|armeabi|armv7*|arm)
            LIBDIR="lib"
            LINKER="linker"
            ARCH="arm"
            ;;
        x86_64|amd64)
            LIBDIR="lib64"
            LINKER="linker64"
            ARCH="x86_64"
            ;;
        x86|i386|i486|i586|i686)
            LIBDIR="lib"
            LINKER="linker"
            ARCH="i386"
            ;;
        *)
            return 1
            ;;
    esac
}

resolve_props() {
    SBP="$SCRIPT_DIR/system/build.prop"
    VBP="$SCRIPT_DIR/vendor/build.prop"
    [ -f "$SBP" ] || die "Missing $SBP"
    [ -f "$VBP" ] || die "Missing $VBP"
}

install_props() {
    SDK_VAL="${SDK:-0}"
    mkdir -p "$DIR/system" "$DIR/vendor"
    sed "s/@SDK@/$SDK_VAL/g" "$SBP" > "$DIR/system/build.prop"
    sed "s/@SDK@/$SDK_VAL/g" "$VBP" > "$DIR/vendor/build.prop"
}

make_dirs() {
    log "Creating filesystem"
    mkdir -p \
        "$DIR/system/bin" \
        "$DIR/system/lib64" \
        "$DIR/system/lib" \
        "$DIR/system/xbin" \
        "$DIR/system/etc" \
        "$DIR/vendor/bin" \
        "$DIR/vendor/lib64" \
        "$DIR/vendor/lib" \
        "$DIR/vendor/xbin" \
        "$DIR/linkerconfig" \
        "$DIR/android" \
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

write_etc() {
    log "Writing /etc (user androidcli, home /android)"
    mkdir -p "$DIR/system/etc"
    if [ -e "$DIR/etc" ] && [ ! -L "$DIR/etc" ]; then
        rm -rf "${DIR:?}/etc"
    fi
    ln -sfn /system/etc "$DIR/etc"
    cat > "$DIR/system/etc/passwd" <<'EOF'
androidcli:x:0:0:AndroidCLI:/android:/system/bin/sh
root:x:0:0:AndroidCLI root:/android:/system/bin/sh
nobody:x:9999:9999:Nobody:/:/system/bin/sh
EOF
    cat > "$DIR/system/etc/group" <<'EOF'
androidcli:x:0:
root:x:0:
nobody:x:9999:
EOF
    printf '127.0.0.1 localhost\n::1 localhost\n' > "$DIR/system/etc/hosts"
    chmod 755 "$DIR/android" 2>/dev/null || true
}

copy_path() {
    if [ -e "$1" ] || [ -L "$1" ]; then
        cp -fL "$1" "$2" 2>/dev/null || cp -f "$1" "$2" 2>/dev/null || return 1
        return 0
    fi
    return 1
}

run_in_rootfs() {
    cb="${CHROOT_BIN:-chroot}"
    if [ -n "$QEMU_NAME" ]; then
        "$cb" "$DIR" "/system/bin/$QEMU_NAME" "$@"
    else
        "$cb" "$DIR" "$@"
    fi
}

install_bins_local() {
    log "Installing binaries ($ARCH)"
    copy_path "/system/bin/sh" "$DIR/system/bin/sh" || die "Failed to copy /system/bin/sh"
    copy_path "/system/bin/$LINKER" "$DIR/system/bin/$LINKER" || die "Failed to copy /system/bin/$LINKER"
    for bin in toybox toolbox getprop setprop logcat; do
        copy_path "/system/bin/$bin" "$DIR/system/bin/$bin" 2>/dev/null || true
    done
    if [ ! -f "$DIR/system/bin/toybox" ] && [ ! -f "$DIR/system/bin/toolbox" ]; then
        warn "No toybox/toolbox found; only limited commands will work"
    fi
}

install_libs_local() {
    log "Installing libraries ($LIBDIR)"
    for lib in $LEGACY_LIBS; do
        copy_path "/system/$LIBDIR/$lib" "$DIR/system/$LIBDIR/$lib" 2>/dev/null || true
    done
    for lib in $LEGACY_LIBS; do
        copy_path "/vendor/$LIBDIR/$lib" "$DIR/vendor/$LIBDIR/$lib" 2>/dev/null || true
    done
    [ -f "$DIR/system/$LIBDIR/libc.so" ] || die "Failed to install libc.so from /system/$LIBDIR"
}

install_etc_local() {
    for f in ld.config.txt public.libraries.txt; do
        copy_path "/system/etc/$f" "$DIR/system/etc/$f" 2>/dev/null || true
    done
}

install_applets() {
    log "Linking applets"
    target=""
    if [ -f "$DIR/system/bin/toybox" ]; then
        target="toybox"
    elif [ -f "$DIR/system/bin/toolbox" ]; then
        target="toolbox"
    fi

    if [ -n "$target" ]; then
        cmds=""
        if [ "$target" = "toybox" ]; then
            cmds=$(run_in_rootfs /system/bin/toybox 2>/dev/null || true)
        fi

        linked=0
        for cmd in $cmds; do
            case "$cmd" in
                ''|*/*|*[!A-Za-z0-9._-]*) continue ;;
            esac
            if [ ! -e "$DIR/system/bin/$cmd" ] && [ ! -L "$DIR/system/bin/$cmd" ]; then
                ln -sf toybox "$DIR/system/bin/$cmd" || true
                linked=1
            fi
        done

        if [ "$linked" -eq 0 ]; then
            if [ "$target" = "toybox" ]; then
                list="$FALLBACK_APPLETS"
            else
                list="$TOOLBOX_APPLETS"
            fi
            for cmd in $list; do
                if [ ! -e "$DIR/system/bin/$cmd" ] && [ ! -L "$DIR/system/bin/$cmd" ]; then
                    ln -sf "$target" "$DIR/system/bin/$cmd" || true
                fi
            done
        fi
    fi

    if [ ! -e "$DIR/system/bin/whoami" ] && [ ! -L "$DIR/system/bin/whoami" ]; then
        cat > "$DIR/system/bin/whoami" <<'EOF'
#!/bin/sh
echo androidcli
EOF
        chmod 755 "$DIR/system/bin/whoami"
    fi
}

install_clim() {
    log "Installing clim"
    CLIM_SRC="$SCRIPT_DIR/vendor/bin/clim"
    [ -f "$CLIM_SRC" ] || die "Missing $CLIM_SRC"
    cp -f "$CLIM_SRC" "$DIR/vendor/bin/clim" || die "Failed to copy clim"
    chmod 755 "$DIR/vendor/bin/clim"
}

install_androidcli() {
    log "Installing androidcli bins"
    mkdir -p "$DIR/system/bin"
    for f in androidcli acli-shell; do
        src="$SCRIPT_DIR/vendor/bin/$f"
        [ -f "$src" ] || die "Missing $src"
        cp -f "$src" "$DIR/system/bin/$f" || die "Failed to copy $f"
        chmod 755 "$DIR/system/bin/$f"
    done
    ln -sfn androidcli "$DIR/system/bin/acli"
}

resolve_chroot() {
    CHROOT_BIN=$(command -v chroot 2>/dev/null || true)
    if [ -z "$CHROOT_BIN" ]; then
        for c in /system/bin/chroot /usr/sbin/chroot /usr/bin/chroot /bin/chroot /sbin/chroot; do
            if [ -x "$c" ]; then
                CHROOT_BIN="$c"
                break
            fi
        done
    fi
    [ -n "$CHROOT_BIN" ] || die "chroot command not found"
}

write_launcher() {
    log "Installing startacli"
    resolve_chroot
    if [ "$MODE" = "android" ]; then
        BIN_DIR="$ANDROID_BIN_DIR"
    else
        BIN_DIR="${ACLI_BIN_DIR:-/usr/local/bin}"
    fi
    if [ "$MODE" = "android" ]; then
        SHEBANG="#!/system/bin/sh"
    else
        SHEBANG="#!/bin/sh"
    fi
    LD_PATH="/system/$LIBDIR:/vendor/$LIBDIR"
    if [ -n "$QEMU_NAME" ]; then
        RUN_CMD="\"/system/bin/$QEMU_NAME\" /system/bin/sh /system/bin/acli-shell"
    else
        RUN_CMD="/system/bin/sh /system/bin/acli-shell"
    fi

    mkdir -p "$BIN_DIR"
    cat > "$BIN_DIR/startacli" <<EOF
$SHEBANG
set -u
SELF="$BIN_DIR/startacli"
DIR="$DIR"
PATH="\$PATH:/system/bin:/system/xbin:/usr/sbin:/sbin:/bin:/usr/bin"

if [ "\$(id -u)" != "0" ]; then
    if command -v su >/dev/null 2>&1; then
        exec su -c "sh '\$SELF' \$*"
    fi
    if command -v sudo >/dev/null 2>&1; then
        exec sudo sh "\$SELF" "\$@"
    fi
    echo "startacli requires root" >&2
    exit 1
fi

cleanup() {
    for m in "\$DIR/dev" "\$DIR/sys" "\$DIR/proc"; do
        umount "\$m" 2>/dev/null || umount -l "\$m" 2>/dev/null || true
    done
    rm -f "\$DIR/tmp/.acli-session.pid" 2>/dev/null || true
}
trap cleanup 0
trap 'exit 130' INT
trap 'exit 143' TERM

mount -t proc proc "\$DIR/proc" 2>/dev/null || true
mount -t sysfs sysfs "\$DIR/sys" 2>/dev/null || true
mount -o bind /dev "\$DIR/dev" 2>/dev/null || mount --bind /dev "\$DIR/dev" 2>/dev/null || true

env -i \\
HOME=/android \\
USER=androidcli \\
LOGNAME=androidcli \\
PWD=/android \\
TERM=\${TERM:-xterm-256color} \\
PATH=/system/bin:/system/xbin:/vendor/bin:/vendor/xbin \\
LD_LIBRARY_PATH=$LD_PATH \\
ACLI_VBP=/vendor/build.prop \\
ACLI_SBP=/system/build.prop \\
LOCALHOST=127.0.0.1 \\
PM=aclim \\
"$CHROOT_BIN" "\$DIR" $RUN_CMD
status=\$?
cleanup
exit \$status
EOF
    chmod 755 "$BIN_DIR/startacli"
}

install_android() {
    resolve_chroot
    need_cmd getprop
    SDK=$(getprop ro.build.version.sdk 2>/dev/null || true)
    ABI=$(getprop ro.product.cpu.abi 2>/dev/null || true)
    if [ -z "$ABI" ]; then
        ABI=$(getprop ro.product.cpu.abilist 2>/dev/null | cut -d, -f1 || true)
    fi
    [ -n "$ABI" ] || die "Could not read device ABI"
    map_abi "$ABI" || die "Unsupported ABI '$ABI'"
    [ -e /system/bin/sh ] || die "/system/bin/sh not found"
    [ -e "/system/bin/$LINKER" ] || die "/system/bin/$LINKER not found"

    if [ -d "$DIR" ] && [ "$FORCE" -ne 1 ] && [ -n "$(ls -A "$DIR" 2>/dev/null || true)" ]; then
        die "$DIR already exists. Use --force to reinstall."
    fi
    [ "$FORCE" -eq 1 ] && rm -rf "$DIR"

    make_dirs
    write_etc
    install_bins_local
    install_libs_local
    install_etc_local
    install_props
    install_clim
    install_androidcli
    install_applets
    write_launcher

    ok "AndroidCLI Legacy installed ($ARCH)."
    ok "Run: startacli"
}

detect_pc_device() {
    need_cmd adb
    adb get-state >/dev/null 2>&1 || die "No Android device connected via adb."

    SDK=$(adb shell getprop ro.build.version.sdk 2>/dev/null | tr -d '\r') || true
    ABI=$(adb shell getprop ro.product.cpu.abi 2>/dev/null | tr -d '\r') || true
    if [ -z "$ABI" ]; then
        ABI=$(adb shell getprop ro.product.cpu.abilist 2>/dev/null | tr -d '\r' | cut -d, -f1) || true
    fi
    [ -n "$ABI" ] || die "Could not read device ABI via adb."
    map_abi "$ABI" || die "Unsupported ABI '$ABI'"

    detect_host_arch
    QEMU_BIN=""
    QEMU_NAME=""
    if [ "$ARCH" != "$HOST_ARCH" ]; then
        if command -v "qemu-${ARCH}-static" >/dev/null 2>&1; then
            QEMU_BIN=$(command -v "qemu-${ARCH}-static")
            QEMU_NAME=$(basename "$QEMU_BIN")
        else
            die "qemu-${ARCH}-static not found (host $HOST_ARCH, device $ABI). Install qemu-user-static (Debian/Ubuntu: apt install qemu-user-static; Arch: pacman -S qemu-user-static; Fedora: dnf install qemu-user-static)."
        fi
    fi
}

adb_exists() {
    [ "$(adb shell "if [ -e '$1' ] || [ -L '$1' ]; then echo yes; fi" 2>/dev/null | tr -d '\r')" = "yes" ]
}

pull_path() {
    adb_exists "$1" || return 1
    tmp="$STAGE/.pull.$$"
    if adb exec-out "cd / && tar -chf - '$1'" > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
        if tar -xf "$tmp" -C "$STAGE" 2>/dev/null; then
            rm -f "$tmp"
            return 0
        fi
    fi
    if adb exec-out "cd / && tar -cf - '$1'" > "$tmp" 2>/dev/null && [ -s "$tmp" ]; then
        if tar -xf "$tmp" -C "$STAGE" 2>/dev/null; then
            rm -f "$tmp"
            return 0
        fi
    fi
    if adb exec-out "cat '$1'" > "$tmp" 2>/dev/null; then
        mkdir -p "$STAGE/$(dirname "$1")" 2>/dev/null || true
        if cp -f "$tmp" "$STAGE/$1" 2>/dev/null; then
            rm -f "$tmp"
            return 0
        fi
    fi
    rm -f "$tmp"
    return 1
}

install_pc() {
    resolve_chroot
    detect_pc_device

    if [ -d "$DIR" ] && [ "$FORCE" -ne 1 ] && [ -n "$(ls -A "$DIR" 2>/dev/null || true)" ]; then
        die "$DIR already exists. Use --force to reinstall."
    fi
    [ "$FORCE" -eq 1 ] && rm -rf "$DIR"

    make_dirs
    write_etc

    STAGE=$(mktemp -d "${TMPDIR:-/tmp}/acli-legacy-stage.XXXXXX")
    trap 'rm -rf "$STAGE"' 0
    trap 'rm -rf "$STAGE"; exit 130' INT
    trap 'rm -rf "$STAGE"; exit 143' TERM

    log "Pulling binaries from device via adb ($ARCH)"
    for bin in sh toybox toolbox "$LINKER" getprop setprop logcat; do
        pull_path "system/bin/$bin" 2>/dev/null || true
    done
    [ -f "$STAGE/system/bin/sh" ] || die "Failed to pull /system/bin/sh from device."
    [ -f "$STAGE/system/bin/$LINKER" ] || die "Failed to pull /system/bin/$LINKER from device."
    for bin in sh toybox toolbox "$LINKER" getprop setprop logcat; do
        if [ -f "$STAGE/system/bin/$bin" ]; then
            cp -f "$STAGE/system/bin/$bin" "$DIR/system/bin/$bin" || die "Failed to copy $bin"
        fi
    done
    if [ ! -f "$DIR/system/bin/toybox" ] && [ ! -f "$DIR/system/bin/toolbox" ]; then
        warn "No toybox/toolbox found on device; only limited commands will work"
    fi

    log "Pulling libraries from device ($LIBDIR)"
    for lib in $LEGACY_LIBS; do
        pull_path "system/$LIBDIR/$lib" 2>/dev/null || true
    done
    for lib in $LEGACY_LIBS; do
        pull_path "vendor/$LIBDIR/$lib" 2>/dev/null || true
    done
    if [ -d "$STAGE/system/$LIBDIR" ]; then
        cp -a "$STAGE/system/$LIBDIR/." "$DIR/system/$LIBDIR/"
    fi
    if [ -d "$STAGE/vendor/$LIBDIR" ]; then
        cp -a "$STAGE/vendor/$LIBDIR/." "$DIR/vendor/$LIBDIR/"
    fi
    [ -f "$DIR/system/$LIBDIR/libc.so" ] || die "Failed to pull libc.so from /system/$LIBDIR"

    for f in ld.config.txt public.libraries.txt; do
        if pull_path "system/etc/$f" 2>/dev/null && [ -f "$STAGE/system/etc/$f" ]; then
            cp -f "$STAGE/system/etc/$f" "$DIR/system/etc/$f" || true
        fi
    done

    if [ -n "$QEMU_BIN" ]; then
        log "Installing QEMU ($QEMU_NAME)"
        cp -f "$QEMU_BIN" "$DIR/system/bin/$QEMU_NAME" || die "Failed to copy QEMU binary"
        chmod 755 "$DIR/system/bin/$QEMU_NAME"
    fi

    install_props
    install_clim
    install_androidcli
    install_applets
    write_launcher

    ok "AndroidCLI Legacy installed (PC mode, host $HOST_ARCH, device $ARCH)."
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
