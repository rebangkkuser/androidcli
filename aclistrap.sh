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
ANDROID_BIN_DIR="/data/local/bin"
APEX_LIVE="/apex/com.android.runtime"

GREEN="\033[32m"
BLUE="\033[34m"
RED="\033[31m"
RESET="\033[0m"

FALLBACK_APPLETS="sh ls cat cp mv rm mkdir rmdir ln chmod chown id whoami echo printf env pwd true false sleep date dmesg df du grep egrep fgrep sed awk find xargs tar gzip gunzip touch head tail cut tr sort uniq wc stat readlink realpath basename dirname mktemp which uname ps kill killall mount umount sync expr seq tee clear more less vi getprop setprop"

usage() {
    cat <<'EOF'
Usage: aclistrap.sh [options]

Options:
  --mode auto|android|pc   Force installation mode (default: auto)
  --uninstall              Remove the androidcli rootfs and launcher
  --force                  Reinstall over an existing rootfs
  -h, --help               Show this help

Android mode requires root (su), Android 10+ (SDK 29+) and kernel 4.4+
(for APEX support).
PC/Linux mode requires adb with a connected device. QEMU user static is
only required when the host architecture differs from the device
architecture (for example Linux x64 with an arm64 device needs
qemu-aarch64-static). On x86_64 Linux with an x86_64 device no QEMU is
required.

For older devices, or devices without APEX, use aclistrap-legacy.sh.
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

kernel_ge_4_4() {
    rel="${1%%-*}"
    major="${rel%%.*}"
    rest="${rel#*.}"
    minor="${rest%%.*}"
    case "$major" in
        ''|*[!0-9]*) return 1 ;;
    esac
    case "$minor" in
        ''|*[!0-9]*) minor=0 ;;
    esac
    [ "$major" -gt 4 ] && return 0
    [ "$major" -eq 4 ] && [ "$minor" -ge 4 ] && return 0
    return 1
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
        "$DIR/apex" \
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

install_apex_tree() {
    APEX_SRC="$1"
    APEX_DST="$2"
    mkdir -p "$APEX_DST/bin" "$APEX_DST/lib64/bionic" "$APEX_DST/etc"

    for rel in bin/linker64 bin/linker etc/linker.config.pb apex_manifest.pb; do
        if [ -e "$APEX_SRC/$rel" ] || [ -L "$APEX_SRC/$rel" ]; then
            mkdir -p "$APEX_DST/$(dirname "$rel")"
            cp -fL "$APEX_SRC/$rel" "$APEX_DST/$rel" 2>/dev/null || true
        fi
    done

    if [ -d "$APEX_SRC/lib64/bionic" ]; then
        for f in "$APEX_SRC/lib64/bionic"/*; do
            [ -e "$f" ] || [ -L "$f" ] || continue
            case "$f" in
                *.so|*.so.*) ;;
                *) continue ;;
            esac
            cp -fL "$f" "$APEX_DST/lib64/bionic/$(basename "$f")" 2>/dev/null || true
        done
    fi

    [ -f "$APEX_DST/lib64/bionic/libc.so" ]
}

extract_apex_archive() {
    apex_arc="$1"
    apex_dst="$2"
    apex_tmp="${TMPDIR:-/tmp}/acli-apex.$$"
    rm -rf "$apex_tmp" 2>/dev/null || true
    mkdir -p "$apex_tmp/mnt" || return 1
    payload="$apex_tmp/apex_payload.img"

    if command -v unzip >/dev/null 2>&1; then
        unzip -p "$apex_arc" apex_payload.img > "$payload" 2>/dev/null || true
    elif command -v busybox >/dev/null 2>&1; then
        busybox unzip -p "$apex_arc" apex_payload.img > "$payload" 2>/dev/null || true
    else
        rm -rf "$apex_tmp"
        return 1
    fi

    if [ ! -s "$payload" ]; then
        rm -rf "$apex_tmp"
        return 1
    fi

    apex_ok=0
    if mount -t ext4 -o loop,ro "$payload" "$apex_tmp/mnt" 2>/dev/null; then
        if install_apex_tree "$apex_tmp/mnt" "$apex_dst"; then
            apex_ok=1
        fi
        umount "$apex_tmp/mnt" 2>/dev/null || umount -l "$apex_tmp/mnt" 2>/dev/null || true
    elif command -v debugfs >/dev/null 2>&1; then
        debugfs -R "rdump / $apex_tmp/mnt" "$payload" >/dev/null 2>&1 || true
        if install_apex_tree "$apex_tmp/mnt" "$apex_dst"; then
            apex_ok=1
        fi
    fi

    rm -rf "$apex_tmp"
    [ "$apex_ok" -eq 1 ]
}

install_apex_system_fallback_local() {
    DEST="$DIR/apex/com.android.runtime"
    mkdir -p "$DEST/bin" "$DEST/lib64/bionic"
    for lib in libc.so libdl.so libm.so libdl_android.so; do
        if [ -e "/system/lib64/$lib" ] || [ -L "/system/lib64/$lib" ]; then
            cp -fL "/system/lib64/$lib" "$DEST/lib64/bionic/$lib" 2>/dev/null || true
        fi
    done
    for bin in linker64 linker; do
        if [ -e "/system/bin/$bin" ] || [ -L "/system/bin/$bin" ]; then
            cp -fL "/system/bin/$bin" "$DEST/bin/$bin" 2>/dev/null || true
        fi
    done
    [ -f "$DEST/lib64/bionic/libc.so" ]
}

install_apex_local() {
    DEST="$DIR/apex/com.android.runtime"
    if install_apex_tree "$APEX_LIVE" "$DEST"; then
        ok "APEX runtime extracted from $APEX_LIVE"
        return 0
    fi

    warn "Could not copy live APEX runtime; trying APEX archive"
    for arc in /system/apex/com.android.runtime.apex /apex/com.android.runtime.apex; do
        if [ -f "$arc" ] && extract_apex_archive "$arc" "$DEST"; then
            ok "APEX runtime extracted from $arc"
            return 0
        fi
    done

    warn "APEX archive extraction failed; using dereferenced system runtime"
    if install_apex_system_fallback_local; then
        ok "System runtime libraries installed"
        return 0
    fi
    die "Failed to extract APEX runtime. Use aclistrap-legacy.sh on devices without APEX."
}

install_android_bins() {
    log "Installing binaries"
    for bin in sh toybox; do
        copy_path "/system/bin/$bin" "$DIR/system/bin/$bin" || die "Failed to copy /system/bin/$bin"
    done
    for bin in linker linker64 toolbox getprop setprop logcat; do
        copy_path "/system/bin/$bin" "$DIR/system/bin/$bin" 2>/dev/null || true
    done
    [ -f "$DIR/system/bin/sh" ] || die "sh not found in $DIR/system/bin"
    [ -f "$DIR/system/bin/toybox" ] || die "toybox not found in $DIR/system/bin"
}

link_bionic() {
    log "Linking APEX bionic libraries"
    BIONIC="$DIR/apex/com.android.runtime/lib64/bionic"
    [ -d "$BIONIC" ] || die "Bionic libraries not found"

    for lib in libc.so libdl.so libm.so; do
        [ -f "$BIONIC/$lib" ] || die "Missing APEX library $lib in $BIONIC"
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
        libpackagelistparser.so \
        libstdc++.so \
        libbase.so \
        libcutils.so \
        libutils.so \
        libandroidicu.so \
        libnetd_client.so \
        libprocessgroup.so \
        libcgrouprc.so
    do
        copy_path "/system/lib64/$lib" "$DIR/system/lib64/$lib" 2>/dev/null || true
    done
}

install_vendor_libs() {
    log "Installing vendor libraries"
    for lib in \
        libc++.so \
        libz.so \
        liblog.so \
        libselinux.so \
        libcrypto.so \
        libstdc++.so \
        libbase.so \
        libcutils.so \
        libutils.so \
        libbinder.so \
        libhidlbase.so \
        libvndksupport.so
    do
        copy_path "/vendor/lib64/$lib" "$DIR/vendor/lib64/$lib" 2>/dev/null || true
    done
}

run_in_rootfs() {
    cb="${CHROOT_BIN:-chroot}"
    if [ -n "$QEMU_NAME" ]; then
        "$cb" "$DIR" "/system/bin/$QEMU_NAME" "$@"
    else
        "$cb" "$DIR" "$@"
    fi
}

link_toybox() {
    log "Linking toybox commands"
    if [ ! -f "$DIR/system/bin/toybox" ]; then
        return 0
    fi

    cmds=$(run_in_rootfs /system/bin/toybox 2>/dev/null || true)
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
        for cmd in $FALLBACK_APPLETS; do
            if [ ! -e "$DIR/system/bin/$cmd" ] && [ ! -L "$DIR/system/bin/$cmd" ]; then
                ln -sf toybox "$DIR/system/bin/$cmd" || true
            fi
        done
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
        LD_PATH="/system/lib64:/vendor/lib64:/apex/com.android.runtime/lib64/bionic"
    else
        SHEBANG="#!/bin/sh"
        LD_PATH="/system/lib64:/vendor/lib64:/apex/com.android.runtime/lib64/bionic"
    fi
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
    KERNEL=$(uname -r 2>/dev/null || true)
    kernel_ge_4_4 "$KERNEL" || die "Kernel $KERNEL is too old for APEX (minimum 4.4). Use aclistrap-legacy.sh."

    SDK=$(getprop ro.build.version.sdk 2>/dev/null || true)
    [ -n "$SDK" ] || die "Could not read ro.build.version.sdk"
    [ "$SDK" -ge 29 ] 2>/dev/null || die "Android 10+ (SDK 29+) required (found SDK $SDK). Use aclistrap-legacy.sh for older devices."
    if [ ! -d "$APEX_LIVE" ] && [ ! -f /system/apex/com.android.runtime.apex ]; then
        die "APEX runtime missing. Use aclistrap-legacy.sh for devices without APEX."
    fi

    ABI=$(getprop ro.product.cpu.abi 2>/dev/null || true)
    case "$ABI" in
        *64*) ;;
        *) die "Unsupported ABI '$ABI': only 64-bit devices are supported (use aclistrap-legacy.sh for 32-bit devices)" ;;
    esac

    if [ -d "$DIR" ] && [ "$FORCE" -ne 1 ] && [ -n "$(ls -A "$DIR" 2>/dev/null || true)" ]; then
        die "$DIR already exists. Use --force to reinstall."
    fi
    [ "$FORCE" -eq 1 ] && rm -rf "$DIR"

    make_dirs
    write_etc

    log "Installing APEX runtime"
    install_apex_local

    install_android_bins
    link_bionic
    install_system_libs
    install_vendor_libs

    log "Installing linker config"
    if [ -d /linkerconfig ]; then
        cp -a /linkerconfig/. "$DIR/linkerconfig/" 2>/dev/null || true
    fi

    install_props
    install_clim
    install_androidcli
    link_toybox
    write_launcher

    ok "AndroidCLI installed."
    ok "Run: startacli"
}

detect_pc_device() {
    need_cmd adb
    adb get-state >/dev/null 2>&1 || die "No Android device connected via adb."

    SDK=$(adb shell getprop ro.build.version.sdk 2>/dev/null | tr -d '\r') || true
    [ -n "$SDK" ] || die "Could not read device SDK via adb."
    [ "$SDK" -ge 29 ] 2>/dev/null || die "Android 10+ (SDK 29+) required on device (found SDK $SDK). Use aclistrap-legacy.sh for older devices."

    KDEV=$(adb shell uname -r 2>/dev/null | tr -d '\r') || true
    kernel_ge_4_4 "$KDEV" || die "Device kernel $KDEV is too old for APEX (minimum 4.4). Use aclistrap-legacy.sh."

    ABI=$(adb shell getprop ro.product.cpu.abi 2>/dev/null | tr -d '\r') || true
    case "$ABI" in
        arm64-v8a|arm64*) ARCH="aarch64" ;;
        x86_64) ARCH="x86_64" ;;
        armeabi-v7a|armeabi) die "Unsupported ABI '$ABI': only 64-bit devices are supported here (use aclistrap-legacy.sh)" ;;
        *) die "Unsupported ABI '$ABI'" ;;
    esac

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

    if ! adb_exists apex/com.android.runtime && ! adb_exists system/apex/com.android.runtime.apex; then
        die "APEX runtime not found on device. Use aclistrap-legacy.sh for devices without APEX."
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

pull_apex_live_pc() {
    rm -rf "$STAGE/apex" 2>/dev/null || true
    for rel in \
        bin/linker64 \
        bin/linker \
        etc/linker.config.pb \
        apex_manifest.pb \
        lib64/bionic/libc.so \
        lib64/bionic/libdl.so \
        lib64/bionic/libm.so \
        lib64/bionic/libdl_android.so
    do
        pull_path "apex/com.android.runtime/$rel" 2>/dev/null || true
    done
    [ -f "$STAGE/apex/com.android.runtime/lib64/bionic/libc.so" ] || return 1
    install_apex_tree "$STAGE/apex/com.android.runtime" "$DIR/apex/com.android.runtime"
}

pull_apex_archive_pc() {
    for rel in system/apex/com.android.runtime.apex apex/com.android.runtime.apex; do
        if adb_exists "$rel"; then
            arc="$STAGE/runtime.apex"
            if adb exec-out "cat '/$rel'" > "$arc" 2>/dev/null && [ -s "$arc" ]; then
                if extract_apex_archive "$arc" "$DIR/apex/com.android.runtime"; then
                    ok "APEX runtime extracted from /$rel"
                    return 0
                fi
            fi
        fi
    done
    return 1
}

pull_apex_system_fallback_pc() {
    for lib in libc.so libdl.so libm.so libdl_android.so; do
        pull_path "system/lib64/$lib" 2>/dev/null || true
    done
    for bin in linker64 linker; do
        pull_path "system/bin/$bin" 2>/dev/null || true
    done

    DEST="$DIR/apex/com.android.runtime"
    mkdir -p "$DEST/bin" "$DEST/lib64/bionic"
    for lib in libc.so libdl.so libm.so libdl_android.so; do
        if [ -f "$STAGE/system/lib64/$lib" ]; then
            cp -f "$STAGE/system/lib64/$lib" "$DEST/lib64/bionic/$lib" || true
        fi
    done
    for bin in linker64 linker; do
        if [ -f "$STAGE/system/bin/$bin" ]; then
            cp -f "$STAGE/system/bin/$bin" "$DEST/bin/$bin" || true
        fi
    done
    [ -f "$DEST/lib64/bionic/libc.so" ]
}

install_apex_pc() {
    if pull_apex_live_pc; then
        ok "APEX runtime extracted from device"
        return 0
    fi

    warn "Could not pull live APEX runtime; trying APEX archive"
    if pull_apex_archive_pc; then
        return 0
    fi

    warn "APEX archive extraction failed; using dereferenced system runtime"
    if pull_apex_system_fallback_pc; then
        ok "System runtime libraries pulled from device"
        return 0
    fi
    die "Failed to extract APEX runtime from device. Use aclistrap-legacy.sh on devices without APEX."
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

    STAGE=$(mktemp -d "${TMPDIR:-/tmp}/acli-stage.XXXXXX")
    trap 'rm -rf "$STAGE"' 0
    trap 'rm -rf "$STAGE"; exit 130' INT
    trap 'rm -rf "$STAGE"; exit 143' TERM

    log "Pulling APEX runtime from device via adb"
    install_apex_pc

    log "Pulling binaries from device"
    for bin in sh toybox linker linker64 toolbox getprop setprop logcat; do
        pull_path "system/bin/$bin" 2>/dev/null || true
    done
    [ -f "$STAGE/system/bin/sh" ] || die "Failed to pull /system/bin/sh from device."
    [ -f "$STAGE/system/bin/toybox" ] || die "Failed to pull /system/bin/toybox from device."
    for bin in sh toybox linker linker64 toolbox getprop setprop logcat; do
        if [ -f "$STAGE/system/bin/$bin" ]; then
            cp -f "$STAGE/system/bin/$bin" "$DIR/system/bin/$bin" || die "Failed to copy $bin"
        fi
    done

    log "Pulling libraries"
    for lib in \
        libc++.so \
        libz.so \
        liblog.so \
        libselinux.so \
        libcrypto.so \
        libcurl.so \
        libpcre2.so \
        libpackagelistparser.so \
        libstdc++.so \
        libbase.so \
        libcutils.so \
        libutils.so \
        libandroidicu.so \
        libnetd_client.so \
        libprocessgroup.so \
        libcgrouprc.so
    do
        pull_path "system/lib64/$lib" 2>/dev/null || true
    done
    for lib in \
        libc++.so \
        libz.so \
        liblog.so \
        libselinux.so \
        libcrypto.so \
        libstdc++.so \
        libbase.so \
        libcutils.so \
        libutils.so \
        libbinder.so \
        libhidlbase.so \
        libvndksupport.so
    do
        pull_path "vendor/lib64/$lib" 2>/dev/null || true
    done
    if [ -d "$STAGE/system/lib64" ]; then
        cp -a "$STAGE/system/lib64/." "$DIR/system/lib64/"
    fi
    if [ -d "$STAGE/vendor/lib64" ]; then
        cp -a "$STAGE/vendor/lib64/." "$DIR/vendor/lib64/"
    fi

    log "Pulling linker config"
    if pull_path linkerconfig 2>/dev/null && [ -d "$STAGE/linkerconfig" ]; then
        cp -a "$STAGE/linkerconfig/." "$DIR/linkerconfig/" 2>/dev/null || true
    fi

    link_bionic

    if [ -n "$QEMU_BIN" ]; then
        log "Installing QEMU ($QEMU_NAME)"
        cp -f "$QEMU_BIN" "$DIR/system/bin/$QEMU_NAME" || die "Failed to copy QEMU binary"
        chmod 755 "$DIR/system/bin/$QEMU_NAME"
    fi

    install_props
    install_clim
    install_androidcli
    link_toybox
    write_launcher

    ok "AndroidCLI installed (PC mode, host $HOST_ARCH, device $ARCH)."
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
    if [ "$MODE" = "android" ] && ! is_android; then
        die "Cannot uninstall an Android-mode rootfs from a non-Android host without --mode pc"
    fi
    uninstall
    exit 0
fi

resolve_props

if [ "$MODE" = "android" ]; then
    install_android
else
    install_pc
fi
