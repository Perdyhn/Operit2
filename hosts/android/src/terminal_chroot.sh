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

# Create host-su bridge inside /run/operit/bin so Linux guest can run native Android root commands
guest_directory /run/operit/bin
cat << 'EOF' > "$destination/host-su"
#!/bin/sh
unset LD_PRELOAD LD_LIBRARY_PATH
exec /system/bin/su -mm -c "$*"
EOF
/system/bin/chmod 0755 "$destination/host-su" 2>/dev/null || true

# Ensure /etc/resolv.conf exists for DNS resolution inside chroot
guest_directory /etc
if [ ! -s "$rootfs/etc/resolv.conf" ]; then
    printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n' > "$rootfs/etc/resolv.conf" 2>/dev/null || true
fi

# Extract directory, prompt, and optional script from JSON request using BusyBox
BUSYBOX="$native_library_dir/liboperit_busybox.so"
TARGET_DIR=$(printf '%s' "$request" | "$BUSYBOX" sed -n 's/.*"directory":"\([^"]*\)".*/\1/p')
PROMPT_CMD=$(printf '%s' "$request" | "$BUSYBOX" sed -n 's/.*"prompt":"\([^"]*\)".*/\1/p' | "$BUSYBOX" sed 's/\\"/"/g; s/\\\\/\\/g')
SCRIPT_CMD=$(printf '%s' "$request" | "$BUSYBOX" sed -n 's/.*"script":"\([^"]*\)".*/\1/p' | "$BUSYBOX" sed 's/\\"/"/g; s/\\\\/\\/g')

case "$TARGET_DIR" in
    ""|/data/user/*|*chroot-home*) TARGET_DIR="/root" ;;
esac

export HOME="/root"
export USER="root"
export LOGNAME="root"
export SHELL="/bin/bash"
export TERM="xterm-256color"
export LANG="C.UTF-8"
export DEBIAN_FRONTEND="noninteractive"
export PS1='\[\e[1;32m\]root@operit\[\e[0m\]:\[\e[1;34m\]\w\[\e[0m\]\$ '
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/root/.npm-global/bin:/root/.cargo/bin:/run/operit/bin"
if [ -n "$PROMPT_CMD" ]; then
    export PROMPT_COMMAND="$PROMPT_CMD"
fi

# Enter chroot directly with BusyBox chroot as root (UID 0), identical to Operit 1
if [ -n "$SCRIPT_CMD" ]; then
    exec "$BUSYBOX" chroot "$rootfs" /bin/bash -c 'mkdir -p /root "$1" 2>/dev/null; cd -- "$1" || cd /root || cd /; exec /bin/bash -c "$2"' operit-chroot "$TARGET_DIR" "$SCRIPT_CMD"
else
    exec "$BUSYBOX" chroot "$rootfs" /bin/bash -c 'mkdir -p /root "$1" 2>/dev/null; cd -- "$1" || cd /root || cd /; exec /bin/bash --login -i' operit-chroot "$TARGET_DIR"
fi
