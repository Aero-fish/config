#!/usr/bin/bash

set -e
[ "${UID}" -eq 0 ] && {
    echo "Do not run as root."
    exit 0
}

## Somehow have to mount a dir as HOME. --tmpfs won't work
home_dir="$XDG_RUNTIME_DIR/HOME115"
mkdir -p "$HOME/.config/115" "$home_dir"

source /usr/local/share/bwrap_share/strict_rules
source /usr/local/share/bwrap_share/net_addon

ro_bind_path+=(
    "$HOME/misc/programs/115life"
    "/tmp/.X11-unix"
)

bind_path=(
    "$HOME/Downloads"
)

source /usr/local/share/bwrap_share/generate_args

bwrap \
    --unshare-user \
    --unshare-ipc \
    --unshare-pid \
    --unshare-uts \
    --unshare-cgroup \
    \
    --hostname my-pc \
    --proc /proc \
    --cap-drop ALL \
    --new-session \
    --die-with-parent \
    --seccomp 9 \
    9</usr/local/share/seccomp-filter/seccomp_filter_allow_get_mempolicy.bpf \
    \
    --clearenv \
    --setenv DBUS_SESSION_BUS_ADDRESS "$DBUS_SESSION_BUS_ADDRESS" \
    --setenv DISPLAY "$DISPLAY" \
    --setenv HOME "$HOME" \
    --setenv PATH "/usr/local/sbin:/usr/local/bin:/usr/bin:/usr/lib/jvm/default/bin:/usr/bin/site_perl:/usr/bin/vendor_perl:/usr/bin/core_perl:/usr/lib/rustup/bin" \
    --setenv QT_QPA_PLATFORM "wayland;xcb" \
    --setenv WAYLAND_DISPLAY "$WAYLAND_DISPLAY" \
    --setenv XDG_RUNTIME_DIR "$XDG_RUNTIME_DIR" \
    \
    "${dev_bind[@]}" \
    "${tmpfs[@]}" \
    --bind-try "$home_dir" "$HOME" \
    "${ro_bind[@]}" \
    "${bind[@]}" \
    "${hide[@]}" \
    "${unhide_ro[@]}" \
    "${unhide[@]}" \
    "${symbolic_link[@]}" \
    "${remount_ro[@]}" \
    --ro-bind-try "$XDG_RUNTIME_DIR/tray-proxy" "$dbus_address" \
    --bind-try "$HOME/.config/115" "$HOME/life115" \
    "$HOME/misc/programs/115life/Life115"
