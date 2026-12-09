set -eu
rootfs=$1
request=$2
classpath=$3
native_library_dir=$4
shift 4

# Requires Root and private propagation before mounting anything.
[ "$(/system/bin/id -u)" = 0 ] || exit 126
/system/bin/mount -o rprivate none /
[ "$rootfs" != / ] && [ "$(/system/bin/realpath "$rootfs")" = "$rootfs" ] || exit 125

# Ensure rootfs parent mount allows execution (removes noexec if present)
/system/bin/mount -o remount,exec,suid,dev "$rootfs" 2>/dev/null || true

guest_directory() {
    destination=$rootfs
    remaining=${1#/}
    while [ -n "$remaining" ]; do
        component=${remaining%%/*}
        case "$component" in
            ''|.|..) return 125 ;;
        esac
        destination=$destination/$component
        if [ -L "$destination" ]; then
            printf 'chroot mount target is a symlink: %s\n' "$1" >&2
            return 125
        fi
        if [ ! -d "$destination" ]; then
            /system/bin/mkdir -p -- "$destination" || return
        fi
        case "$remaining" in
            */*) remaining=${remaining#*/} ;;
            *) remaining= ;;
        esac
    done
}

while [ "$#" -gt 0 ]; do
    if [ -d "$1" ]; then
        guest_directory "$2"
        /system/bin/mount -o "$3" "$1" "$destination" 2>/dev/null || true
    fi
    shift 3
done

# Ensure /dev/pts and /dev/shm are properly mounted inside chroot for PTY stability
guest_directory /dev/pts
/system/bin/mount -t devpts -o rw,nosuid,noexec,gid=5,mode=620,ptmxmode=000 devpts "$destination" 2>/dev/null || \
    /system/bin/mount -o bind /dev/pts "$destination" 2>/dev/null || true

guest_directory /dev/shm
/system/bin/mount -t tmpfs -o rw,nosuid,nodev,mode=1777 tmpfs "$destination" 2>/dev/null || true

# Bind Magisk / KernelSU / APatch directories
if [ -d /data/adb ]; then
    guest_directory /data/adb
    /system/bin/mount -o rbind /data/adb "$destination" 2>/dev/null || true
fi

# Create host-su bridge inside /run/operit/bin so Ubuntu can execute native Android root commands
guest_directory /run/operit/bin
cat << 'EOF' > "$destination/host-su"
#!/bin/sh
unset LD_PRELOAD LD_LIBRARY_PATH
exec /system/bin/su -mm -c "$*"
EOF
/system/bin/chmod 0755 "$destination/host-su" 2>/dev/null || true

export CLASSPATH=$classpath LD_LIBRARY_PATH=$native_library_dir
exec /system/bin/app_process / app.operit.AndroidChrootProcess \
    "$native_library_dir/liboperit_flutter_bridge.so" "$rootfs" "$request"
