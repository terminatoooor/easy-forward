#!/bin/bash
#
# port-forward.sh - Manage port forwarding with iptables (DNAT + MASQUERADE)
#
# Run with no arguments to open the interactive menu:
#   sudo ./port-forward.sh
#
# Non-interactive / scriptable CLI mode is also supported:
#   sudo ./port-forward.sh add <destination_ip> <ports> [tcp|udp|both]
#   sudo ./port-forward.sh del <number>
#   sudo ./port-forward.sh list
#   sudo ./port-forward.sh reapply
#   sudo ./port-forward.sh status
#
# Port formats:
#   single:      443
#   list:        443,8443,4029
#   range:       100-200
#   mixed:       100-200,443,2096

set -uo pipefail

# ---------- Config ----------
DB_DIR="/etc/port-forward"
DB_FILE="${DB_DIR}/forwards.db"     # each line: IP|PORTS_RAW|PROTO
SAVE_DIR="/etc/iptables"
SAVE_FILE="${SAVE_DIR}/rules.v4"
SERVICE_NAME="port-forward-restore.service"
SERVICE_PATH="/etc/systemd/system/${SERVICE_NAME}"
CRON_FILE="/etc/cron.d/port-forward-reapply"
SCRIPT_PATH="$(readlink -f "$0" 2>/dev/null || realpath "$0" 2>/dev/null || echo "$0")"

# ---------- Helpers ----------

err() { echo "Error: $*" >&2; }
die() { echo "Error: $*" >&2; exit 1; }

need_root() {
    [ "$(id -u)" -eq 0 ] || die "This script must be run as root/sudo."
}

# ---------- Prerequisite bootstrap ----------
# Installs and enables everything needed so rules survive a reboot, without
# any interactive prompts. Safe to run every time the script starts -
# already-installed / already-enabled things are skipped quickly.

PKG_MANAGER=""

detect_pkg_manager() {
    if command -v apt-get >/dev/null 2>&1; then
        PKG_MANAGER="apt"
    elif command -v dnf >/dev/null 2>&1; then
        PKG_MANAGER="dnf"
    elif command -v yum >/dev/null 2>&1; then
        PKG_MANAGER="yum"
    else
        PKG_MANAGER=""
    fi
}

apt_install() {
    export DEBIAN_FRONTEND=noninteractive
    # pre-answer iptables-persistent's "save current rules?" prompts so
    # apt never blocks waiting for input
    if command -v debconf-set-selections >/dev/null 2>&1; then
        printf 'iptables-persistent iptables-persistent/autosave_v4 boolean true\n' | debconf-set-selections
        printf 'iptables-persistent iptables-persistent/autosave_v6 boolean true\n' | debconf-set-selections
    fi
    apt-get update -qq >/dev/null 2>&1 || true
    apt-get install -y -qq "$@" >/dev/null 2>&1
}

ensure_prerequisites() {
    detect_pkg_manager

    # --- iptables itself ---
    if ! command -v iptables >/dev/null 2>&1; then
        echo "iptables not found, installing..."
        case "$PKG_MANAGER" in
            apt) apt_install iptables ;;
            dnf) dnf install -y -q iptables >/dev/null 2>&1 ;;
            yum) yum install -y -q iptables >/dev/null 2>&1 ;;
            *)   echo "Warning: no supported package manager found (apt/dnf/yum). Install iptables manually." ;;
        esac
    fi

    # --- persistence helper (netfilter-persistent / iptables-services) ---
    if ! command -v netfilter-persistent >/dev/null 2>&1 && ! systemctl list-unit-files 2>/dev/null | grep -q "^iptables.service"; then
        echo "Installing rule-persistence package..."
        case "$PKG_MANAGER" in
            apt) apt_install iptables-persistent netfilter-persistent ;;
            dnf) dnf install -y -q iptables-services >/dev/null 2>&1 ;;
            yum) yum install -y -q iptables-services >/dev/null 2>&1 ;;
            *)   echo "Warning: could not install a persistence package automatically." ;;
        esac
    fi

    # --- make sure the persistence service is enabled at boot ---
    if command -v systemctl >/dev/null 2>&1; then
        systemctl enable netfilter-persistent >/dev/null 2>&1 || true
        systemctl enable iptables >/dev/null 2>&1 || true
    fi

    # --- required kernel/base tools ---
    if ! command -v sysctl >/dev/null 2>&1; then
        case "$PKG_MANAGER" in
            apt) apt_install procps ;;
            dnf) dnf install -y -q procps-ng >/dev/null 2>&1 ;;
            yum) yum install -y -q procps-ng >/dev/null 2>&1 ;;
        esac
    fi

    mkdir -p "$SAVE_DIR" "$DB_DIR"
    # make sure a save file exists so our restore service's
    # ConditionPathExists is satisfied even before the first add/save
    [ -f "$SAVE_FILE" ] || iptables-save > "$SAVE_FILE" 2>/dev/null || touch "$SAVE_FILE"

    # make sure ip_forward survives reboot too (belt and suspenders,
    # also re-applied every time a forward is added)
    enable_ip_forward

    # our own restore service must always be installed+enabled, not only
    # after the first add/save - this is what was showing "not-installed"
    install_restore_service
}

check_ip() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || { err "Invalid IP address: $ip"; return 1; }
    return 0
}

init_db() {
    mkdir -p "$DB_DIR"
    [ -f "$DB_FILE" ] || touch "$DB_FILE"
}

enable_ip_forward() {
    if [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" != "1" ]; then
        sysctl -w net.ipv4.ip_forward=1 >/dev/null
        if grep -q "^net.ipv4.ip_forward" /etc/sysctl.conf 2>/dev/null; then
            sed -i 's/^net.ipv4.ip_forward.*/net.ipv4.ip_forward=1/' /etc/sysctl.conf
        else
            echo "net.ipv4.ip_forward=1" >> /etc/sysctl.conf
        fi
    fi
}

# Convert a port string (100-200,443,2096) into an array of "start:end" or "port"
parse_ports() {
    local raw="$1"
    local IFS=','
    local parts=($raw)
    local out=()
    local p
    for p in "${parts[@]}"; do
        p="$(echo "$p" | xargs)"
        if [[ "$p" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            local start="${BASH_REMATCH[1]}"
            local end="${BASH_REMATCH[2]}"
            if ! { [ "$start" -ge 1 ] && [ "$end" -le 65535 ] && [ "$start" -le "$end" ]; }; then
                err "Invalid port range: $p"; return 1
            fi
            out+=("${start}:${end}")
        elif [[ "$p" =~ ^[0-9]+$ ]]; then
            if ! { [ "$p" -ge 1 ] && [ "$p" -le 65535 ]; }; then
                err "Invalid port: $p"; return 1
            fi
            out+=("$p")
        else
            err "Invalid port format: $p"; return 1
        fi
    done
    echo "${out[@]}"
}

protocols_from_choice() {
    # input: 1=tcp 2=udp 3=both  or directly tcp/udp/both
    case "$1" in
        1|tcp)  echo "tcp" ;;
        2|udp)  echo "udp" ;;
        3|both) echo "tcp udp" ;;
        *)      return 1 ;;
    esac
}

proto_label() {
    case "$1" in
        1|tcp)  echo "tcp" ;;
        2|udp)  echo "udp" ;;
        3|both) echo "tcp+udp" ;;
        *)      echo "$1" ;;
    esac
}

# ---------- Backend detection (nft vs legacy) ----------

detect_iptables_backend() {
    if command -v iptables >/dev/null 2>&1; then
        if iptables --version 2>&1 | grep -qi "nf_tables"; then
            echo "nft"
        else
            echo "legacy"
        fi
    else
        echo "missing"
    fi
}

resolve_bin() {
    # returns absolute path of a binary, falling back to common locations
    local name="$1"
    command -v "$name" 2>/dev/null && return 0
    for p in "/usr/sbin/$name" "/sbin/$name"; do
        [ -x "$p" ] && { echo "$p"; return 0; }
    done
    return 1
}

# ---------- Persistence ----------

install_restore_service() {
    local restore_bin
    restore_bin="$(resolve_bin iptables-restore)" || restore_bin="/usr/sbin/iptables-restore"

    mkdir -p "$SAVE_DIR"
    cat > "$SERVICE_PATH" <<EOF
[Unit]
Description=Restore port-forward iptables rules
DefaultDependencies=no
After=network-pre.target local-fs.target
After=ufw.service netfilter-persistent.service
Before=network-online.target
Wants=network-pre.target
ConditionPathExists=${SAVE_FILE}

[Service]
Type=oneshot
ExecStart=${restore_bin} ${SAVE_FILE}
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

    if command -v systemctl >/dev/null 2>&1; then
        systemctl daemon-reload >/dev/null 2>&1 || true
        systemctl enable "$SERVICE_NAME" >/dev/null 2>&1 || true
    fi
}

save_rules() {
    mkdir -p "$SAVE_DIR"
    local save_bin
    save_bin="$(resolve_bin iptables-save)" || { err "iptables-save not found"; return 1; }
    "$save_bin" > "$SAVE_FILE"

    if command -v netfilter-persistent >/dev/null 2>&1; then
        netfilter-persistent save >/dev/null 2>&1 || true
    fi

    install_restore_service
}

ensure_cron_installed() {
    if command -v crontab >/dev/null 2>&1 || [ -d /etc/cron.d ]; then
        return 0
    fi
    echo "cron not found, installing..."
    case "$PKG_MANAGER" in
        apt) apt_install cron ;;
        dnf) dnf install -y -q cronie >/dev/null 2>&1 ;;
        yum) yum install -y -q cronie >/dev/null 2>&1 ;;
        *)   err "No supported package manager found to install cron." ; return 1 ;;
    esac
    if command -v systemctl >/dev/null 2>&1; then
        systemctl enable --now cron 2>/dev/null || systemctl enable --now crond 2>/dev/null || true
    fi
}

setup_cron_reapply() {
    echo
    echo "--- Setting up @reboot auto-reapply (cron) ---"
    ensure_cron_installed

    cat > "$CRON_FILE" <<EOF
# Auto-generated by port-forward.sh - reapplies saved port forwards after boot
@reboot root ${SCRIPT_PATH} reapply >> /var/log/port-forward-reapply.log 2>&1
EOF
    chmod 644 "$CRON_FILE"

    if command -v systemctl >/dev/null 2>&1; then
        systemctl restart cron 2>/dev/null || systemctl restart crond 2>/dev/null || true
    fi

    echo "Cron job installed: $CRON_FILE"
    echo "It will run: ${SCRIPT_PATH} reapply"
    echo "right after every boot, logging to /var/log/port-forward-reapply.log"
}

apply_one_rule() {
    local action="$1" dst_ip="$2" port="$3" proto="$4"
    local a
    [ "$action" = "add" ] && a="-A" || a="-D"

    iptables -t nat $a PREROUTING -p "$proto" --dport "$port" \
        -j DNAT --to-destination "${dst_ip}" 2>/dev/null

    iptables $a FORWARD -p "$proto" -d "$dst_ip" --dport "$port" \
        -j ACCEPT 2>/dev/null

    iptables -t nat $a POSTROUTING -p "$proto" -d "$dst_ip" --dport "$port" \
        -j MASQUERADE 2>/dev/null
}

# Apply/remove one full forward "group" (multiple ports/protocols)
# quiet_del=1 -> attempt delete first without caring if it fails (used by reapply, to avoid dup rules)
apply_forward_group() {
    local action="$1" dst_ip="$2" ports_raw="$3" proto_arg="$4" quiet_del="${5:-0}"

    local protocols
    protocols=$(protocols_from_choice "$proto_arg") || { err "Invalid protocol"; return 1; }
    local ports
    ports=($(parse_ports "$ports_raw")) || return 1

    [ "$action" = "add" ] && enable_ip_forward

    local proto port
    for proto in $protocols; do
        for port in "${ports[@]}"; do
            if [ "$quiet_del" = "1" ]; then
                apply_one_rule "del" "$dst_ip" "$port" "$proto" 2>/dev/null
            fi
            apply_one_rule "$action" "$dst_ip" "$port" "$proto"
        done
    done
    return 0
}

# ---------- Database operations ----------

db_add() {
    local ip="$1" ports="$2" proto="$3"
    echo "${ip}|${ports}|${proto}" >> "$DB_FILE"
}

db_list() {
    local i=0
    local found=0
    while IFS='|' read -r ip ports proto; do
        [ -z "$ip" ] && continue
        i=$((i+1))
        found=1
        printf "%d) %-16s -> %-30s [%s]\n" "$i" "$ip" "$ports" "$(proto_label "$proto")"
    done < "$DB_FILE"
    [ "$found" -eq 0 ] && echo "No forwards configured yet."
    return 0
}

db_get_line() {
    local num="$1"
    sed -n "${num}p" "$DB_FILE"
}

db_delete_line() {
    local num="$1"
    sed -i "${num}d" "$DB_FILE"
}

db_count() {
    grep -c . "$DB_FILE" 2>/dev/null || echo 0
}

# Reapply every entry in the DB straight into the live iptables tables,
# then re-save + re-install the restore service. Fixes the "rules gone
# after reboot" situation without needing to delete/re-add manually.
reapply_all() {
    echo
    echo "--- Reapplying all forwards from database ---"
    if [ "$(db_count)" -eq 0 ]; then
        echo "Nothing to reapply, database is empty."
        return
    fi

    enable_ip_forward

    local ip ports proto
    while IFS='|' read -r ip ports proto; do
        [ -z "$ip" ] && continue
        echo "  reapplying $ip -> $ports [$(proto_label "$proto")]"
        apply_forward_group add "$ip" "$ports" "$proto" 1
    done < "$DB_FILE"

    save_rules
    echo
    echo "Done. All rules reapplied and re-saved."
}

show_status() {
    echo
    echo "--- Diagnostics ---"
    echo "ip_forward:        $(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo unknown)"
    echo "iptables backend:  $(detect_iptables_backend)"

    if command -v systemctl >/dev/null 2>&1; then
        local enabled active
        enabled=$(systemctl is-enabled "$SERVICE_NAME" 2>/dev/null || echo "not-installed")
        active=$(systemctl is-active "$SERVICE_NAME" 2>/dev/null || echo "inactive")
        echo "restore service:   $SERVICE_NAME (enabled=$enabled, active=$active)"
    else
        echo "restore service:   systemd not detected"
    fi

    if command -v ufw >/dev/null 2>&1; then
        echo "ufw:                installed ($(ufw status 2>/dev/null | head -1))"
        echo "  note: if ufw is active, it can interfere with NAT rules on boot."
        echo "  make sure ufw allows forwarded traffic and doesn't run after this service resets rules."
    else
        echo "ufw:                not installed"
    fi

    echo "save file:          $SAVE_FILE $( [ -f "$SAVE_FILE" ] && echo '(exists)' || echo '(missing)' )"
    echo "db entries:          $(db_count)"
    echo "package manager:     ${PKG_MANAGER:-unknown}"
    if command -v netfilter-persistent >/dev/null 2>&1; then
        echo "netfilter-persistent: installed"
    else
        echo "netfilter-persistent: not found"
    fi
    echo
    echo "If rules keep disappearing after reboot on Ubuntu 22.04, the most common causes are:"
    echo "  1) iptables-persistent/netfilter-persistent not installed:"
    echo "       sudo apt install iptables-persistent"
    echo "  2) ufw or netplan resetting the tables after this service runs."
    echo "  3) mixed iptables-legacy/iptables-nft binaries (check 'iptables backend' above"
    echo "     matches what 'iptables-save' was generated with)."
    echo "Use menu option 4 (Reapply) right after boot to confirm rules come back correctly,"
    echo "or use menu option 6 (Setup auto-reapply on boot) to install a @reboot cron job"
    echo "automatically - no manual steps needed."
    if [ -f "$CRON_FILE" ]; then
        echo "cron @reboot job:   already installed ($CRON_FILE)"
    else
        echo "cron @reboot job:   not installed yet"
    fi
}

# ---------- Interactive menu ----------

interactive_add() {
    echo
    echo "--- Add new forward ---"
    local ip ports proto_choice

    while true; do
        read -rp "Destination IP: " ip
        check_ip "$ip" && break
        echo "Please try again."
    done

    while true; do
        read -rp "Ports (e.g. 443 or 443,8443 or 100-200 or 100-200,443): " ports
        if parse_ports "$ports" >/dev/null 2>&1; then
            break
        fi
        echo "Invalid port format, please try again."
    done

    while true; do
        echo "Select protocol:"
        echo "  1) tcp"
        echo "  2) udp"
        echo "  3) both (tcp+udp)"
        read -rp "Choice [1-3]: " proto_choice
        if protocols_from_choice "$proto_choice" >/dev/null 2>&1; then
            break
        fi
        echo "Invalid choice."
    done

    if apply_forward_group add "$ip" "$ports" "$proto_choice"; then
        db_add "$ip" "$ports" "$proto_choice"
        save_rules
        echo
        echo "Forward added successfully: $ip -> $ports [$(proto_label "$proto_choice")]"
    else
        echo
        echo "Failed to apply rules."
    fi
}

interactive_del() {
    echo
    echo "--- Delete forward ---"
    if [ "$(db_count)" -eq 0 ]; then
        echo "No forwards to delete."
        return
    fi
    db_list
    echo
    read -rp "Number to delete (or 0 to cancel): " num

    [ "$num" = "0" ] && { echo "Cancelled."; return; }

    if ! [[ "$num" =~ ^[0-9]+$ ]]; then
        echo "Invalid input."
        return
    fi

    local line
    line="$(db_get_line "$num")"
    if [ -z "$line" ]; then
        echo "Invalid number."
        return
    fi

    local ip ports proto
    IFS='|' read -r ip ports proto <<< "$line"

    if apply_forward_group del "$ip" "$ports" "$proto"; then
        db_delete_line "$num"
        save_rules
        echo
        echo "Forward removed: $ip -> $ports [$(proto_label "$proto")]"
    else
        echo
        echo "Failed to remove rules."
    fi
}

interactive_list() {
    echo
    echo "--- Existing forwards ---"
    db_list
}

interactive_reapply() {
    reapply_all
}

interactive_status() {
    show_status
}

interactive_cron() {
    setup_cron_reapply
}

show_menu() {
    echo
    echo "============================="
    echo "   Port Forward Manager"
    echo "============================="
    echo "1) Add forward"
    echo "2) Delete forward"
    echo "3) List existing forwards"
    echo "4) Reapply all forwards (fix after reboot)"
    echo "5) Show status / diagnostics"
    echo "6) Setup auto-reapply on boot (cron)"
    echo "0) Exit"
    echo "-----------------------------"
}

run_menu() {
    while true; do
        show_menu
        read -rp "Your choice: " choice
        case "$choice" in
            1) interactive_add ;;
            2) interactive_del ;;
            3) interactive_list ;;
            4) interactive_reapply ;;
            5) interactive_status ;;
            6) interactive_cron ;;
            0) echo "Exiting..."; exit 0 ;;
            *) echo "Invalid option." ;;
        esac
    done
}

# ---------- CLI (non-interactive) mode ----------

cli_usage() {
    cat <<EOF
Usage:
  $0                                  (open interactive menu)
  $0 add <destination_ip> <ports> [tcp|udp|both]
  $0 del <number>
  $0 list
  $0 reapply
  $0 status
  $0 setup-cron

Example:
  $0 add 10.0.0.5 100-200,443,2096 both
  $0 del 2
  $0 reapply
  $0 setup-cron
EOF
    exit 1
}

cli_main() {
    case "$1" in
        add)
            [ $# -ge 3 ] || cli_usage
            local ip="$2" ports="$3" proto="${4:-tcp}"
            check_ip "$ip" || exit 1
            parse_ports "$ports" >/dev/null || exit 1
            protocols_from_choice "$proto" >/dev/null 2>&1 || die "Invalid protocol: $proto"
            if apply_forward_group add "$ip" "$ports" "$proto"; then
                db_add "$ip" "$ports" "$proto"
                save_rules
                echo "Added."
            fi
            ;;
        del)
            [ $# -ge 2 ] || cli_usage
            local num="$2"
            local line
            line="$(db_get_line "$num")"
            [ -z "$line" ] && die "Invalid number."
            local ip ports proto
            IFS='|' read -r ip ports proto <<< "$line"
            if apply_forward_group del "$ip" "$ports" "$proto"; then
                db_delete_line "$num"
                save_rules
                echo "Deleted."
            fi
            ;;
        list)
            db_list
            ;;
        reapply)
            reapply_all
            ;;
        status)
            show_status
            ;;
        setup-cron)
            setup_cron_reapply
            ;;
        *)
            cli_usage
            ;;
    esac
}

# ---------- main ----------
need_root
ensure_prerequisites
init_db

if [ $# -eq 0 ]; then
    run_menu
else
    cli_main "$@"
fi
