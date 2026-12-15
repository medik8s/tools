#!/bin/sh
# Run inside a Kind node before kubelet starts and on explicit watcher recovery.
set -eu

if [ ! -f /etc/systemd/system/kubelet.service.d/20-medik8s-watchdog.conf ]; then
    echo "Run setup-null-device-watchdog.sh to prepare the Kind node first." >&2
    exit 1
fi

# The watcher and kubelet can start this script at the same time.
exec 9>/run/medik8s-null-watchdog.lock
flock 9

# Ensure the kernel provides the mount point. Never open the shared softdog.
grep -q '^softdog ' /proc/modules || modprobe softdog soft_noboot=1
target=/sys/class/watchdog
source_dir=/run/medik8s-null-watchdog
if ! mountpoint -q "$target"; then
    mkdir -p "$source_dir/watchdog0"
    printf '1:3\n' > "$source_dir/watchdog0/dev"
    printf '60\n' > "$source_dir/watchdog0/timeout"
    # Keep the simulated sysfs files inside this node.
    mount --make-private /sys
    mount -o bind,ro "$source_dir" "$target"
fi

if [ ! -c /dev/watchdog ] || [ "$(stat -Lc '%t:%T' /dev/watchdog)" != 1:3 ]; then
    rm -f /dev/watchdog
    mknod /dev/watchdog c 1 3
fi

test "$(cat "$target/watchdog0/dev")" = "$(stat -Lc '%t:%T' /dev/watchdog)"
test "$(cat "$target/watchdog0/timeout")" = 60
echo "Kind watchdog ready: /dev/watchdog (1:3), timeout 60s"
