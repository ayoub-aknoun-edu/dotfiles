#!/usr/bin/env bash
# System-level (/etc, /var) parts of the rice that stow can't link.
# Run with sudo from the repo:
#
#   sudo scripts/setup-system.sh services          enable NetworkManager, iwd, bluetooth, fstrim + paccache timers
#   sudo scripts/setup-system.sh network           NetworkManager on iwd + systemd-resolved (stub resolv.conf)
#   sudo scripts/setup-system.sh logind            lid close suspends; lock every session before sleep
#   sudo scripts/setup-system.sh bluetooth         don't power Bluetooth on at every boot
#   sudo scripts/setup-system.sh charge-limit      battery care: charge 75→80 % (skipped if unsupported)
#   sudo scripts/setup-system.sh battery-cleanup   remove the old battery-threshold plugin's udev rule + group
#   sudo scripts/setup-system.sh greeter           login screen: greetd + Noctalia Greeter
#   sudo scripts/setup-system.sh greeter-config    reinstall only greeter.toml (login screen look)
#   sudo scripts/setup-system.sh greeter-sync      let Noctalia sync wallpaper/colors to the login screen without a password
#   sudo scripts/setup-system.sh thorium-theme     Thorium's theme color follows the wallpaper (BrowserThemeColor policy)
#   sudo scripts/setup-system.sh firewall          block incoming connections (keeps Docker, mDNS, second-screen, LAN dev ports) + LLMNR off
#   sudo scripts/setup-system.sh fallback-kernel   boot menu entry for linux-lts (install it first), in case a kernel update breaks boot
#   sudo scripts/setup-system.sh docker-priority   containers + builds get lower CPU/IO priority than the desktop (no lag)
#   sudo scripts/setup-system.sh coredump-limit    don't process multi-GB crash dumps (crash storms froze the desktop)
#   sudo scripts/setup-system.sh ssd-health        daily SSD (NVMe) health check + notification on problems ('ssd-health' shows it)
#   sudo scripts/setup-system.sh greeter-fallback  greetd with the plain tuigreet (if the greeter breaks)
#   sudo scripts/setup-system.sh docker            socket-activate Docker + add you to the docker group
#   sudo scripts/setup-system.sh vm                socket-activate libvirtd + libvirt group + IPv4 forwarding
#   sudo scripts/setup-system.sh memory            systemd-oomd (kill the hog early, not freeze) + zram tuning
#   sudo scripts/setup-system.sh monitor-control   DDC/CI: control external monitors (brightness, input) from the PC
#   sudo scripts/setup-system.sh crash-trace       log who sends kill signals to Hyprland (debugging; 'crash-trace-off' undoes)
#
# Idempotent; every replaced file is backed up as <file>.bak-<date>.
# Display-manager changes apply on the next boot (never --now: that would kill
# the running session). Recovery from a broken login: Ctrl+Alt+F2, log in,
# run `sudo ~/dotfiles/scripts/setup-system.sh greeter-fallback`, reboot.

set -euo pipefail

REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
SYS="$REPO/system"
TARGET_USER="${SUDO_USER:-}"
STAMP="$(date +%Y%m%d-%H%M%S)"

info() { printf '\033[1;34m::\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m✓\033[0m  %s\n' "$*"; }
die()  { printf '\033[1;31m✗\033[0m  %s\n' "$*" >&2; exit 1; }

[[ $EUID -eq 0 ]] || die "run with sudo"
[[ -n "$TARGET_USER" && "$TARGET_USER" != root ]] || die "run via sudo from your user account"

# install_file <src> <dest> [mode]: back up a differing existing file, then copy.
install_file() {
    local src="$1" dest="$2" mode="${3:-644}"
    if [[ -e "$dest" ]] && ! cmp -s "$src" "$dest"; then
        cp -a "$dest" "$dest.bak-$STAMP"
        info "backed up $dest → $dest.bak-$STAMP"
    fi
    install -Dm"$mode" "$src" "$dest"
    ok "installed $dest"
}

require_pkgs() {
    local missing=()
    local p
    for p in "$@"; do pacman -Q "$p" >/dev/null 2>&1 || missing+=("$p"); done
    (( ${#missing[@]} == 0 )) || die "install first: yay -S --needed ${missing[*]}"
}

# The charge cap now comes from Noctalia's Control Center (UPower); undo
# what the battery-threshold plugin setup installed.
cmd_battery_cleanup() {
    rm -f /etc/udev/rules.d/99-battery-threshold.rules
    udevadm control --reload-rules
    if getent group battery_ctl >/dev/null; then
        groupdel battery_ctl
        ok "removed group battery_ctl"
    fi
    ok "battery-threshold udev rule removed"
}

cmd_charge_limit() {
    local bat="" b
    for b in /sys/class/power_supply/BAT*; do
        [[ -w "$b/charge_control_end_threshold" ]] && { bat="$b"; break; }
    done
    if [[ -z "$bat" ]]; then
        info "charge-limit: no battery with charge_control_*_threshold here — skipped"
        return 0
    fi
    install_file "$SYS/udev/90-charge-limit.rules" /etc/udev/rules.d/90-charge-limit.rules
    udevadm control --reload-rules
    udevadm trigger --action=change --subsystem-match=power_supply
    sleep 1
    systemctl restart upower.service
    sleep 1
    ok "$(basename "$bat") now: start=$(cat "$bat/charge_control_start_threshold" 2>/dev/null || echo ?)% end=$(cat "$bat/charge_control_end_threshold")%"
}

# enable_units <unit...>: enable for next boot (never --now: safe from a live session).
enable_units() {
    local u
    for u in "$@"; do
        if systemctl list-unit-files "$u" >/dev/null 2>&1; then
            systemctl enable "$u" >/dev/null 2>&1 && ok "enabled $u" || info "could not enable $u"
        else
            info "$u not installed — skipped"
        fi
    done
}

cmd_services() {
    enable_units NetworkManager.service iwd.service bluetooth.service \
                 systemd-timesyncd.service fstrim.timer paccache.timer
    # iwd is NetworkManager's Wi-Fi backend (see `network`); wpa_supplicant must not compete.
    systemctl disable wpa_supplicant.service >/dev/null 2>&1 || true
}

cmd_network() {
    require_pkgs networkmanager iwd
    local f
    for f in "$SYS"/networkmanager/*.conf; do
        install_file "$f" "/etc/NetworkManager/conf.d/$(basename "$f")"
    done
    systemctl enable --now systemd-resolved.service
    if [[ "$(readlink /etc/resolv.conf)" != /run/systemd/resolve/stub-resolv.conf ]]; then
        [[ -e /etc/resolv.conf && ! -L /etc/resolv.conf ]] && cp -a /etc/resolv.conf "/etc/resolv.conf.bak-$STAMP"
        ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf
        ok "/etc/resolv.conf → systemd-resolved stub"
    else
        ok "/etc/resolv.conf already uses systemd-resolved"
    fi
    info "NetworkManager picks up the iwd backend after a reboot."
}

cmd_logind() {
    install_file "$SYS/logind/lid.conf" /etc/systemd/logind.conf.d/lid.conf
    install_file "$SYS/system-sleep/lock-before-sleep.sh" /etc/systemd/system-sleep/lock-before-sleep.sh 755
    systemctl kill -s HUP systemd-logind
    ok "logind reloaded"
}

cmd_docker() {
    require_pkgs docker
    # Start on first use: docker.socket launches dockerd (and containerd) the
    # first time something talks to /run/docker.sock.
    systemctl disable docker.service containerd.service >/dev/null 2>&1 || true
    enable_units docker.socket
    usermod -aG docker "$TARGET_USER"
    ok "$TARGET_USER added to docker (log out/in to apply)"
    cmd_docker_priority
}

# Heavy container builds (dotnet, node) used to make the desktop lag: run
# containers in docker.slice and dockerd's builds with CPU/IO weight 20.
# Never restarts Docker; running containers are lowered on the spot.
cmd_docker_priority() {
    require_pkgs docker
    install_file "$SYS/docker/docker.slice" /etc/systemd/system/docker.slice
    install_file "$SYS/docker/docker-priority.conf" /etc/systemd/system/docker.service.d/50-priority.conf
    local cfg=/etc/docker/daemon.json tmp
    tmp="$(mktemp)"
    python3 -I - "$cfg" > "$tmp" <<'PY'
import json, os, sys
path = sys.argv[1]
cfg = json.load(open(path)) if os.path.exists(path) and os.path.getsize(path) else {}
cfg["cgroup-parent"] = "docker.slice"
print(json.dumps(cfg, indent=2))
PY
    install_file "$tmp" "$cfg"
    rm -f "$tmp"
    systemctl daemon-reload
    systemctl set-property --runtime docker.service CPUWeight=20 IOWeight=20 2>/dev/null || true
    local scope n=0
    for scope in $(systemctl list-units --type=scope --state=running --no-legend 'docker-*.scope' | awk '{print $1}'); do
        systemctl set-property --runtime "$scope" CPUWeight=20 IOWeight=20 && n=$((n + 1))
    done
    ok "Docker priority lowered ($n running container(s) adjusted now; new containers use docker.slice after Docker's next start/reboot)"
}

cmd_memory() {
    install_file "$SYS/sysctl/99-zram.conf" /etc/sysctl.d/99-zram.conf
    sysctl -q --system
    install_file "$SYS/oomd/user-oomd.conf" /etc/systemd/system/user@.service.d/90-oomd.conf
    install_file "$SYS/oomd/root-slice-oomd.conf" /etc/systemd/system/-.slice.d/90-oomd.conf
    systemctl daemon-reload
    systemctl enable --now systemd-oomd.service
    ok "systemd-oomd active; zram tuning applied (swappiness=$(sysctl -n vm.swappiness))"
    oomctl | head -n 20
}

# DDC/CI over the display cable: ddcutil needs /dev/i2c-* (i2c-dev module).
# Access for the logged-in user comes from ddcutil's own udev rule (uaccess).
cmd_monitor_control() {
    require_pkgs ddcutil
    install_file "$SYS/modules-load/i2c-dev.conf" /etc/modules-load.d/i2c-dev.conf
    modprobe i2c-dev
    udevadm control --reload-rules
    udevadm trigger --action=add --subsystem-match=i2c-dev
    udevadm settle
    local rule
    rule="$(compgen -G '/usr/lib/udev/rules.d/*ddcutil*.rules' | head -n1 || true)"
    [[ -n "$rule" ]] && ok "user access via $rule" \
        || info "no ddcutil udev rule found: ddcutil may need sudo"
    info "detected displays (as $TARGET_USER):"
    sudo -u "$TARGET_USER" ddcutil detect --brief 2>&1 | sed 's/^/   /' || true
    ok "monitor control ready (enable 'DDC/CI' in the monitor's OSD if nothing was detected)"
}

# Debug aid for silent Hyprland deaths: a bpftrace probe logs every
# terminating signal sent to Hyprland with the sender's name/pid (journal).
cmd_crash_trace() {
    require_pkgs bpftrace
    install_file "$SYS/crash-trace/hypr-signal-trace.bt" /etc/hypr-signal-trace.bt
    install_file "$SYS/crash-trace/hypr-signal-trace.service" /etc/systemd/system/hypr-signal-trace.service
    systemctl daemon-reload
    systemctl enable hypr-signal-trace.service
    systemctl restart hypr-signal-trace.service   # pick up a changed probe
    sleep 3
    systemctl is-active --quiet hypr-signal-trace.service \
        && ok "tracing signals to Hyprland (journalctl -u hypr-signal-trace)" \
        || die "tracer failed: journalctl -u hypr-signal-trace -n 20"
}

cmd_crash_trace_off() {
    systemctl disable --now hypr-signal-trace.service 2>/dev/null || true
    rm -f /etc/systemd/system/hypr-signal-trace.service /etc/hypr-signal-trace.bt
    systemctl daemon-reload
    ok "Hyprland signal tracing removed"
}

cmd_vm() {
    require_pkgs libvirt qemu-desktop
    install_file "$SYS/sysctl/30-ipforward.conf" /etc/sysctl.d/30-ipforward.conf
    sysctl -q --system
    # Start on first use: the sockets launch libvirtd, which exits again after
    # 120s idle with no running VMs. Disabling the service also disables the
    # sockets listed in its Also=, so enable them after.
    systemctl disable libvirtd.service >/dev/null 2>&1 || true
    enable_units libvirtd.socket libvirtd-ro.socket libvirtd-admin.socket virtlogd.socket virtlockd.socket
    usermod -aG libvirt "$TARGET_USER"
    ok "$TARGET_USER added to libvirt (log out/in to apply)"
}

# BlueZ powers every adapter on when it appears (AutoEnable defaults to true).
# Off at boot; turn it on from the bar when needed.
cmd_bluetooth() {
    local conf=/etc/bluetooth/main.conf
    [[ -f "$conf" ]] || die "$conf missing (is bluez installed?)"
    if grep -qE '^AutoEnable=false' "$conf"; then
        ok "Bluetooth AutoEnable already off"
        return
    fi
    cp -a "$conf" "$conf.bak-$STAMP"
    if grep -qE '^#?AutoEnable=' "$conf"; then
        sed -i -E 's/^#?AutoEnable=.*/AutoEnable=false/' "$conf"
    else
        sed -i '/^\[Policy\]/a AutoEnable=false' "$conf"
    fi
    grep -qE '^AutoEnable=false' "$conf" || die "could not set AutoEnable=false"
    ok "Bluetooth no longer powers on at boot (applies after restart of bluetooth.service)"
}

# greetd's PAM file lacks gnome-keyring: without it the login keyring stays
# locked after logging in (SDDM had these lines).
ensure_keyring_pam() {
    local pam=/etc/pam.d/greetd
    [[ -f "$pam" ]] || die "$pam missing (is greetd installed?)"
    grep -q pam_gnome_keyring "$pam" && { ok "keyring already in $pam"; return; }
    cp -a "$pam" "$pam.bak-$STAMP"
    sed -i '/^auth[[:space:]]\+include/a -auth       optional     pam_gnome_keyring.so' "$pam"
    sed -i '/^session[[:space:]]\+include/a -session    optional     pam_gnome_keyring.so auto_start' "$pam"
    grep -q pam_gnome_keyring "$pam" || die "could not add keyring lines to $pam"
    ok "added gnome-keyring unlock to $pam"
}

switch_dm_to_greetd() {
    local dm
    for dm in sddm gdm lightdm ly; do
        systemctl disable "$dm.service" >/dev/null 2>&1 || true
    done
    systemctl enable greetd.service
    ok "greetd enabled for next boot"
}

cmd_greeter_config() {
    local tmp
    tmp="$(mktemp)"
    sed "s/@USER@/$TARGET_USER/" "$SYS/noctalia-greeter/greeter.toml" > "$tmp"
    install_file "$tmp" /var/lib/noctalia-greeter/greeter.toml
    rm -f "$tmp"
}

cmd_greeter() {
    require_pkgs greetd noctalia-greeter greetd-tuigreet accountsservice
    [[ -x /usr/bin/noctalia-greeter-session ]] || die "/usr/bin/noctalia-greeter-session not found"

    install_file "$SYS/greetd/config.toml" /etc/greetd/config.toml
    ensure_keyring_pam

    cmd_greeter_config

    systemctl enable accounts-daemon.service
    switch_dm_to_greetd
    echo
    info "Reboot to see the new login screen."
    info "Then in Noctalia: Settings → Security → Noctalia Greeter → Sync Now (and Auto-Sync)."
}

# Noctalia syncs its look to the greeter via pkexec on every palette change;
# allow that one polkit action without a password prompt.
cmd_greeter_sync() {
    install_file "$SYS/polkit/50-noctalia-greeter-sync.rules" /etc/polkit-1/rules.d/50-noctalia-greeter-sync.rules
    chmod 644 /etc/polkit-1/rules.d/50-noctalia-greeter-sync.rules
    # polkitd watches rules.d and reloads on its own; restarting is harmless.
    systemctl try-restart polkit.service
    ok "greeter sync no longer asks for a password (action org.noctalia.greeter.sync-appearance)"
}

# Thorium builds its Material You theme from the wallpaper seed color that a
# Noctalia template writes; a root path unit turns it into a policy.
cmd_thorium_theme() {
    install_file "$SYS/thorium-theme/thorium-theme-sync" /usr/local/lib/thorium-theme-sync 755
    install_file "$SYS/thorium-theme/thorium-theme@.service" /etc/systemd/system/thorium-theme@.service
    install_file "$SYS/thorium-theme/thorium-theme@.path" /etc/systemd/system/thorium-theme@.path
    systemctl daemon-reload
    systemctl enable --now "thorium-theme@$TARGET_USER.path"
    systemctl start "thorium-theme@$TARGET_USER.service" || true
    ok "Thorium theme follows the wallpaper (policy: /etc/chromium/policies/managed/noctalia-theme.json)"
}

# Incoming firewall in its own nftables table (never flushes Docker's rules)
# and LLMNR off in systemd-resolved.
cmd_firewall() {
    require_pkgs nftables
    nft -c -f "$SYS/firewall/host-firewall.nft" || die "firewall rules failed the syntax check; nothing changed"
    install_file "$SYS/firewall/host-firewall.nft" /etc/nftables.d/host-firewall.nft
    install_file "$SYS/firewall/host-firewall.service" /etc/systemd/system/host-firewall.service
    install_file "$SYS/resolved/no-llmnr.conf" /etc/systemd/resolved.conf.d/no-llmnr.conf
    systemctl daemon-reload
    systemctl enable host-firewall.service
    systemctl restart host-firewall.service
    systemctl restart systemd-resolved.service
    ok "firewall active: $(nft list chain inet host_fw input | grep -c accept) allow rules, default drop"
    ok "LLMNR: $(grep -m1 -o '[+-]LLMNR' < <(resolvectl status))"
}

# Second boot entry for the LTS kernel, cloned from the main linux entry so it
# keeps this machine's root= and kernel options (systemd-boot, manual entries).
cmd_fallback_kernel() {
    require_pkgs linux-lts
    local entries=/boot/loader/entries main lts=/boot/loader/entries/arch-linux-lts.conf
    main="$(grep -l '^linux[[:space:]]\+/vmlinuz-linux$' "$entries"/*.conf 2>/dev/null | grep -v linux-lts | head -n1 || true)"
    [[ -n "$main" ]] || die "no systemd-boot entry for /vmlinuz-linux found in $entries"
    [[ -f /boot/vmlinuz-linux-lts && -f /boot/initramfs-linux-lts.img ]] \
        || die "linux-lts images missing in /boot (did the pacman install finish?)"
    local tmp
    tmp="$(mktemp)"
    sed -e 's#^title .*#title   Arch Linux (linux-lts, fallback)#' \
        -e 's#/vmlinuz-linux$#/vmlinuz-linux-lts#' \
        -e 's#/initramfs-linux\.img$#/initramfs-linux-lts.img#' \
        -e '/^# Created/d' "$main" > "$tmp"
    sed -i '1i # Fallback kernel — scripts/setup-system.sh fallback-kernel (cloned from '"$(basename "$main")"')' "$tmp"
    install_file "$tmp" "$lts"
    rm -f "$tmp"
    ok "boot menu: '$(sed -n 's/^title[[:space:]]*//p' "$main")' (default) + 'Arch Linux (linux-lts, fallback)'"
    bootctl list --no-pager 2>/dev/null | grep -E 'title:' || true
}

cmd_coredump_limit() {
    install_file "$SYS/coredump/50-size-limit.conf" /etc/systemd/coredump.conf.d/50-size-limit.conf
    systemctl daemon-reload
    ok "core dumps of processes > 1 GiB are skipped (systemd-coredump reads its config per crash)"
}

# Daily SMART check of the NVMe SSD; summary in /var/lib/ssd-health (readable
# by ~/.local/bin/ssd-health), desktop notification when the drive reports a problem.
cmd_ssd_health() {
    require_pkgs smartmontools jq libnotify
    install_file "$SYS/ssd-health/ssd-health" /usr/local/lib/ssd-health 755
    install_file "$SYS/ssd-health/ssd-health.service" /etc/systemd/system/ssd-health.service
    install_file "$SYS/ssd-health/ssd-health.timer" /etc/systemd/system/ssd-health.timer
    systemctl daemon-reload
    systemctl enable --now ssd-health.timer
    systemctl start ssd-health.service
    ok "SSD health: $(cat /var/lib/ssd-health/*.json 2>/dev/null | jq -r '"\(.model): wear \(.percentage_used) %, " + (if .issues == "" then "no problems" else .issues end)')"
}

cmd_greeter_fallback() {
    require_pkgs greetd greetd-tuigreet
    local tmp
    tmp="$(mktemp)"
    cat > "$tmp" <<'EOF'
# /etc/greetd/config.toml — fallback (scripts/setup-system.sh greeter-fallback)
[terminal]
vt = 1

[default_session]
command = "tuigreet --time --remember --remember-session --asterisks --sessions /usr/share/wayland-sessions"
user = "greeter"
EOF
    install_file "$tmp" /etc/greetd/config.toml
    rm -f "$tmp"
    switch_dm_to_greetd
    info "Reboot (or: systemctl restart greetd from a TTY) for the text login."
}

[[ $# -gt 0 ]] || { sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
for cmd in "$@"; do
    case "$cmd" in
        services)         cmd_services ;;
        network)          cmd_network ;;
        logind)           cmd_logind ;;
        docker)           cmd_docker ;;
        vm)               cmd_vm ;;
        memory)           cmd_memory ;;
        monitor-control)  cmd_monitor_control ;;
        crash-trace)      cmd_crash_trace ;;
        crash-trace-off)  cmd_crash_trace_off ;;
        bluetooth)        cmd_bluetooth ;;
        charge-limit)     cmd_charge_limit ;;
        battery-cleanup)  cmd_battery_cleanup ;;
        greeter)          cmd_greeter ;;
        greeter-config)   cmd_greeter_config ;;
        greeter-sync)     cmd_greeter_sync ;;
        thorium-theme)    cmd_thorium_theme ;;
        firewall)         cmd_firewall ;;
        fallback-kernel)  cmd_fallback_kernel ;;
        docker-priority)  cmd_docker_priority ;;
        coredump-limit)   cmd_coredump_limit ;;
        ssd-health)       cmd_ssd_health ;;
        greeter-fallback) cmd_greeter_fallback ;;
        *) die "unknown command: $cmd" ;;
    esac
done
