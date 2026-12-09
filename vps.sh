#!/bin/bash
###############################################################################
#  vps.sh — VPS end of the MPTCP bonding tunnel (shadowsocks-rust server)
#
#  Run on:  the VPS (Ubuntu 22.04+ / Debian 12+, kernel 5.6+, 6.2+ recommended)
#  Usage:   sudo bash vps.sh          asks a few questions (Enter = [default])
#           sudo bash vps.sh --yes    re-run with the saved answers
#
#  Installs ssserver (TCP, bonded over MPTCP) and the all-protocol WireGuard
#  tunnels (UDP, ping, everything else), applies kernel + NIC tuning and makes
#  all of it survive reboots. Safe to re-run: the password is kept unless you
#  ask for a new one (a new one means re-running router.sh too).
#
#  What it leaves on the machine:
#    /usr/local/sbin/mptcp-vps       copy of this script; `mptcp-vps apply`
#                                    re-applies tunnels, NAT and tuning
#    /etc/mptcp/vps.conf             your answers
#    /etc/shadowsocks-rust/config.json
#    /etc/sysctl.d/90-mptcp.conf     kernel tuning
#    ssserver-mptcp.service          the TCP tunnel server
#    mptcp-tune.service              re-applies tunnels/NAT/tuning at boot
###############################################################################

set -euo pipefail

CONF=/etc/mptcp/vps.conf
SS_CONF=/etc/shadowsocks-rust/config.json
SYSCTL_CONF=/etc/sysctl.d/90-mptcp.conf
SELF_DST=/usr/local/sbin/mptcp-vps
SS_FALLBACK_VERSION=1.25.0
SS_METHODS=(2022-blake3-aes-128-gcm 2022-blake3-aes-256-gcm 2022-blake3-chacha20-poly1305)
# All-protocol tunnels: one WireGuard interface per possible line (MPTCP's max
# is 8), tunnel i = wgm<i> on UDP port base+i, addresses WG_NET.(4i+1|4i+2)/30.
# Must match router.sh.
WG_TUNNELS=8
WG_NET=172.31.250

# Saved settings (filled from $CONF when it exists)
VPS_INTERFACE="" SS_PORT="" SS_METHOD="" MPTCP_SUBFLOW_LIMIT=""
WG_ENABLE="" WG_PORT_BASE=""
SS_PASSWORD=""
ASSUME_YES=0

###############################################################################
# Output + prompts
###############################################################################
if [[ -t 1 ]]; then
    RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
    CYAN='\033[0;36m'; BOLD='\033[1m'; DIM='\033[2m'; NC='\033[0m'
else
    RED='' GREEN='' YELLOW='' CYAN='' BOLD='' DIM='' NC=''
fi
log()    { echo -e "${GREEN}[✓]${NC} $*"; }
warn()   { echo -e "${YELLOW}[!]${NC} $*"; }
err()    { echo -e "${RED}[✗]${NC} $*" >&2; }
banner() { echo -e "\n${CYAN}${BOLD}═══ $* ═══${NC}\n"; }
hint()   { (( ASSUME_YES )) || echo -e "${DIM}$*${NC}" >/dev/tty; }
trim()   { local s=$1; s=${s#"${s%%[![:space:]]*}"}; echo "${s%"${s##*[![:space:]]}"}"; }

# ask VAR "question" "default" [validator] [label shown instead of the default]
ask() {
    local __var=$1 __q=$2 __def=${3-} __check=${4-} __shown=${5-${3-}} __val
    if (( ASSUME_YES )); then
        [[ -n $__def ]] || { err "No saved value for \"$__q\" — run once without --yes"; exit 1; }
        printf -v "$__var" '%s' "$__def"; return 0
    fi
    while :; do
        printf '%b' "${BOLD}?${NC} ${__q}${__shown:+ ${DIM}[${__shown}]${NC}}: " >/dev/tty
        IFS= read -r __val </dev/tty || { echo; err "No input"; exit 1; }
        __val=$(trim "$__val"); __val=${__val:-$__def}
        [[ -n $__val ]] || { warn "A value is required."; continue; }
        if [[ -n $__check ]] && ! "$__check" "$__val"; then continue; fi
        printf -v "$__var" '%s' "$__val"; return 0
    done
}

# ask_yn VAR "question" default(1|0)
ask_yn() {
    local __var=$1 __q=$2 __def=$3 __val __hint="y/N"
    (( __def )) && __hint="Y/n"
    if (( ASSUME_YES )); then printf -v "$__var" '%s' "$__def"; return 0; fi
    while :; do
        printf '%b' "${BOLD}?${NC} ${__q} ${DIM}[${__hint}]${NC}: " >/dev/tty
        IFS= read -r __val </dev/tty || { echo; err "No input"; exit 1; }
        case $(trim "${__val,,}") in
            '')     printf -v "$__var" '%s' "$__def"; return 0 ;;
            y|yes)  printf -v "$__var" 1; return 0 ;;
            n|no)   printf -v "$__var" 0; return 0 ;;
            *)      warn "Answer y or n." ;;
        esac
    done
}

is_port()   { [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )) && return 0; warn "Not a port number: $1"; return 1; }
is_iface()  { [[ -n $1 && -e /sys/class/net/$1 ]] && return 0; warn "No such network interface: $1 (list them with: ip -brief link)"; return 1; }
is_method() { local m; for m in "${SS_METHODS[@]}"; do [[ $1 == "$m" ]] && return 0; done; warn "Pick one of: ${SS_METHODS[*]}"; return 1; }
is_limit()  { [[ $1 =~ ^[1-8]$ ]] && return 0; warn "Pick a number from 1 to 8 (kernel maximum is 8)"; return 1; }
is_wg_base() { is_port "$1" && (( 10#$1 + 7 <= 65535 )) && return 0; warn "Needs 8 free ports in a row below 65536"; return 1; }

###############################################################################
# Small helpers
###############################################################################
need_root() { [[ $EUID -eq 0 ]] || { err "Run as root: sudo bash vps.sh"; exit 1; }; }

KVER=$(uname -r)
IFS=. read -r KMAJ KMIN _ <<<"$KVER"; KMIN=${KMIN%%[!0-9]*}
kernel_at_least() { (( KMAJ > $1 || (KMAJ == $1 && KMIN >= $2) )); }

NCPU=$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc)

default_iface() { ip -4 route show default 2>/dev/null | awk '{for (i = 1; i < NF; i++) if ($i == "dev") {print $(i + 1); exit}}'; }

load_conf() {
    [[ -r $CONF ]] || return 1
    # shellcheck source=/dev/null
    . "$CONF"
}

save_conf() {
    install -d -m 700 /etc/mptcp
    {
        echo "# Saved by vps.sh. Re-run 'sudo bash vps.sh --yes' after editing."
        printf 'VPS_INTERFACE=%q\nSS_PORT=%q\nSS_METHOD=%q\nMPTCP_SUBFLOW_LIMIT=%q\nWG_ENABLE=%q\nWG_PORT_BASE=%q\n' \
            "$VPS_INTERFACE" "$SS_PORT" "$SS_METHOD" "$MPTCP_SUBFLOW_LIMIT" "$WG_ENABLE" "$WG_PORT_BASE"
    } > "$CONF.tmp"
    chmod 600 "$CONF.tmp"; mv "$CONF.tmp" "$CONF"
}

install_pkgs() {
    local p missing=()
    for p in "$@"; do
        dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'ok installed' || missing+=("$p")
    done
    if (( ${#missing[@]} == 0 )); then log "Packages already installed"; return 0; fi
    log "Installing: ${missing[*]}"
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq
    apt-get install -y -qq "${missing[@]}" >/dev/null
}

# install_ssrust <binary that must work afterwards>
install_ssrust() {
    local want=$1 triple ver tmp url sum have p f
    case $(uname -m) in
        x86_64)        triple=x86_64-unknown-linux-gnu ;;
        aarch64|arm64) triple=aarch64-unknown-linux-gnu ;;
        *) err "Unsupported CPU architecture: $(uname -m)"; exit 1 ;;
    esac
    ver=$(curl -fsSL --max-time 15 https://api.github.com/repos/shadowsocks/shadowsocks-rust/releases/latest \
          | jq -r '.tag_name // empty' | sed 's/^v//') || true
    if [[ -z $ver ]]; then ver=$SS_FALLBACK_VERSION; warn "GitHub API unreachable, using v${ver}"; fi
    url="https://github.com/shadowsocks/shadowsocks-rust/releases/download/v${ver}/shadowsocks-v${ver}.${triple}.tar.xz"
    tmp=$(mktemp -d)
    log "Downloading shadowsocks-rust v${ver} (${triple})..."
    curl -fL --retry 3 --max-time 300 -o "$tmp/ss.tar.xz" "$url" || { err "Download failed: $url"; rm -rf "$tmp"; exit 1; }
    if curl -fsSL --retry 3 --max-time 30 -o "$tmp/ss.sha256" "${url}.sha256"; then
        sum=$(awk '{print $1; exit}' "$tmp/ss.sha256")
        have=$(sha256sum "$tmp/ss.tar.xz" | awk '{print $1}')
        if [[ $sum != "$have" ]]; then err "Checksum mismatch for $url — not installing"; rm -rf "$tmp"; exit 1; fi
        log "Checksum verified"
    else
        warn "No .sha256 published for v${ver}; installing without checksum verification"
    fi
    tar xJf "$tmp/ss.tar.xz" -C "$tmp" || { err "Archive is corrupt"; rm -rf "$tmp"; exit 1; }
    for f in ssserver sslocal; do
        p=$(find "$tmp" -name "$f" -type f | head -1)
        [[ -n $p ]] && install -m 755 "$p" "/usr/local/bin/$f"
    done
    rm -rf "$tmp"
    "/usr/local/bin/$want" --version &>/dev/null || { err "$want installed but won't run (wrong architecture?)"; exit 1; }
    log "Installed: $("/usr/local/bin/$want" --version 2>/dev/null)"
}

# sysfs cpumask for the given CPU numbers: comma-separated 32-bit hex words,
# so it stays valid above 32 CPUs (the old single printf broke there).
cpumask() {
    local words=$(( (NCPU + 31) / 32 )) i c out=""
    local -a w=()
    for (( i = 0; i < words; i++ )); do w[i]=0; done
    for c in "$@"; do (( w[c / 32] |= 1 << (c % 32) )); done
    for (( i = words - 1; i >= 0; i-- )); do
        out+=$(printf '%08x' "${w[i]}")
        if (( i > 0 )); then out+=,; fi
    done
    echo "$out"
}

# Per-NIC tuning. Everything here is forgotten on reboot, so it runs at boot.
tune_nic() {
    local dev=$1 drv qmax qcur want rmax tmax rcur tcur rset tset f i c nrx=0 ntx=0 all none rps
    local -a notes=() cpus=()
    [[ -e /sys/class/net/$dev ]] || { warn "$dev: not present, skipped"; return 0; }
    drv=$(ethtool -i "$dev" 2>/dev/null | awk '/^driver:/ {print $2}')

    # Use every hardware queue the NIC offers: RSS spreads load in hardware,
    # which is cheaper than software RPS
    read -r qmax qcur < <(ethtool -l "$dev" 2>/dev/null |
        awk '/^Combined:/ {v[++n] = $2 + 0} END {print v[1] + 0, v[2] + 0}')
    want=$(( qmax < NCPU ? qmax : NCPU ))
    if (( qcur > 0 && want > qcur )); then
        ethtool -L "$dev" combined "$want" 2>/dev/null && notes+=("queues ${qcur}→${want}")
    fi
    if [[ $drv == virtio_net ]] && (( qmax <= 1 && NCPU > 1 )); then
        warn "$dev: single-queue virtio NIC — if you control the hypervisor, set Multiqueue = vCPU count (Proxmox: VM → Hardware → Network Device → Advanced)"
    fi

    # Rings: grow toward 4096 but never past the driver maximum (ethtool -G
    # rejects the whole call if one value is too big)
    read -r rmax tmax rcur tcur < <(ethtool -g "$dev" 2>/dev/null |
        awk '/^RX:/ {r[++a] = $2 + 0} /^TX:/ {t[++b] = $2 + 0} END {print r[1] + 0, t[1] + 0, r[2] + 0, t[2] + 0}')
    rset=$(( rmax < 4096 ? rmax : 4096 )); (( rset < rcur )) && rset=$rcur
    tset=$(( tmax < 4096 ? tmax : 4096 )); (( tset < tcur )) && tset=$tcur
    if (( rcur > 0 && tcur > 0 && (rset > rcur || tset > tcur) )); then
        ethtool -G "$dev" rx "$rset" tx "$tset" 2>/dev/null && notes+=("rings ${rcur}/${tcur}→${rset}/${tset}")
    fi
    ethtool -C "$dev" adaptive-rx on 2>/dev/null
    for f in gro gso tso; do ethtool -K "$dev" "$f" on 2>/dev/null; done

    # RPS only when there are fewer RX queues than CPUs. With enough hardware
    # queues RPS just adds a cross-CPU hop per packet. RFS (flow → consuming
    # CPU) is kept either way.
    for f in /sys/class/net/"$dev"/queues/rx-*; do [[ -e $f ]] && nrx=$(( nrx + 1 )); done
    for f in /sys/class/net/"$dev"/queues/tx-*; do [[ -e $f ]] && ntx=$(( ntx + 1 )); done
    all=$(cpumask $(seq 0 $(( NCPU - 1 )))); none=$(cpumask)
    if (( nrx > 0 && nrx < NCPU )); then
        rps=$all; notes+=("RPS on (${nrx} rx queue(s), ${NCPU} CPUs)")
    else
        rps=$none; (( nrx > 0 )) && notes+=("RPS off (${nrx} hardware queues)")
    fi
    for (( i = 0; i < nrx; i++ )); do
        echo "$rps" > "/sys/class/net/$dev/queues/rx-$i/rps_cpus" 2>/dev/null
        echo $(( 32768 / nrx )) > "/sys/class/net/$dev/queues/rx-$i/rps_flow_cnt" 2>/dev/null
    done

    # XPS: every CPU gets a TX queue (queue i ← CPUs i, i+n, i+2n, ...).
    # The old 1:1 map left CPUs beyond the queue count unmapped.
    if (( ntx > 1 )); then
        for (( i = 0; i < ntx; i++ )); do
            cpus=()
            for (( c = i; c < NCPU; c += ntx )); do cpus+=("$c"); done
            cpumask "${cpus[@]}" > "/sys/class/net/$dev/queues/tx-$i/xps_cpus" 2>/dev/null
        done
        notes+=("XPS over ${ntx} tx queues")
    elif (( ntx == 1 )); then
        echo "$none" > "/sys/class/net/$dev/queues/tx-0/xps_cpus" 2>/dev/null
    fi
    log "$dev${drv:+ ($drv)}: $(IFS=';'; echo "${notes[*]:-defaults kept}" | sed 's/;/, /g')"
}

renice_ksoftirqd() {
    local p
    for p in $(pgrep ksoftirqd 2>/dev/null); do renice -n -5 -p "$p" >/dev/null 2>&1; done
}

# WireGuard keys are derived from the tunnel password (labels: vps, router,
# psk), so the router needs nothing beyond the password it already has.
# Must match router.sh.
wg_derive() { printf '%s' "mptcp-wg/$1/$2" | openssl dgst -sha256 -binary | base64; }

ensure_jump() { # table chain target
    iptables -t "$1" -C "$2" -j "$3" 2>/dev/null || iptables -t "$1" -I "$2" 1 -j "$3"
}

# Delete rules in a built-in chain whose `-S` line contains every pattern
del_matching() {
    local t=$1 c=$2 line p ok
    local -a args
    shift 2
    while IFS= read -r line; do
        ok=1
        for p in "$@"; do [[ $line == *"$p"* ]] || ok=0; done
        (( ok )) || continue
        read -ra args <<<"${line/#-A /-D }"
        iptables -t "$t" "${args[@]}" 2>/dev/null
    done < <(iptables -t "$t" -S "$c" 2>/dev/null | grep '^-A ')
}

# Own chains, replaced atomically; nothing else in the built-in chains is touched
apply_firewall() { # dev ss_port wg_on wg_port_base
    local dev=$1 port=$2 wg=$3 base=$4 last=$(( $4 + WG_TUNNELS - 1 )) r
    r="*raw
:MPTCP_RAW_PRE - [0:0]
:MPTCP_RAW_OUT - [0:0]
-A MPTCP_RAW_PRE -p tcp --dport ${port} -j NOTRACK
-A MPTCP_RAW_OUT -p tcp --sport ${port} -j NOTRACK
"
    if (( wg )); then
        # The tunnels' own UDP packets skip conntrack too
        r+="-A MPTCP_RAW_PRE -p udp --dport ${base}:${last} -j NOTRACK
-A MPTCP_RAW_OUT -p udp --sport ${base}:${last} -j NOTRACK
"
    fi
    r+="COMMIT
*nat
:MPTCP_VPS_NAT - [0:0]
"
    if (( wg )); then
        r+="-A MPTCP_VPS_NAT -s ${WG_NET}.0/24 -o ${dev} -j MASQUERADE
"
    fi
    r+="COMMIT
*filter
:MPTCP_VPS_FWD - [0:0]
"
    if (( wg )); then
        r+="-A MPTCP_VPS_FWD -i wgm+ -o ${dev} -j ACCEPT
-A MPTCP_VPS_FWD -i ${dev} -o wgm+ -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
"
    fi
    r+="COMMIT
"
    if iptables-restore --noflush <<<"$r"; then
        ensure_jump raw PREROUTING MPTCP_RAW_PRE
        ensure_jump raw OUTPUT MPTCP_RAW_OUT
        ensure_jump nat POSTROUTING MPTCP_VPS_NAT
        ensure_jump filter FORWARD MPTCP_VPS_FWD
    else
        err "iptables-restore failed — firewall rules not applied"
    fi
    # Earlier versions put the NOTRACK rules straight into the built-in chains
    del_matching raw PREROUTING "--dport ${port} " "NOTRACK"
    del_matching raw OUTPUT "--sport ${port} " "NOTRACK"
    del_matching raw PREROUTING "--dport ${port} " "--notrack"
    del_matching raw OUTPUT "--sport ${port} " "--notrack"
}

# All-protocol tunnels: router's line i talks to wgm<i> here
apply_wg() { # wg_on port_base
    local on=$1 base=$2 i dev pw vpriv rpub psk p
    if (( ! on )); then
        for (( i = 0; i < WG_TUNNELS; i++ )); do ip link del "wgm$i" 2>/dev/null; done
        return 0
    fi
    pw=$(jq -r '.password // empty' "$SS_CONF" 2>/dev/null)
    if [[ -z $pw ]]; then warn "All-protocol tunnel: no password in ${SS_CONF} yet"; return 0; fi
    if ! command -v wg >/dev/null; then warn "All-protocol tunnel: wireguard-tools missing"; return 0; fi
    modprobe -q wireguard 2>/dev/null
    vpriv=$(wg_derive vps "$pw")
    rpub=$(wg pubkey <<<"$(wg_derive router "$pw")")
    psk=$(wg_derive psk "$pw")
    for (( i = 0; i < WG_TUNNELS; i++ )); do
        dev=wgm$i
        if ! ip link show "$dev" >/dev/null 2>&1 && ! ip link add "$dev" type wireguard 2>/dev/null; then
            warn "All-protocol tunnel: can't create WireGuard interfaces (kernel module missing?)"
            return 0
        fi
        # A changed password means a new router key: drop the old peer
        for p in $(wg show "$dev" peers 2>/dev/null); do
            [[ $p == "$rpub" ]] || wg set "$dev" peer "$p" remove
        done
        # The router NATs each flow to its tunnel's address; accepting the whole
        # /24 on every tunnel lets a flow keep working if the router's balancer
        # moves it to another line
        wg set "$dev" listen-port $(( base + i )) private-key <(echo "$vpriv") \
            peer "$rpub" preshared-key <(echo "$psk") allowed-ips "${WG_NET}.0/24"
        ip addr replace "${WG_NET}.$(( 4 * i + 1 ))/30" dev "$dev"
        ip link set "$dev" mtu 1420 up
        echo 2 > "/proc/sys/net/ipv4/conf/$dev/rp_filter"
    done
    sysctl -qw net.ipv4.ip_forward=1 >/dev/null
    log "All-protocol tunnel: WireGuard wgm0-wgm$(( WG_TUNNELS - 1 )) on UDP ${base}-$(( base + WG_TUNNELS - 1 )), NAT via the VPS address"
}

apply_sysctl_file() {
    local bin
    for bin in /usr/lib/systemd/systemd-sysctl /lib/systemd/systemd-sysctl; do
        if [[ -x $bin ]]; then
            "$bin" "$1" || warn "Some sysctl keys could not be applied (see above)"
            return 0
        fi
    done
    # No systemd-sysctl: plain sysctl doesn't understand the '-' prefix
    sed 's/^-//' "$1" > "$1.plain.tmp"
    sysctl -q -p "$1.plain.tmp" 2>&1 | grep -v 'No such file' || true
    rm -f "$1.plain.tmp"
}

check_steal() {
    command -v mpstat >/dev/null || return 0
    local s
    s=$(LC_ALL=C mpstat 1 1 2>/dev/null | awk '/^Average/ {print $9}') || true
    s=${s%.*}
    [[ $s =~ ^[0-9]+$ ]] || return 0
    if (( s > 10 )); then
        warn "CPU steal ${s}%: the hypervisor is taking CPU time — likely your biggest bottleneck. Ask for dedicated vCPUs or move to a less crowded host."
    elif (( s > 2 )); then
        warn "CPU steal ${s}%: mild hypervisor contention"
    else
        log "CPU steal ${s}%: fine"
    fi
}

###############################################################################
# `mptcp-vps apply` — runtime state the kernel forgets on reboot
###############################################################################
cmd_apply() {
    set +e +o pipefail
    load_conf || warn "No $CONF yet — using defaults"
    local dev=${VPS_INTERFACE:-} lim=${MPTCP_SUBFLOW_LIMIT:-8} port=${SS_PORT:-8389}
    local wg_on=${WG_ENABLE:-1} wg_base=${WG_PORT_BASE:-51820}
    [[ -n $dev && -e /sys/class/net/$dev ]] || dev=$(default_iface)
    (( lim > 8 )) && lim=8

    # Kernel default is 2 extra subflows: without this, a VPS reboot silently
    # drops every line past the third
    if ip mptcp limits set subflow "$lim" add_addr_accepted "$lim" 2>/dev/null; then
        log "MPTCP limits: subflow=${lim} (kernel default 2)"
    else
        warn "Could not set MPTCP limits"
    fi

    echo 32768 > /proc/sys/net/core/rps_sock_flow_entries 2>/dev/null
    if [[ -n $dev ]]; then tune_nic "$dev"; else warn "No interface to tune"; fi

    apply_wg "$wg_on" "$wg_base"
    apply_firewall "$dev" "$port" "$wg_on" "$wg_base"

    renice_ksoftirqd
    return 0
}

###############################################################################
# Install / reconfigure
###############################################################################
configure() {
    local adv=0 detected
    detected=$(default_iface) || true
    banner "Settings"
    if [[ -r $CONF ]]; then echo -e "${DIM}Saved settings found — press Enter to keep each one.${NC}\n"; fi
    ask VPS_INTERFACE "Internet-facing network interface" "${VPS_INTERFACE:-$detected}" is_iface
    ask SS_PORT "Tunnel port (TCP + UDP)" "${SS_PORT:-8389}" is_port
    SS_PORT=$(( 10#$SS_PORT ))
    WG_PORT_BASE=${WG_PORT_BASE:-51820}
    hint "\nAll-protocol tunnel: lets the router send UDP, ping and everything else through"
    hint "this VPS too (WireGuard, UDP ports ${WG_PORT_BASE}-$(( WG_PORT_BASE + WG_TUNNELS - 1 )); open them in your provider's firewall)."
    ask_yn WG_ENABLE "Enable the all-protocol tunnel?" "${WG_ENABLE:-1}"
    ask_yn adv "Change advanced settings (cipher, MPTCP subflow limit, WireGuard ports)?" 0
    if (( adv )); then
        ask SS_METHOD "Cipher (${SS_METHODS[*]})" "${SS_METHOD:-${SS_METHODS[0]}}" is_method
        ask MPTCP_SUBFLOW_LIMIT "Max extra subflows per connection (1-8)" "${MPTCP_SUBFLOW_LIMIT:-8}" is_limit
        ask WG_PORT_BASE "First WireGuard port (8 in a row; same on the router)" "$WG_PORT_BASE" is_wg_base
    fi
    SS_METHOD=${SS_METHOD:-${SS_METHODS[0]}}
    MPTCP_SUBFLOW_LIMIT=${MPTCP_SUBFLOW_LIMIT:-8}
    WG_PORT_BASE=$(( 10#$WG_PORT_BASE ))

    # Password: keep the existing one when it still fits the cipher
    local keylen=32 old_pw="" keep=1
    [[ $SS_METHOD == *aes-128* ]] && keylen=16
    if [[ -r $SS_CONF ]]; then old_pw=$(jq -r '.password // empty' "$SS_CONF" 2>/dev/null) || old_pw=""; fi
    if [[ -n $old_pw ]] && (( $(printf '%s' "$old_pw" | base64 -d 2>/dev/null | wc -c) == keylen )); then
        ask_yn keep "Keep the existing password (the router keeps working unchanged)?" 1
        if (( keep )); then SS_PASSWORD=$old_pw; fi
    else
        [[ -n $old_pw ]] && warn "The existing password doesn't fit ${SS_METHOD}; generating a new one"
        keep=0
    fi
    if (( ! keep )); then
        SS_PASSWORD=$(openssl rand -base64 "$keylen")
        log "Generated a new password (re-run router.sh with it)"
    fi
}

write_sysctl() {
    local page mem_pages tcp_mem
    page=$(getconf PAGESIZE 2>/dev/null || echo 4096)
    mem_pages=$(( $(awk '/^MemTotal:/ {print $2}' /proc/meminfo) * 1024 / page ))
    # Total TCP memory scaled to RAM (min 1/16, pressure 1/8, max 1/4).
    # The old fixed 2 GiB max was all of the RAM on a 2 GB VPS.
    tcp_mem="$(( mem_pages / 16 )) $(( mem_pages / 8 )) $(( mem_pages / 4 ))"

    local fwd="# (no forwarding: the all-protocol tunnel is off)"
    (( WG_ENABLE )) && fwd="# The all-protocol tunnel forwards + NATs the router's traffic
net.ipv4.ip_forward=1"

    cat > "$SYSCTL_CONF" <<EOF
# Written by vps.sh — re-running the script rewrites this file.
net.mptcp.enabled=1
${fwd}

# ── Buffers: 64 MiB per socket covers ~5 Gbit/s at 100 ms ──
net.core.rmem_max=67108864
net.core.wmem_max=67108864
net.core.rmem_default=1048576
net.core.wmem_default=1048576
net.ipv4.tcp_rmem=4096 1048576 67108864
net.ipv4.tcp_wmem=4096 1048576 67108864
net.ipv4.tcp_mem=${tcp_mem}
# Little unsent data parked in socket buffers = snappier pages during downloads
net.ipv4.tcp_notsent_lowat=131072

# ── Queues ──
net.core.netdev_max_backlog=10000
net.ipv4.tcp_max_syn_backlog=30000
net.core.somaxconn=65535
net.ipv4.tcp_congestion_control=bbr
net.core.default_qdisc=fq

# ── Softirq: 600 packets per cycle, default 2 ms time cap (8 ms added jitter) ──
net.core.netdev_budget=600
net.core.netdev_budget_usecs=2000
# Busy polling off: microseconds saved on a millisecond path, CPU lost to crypto
net.core.busy_read=0
net.core.busy_poll=0

# ── TCP ──
# Default reordering: MPTCP reorders across lines itself; a higher value only
# slows loss recovery on each line
net.ipv4.tcp_reordering=3
net.ipv4.tcp_slow_start_after_idle=0
net.ipv4.tcp_no_metrics_save=1
net.ipv4.tcp_mtu_probing=1
net.ipv4.tcp_fastopen=3
net.ipv4.tcp_timestamps=0

# ── Conntrack ('-' = skip quietly if the module isn't loaded yet) ──
-net.netfilter.nf_conntrack_max=262144
-net.netfilter.nf_conntrack_buckets=65536
# RFC 5382: idle established connections must survive at least 2 h 4 min
-net.netfilter.nf_conntrack_tcp_timeout_established=7440
EOF
    # Load modules before sysctl runs at boot, so conntrack/BBR keys apply
    printf 'tcp_bbr\nnf_conntrack\n' > /etc/modules-load.d/mptcp-tunnel.conf
    modprobe -q tcp_bbr 2>/dev/null || true
    modprobe -q nf_conntrack 2>/dev/null || true
    apply_sysctl_file "$SYSCTL_CONF"
    log "Kernel tuning written to ${SYSCTL_CONF} and applied"
}

write_ss_config() {
    local fo=false listen="::"
    kernel_at_least 6 2 && fo=true
    [[ -e /proc/net/if_inet6 ]] || listen="0.0.0.0"
    install -d -m 755 /etc/shadowsocks-rust
    jq -n --arg listen "$listen" --argjson port "$SS_PORT" --arg pw "$SS_PASSWORD" \
          --arg m "$SS_METHOD" --argjson fo "$fo" '{
        server: $listen, server_port: $port, password: $pw, method: $m,
        mode: "tcp_and_udp", mptcp: true, no_delay: true, keep_alive: 15,
        fast_open: $fo }' > "$SS_CONF.tmp"
    chmod 600 "$SS_CONF.tmp"; mv "$SS_CONF.tmp" "$SS_CONF"
    if [[ $fo == true ]]; then
        log "ssserver config: MPTCP + TCP Fast Open (saves a round trip per connection)"
    else
        log "ssserver config: MPTCP (TCP Fast Open needs kernel 6.2+)"
    fi
}

install_self() {
    local src
    src=$(readlink -f "${BASH_SOURCE[0]}")
    if [[ ! -f $src ]]; then
        err "Can't copy this script (piped?). Save it to a file and run: sudo bash vps.sh"
        exit 1
    fi
    [[ $src -ef $SELF_DST ]] || install -m 755 "$src" "$SELF_DST"
}

write_units() {
    local ip_bin
    ip_bin=$(command -v ip)
    cat > /etc/systemd/system/mptcp-tune.service <<EOF
[Unit]
Description=MPTCP tunnel: MPTCP limits + NIC tuning (re-applied every boot)
After=network-online.target
Wants=network-online.target
Before=ssserver-mptcp.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${SELF_DST} apply

[Install]
WantedBy=multi-user.target
EOF

    cat > /etc/systemd/system/ssserver-mptcp.service <<EOF
[Unit]
Description=MPTCP tunnel server (shadowsocks-rust ssserver)
After=network-online.target mptcp-tune.service
Wants=network-online.target mptcp-tune.service

[Service]
Type=simple
# Belt and braces: the subflow limit is what lets every line join
ExecStartPre=-${ip_bin} mptcp limits set subflow ${MPTCP_SUBFLOW_LIMIT} add_addr_accepted ${MPTCP_SUBFLOW_LIMIT}
ExecStart=/usr/local/bin/ssserver -c ${SS_CONF}
Restart=always
RestartSec=2
LimitNOFILE=1048576
Nice=-5

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable mptcp-tune ssserver-mptcp >/dev/null 2>&1
    log "Services: ssserver-mptcp, mptcp-tune (enabled at boot)"
}

cleanup_legacy() {
    if [[ -e /etc/systemd/system/rps-persist.service ]]; then
        systemctl disable --now rps-persist >/dev/null 2>&1 || true
        rm -f /etc/systemd/system/rps-persist.service
        log "Removed old rps-persist.service (now part of mptcp-tune)"
    fi
    rm -f /usr/local/bin/apply-rps.sh
    if [[ -e /etc/sysctl.d/91-optimize.conf ]]; then
        rm -f /etc/sysctl.d/91-optimize.conf
        log "Removed old 91-optimize.conf (merged into 90-mptcp.conf)"
    fi
    # Earlier versions added these; ssserver doesn't need them (it opens its
    # own connections, nothing is forwarded). Other services often use the
    # exact same rules (WireGuard, Docker), so they're only pointed out.
    if iptables -t nat -C POSTROUTING -o "$VPS_INTERFACE" -j MASQUERADE 2>/dev/null; then
        warn "Not needed by the tunnel: 'iptables -t nat -A POSTROUTING -o ${VPS_INTERFACE} -j MASQUERADE'. Remove it if nothing else uses it."
    fi
    if iptables -t mangle -C FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null; then
        warn "Not needed by the tunnel: the TCPMSS clamp in mangle FORWARD. Remove it if nothing else uses it."
    fi
}

setup_firewall() {
    if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
        local p
        local i
        ufw allow "${SS_PORT}/tcp" >/dev/null
        ufw allow "${SS_PORT}/udp" >/dev/null
        for p in $(ss -Htlnp 2>/dev/null | awk '/"sshd"/ {n = split($4, a, ":"); print a[n]}' | sort -u); do
            ufw allow "${p}/tcp" >/dev/null
        done
        if (( WG_ENABLE )); then
            ufw allow "${WG_PORT_BASE}:$(( WG_PORT_BASE + WG_TUNNELS - 1 ))/udp" >/dev/null
            # Forwarding stays allowed even if a ufw reload drops our own chain
            for (( i = 0; i < WG_TUNNELS; i++ )); do
                ufw route allow in on "wgm$i" out "$VPS_INTERFACE" >/dev/null
            done
        fi
        log "UFW: allowed ${SS_PORT}/tcp+udp, SSH$( (( WG_ENABLE )) && echo ", WireGuard ${WG_PORT_BASE}-$(( WG_PORT_BASE + WG_TUNNELS - 1 ))/udp + forwarding")"
    fi
    if command -v netfilter-persistent >/dev/null; then
        netfilter-persistent save >/dev/null 2>&1 && log "iptables rules saved (netfilter-persistent)"
    fi
}

show_summary() {
    local addr fo
    addr=$(ip -4 -o addr show dev "$VPS_INTERFACE" scope global 2>/dev/null | awk '{split($4, a, "/"); print a[1]; exit}') || true
    fo=$(jq -r '.fast_open' "$SS_CONF" 2>/dev/null) || fo="?"

    banner "Verification"
    echo -e "${BOLD}MPTCP limits:${NC}  $(ip mptcp limits show 2>/dev/null | tr '\n' ' ')"
    echo -e "${BOLD}ssserver:${NC}      $(systemctl is-active ssserver-mptcp)   fast_open=${fo}"
    if (( WG_ENABLE )); then
        echo -e "${BOLD}All-protocol:${NC}  $(ip -o link show type wireguard 2>/dev/null | grep -c ': wgm') WireGuard tunnels, UDP ${WG_PORT_BASE}-$(( WG_PORT_BASE + WG_TUNNELS - 1 ))"
    else
        echo -e "${BOLD}All-protocol:${NC}  off"
    fi
    echo -e "${BOLD}Key sysctls:${NC}"
    local k
    for k in net.ipv4.tcp_congestion_control net.ipv4.tcp_reordering net.core.busy_poll \
             net.ipv4.tcp_notsent_lowat net.netfilter.nf_conntrack_tcp_timeout_established; do
        printf "  %-52s %s\n" "$k" "$(sysctl -n "$k" 2>/dev/null || echo n/a)"
    done

    banner "VPS ready ✅"
    echo -e "${BOLD}┌─────────────────────────────────────────────────────────────${NC}"
    echo -e "${BOLD}│${NC}  VPS address: ${CYAN}${addr:-see your provider panel}${NC}${addr:+  (on ${VPS_INTERFACE})}"
    echo -e "${BOLD}│${NC}  Port:        ${CYAN}${SS_PORT}${NC}"
    echo -e "${BOLD}│${NC}  Cipher:      ${CYAN}${SS_METHOD}${NC}"
    echo -e "${BOLD}│${NC}  Password:    ${CYAN}${SS_PASSWORD}${NC}"
    if (( WG_ENABLE )); then
        echo -e "${BOLD}│${NC}  All-protocol: ${CYAN}UDP ${WG_PORT_BASE}-$(( WG_PORT_BASE + WG_TUNNELS - 1 ))${NC} (open these + ${SS_PORT}/tcp in your provider's firewall)"
    fi
    echo -e "${BOLD}│${NC}"
    echo -e "${BOLD}│${NC}  ${YELLOW}Next, on the home router:${NC} ${CYAN}sudo bash router.sh${NC}"
    echo -e "${BOLD}│${NC}  It asks for the VPS address, the port and this password."
    echo -e "${BOLD}└─────────────────────────────────────────────────────────────${NC}"
}

cmd_install() {
    need_root
    kernel_at_least 5 6 || { err "Kernel ${KVER} is too old: MPTCP needs 5.6+"; exit 1; }
    if (( ! ASSUME_YES )) && ! { : </dev/tty; } 2>/dev/null; then
        err "No terminal to ask questions on. Run it interactively, or with --yes after a first run."
        exit 1
    fi

    banner "MPTCP tunnel — VPS setup"
    log "Kernel ${KVER}, ${NCPU} CPU cores"
    kernel_at_least 6 2 || warn "Kernel < 6.2: TCP Fast Open over MPTCP stays off (upgrade to save a round trip per connection)"
    load_conf || true

    configure
    save_conf

    banner "Packages"
    install_pkgs iproute2 curl jq openssl iptables iptables-persistent xz-utils ethtool sysstat iperf3 wireguard-tools

    banner "shadowsocks-rust"
    if [[ -x /usr/local/bin/ssserver ]] && /usr/local/bin/ssserver --version &>/dev/null; then
        log "ssserver already installed: $(/usr/local/bin/ssserver --version 2>/dev/null)"
    else
        install_ssrust ssserver
    fi

    banner "Kernel tuning"
    write_sysctl

    banner "Tunnel server config"
    write_ss_config

    banner "Boot persistence"
    install_self
    cleanup_legacy
    write_units

    banner "Applying runtime tuning"
    ( cmd_apply )
    setup_firewall

    banner "Starting ssserver"
    systemctl restart ssserver-mptcp
    sleep 2
    if systemctl is-active --quiet ssserver-mptcp; then
        log "ssserver-mptcp is running"
    else
        err "ssserver-mptcp failed to start:"
        journalctl -u ssserver-mptcp -n 20 --no-pager
        exit 1
    fi

    banner "VM health"
    check_steal

    show_summary
}

usage() {
    cat <<EOF
Usage: sudo bash vps.sh [--yes]     install / reconfigure (asks questions)
       sudo mptcp-vps apply         re-apply runtime tuning (also runs at boot)

  -y, --yes   reuse saved answers from ${CONF} without asking
EOF
}

main() {
    local cmd=install
    while (( $# )); do
        case $1 in
            -y|--yes)  ASSUME_YES=1 ;;
            -h|--help) usage; exit 0 ;;
            apply)     cmd=apply ;;
            *)         err "Unknown argument: $1"; usage; exit 1 ;;
        esac
        shift
    done
    case $cmd in
        install) cmd_install ;;
        apply)   need_root; cmd_apply ;;
    esac
}

main "$@"
