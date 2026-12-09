#!/bin/bash
###############################################################################
#  router.sh — home-router end of the MPTCP bonding tunnel (sslocal)
#
#  Run on:  the Linux box that routes your home network (Ubuntu 22.04+)
#  Usage:   sudo bash router.sh                asks questions (Enter = [default])
#           sudo bash router.sh --yes          re-run with the saved answers
#           sudo bash router.sh "<PASSWORD>"   pre-fill the password from vps.sh
#
#  One script does install, configuration, speed tuning and line failover,
#  and makes all of it survive reboots. Safe to re-run.
#
#  TCP rides the MPTCP tunnel (one download uses every line at once). In
#  all-protocol mode everything else (UDP, ping, ...) rides one WireGuard
#  tunnel per line, flows spread by line speed, so every device shows the
#  VPS's IP for every protocol.
#
#  What it leaves on the machine:
#    /usr/local/sbin/mptcp-router    copy of this script:
#        mptcp-router apply            re-apply routing, firewall and tuning
#        mptcp-router status           line health, routes, subflows
#        mptcp-router watchdog         failover loop (run by systemd)
#    /usr/local/bin/mptcp-setup.sh   shortcut for `mptcp-router apply`
#    /etc/mptcp/router.conf          your answers
#    /etc/shadowsocks-rust/config.json
#    /etc/sysctl.d/90-mptcp.conf     kernel tuning
#    sslocal-mptcp.service           the tunnel client
#    mptcp-routing.service           runs `mptcp-router apply` at boot
#    mptcp-watchdog.service          moves traffic off dead lines
###############################################################################

set -euo pipefail

CONF=/etc/mptcp/router.conf
SS_CONF=/etc/shadowsocks-rust/config.json
SYSCTL_CONF=/etc/sysctl.d/90-mptcp.conf
SELF_DST=/usr/local/sbin/mptcp-router
SS_FALLBACK_VERSION=1.25.0
SS_METHODS=(2022-blake3-aes-128-gcm 2022-blake3-aes-256-gcm 2022-blake3-chacha20-poly1305)
BYPASS_SET=ss-bypass
IFB_DEV=ifb-mptcp
RULE_PRIO_MAIN=32000     # main table, default routes ignored
RULE_PRIO_LAN=32001      # all-protocol mode: LAN traffic → WireGuard tunnels
RULE_PRIO_ACTIVE=32002   # then the failover table (healthy lines only)
# All-protocol tunnels (must match vps.sh): tunnel i = wgm<i>, UDP port
# base+i, addresses WG_NET.(4i+1 VPS | 4i+2 router)/30, firewall mark below
WG_NET=172.31.250
WG_MARK_BASE=19792       # 0x4d50; tunnel i's own packets carry mark base+i
# Never tunneled: private, CGNAT, link-local, loopback, multicast, reserved
PRIVATE_NETS=(0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16
              172.16.0.0/12 192.168.0.0/16 224.0.0.0/4 240.0.0.0/4)

# Saved settings (filled from $CONF when it exists)
VPS_IP="" SS_PORT="" SS_METHOD="" SS_PASSWORD=""
LAN_IF="" LAN_IP="" LAN_SUBNET=""
WAN_INTERFACES=() WAN_IPS=() WAN_GATEWAYS=() WAN_SUBNETS=()
REDIR_PORT="" DNS_PORT="" DNS_UPSTREAM="" RT_TABLE_START="" RT_TABLE_ACTIVE=""
BLOCK_QUIC="" BLOCK_IPV6="" DNS_VIA_TUNNEL="" CAKE_WAN1=""
ALL_VIA_VPS="" WG_PORT_BASE="" RT_TABLE_WG="" WAN_SPEEDS=()
ARG_PASSWORD=""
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
        [[ -n $__def ]] || { err "No saved value for \"$(trim "$__q")\" — run once without --yes"; exit 1; }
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

ipv4_ok() {
    local x
    local -a o
    [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -ra o <<<"$1"
    for x in "${o[@]}"; do (( 10#$x <= 255 )) || return 1; done
}
is_ipv4() { ipv4_ok "$1" && return 0; warn "Not an IPv4 address: $1"; return 1; }
is_cidr() {
    if [[ $1 == */* && ${1#*/} =~ ^[0-9]{1,2}$ ]] && (( 10#${1#*/} <= 32 )) && ipv4_ok "${1%/*}"; then
        return 0
    fi
    warn "Not a subnet like 192.168.1.0/24: $1"; return 1
}
is_port()   { [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )) && return 0; warn "Not a port number: $1"; return 1; }
is_iface()  { [[ -n $1 && -e /sys/class/net/$1 ]] && return 0; warn "No such network interface: $1 (list them with: ip -brief link)"; return 1; }
is_method() { local m; for m in "${SS_METHODS[@]}"; do [[ $1 == "$m" ]] && return 0; done; warn "Pick one of: ${SS_METHODS[*]}"; return 1; }
is_table()  { [[ $1 =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 252 )) && return 0; warn "Pick a table number from 1 to 252"; return 1; }
is_speed()  { [[ $1 =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 1000000 )) && return 0; warn "Enter a speed in Mbit/s, e.g. 1000"; return 1; }
is_wg_base() { is_port "$1" && (( 10#$1 + 7 <= 65535 )) && return 0; warn "Needs 8 free ports in a row below 65536"; return 1; }
is_cake()   { [[ $1 == off || $1 =~ ^[1-9][0-9]*/[1-9][0-9]*$ ]] && return 0; warn "Enter DOWN/UP in Mbit/s (e.g. 1000/500) or 'off'"; return 1; }
is_wan_list() {
    local -a l; local d seen=" "
    read -ra l <<<"$1"
    (( ${#l[@]} >= 1 && ${#l[@]} <= 8 )) || { warn "List 1 to 8 interfaces (MPTCP allows at most 8 paths)"; return 1; }
    for d in "${l[@]}"; do
        is_iface "$d" || return 1
        [[ $d != "$LAN_IF" ]] || { warn "$d is the LAN interface"; return 1; }
        [[ $seen != *" $d "* ]] || { warn "$d is listed twice"; return 1; }
        seen+="$d "
    done
}

###############################################################################
# Small helpers
###############################################################################
need_root() { [[ $EUID -eq 0 ]] || { err "Run as root: sudo bash router.sh"; exit 1; }; }

KVER=$(uname -r)
IFS=. read -r KMAJ KMIN _ <<<"$KVER"; KMIN=${KMIN%%[!0-9]*}
kernel_at_least() { (( KMAJ > $1 || (KMAJ == $1 && KMIN >= $2) )); }

NCPU=$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc)

yesno() { if (( $1 )); then echo yes; else echo no; fi; }

iface_cidr() { ip -4 -o addr show dev "$1" scope global 2>/dev/null | awk '{print $4; exit}'; }

cidr_network() { # 192.168.1.4/24 → 192.168.1.0/24
    local ip=${1%/*} p=$(( 10#${1#*/} )) a b c d n m
    IFS=. read -r a b c d <<<"$ip"
    n=$(( (10#$a << 24) | (10#$b << 16) | (10#$c << 8) | 10#$d ))
    m=$(( p == 0 ? 0 : (0xFFFFFFFF << (32 - p)) & 0xFFFFFFFF ))
    n=$(( n & m ))
    echo "$(( n >> 24 & 255 )).$(( n >> 16 & 255 )).$(( n >> 8 & 255 )).$(( n & 255 ))/$p"
}
in_subnet() { [[ $(cidr_network "$1/${2#*/}") == "$(cidr_network "$2")" ]]; }

# Gateway an interface already uses (any table), else the subnet's first host
iface_gateway() {
    local gw n
    gw=$(ip -4 route show table all default dev "$1" 2>/dev/null |
         awk '{for (i = 1; i < NF; i++) if ($i == "via") {print $(i + 1); exit}}') || true
    if [[ -z $gw && -n ${2:-} ]]; then
        n=${2%/*}; gw="${n%.*}.$(( ${n##*.} + 1 ))"
    fi
    echo "$gw"
}

# Interfaces with a global IPv4, minus the obviously virtual ones
candidate_ifaces() {
    ip -4 -o addr show scope global 2>/dev/null | awk '!seen[$2]++ {print $2}' |
        grep -Ev '^(lo|docker|br-|veth|virbr|tun|tap|wg|tailscale|zt|ifb|cni|flannel|kube)' || true
}

show_ifaces() {
    local dev cidr gw
    echo -e "${DIM}Interfaces with an IPv4 address:${NC}"
    while read -r dev; do
        [[ -n $dev ]] || continue
        cidr=$(iface_cidr "$dev"); gw=$(iface_gateway "$dev")
        printf "  %-14s %-20s %s\n" "$dev" "$cidr" "${gw:+gateway $gw}"
    done < <(candidate_ifaces)
    echo
}

load_conf() {
    [[ -r $CONF ]] || return 1
    # shellcheck source=/dev/null
    . "$CONF"
}

conf_defaults() {
    SS_PORT=${SS_PORT:-8389}
    SS_METHOD=${SS_METHOD:-${SS_METHODS[0]}}
    REDIR_PORT=${REDIR_PORT:-60080}
    DNS_PORT=${DNS_PORT:-60053}
    DNS_UPSTREAM=${DNS_UPSTREAM:-8.8.8.8}
    RT_TABLE_START=${RT_TABLE_START:-101}
    RT_TABLE_ACTIVE=${RT_TABLE_ACTIVE:-100}
    BLOCK_QUIC=${BLOCK_QUIC:-1}
    BLOCK_IPV6=${BLOCK_IPV6:-1}
    DNS_VIA_TUNNEL=${DNS_VIA_TUNNEL:-0}
    CAKE_WAN1=${CAKE_WAN1:-off}
    ALL_VIA_VPS=${ALL_VIA_VPS:-1}
    WG_PORT_BASE=${WG_PORT_BASE:-51820}
    RT_TABLE_WG=${RT_TABLE_WG:-99}
}

print_array() { local name=$1; shift; printf '%s=(' "$name"; printf ' %q' "$@"; printf ' )\n'; }

save_conf() {
    local v
    install -d -m 700 /etc/mptcp
    {
        echo "# Saved by router.sh. After editing run: sudo mptcp-router apply"
        echo "# (port, password, cipher or DNS changes: sudo bash router.sh --yes)"
        for v in VPS_IP SS_PORT SS_METHOD LAN_IF LAN_IP LAN_SUBNET REDIR_PORT DNS_PORT \
                 DNS_UPSTREAM RT_TABLE_START RT_TABLE_ACTIVE BLOCK_QUIC BLOCK_IPV6 \
                 DNS_VIA_TUNNEL CAKE_WAN1 ALL_VIA_VPS WG_PORT_BASE RT_TABLE_WG; do
            printf '%s=%q\n' "$v" "${!v}"
        done
        print_array WAN_INTERFACES "${WAN_INTERFACES[@]}"
        print_array WAN_IPS "${WAN_IPS[@]}"
        print_array WAN_GATEWAYS "${WAN_GATEWAYS[@]}"
        print_array WAN_SUBNETS "${WAN_SUBNETS[@]}"
        print_array WAN_SPEEDS "${WAN_SPEEDS[@]}"
    } > "$CONF.tmp"
    chmod 600 "$CONF.tmp"; mv "$CONF.tmp" "$CONF"
}

install_pkgs() {
    local p missing=()
    for p in "$@"; do
        dpkg-query -W -f='${Status}' "$p" 2>/dev/null | grep -q 'ok installed' || missing+=("$p")
    done
    if (( ${#missing[@]} == 0 )); then log "Packages already installed: $*"; return 0; fi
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
        warn "$dev: single-queue virtio NIC — set Multiqueue = vCPU count on it in the hypervisor (Proxmox: VM → Hardware → Network Device → Advanced). One host thread per queue instead of one per NIC."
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
        warn "CPU steal ${s}%: the hypervisor is taking CPU time — likely your biggest bottleneck."
        warn "  Proxmox: VM → Hardware → Processor → Type 'host' (AES-NI for encryption), remove CPU limits, quiet other VMs."
    elif (( s > 2 )); then
        warn "CPU steal ${s}%: mild hypervisor contention"
    else
        log "CPU steal ${s}%: fine"
    fi
}

###############################################################################
# All-protocol tunnels
###############################################################################
# WireGuard keys are derived from the tunnel password (labels: vps, router,
# psk), so nothing beyond the password has to be copied. Must match vps.sh.
wg_derive() { printf '%s' "mptcp-wg/$1/$2" | openssl dgst -sha256 -binary | base64; }

# Share of new flows for tunnel i (1-100), from the line speeds
wg_weight() {
    local i=$1 s max=1
    for s in "${WAN_SPEEDS[@]}"; do (( s > max )) && max=$s; done
    s=${WAN_SPEEDS[i]:-$max}
    s=$(( s * 100 / max ))
    echo $(( s < 1 ? 1 : s ))
}

# Point the tunnel table's default route at the given tunnels. Each new flow
# is hashed (addresses + ports) to one of them, weighted by line speed.
wg_set_default() {
    local i
    local -a nh=()
    for i in "$@"; do nh+=(nexthop dev "wgm$i" weight "$(wg_weight "$i")"); done
    (( ${#nh[@]} )) || return 0
    ip route replace default table "$RT_TABLE_WG" "${nh[@]}" 2>/dev/null
}

apply_wireguard() {
    local i dev pw rpriv vpub psk p wmtu mtu
    # Remove tunnels that are no longer wanted
    for dev in $(ip -o link show type wireguard 2>/dev/null | awk -F': ' '{sub(/@.*/, "", $2); print $2}' | grep '^wgm[0-9]$'); do
        i=${dev#wgm}
        if (( ! ALL_VIA_VPS || i >= ${#WAN_IPS[@]} )); then ip link del "$dev" 2>/dev/null; fi
    done
    (( ALL_VIA_VPS )) || return 0

    pw=$(jq -r '.password // empty' "$SS_CONF" 2>/dev/null)
    if [[ -z $pw ]]; then warn "All-protocol: no password in ${SS_CONF}"; return 0; fi
    if ! command -v wg >/dev/null; then warn "All-protocol: wireguard-tools missing"; return 0; fi
    modprobe -q wireguard 2>/dev/null
    rpriv=$(wg_derive router "$pw")
    vpub=$(wg pubkey <<<"$(wg_derive vps "$pw")")
    psk=$(wg_derive psk "$pw")
    for i in "${!WAN_IPS[@]}"; do
        dev=wgm$i
        if ! ip link show "$dev" >/dev/null 2>&1 && ! ip link add "$dev" type wireguard 2>/dev/null; then
            warn "All-protocol: can't create WireGuard interfaces (kernel module missing?)"
            return 0
        fi
        for p in $(wg show "$dev" peers 2>/dev/null); do
            [[ $p == "$vpub" ]] || wg set "$dev" peer "$p" remove
        done
        # The mark sends this tunnel's own UDP packets out of line i (see the
        # fwmark rules in apply_routing)
        wg set "$dev" private-key <(echo "$rpriv") fwmark $(( WG_MARK_BASE + i )) \
            peer "$vpub" preshared-key <(echo "$psk") endpoint "${VPS_IP}:$(( WG_PORT_BASE + i ))" \
            allowed-ips 0.0.0.0/0 persistent-keepalive 25
        # Outer IPv4 + UDP + WireGuard = 60 bytes; 1420 also fits PPPoE lines
        wmtu=$(cat "/sys/class/net/${WAN_INTERFACES[i]}/mtu" 2>/dev/null || echo 1500)
        mtu=$(( wmtu - 60 )); (( mtu > 1420 )) && mtu=1420
        ip addr replace "${WG_NET}.$(( 4 * i + 2 ))/30" dev "$dev"
        ip link set "$dev" mtu "$mtu" up
        echo 2 > "/proc/sys/net/ipv4/conf/$dev/rp_filter"
    done
    log "All-protocol: ${#WAN_IPS[@]} WireGuard tunnel(s) to ${VPS_IP}:${WG_PORT_BASE}+, one per line"
}

###############################################################################
# `mptcp-router apply` — routing, firewall, tuning (runs at every boot)
###############################################################################
ensure_jump() { # iptables|ip6tables table chain target
    "$1" -t "$2" -C "$3" -j "$4" 2>/dev/null || "$1" -t "$2" -I "$3" 1 -j "$4"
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
        iptables -t "$t" "${args[@]}" 2>/dev/null && log "Removed old rule: iptables -t $t ${line#-A }"
    done < <(iptables -t "$t" -S "$c" 2>/dev/null | grep '^-A ')
}

apply_legacy_cleanup() {
    local dev
    # Pre-2.0 versions put their rules straight into the built-in chains
    del_matching nat PREROUTING "-s $LAN_SUBNET" "-j REDIRECT"
    del_matching nat PREROUTING "-s $LAN_SUBNET" "-j RETURN"
    for dev in "${WAN_INTERFACES[@]}" tun-mptcp; do
        del_matching nat POSTROUTING "-s $LAN_SUBNET" "-o $dev " "-j SNAT"
        del_matching nat POSTROUTING "-s $LAN_SUBNET" "-o $dev " "-j MASQUERADE"
    done
    del_matching mangle FORWARD "-j TCPMSS" "--clamp-mss-to-pmtu"
    del_matching raw PREROUTING "${VPS_IP}/32" "NOTRACK"
    del_matching raw OUTPUT "${VPS_IP}/32" "NOTRACK"
    del_matching raw PREROUTING "${VPS_IP}/32" "--notrack"
    del_matching raw OUTPUT "${VPS_IP}/32" "--notrack"
    # VPS /32 routes in main pinned the tunnel to WAN1; the failover table owns that now
    while ip route del "${VPS_IP}/32" 2>/dev/null; do :; done
    ip rule del from "$LAN_SUBNET" table 200 2>/dev/null
}

apply_routing() {
    local i t dev net
    for dev in "${WAN_INTERFACES[@]}"; do
        # Stop using a route the moment its link loses carrier
        echo 1 > "/proc/sys/net/ipv4/conf/$dev/ignore_routes_with_linkdown" 2>/dev/null
    done
    # One table per line: traffic from line N's address leaves via line N
    for i in "${!WAN_IPS[@]}"; do
        t=$(( RT_TABLE_START + i ))
        if ! { ip route replace "${WAN_SUBNETS[i]}" dev "${WAN_INTERFACES[i]}" scope link table "$t" 2>/dev/null &&
               ip route replace default via "${WAN_GATEWAYS[i]}" dev "${WAN_INTERFACES[i]}" table "$t" 2>/dev/null; }; then
            warn "WAN$(( i + 1 )) ${WAN_INTERFACES[i]}: routes not added (interface down?) — the watchdog keeps retrying"
        fi
        while ip rule del priority "$t" 2>/dev/null; do :; done
        ip rule add from "${WAN_IPS[i]}" table "$t" priority "$t"
    done
    # WireGuard tunnel i's own packets (marked) leave via line i
    for (( i = 0; i < 8; i++ )); do
        while ip rule del priority $(( RT_TABLE_START + 20 + i )) 2>/dev/null; do :; done
    done
    if (( ALL_VIA_VPS )); then
        for i in "${!WAN_IPS[@]}"; do
            ip rule add fwmark $(( WG_MARK_BASE + i )) lookup $(( RT_TABLE_START + i )) priority $(( RT_TABLE_START + 20 + i ))
        done
    fi
    # Everything else: specific routes from main first (LAN, line subnets,
    # VPNs...), then in all-protocol mode LAN traffic into the tunnels, then
    # the failover table. It holds one default per line (metric = line
    # order); the kernel skips lines without carrier and the watchdog removes
    # lines whose upstream is dead.
    while ip rule del priority "$RULE_PRIO_MAIN" 2>/dev/null; do :; done
    while ip rule del priority "$RULE_PRIO_LAN" 2>/dev/null; do :; done
    while ip rule del priority "$RULE_PRIO_ACTIVE" 2>/dev/null; do :; done
    ip rule add priority "$RULE_PRIO_MAIN" lookup main suppress_prefixlength 0
    if (( ALL_VIA_VPS )); then
        ip rule add priority "$RULE_PRIO_LAN" from "$LAN_SUBNET" lookup "$RT_TABLE_WG"
    fi
    ip rule add priority "$RULE_PRIO_ACTIVE" lookup "$RT_TABLE_ACTIVE"
    ip route flush table "$RT_TABLE_ACTIVE" 2>/dev/null
    for i in "${!WAN_IPS[@]}"; do
        ip route replace default via "${WAN_GATEWAYS[i]}" dev "${WAN_INTERFACES[i]}" \
            metric $(( (i + 1) * 10 )) table "$RT_TABLE_ACTIVE" 2>/dev/null
    done

    ip route flush table "$RT_TABLE_WG" 2>/dev/null
    if (( ALL_VIA_VPS )); then
        # Private/local destinations and the VPS itself fall through to the
        # direct path ("throw" = continue with the next rule)
        for net in "${PRIVATE_NETS[@]}" "${WAN_SUBNETS[@]}" "${VPS_IP}/32"; do
            ip route replace throw "$net" table "$RT_TABLE_WG" 2>/dev/null
        done
        # Kill switch: with no usable tunnel, LAN traffic is dropped instead of
        # leaving with your home IP
        ip route replace unreachable default metric 4000 table "$RT_TABLE_WG" 2>/dev/null
        wg_set_default "${!WAN_IPS[@]}" ||
            warn "All-protocol: tunnel route not set (tunnels missing?) — LAN traffic other than TCP is blocked"
    fi
    log "Routing: per-line tables ${RT_TABLE_START}-$(( RT_TABLE_START + ${#WAN_IPS[@]} - 1 )), failover table ${RT_TABLE_ACTIVE}$( (( ALL_VIA_VPS )) && echo ", tunnel table ${RT_TABLE_WG}")"
}

apply_endpoints() {
    local line addr id i keep have
    # Sync instead of flush: flushing tears down the subflows of every open
    # connection, so a re-run used to drop everything to one line
    while read -r line; do
        [[ -n $line ]] || continue
        addr=${line%% *}
        id=$(awk '{for (i = 1; i < NF; i++) if ($i == "id") {print $(i + 1); exit}}' <<<"$line")
        keep=0
        for i in "${!WAN_IPS[@]}"; do
            if [[ ${WAN_IPS[i]} == "$addr" && $line == *subflow* && $line == *fullmesh* &&
                  " $line " == *" dev ${WAN_INTERFACES[i]} "* ]]; then
                keep=1
            fi
        done
        if (( ! keep )) && [[ -n $id ]]; then
            ip mptcp endpoint delete id "$id" 2>/dev/null && log "MPTCP: removed endpoint ${addr}"
        fi
    done < <(ip mptcp endpoint show 2>/dev/null)
    have=$(ip mptcp endpoint show 2>/dev/null | awk '{print $1}')
    local failed=0
    for i in "${!WAN_IPS[@]}"; do
        if ! grep -qxF "${WAN_IPS[i]}" <<<"$have"; then
            if ! ip mptcp endpoint add "${WAN_IPS[i]}" dev "${WAN_INTERFACES[i]}" subflow fullmesh 2>/dev/null; then
                warn "MPTCP: could not add endpoint ${WAN_IPS[i]} on ${WAN_INTERFACES[i]}"; failed=1
            fi
        fi
    done
    if ! ip mptcp limits set subflow 8 add_addr_accepted 8 2>/dev/null; then
        warn "MPTCP: could not set limits (is MPTCP enabled in this kernel?)"; failed=1
    fi
    (( failed )) || log "MPTCP: ${#WAN_IPS[@]} endpoints (fullmesh), up to 8 subflows per connection"
}

apply_firewall() {
    local net dev i lan=$LAN_SUBNET r4 r6
    # Destinations that never go through the tunnel. Built in a scratch set
    # and swapped in, so a re-run never leaves a gap.
    ipset create "$BYPASS_SET" hash:net -exist
    ipset create "${BYPASS_SET}-new" hash:net -exist
    ipset flush "${BYPASS_SET}-new"
    for net in "${PRIVATE_NETS[@]}" "$LAN_SUBNET" "${WAN_SUBNETS[@]}" "${VPS_IP}/32"; do
        ipset add "${BYPASS_SET}-new" "$net" -exist
    done
    ipset swap "${BYPASS_SET}-new" "$BYPASS_SET"
    ipset destroy "${BYPASS_SET}-new"

    # Own chains, replaced atomically in one iptables-restore. Nothing else
    # in the built-in chains is flushed (port forwards, Docker, VPNs survive).
    r4="*raw
:MPTCP_RAW_PRE - [0:0]
:MPTCP_RAW_OUT - [0:0]
-A MPTCP_RAW_PRE -s ${VPS_IP}/32 -p tcp --sport ${SS_PORT} -j NOTRACK
-A MPTCP_RAW_OUT -d ${VPS_IP}/32 -p tcp --dport ${SS_PORT} -j NOTRACK
"
    if (( ALL_VIA_VPS )); then
        r4+="-A MPTCP_RAW_PRE -s ${VPS_IP}/32 -p udp --sport ${WG_PORT_BASE}:$(( WG_PORT_BASE + 7 )) -j NOTRACK
-A MPTCP_RAW_OUT -d ${VPS_IP}/32 -p udp --dport ${WG_PORT_BASE}:$(( WG_PORT_BASE + 7 )) -j NOTRACK
"
    fi
    r4+="COMMIT
*mangle
:MPTCP_MSS - [0:0]
"
    if (( ALL_VIA_VPS )); then
        r4+="-A MPTCP_MSS -o wgm+ -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu
"
    fi
    r4+="COMMIT
*nat
:MPTCP_REDIR - [0:0]
:MPTCP_SNAT - [0:0]
-A MPTCP_REDIR ! -s ${lan} -j RETURN
"
    if (( DNS_VIA_TUNNEL )); then
        r4+="-A MPTCP_REDIR ! -d ${LAN_IP}/32 -p udp --dport 53 -j REDIRECT --to-ports ${DNS_PORT}
-A MPTCP_REDIR ! -d ${LAN_IP}/32 -p tcp --dport 53 -j REDIRECT --to-ports ${DNS_PORT}
"
    fi
    r4+="-A MPTCP_REDIR -m set --match-set ${BYPASS_SET} dst -j RETURN
-A MPTCP_REDIR -p tcp -j REDIRECT --to-ports ${REDIR_PORT}
"
    # Tunneled flows take their tunnel's address; the VPS NATs them again
    if (( ALL_VIA_VPS )); then
        r4+="-A MPTCP_SNAT -s ${lan} -o wgm+ -j MASQUERADE
"
    fi
    # SNAT for every line, so direct traffic keeps working on whichever line is active
    for i in "${!WAN_IPS[@]}"; do
        r4+="-A MPTCP_SNAT -s ${lan} -o ${WAN_INTERFACES[i]} -j SNAT --to-source ${WAN_IPS[i]}
"
    done
    r4+="COMMIT
*filter
:MPTCP_FWD - [0:0]
"
    if (( BLOCK_QUIC )); then
        r4+="-A MPTCP_FWD -s ${lan} -p udp --dport 443 -m set ! --match-set ${BYPASS_SET} dst -j REJECT --reject-with icmp-port-unreachable
"
    fi
    r4+="-A MPTCP_FWD -s ${lan} -j ACCEPT
-A MPTCP_FWD -d ${lan} -m conntrack --ctstate RELATED,ESTABLISHED,DNAT -j ACCEPT
"
    # Unsolicited traffic from the internet lines (or the tunnels) into the LAN: drop
    for dev in "${WAN_INTERFACES[@]}"; do
        r4+="-A MPTCP_FWD -i ${dev} -d ${lan} -j DROP
"
    done
    r4+="-A MPTCP_FWD -i wgm+ -d ${lan} -j DROP
"
    r4+="COMMIT
"
    if iptables-restore --noflush <<<"$r4"; then
        ensure_jump iptables raw PREROUTING MPTCP_RAW_PRE
        ensure_jump iptables raw OUTPUT MPTCP_RAW_OUT
        ensure_jump iptables mangle FORWARD MPTCP_MSS
        ensure_jump iptables nat PREROUTING MPTCP_REDIR
        ensure_jump iptables nat POSTROUTING MPTCP_SNAT
        ensure_jump iptables filter FORWARD MPTCP_FWD
        log "Firewall: LAN TCP → :${REDIR_PORT}$( (( ALL_VIA_VPS )) && echo ', everything else → tunnels'), SNAT on ${#WAN_IPS[@]} lines$( (( BLOCK_QUIC )) && echo ', QUIC blocked')$( (( DNS_VIA_TUNNEL )) && echo ", DNS → :${DNS_PORT}")"
    else
        err "iptables-restore failed — firewall rules not applied"
    fi

    if command -v ip6tables-restore >/dev/null; then
        r6="*filter
:MPTCP_FWD6 - [0:0]
"
        if (( BLOCK_IPV6 )); then
            r6+="-A MPTCP_FWD6 -i ${LAN_IF} -p tcp -j REJECT --reject-with tcp-reset
-A MPTCP_FWD6 -i ${LAN_IF} -j REJECT --reject-with icmp6-adm-prohibited
"
        fi
        r6+="COMMIT
"
        if ip6tables-restore --noflush <<<"$r6"; then
            ensure_jump ip6tables filter FORWARD MPTCP_FWD6
            (( BLOCK_IPV6 )) && log "Firewall: IPv6 from the LAN rejected (devices fall back to bonded IPv4)"
        fi
    fi
}

apply_cake() {
    local dev=${WAN_INTERFACES[0]} down up
    if [[ ${CAKE_WAN1:-off} == off ]]; then
        if ip link show "$IFB_DEV" >/dev/null 2>&1; then
            tc qdisc del dev "$dev" ingress 2>/dev/null
            tc qdisc del dev "$dev" root 2>/dev/null
            ip link del "$IFB_DEV" 2>/dev/null
            log "WAN1 shaping removed"
        fi
        return 0
    fi
    down=$(( ${CAKE_WAN1%/*} * 95 / 100 )); up=$(( ${CAKE_WAN1#*/} * 95 / 100 ))
    modprobe -q sch_cake 2>/dev/null; modprobe -q ifb 2>/dev/null; modprobe -q act_mirred 2>/dev/null
    ip link add name "$IFB_DEV" type ifb 2>/dev/null
    ip link set "$IFB_DEV" up 2>/dev/null
    tc qdisc del dev "$dev" ingress 2>/dev/null
    if tc qdisc replace dev "$dev" root cake bandwidth "${up}mbit" diffserv4 nat &&
       tc qdisc replace dev "$IFB_DEV" root cake bandwidth "${down}mbit" besteffort nat wash ingress &&
       tc qdisc add dev "$dev" handle ffff: ingress &&
       tc filter add dev "$dev" parent ffff: matchall action mirred egress redirect dev "$IFB_DEV"; then
        log "WAN1 shaping: CAKE ${down}/${up} Mbit/s (95% of line rate) on ${dev}"
    else
        warn "CAKE shaping failed (missing sch_cake? try: apt install linux-modules-extra-$(uname -r))"
        tc qdisc del dev "$dev" ingress 2>/dev/null
        tc qdisc del dev "$dev" root 2>/dev/null
        ip link del "$IFB_DEV" 2>/dev/null
    fi
}

cmd_apply() {
    set +e +o pipefail
    load_conf || { err "No ${CONF} — run router.sh first"; return 1; }
    conf_defaults
    local dev
    log "Applying: ${#WAN_IPS[@]} lines, LAN ${LAN_SUBNET}, VPS ${VPS_IP}:${SS_PORT}"
    sysctl -qw net.mptcp.enabled=1 net.ipv4.ip_forward=1 >/dev/null

    apply_legacy_cleanup
    apply_wireguard
    apply_routing
    apply_endpoints
    apply_firewall
    apply_cake

    echo 32768 > /proc/sys/net/core/rps_sock_flow_entries 2>/dev/null
    for dev in $(printf '%s\n' "${WAN_INTERFACES[@]}" "$LAN_IF" | sort -u); do
        tune_nic "$dev"
    done
    renice_ksoftirqd

    # The watchdog restarts with all lines assumed healthy, matching the
    # freshly rebuilt failover table (at boot it isn't running yet: skip)
    if [[ ${MPTCP_FROM_WATCHDOG:-0} != 1 ]] && systemctl is-active --quiet mptcp-watchdog 2>/dev/null; then
        systemctl --no-block restart mptcp-watchdog.service 2>/dev/null
    fi
    log "Applied at $(date '+%F %T')"
    return 0
}

###############################################################################
# `mptcp-router watchdog` — failover loop
###############################################################################
# These use the `up` array of cmd_watchdog (bash dynamic scoping)
wd_any_up()  { local i; for i in "${!up[@]}"; do (( up[i] )) && return 0; done; return 1; }
wd_primary() { local i; for i in "${!up[@]}"; do if (( up[i] )); then echo "$i"; return; fi; done; echo 0; }

wd_apply_active() {
    # Healthy lines keep their default route, dead ones lose it. If every
    # line looks dead it's more likely the VPS is down: keep them all.
    local i all=0
    wd_any_up || all=1
    for i in "${!WAN_IPS[@]}"; do
        if (( up[i] || all )); then
            ip route replace default via "${WAN_GATEWAYS[i]}" dev "${WAN_INTERFACES[i]}" \
                metric $(( (i + 1) * 10 )) table "$RT_TABLE_ACTIVE" 2>/dev/null
        fi
    done
    for i in "${!WAN_IPS[@]}"; do
        if (( ! up[i] && ! all )); then
            ip route del default via "${WAN_GATEWAYS[i]}" dev "${WAN_INTERFACES[i]}" \
                metric $(( (i + 1) * 10 )) table "$RT_TABLE_ACTIVE" 2>/dev/null
        fi
    done
}

wd_any_tunnel_up() { local i; for i in "${!tup[@]}"; do (( tup[i] )) && return 0; done; return 1; }

wd_apply_wg() {
    # Spread new flows over healthy tunnels only. With none healthy keep them
    # all: traffic is dropped either way, and the kill switch stays closed.
    local i
    local -a ok=()
    for i in "${!tup[@]}"; do (( tup[i] )) && ok+=("$i"); done
    if (( ${#ok[@]} )); then wg_set_default "${ok[@]}"; else wg_set_default "${!tup[@]}"; fi
}

wd_rules_present() {
    iptables -t nat -C PREROUTING -j MPTCP_REDIR 2>/dev/null && iptables -C FORWARD -j MPTCP_FWD 2>/dev/null
}

wd_repair_line() {
    # A link flap can delete a line's routes; put them back so it can recover
    local i=$1 t=$(( RT_TABLE_START + $1 ))
    ip route replace "${WAN_SUBNETS[i]}" dev "${WAN_INTERFACES[i]}" scope link table "$t" 2>/dev/null
    ip route replace default via "${WAN_GATEWAYS[i]}" dev "${WAN_INTERFACES[i]}" table "$t" 2>/dev/null
}

cmd_watchdog() {
    set +e +o pipefail
    load_conf || { err "No ${CONF}"; exit 1; }
    conf_defaults
    local n=${#WAN_IPS[@]} i tick=0 changed tchanged np primary heal_at=0
    local interval=${WATCHDOG_INTERVAL:-1} need=${WATCHDOG_MISSES:-3}
    local -a up=() fails=() oks=() pid=() tup=() tfails=() toks=() tpid=()
    for (( i = 0; i < n; i++ )); do
        up[i]=1; fails[i]=0; oks[i]=0; tup[i]=1; tfails[i]=0; toks[i]=0
    done
    primary=0
    echo "watchdog: pinging ${VPS_IP} out of ${n} line(s)$( (( ALL_VIA_VPS )) && echo " and through ${n} tunnel(s)") every ~${interval}s; down after ${need} misses"

    while :; do
        for (( i = 0; i < n; i++ )); do
            ping -n -q -c 1 -W 1 -I "${WAN_IPS[i]}" "$VPS_IP" >/dev/null 2>&1 &
            pid[i]=$!
            if (( ALL_VIA_VPS )); then
                ping -n -q -c 1 -W 1 -I "wgm$i" "${WG_NET}.$(( 4 * i + 1 ))" >/dev/null 2>&1 &
                tpid[i]=$!
            fi
        done
        changed=0
        for (( i = 0; i < n; i++ )); do
            if wait "${pid[i]}"; then
                fails[i]=0
                (( oks[i] < need )) && oks[i]=$(( oks[i] + 1 ))
                if (( ! up[i] && oks[i] >= need )); then
                    up[i]=1; changed=1
                    echo "WAN$(( i + 1 )) ${WAN_INTERFACES[i]}: back up"
                fi
            else
                oks[i]=0
                (( fails[i] < need )) && fails[i]=$(( fails[i] + 1 ))
                if (( up[i] && fails[i] >= need )); then
                    up[i]=0; changed=1
                    echo "WAN$(( i + 1 )) ${WAN_INTERFACES[i]}: DOWN (no reply from VPS)"
                fi
                (( fails[i] >= need )) && wd_repair_line "$i"
            fi
        done

        tchanged=0
        if (( ALL_VIA_VPS )); then
            for (( i = 0; i < n; i++ )); do
                if wait "${tpid[i]}"; then
                    tfails[i]=0
                    (( toks[i] < need )) && toks[i]=$(( toks[i] + 1 ))
                    if (( ! tup[i] && toks[i] >= need )); then
                        tup[i]=1; tchanged=1
                        echo "Tunnel wgm$i (${WAN_INTERFACES[i]}): back up"
                    fi
                else
                    toks[i]=0
                    (( tfails[i] < need )) && tfails[i]=$(( tfails[i] + 1 ))
                    if (( tup[i] && tfails[i] >= need )); then
                        tup[i]=0; tchanged=1
                        echo "Tunnel wgm$i (${WAN_INTERFACES[i]}): DOWN"
                        # Flows NATed to this tunnel's address can't move; drop
                        # them so they restart on a working tunnel
                        command -v conntrack >/dev/null &&
                            conntrack -D --reply-dst "${WG_NET}.$(( 4 * i + 2 ))" >/dev/null 2>&1
                    fi
                fi
            done
            if (( tchanged || tick % 15 == 0 )); then
                wd_apply_wg
                if (( tchanged )) && ! wd_any_tunnel_up; then
                    echo "No tunnel answers — LAN stays offline (no leak of your home IP) until the VPS is back"
                fi
            fi
        fi

        if (( changed || tick % 15 == 0 )); then
            wd_apply_active
            np=$(wd_primary)
            if (( np != primary )); then
                echo "Direct traffic + new tunnel connections: WAN$(( primary + 1 )) → WAN$(( np + 1 )) (${WAN_INTERFACES[np]})"
                # Flows NATed to the old line's address can't move; drop them
                # so they re-establish on the new line
                command -v conntrack >/dev/null && conntrack -D --reply-dst "${WAN_IPS[primary]}" >/dev/null 2>&1
                primary=$np
            fi
            if (( changed )) && ! wd_any_up; then
                echo "No line reaches the VPS (VPS down, or it drops ping?) — keeping all routes"
            fi
        fi

        # Self-heal: a firewall reload (ufw, iptables-restore) wipes our jumps.
        # If re-applying doesn't fix it, back off for 5 minutes instead of
        # retrying (and logging) every few seconds.
        if (( tick >= heal_at && tick % 15 == 0 )) && ! wd_rules_present; then
            echo "Tunnel firewall rules missing — re-applying"
            ( MPTCP_FROM_WATCHDOG=1 cmd_apply )
            wd_apply_active
            (( ALL_VIA_VPS )) && wd_apply_wg
            if ! wd_rules_present; then
                echo "Re-applying didn't restore the firewall rules; next try in 5 minutes"
                heal_at=$(( tick + 300 ))
            fi
        fi

        tick=$(( tick + 1 ))
        sleep "$interval"
    done
}

###############################################################################
# `mptcp-router status`
###############################################################################
cmd_status() {
    set +e +o pipefail
    load_conf || { err "No ${CONF} — run router.sh first"; exit 1; }
    conf_defaults
    local i rtt c s
    echo -e "${BOLD}Lines${NC} (ping ${VPS_IP} out of each WAN):"
    for i in "${!WAN_IPS[@]}"; do
        rtt=$(ping -n -q -c 3 -i 0.2 -W 1 -I "${WAN_IPS[i]}" "$VPS_IP" 2>/dev/null |
              awk -F/ '/^(rtt|round-trip)/ {printf "%.1f ms", $5}') || true
        c=$(ss -Htn state established src "${WAN_IPS[i]}" dst "$VPS_IP" 2>/dev/null | wc -l) || c=0
        printf "  WAN%-2d %-12s %-16s %-12s %s tunnel subflows\n" "$(( i + 1 ))" "${WAN_INTERFACES[i]}" \
            "${WAN_IPS[i]}" "${rtt:-NO REPLY}" "$c"
    done
    if (( ALL_VIA_VPS )); then
        local now hs age rx tx
        now=$(date +%s)
        echo -e "\n${BOLD}All-protocol tunnels${NC} (UDP, ping and everything except TCP):"
        for i in "${!WAN_IPS[@]}"; do
            rtt=$(ping -n -q -c 3 -i 0.2 -W 1 -I "wgm$i" "${WG_NET}.$(( 4 * i + 1 ))" 2>/dev/null |
                  awk -F/ '/^(rtt|round-trip)/ {printf "%.1f ms", $5}')
            hs=$(wg show "wgm$i" latest-handshakes 2>/dev/null | awk '{print $2; exit}')
            if [[ -n $hs && $hs != 0 ]]; then age="handshake $(( now - hs ))s ago"; else age="no handshake yet"; fi
            read -r rx tx < <(wg show "wgm$i" transfer 2>/dev/null | awk '{print $2, $3; exit}')
            printf "  wgm%-2d %-12s weight %-4s %-12s %-24s ↓%s ↑%s\n" "$i" "${WAN_INTERFACES[i]}" \
                "$(wg_weight "$i")" "${rtt:-NO REPLY}" "$age" \
                "$(numfmt --to=iec "${rx:-0}" 2>/dev/null || echo "${rx:-0}")" \
                "$(numfmt --to=iec "${tx:-0}" 2>/dev/null || echo "${tx:-0}")"
        done
        echo -e "\n${BOLD}Tunnel table ${RT_TABLE_WG}${NC} (each new LAN flow is hashed to one tunnel):"
        ip route show table "$RT_TABLE_WG" 2>/dev/null | grep -v '^throw' | sed 's/^/  /'
    fi
    echo -e "\n${BOLD}Failover table ${RT_TABLE_ACTIVE}${NC} (lowest metric = the line in use for direct traffic + new TCP-tunnel connections):"
    ip route show table "$RT_TABLE_ACTIVE" 2>/dev/null | sed 's/^/  /'
    echo -e "\n${BOLD}MPTCP endpoints:${NC}"
    ip mptcp endpoint show 2>/dev/null | sed 's/^/  /'
    echo -e "\n${BOLD}Services:${NC}"
    for s in sslocal-mptcp mptcp-routing mptcp-watchdog; do
        printf "  %-16s %s\n" "$s" "$(systemctl is-active "$s" 2>/dev/null)"
    done
    echo -e "\n${BOLD}Recent watchdog events:${NC}"
    journalctl -u mptcp-watchdog -n 5 --no-pager -o short-iso 2>/dev/null | grep -v '^-- ' | sed 's/^/  /'
}

###############################################################################
# Install / reconfigure
###############################################################################
configure() {
    local adv=0 i j dev cidr si list d_ip d_gw d_net lan_cidr saved_pw="" label=""
    local saved_lan_if=$LAN_IF lan_guess=$LAN_IF wan_guess
    local -a cands=() g=() new_ifs=() n_ips=() n_gws=() n_nets=() n_speeds=() d_speeds=()
    local -a s_ifs=("${WAN_INTERFACES[@]}") s_ips=("${WAN_IPS[@]}")
    local -a s_gws=("${WAN_GATEWAYS[@]}") s_nets=("${WAN_SUBNETS[@]}") s_speeds=("${WAN_SPEEDS[@]}")

    banner "Settings"
    if [[ -r $CONF ]] && (( ! ASSUME_YES )); then
        echo -e "${DIM}Saved settings found — press Enter to keep each one.${NC}\n"
    fi
    (( ASSUME_YES )) || show_ifaces
    mapfile -t cands < <(candidate_ifaces)

    # ── VPS ──
    ask VPS_IP "VPS public IPv4 address" "$VPS_IP" is_ipv4
    ask SS_PORT "Tunnel port (as set on the VPS)" "$SS_PORT" is_port
    SS_PORT=$(( 10#$SS_PORT ))
    if [[ -r $SS_CONF ]]; then saved_pw=$(jq -r '.password // empty' "$SS_CONF" 2>/dev/null) || saved_pw=""; fi
    if [[ -n $ARG_PASSWORD ]]; then label="from command line"; elif [[ -n $saved_pw ]]; then label="saved"; fi
    ask SS_PASSWORD "Password printed at the end of vps.sh" "${ARG_PASSWORD:-$saved_pw}" "" "$label"

    # ── LAN ──
    if [[ -z $lan_guess ]]; then
        for dev in "${cands[@]}"; do
            if [[ -z $(iface_gateway "$dev") ]]; then lan_guess=$dev; break; fi
        done
    fi
    ask LAN_IF "LAN interface (your home network side)" "$lan_guess" is_iface
    lan_cidr=$(iface_cidr "$LAN_IF") || lan_cidr=""
    if [[ $LAN_IF == "$saved_lan_if" && -n $LAN_IP ]]; then
        d_ip=$LAN_IP; d_net=$LAN_SUBNET
    else
        d_ip=${lan_cidr%/*}; d_net=""
        if [[ -n $lan_cidr ]]; then d_net=$(cidr_network "$lan_cidr"); fi
    fi
    ask LAN_IP "This router's LAN address" "$d_ip" is_ipv4
    ask LAN_SUBNET "LAN subnet" "$d_net" is_cidr
    LAN_SUBNET=$(cidr_network "$LAN_SUBNET")

    # ── WAN lines ──
    hint "\nPut your lowest-latency, most reliable line first. WAN1 carries the first"
    hint "subflow of every new connection (and, unless everything goes via the VPS, DNS, games and calls)."
    wan_guess="${s_ifs[*]}"
    if [[ -z $wan_guess ]]; then
        for dev in "${cands[@]}"; do
            if [[ $dev != "$LAN_IF" ]]; then g+=("$dev"); fi
        done
        wan_guess="${g[*]}"
    fi
    ask list "WAN interfaces, best line first (space-separated)" "$wan_guess" is_wan_list
    read -ra new_ifs <<<"$list"
    for i in "${!new_ifs[@]}"; do
        dev=${new_ifs[i]}; si=""
        for j in "${!s_ifs[@]}"; do
            if [[ ${s_ifs[j]} == "$dev" ]]; then si=$j; fi
        done
        d_speeds[i]=1000
        if [[ -n $si ]]; then
            d_ip=${s_ips[si]}; d_gw=${s_gws[si]}; d_net=${s_nets[si]}
            if [[ -n ${s_speeds[si]:-} ]]; then d_speeds[i]=${s_speeds[si]}; fi
        else
            cidr=$(iface_cidr "$dev") || cidr=""
            d_ip=${cidr%/*}; d_net=""
            if [[ -n $cidr ]]; then d_net=$(cidr_network "$cidr"); fi
            d_gw=$(iface_gateway "$dev" "$d_net")
        fi
        (( ASSUME_YES )) || echo -e "${BOLD}WAN$(( i + 1 )): ${dev}${NC}" >/dev/tty
        ask "n_ips[$i]"  "  this router's address on ${dev}" "$d_ip" is_ipv4
        ask "n_nets[$i]" "  subnet on ${dev}" "$d_net" is_cidr
        n_nets[i]=$(cidr_network "${n_nets[i]}")
        ask "n_gws[$i]"  "  gateway (ISP modem/router) on ${dev}" "$d_gw" is_ipv4
    done
    WAN_INTERFACES=("${new_ifs[@]}"); WAN_IPS=("${n_ips[@]}")
    WAN_GATEWAYS=("${n_gws[@]}");     WAN_SUBNETS=("${n_nets[@]}")

    # ── Options ──
    (( ASSUME_YES )) || banner "Options"
    hint "All-protocol mode: besides TCP, everything else (UDP, ping, games, calls, VPN apps)"
    hint "also leaves through the VPS, over one WireGuard tunnel per line. Every device then"
    hint "shows the VPS's IP for every protocol. Separate UDP flows spread over all lines (one"
    hint "flow stays on one line). Games and calls get the VPS's extra latency. If the VPS is"
    hint "unreachable the LAN goes offline instead of leaking your home IP."
    hint "Needs this version of vps.sh on the VPS, with UDP ${WG_PORT_BASE}-$(( WG_PORT_BASE + 7 )) open."
    ask_yn ALL_VIA_VPS "Send ALL traffic through the VPS?" "$ALL_VIA_VPS"
    WAN_SPEEDS=()
    if (( ALL_VIA_VPS )); then
        hint "\nLine download speeds decide how many UDP flows each line gets (only the ratio matters)."
        for i in "${!WAN_INTERFACES[@]}"; do
            ask "n_speeds[$i]" "WAN$(( i + 1 )) (${WAN_INTERFACES[i]}) download speed in Mbit/s" "${d_speeds[i]}" is_speed
            n_speeds[i]=$(( 10#${n_speeds[i]} ))
        done
        WAN_SPEEDS=("${n_speeds[@]}")
        hint "\nQUIC (HTTP/3) is UDP: it now exits at the VPS too, but one QUIC download stays on"
        hint "one line. Blocking it makes browsers use TCP, which spreads one download over all lines."
    else
        hint "\nQUIC (HTTP/3) runs over UDP, so it skips the tunnel and uses WAN1 alone —"
        hint "that's most YouTube/Google/Cloudflare traffic. Blocking it makes browsers use TCP, which gets bonded."
    fi
    ask_yn BLOCK_QUIC "Block QUIC (UDP 443) from the LAN?" "$BLOCK_QUIC"
    hint "\nThe tunnels carry IPv4 only. Any IPv6 your devices have would skip them."
    ask_yn BLOCK_IPV6 "Reject IPv6 from the LAN so devices use IPv4?" "$BLOCK_IPV6"
    if (( ALL_VIA_VPS )); then
        DNS_VIA_TUNNEL=0   # DNS already goes through the tunnels
    else
        hint "\nYour traffic exits at the VPS, but DNS answers are picked for your home line,"
        hint "so CDNs can hand out servers that are far from the VPS. Tunneled DNS fixes that"
        hint "and keeps DNS up if WAN1 dies. Queries to this router itself are left alone."
        ask_yn DNS_VIA_TUNNEL "Send LAN DNS through the tunnel?" "$DNS_VIA_TUNNEL"
    fi
    hint "\nDuring a big download WAN1's queue fills up and adds lag to everything on it."
    hint "CAKE shaping (at 95% of the speed you enter) prevents that; it costs CPU above ~1 Gbit/s."
    ask CAKE_WAN1 "WAN1 speed for latency shaping as DOWN/UP Mbit/s (e.g. 1000/500), or 'off'" "$CAKE_WAN1" is_cake
    hint ""
    ask_yn adv "Change advanced settings (cipher, ports, DNS upstream, routing tables)?" 0
    if (( adv )); then
        ask SS_METHOD "Cipher (same as the VPS: ${SS_METHODS[*]})" "$SS_METHOD" is_method
        ask REDIR_PORT "Local port for redirected TCP" "$REDIR_PORT" is_port
        ask DNS_PORT "Local port for tunneled DNS" "$DNS_PORT" is_port
        ask DNS_UPSTREAM "DNS server queried from the VPS" "$DNS_UPSTREAM" is_ipv4
        ask WG_PORT_BASE "First WireGuard port on the VPS (same as in vps.sh)" "$WG_PORT_BASE" is_wg_base
        ask RT_TABLE_START "First per-line routing table number" "$RT_TABLE_START" is_table
        ask RT_TABLE_ACTIVE "Failover routing table number" "$RT_TABLE_ACTIVE" is_table
        ask RT_TABLE_WG "Tunnel routing table number" "$RT_TABLE_WG" is_table
    fi
    REDIR_PORT=$(( 10#$REDIR_PORT )); DNS_PORT=$(( 10#$DNS_PORT )); WG_PORT_BASE=$(( 10#$WG_PORT_BASE ))
    RT_TABLE_START=$(( 10#$RT_TABLE_START )); RT_TABLE_ACTIVE=$(( 10#$RT_TABLE_ACTIVE ))
    RT_TABLE_WG=$(( 10#$RT_TABLE_WG ))
}

validate_config() {
    local i j n=${#WAN_IPS[@]} bad=0
    if [[ " ${WAN_INTERFACES[*]} " == *" $LAN_IF "* ]]; then
        err "LAN interface ${LAN_IF} is also listed as a WAN"; bad=1
    fi
    in_subnet "$LAN_IP" "$LAN_SUBNET" || warn "LAN address ${LAN_IP} is outside ${LAN_SUBNET}"
    ip -4 -o addr show dev "$LAN_IF" 2>/dev/null | grep -qF " ${LAN_IP}/" ||
        warn "${LAN_IP} isn't on ${LAN_IF} right now; sslocal listens on it and will keep retrying"
    for (( i = 0; i < n; i++ )); do
        in_subnet "${WAN_GATEWAYS[i]}" "${WAN_SUBNETS[i]}" ||
            warn "WAN$(( i + 1 )): gateway ${WAN_GATEWAYS[i]} is outside ${WAN_SUBNETS[i]}"
        ip -4 -o addr show dev "${WAN_INTERFACES[i]}" 2>/dev/null | grep -qF " ${WAN_IPS[i]}/" ||
            warn "WAN$(( i + 1 )): ${WAN_IPS[i]} isn't on ${WAN_INTERFACES[i]} right now (that line can't carry subflows until it is)"
        for (( j = i + 1; j < n; j++ )); do
            if [[ ${WAN_IPS[i]} == "${WAN_IPS[j]}" ]]; then err "WAN$(( i + 1 )) and WAN$(( j + 1 )) have the same address"; bad=1; fi
        done
    done
    if (( RT_TABLE_ACTIVE >= RT_TABLE_START && RT_TABLE_ACTIVE < RT_TABLE_START + n )); then
        err "Failover table ${RT_TABLE_ACTIVE} overlaps the per-line tables ${RT_TABLE_START}-$(( RT_TABLE_START + n - 1 ))"; bad=1
    fi
    if (( RT_TABLE_WG == RT_TABLE_ACTIVE || (RT_TABLE_WG >= RT_TABLE_START && RT_TABLE_WG < RT_TABLE_START + n) )); then
        err "Tunnel table ${RT_TABLE_WG} overlaps another routing table"; bad=1
    fi
    if (( RT_TABLE_START + n - 1 > 252 )); then err "Per-line tables would go past 252"; bad=1; fi
    if (( REDIR_PORT == DNS_PORT )); then err "Redirect port and DNS port must differ"; bad=1; fi
    if (( n == 1 )); then warn "Only one WAN line: the tunnel works, but there is nothing to bond"; fi
    if (( bad )); then exit 1; fi
}

show_plan() {
    local i
    echo -e "${BOLD}Summary${NC}"
    printf "  %-6s %s:%s  (%s)\n" VPS "$VPS_IP" "$SS_PORT" "$SS_METHOD"
    printf "  %-6s %-12s %-16s %s\n" LAN "$LAN_IF" "$LAN_IP" "$LAN_SUBNET"
    for i in "${!WAN_IPS[@]}"; do
        printf "  %-6s %-12s %-16s %-19s gw %s\n" "WAN$(( i + 1 ))" "${WAN_INTERFACES[i]}" \
            "${WAN_IPS[i]}" "${WAN_SUBNETS[i]}" "${WAN_GATEWAYS[i]}"
    done
    if (( ALL_VIA_VPS )); then
        printf "  All traffic via VPS: yes — UDP/other flows shared by speed: %s Mbit/s\n" "$(IFS=/; echo "${WAN_SPEEDS[*]}")"
    else
        printf "  All traffic via VPS: no — only TCP is tunneled\n"
    fi
    printf "  QUIC blocked: %s   IPv6 rejected: %s   DNS via tunnel: %s   WAN1 shaping: %s\n" \
        "$(yesno "$BLOCK_QUIC")" "$(yesno "$BLOCK_IPV6")" \
        "$( (( ALL_VIA_VPS )) && echo 'yes (all-protocol)' || yesno "$DNS_VIA_TUNNEL")" "$CAKE_WAN1"
}

write_sysctl() {
    local page mem_pages tcp_mem
    page=$(getconf PAGESIZE 2>/dev/null || echo 4096)
    mem_pages=$(( $(awk '/^MemTotal:/ {print $2}' /proc/meminfo) * 1024 / page ))
    # Total TCP memory scaled to RAM (min 1/16, pressure 1/8, max 1/4)
    tcp_mem="$(( mem_pages / 16 )) $(( mem_pages / 8 )) $(( mem_pages / 4 ))"

    cat > "$SYSCTL_CONF" <<EOF
# Written by router.sh — re-running the script rewrites this file.
net.mptcp.enabled=1
net.ipv4.ip_forward=1

# ── Failover: ignore routes whose link has no carrier ──
net.ipv4.conf.all.ignore_routes_with_linkdown=1
net.ipv4.conf.default.ignore_routes_with_linkdown=1
# Keep sslocal's ports out of the ephemeral range (else a restart can fail)
net.ipv4.ip_local_reserved_ports=${REDIR_PORT},${DNS_PORT}
# All-protocol tunnels: pick a tunnel per flow (addresses + ports), not per host
net.ipv4.fib_multipath_hash_policy=1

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
# RFC 5382: idle established connections must survive at least 2 h 4 min.
# At 600 s, push-notification and SSH connections that sat idle lost their
# redirect mapping and were reset.
-net.netfilter.nf_conntrack_tcp_timeout_established=7440
EOF
    printf 'tcp_bbr\nnf_conntrack\n' > /etc/modules-load.d/mptcp-tunnel.conf
    modprobe -q tcp_bbr 2>/dev/null || true
    modprobe -q nf_conntrack 2>/dev/null || true
    apply_sysctl_file "$SYSCTL_CONF"
    log "Kernel tuning written to ${SYSCTL_CONF} and applied"
}

write_ss_config() {
    local fo=false locals
    kernel_at_least 6 2 && fo=true
    locals=$(jq -n --arg ip "$LAN_IP" --argjson port "$REDIR_PORT" \
        '[{local_address: $ip, local_port: $port, protocol: "redir", tcp_redir: "redirect"}]')
    if (( DNS_VIA_TUNNEL )); then
        locals=$(jq --arg ip "$LAN_IP" --argjson port "$DNS_PORT" --arg up "$DNS_UPSTREAM" \
            '. + [{local_address: $ip, local_port: $port, protocol: "dns", mode: "tcp_and_udp",
                   local_dns_address: $up, local_dns_port: 53,
                   remote_dns_address: $up, remote_dns_port: 53}]' <<<"$locals")
    fi
    install -d -m 755 /etc/shadowsocks-rust
    jq -n --argjson locals "$locals" --arg server "$VPS_IP" --argjson sport "$SS_PORT" \
          --arg pw "$SS_PASSWORD" --arg m "$SS_METHOD" --argjson fo "$fo" '{
        locals: $locals, server: $server, server_port: $sport, password: $pw, method: $m,
        mptcp: true, no_delay: true, keep_alive: 15, fast_open: $fo }' > "$SS_CONF.tmp"
    chmod 600 "$SS_CONF.tmp"; mv "$SS_CONF.tmp" "$SS_CONF"
    log "sslocal config: REDIR on ${LAN_IP}:${REDIR_PORT}$( (( DNS_VIA_TUNNEL )) && echo ", DNS on ${LAN_IP}:${DNS_PORT}"), MPTCP$( [[ $fo == true ]] && echo ' + TCP Fast Open')"
}

install_self() {
    local src
    src=$(readlink -f "${BASH_SOURCE[0]}")
    if [[ ! -f $src ]]; then
        err "Can't copy this script (piped?). Save it to a file and run: sudo bash router.sh"
        exit 1
    fi
    [[ $src -ef $SELF_DST ]] || install -m 755 "$src" "$SELF_DST"
    cat > /usr/local/bin/mptcp-setup.sh <<EOF
#!/bin/bash
# Shortcut kept from older versions: same as 'mptcp-router apply'
exec ${SELF_DST} apply "\$@"
EOF
    chmod 755 /usr/local/bin/mptcp-setup.sh
}

write_units() {
    cat > /etc/systemd/system/mptcp-routing.service <<EOF
[Unit]
Description=MPTCP tunnel: routing, firewall and NIC tuning
After=network-online.target
Wants=network-online.target
Before=sslocal-mptcp.service mptcp-watchdog.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${SELF_DST} apply

[Install]
WantedBy=multi-user.target
EOF

    cat > /etc/systemd/system/sslocal-mptcp.service <<EOF
[Unit]
Description=MPTCP tunnel client (shadowsocks-rust sslocal, REDIR mode)
After=network-online.target mptcp-routing.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/local/bin/sslocal -c ${SS_CONF}
Restart=always
RestartSec=2
LimitNOFILE=1048576
Nice=-5

[Install]
WantedBy=multi-user.target
EOF

    cat > /etc/systemd/system/mptcp-watchdog.service <<EOF
[Unit]
Description=MPTCP tunnel: line health checks + failover
After=mptcp-routing.service
Wants=mptcp-routing.service

[Service]
Type=simple
ExecStart=${SELF_DST} watchdog
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable mptcp-routing sslocal-mptcp mptcp-watchdog >/dev/null 2>&1
    log "Services: sslocal-mptcp, mptcp-routing, mptcp-watchdog (enabled at boot)"
}

cleanup_legacy() {
    local i
    if [[ -e /etc/systemd/system/rps-persist.service ]]; then
        systemctl disable --now rps-persist >/dev/null 2>&1 || true
        rm -f /etc/systemd/system/rps-persist.service
        log "Removed old rps-persist.service (now part of mptcp-routing)"
    fi
    rm -f /usr/local/bin/apply-rps.sh
    if [[ -e /etc/sysctl.d/91-router-optimize.conf ]]; then
        rm -f /etc/sysctl.d/91-router-optimize.conf
        log "Removed old 91-router-optimize.conf (merged into 90-mptcp.conf)"
    fi
    if systemctl is-active --quiet sing-box 2>/dev/null; then
        warn "Stopping sing-box (replaced by this tunnel)"
        systemctl disable --now sing-box >/dev/null 2>&1 || true
    fi
    ip link del tun-mptcp 2>/dev/null || true
    # Table names for `ip route show table wan1` (cosmetic)
    install -d /etc/iproute2/rt_tables.d
    {
        echo "# Written by router.sh"
        echo "${RT_TABLE_ACTIVE} wanactive"
        for i in "${!WAN_IPS[@]}"; do echo "$(( RT_TABLE_START + i )) wan$(( i + 1 ))"; done
    } > /etc/iproute2/rt_tables.d/mptcp.conf
}

setup_ufw() {
    if command -v ufw >/dev/null && ufw status 2>/dev/null | grep -q '^Status: active'; then
        ufw allow in on "$LAN_IF" from "$LAN_SUBNET" >/dev/null
        # Tunnel replies skip conntrack, so UFW has to allow them statelessly
        ufw allow proto tcp from "$VPS_IP" port "$SS_PORT" to any >/dev/null
        ufw allow proto udp from "$VPS_IP" port "$SS_PORT" to any >/dev/null
        if (( ALL_VIA_VPS )); then
            ufw allow proto udp from "$VPS_IP" port "${WG_PORT_BASE}:$(( WG_PORT_BASE + 7 ))" to any >/dev/null
        fi
        log "UFW: allowed the LAN and tunnel replies from ${VPS_IP}"
    fi
}

start_sslocal() {
    systemctl restart sslocal-mptcp
    sleep 2
    if systemctl is-active --quiet sslocal-mptcp; then log "sslocal-mptcp is running"; return 0; fi
    if (( DNS_VIA_TUNNEL )); then
        warn "sslocal failed with DNS-through-tunnel on; retrying without it"
        journalctl -u sslocal-mptcp -n 8 --no-pager || true
        DNS_VIA_TUNNEL=0
        save_conf; write_ss_config
        ( cmd_apply ) >/dev/null
        systemctl restart sslocal-mptcp
        sleep 2
        if systemctl is-active --quiet sslocal-mptcp; then
            log "sslocal-mptcp is running (DNS through the tunnel turned off)"; return 0
        fi
    fi
    err "sslocal-mptcp failed to start:"
    journalctl -u sslocal-mptcp -n 20 --no-pager || true
    exit 1
}

# All-protocol mode drops LAN traffic when no tunnel works (kill switch). If
# the VPS side isn't set up, that would leave the LAN without UDP/DNS, so
# check right away and offer to turn the mode off.
verify_tunnels() {
    (( ALL_VIA_VPS )) || return 0
    local t i off=1
    for t in 1 2 3 4 5 6 7 8 9 10; do
        for i in "${!WAN_IPS[@]}"; do
            if ping -n -q -c 1 -W 1 -I "wgm$i" "${WG_NET}.$(( 4 * i + 1 ))" >/dev/null 2>&1; then
                log "All-protocol tunnels answer (checked wgm$i)"
                return 0
            fi
        done
        sleep 1
    done
    err "No all-protocol tunnel answers. On the VPS: run this version of vps.sh with the"
    err "all-protocol tunnel enabled, and open UDP ${WG_PORT_BASE}-$(( WG_PORT_BASE + 7 )) in your provider's firewall."
    if (( ASSUME_YES )); then
        warn "Turning all-protocol mode off so the LAN keeps UDP/DNS. Re-run router.sh once the VPS is ready."
    else
        ask_yn off "Turn all-protocol mode off for now (otherwise UDP and DNS stay blocked)?" 1
    fi
    if (( off )); then
        ALL_VIA_VPS=0
        save_conf
        ( cmd_apply ) >/dev/null
        systemctl restart mptcp-watchdog
        warn "All-protocol mode is off; only TCP goes through the VPS"
    fi
}

persist_rules() {
    # The boot service rebuilds every rule, so persistence is optional. Older
    # versions installed netfilter-persistent, and its saved rules referenced
    # the ipset without saving it, so the restore failed at boot. Save both.
    if command -v netfilter-persistent >/dev/null; then
        install_pkgs ipset-persistent || warn "Couldn't install ipset-persistent"
        netfilter-persistent save >/dev/null 2>&1 && log "Saved rules + ipset for netfilter-persistent"
    fi
}

cmd_install() {
    need_root
    kernel_at_least 5 6 || { err "Kernel ${KVER} is too old: MPTCP needs 5.6+"; exit 1; }
    if (( ! ASSUME_YES )) && ! { : </dev/tty; } 2>/dev/null; then
        err "No terminal to ask questions on. Run it interactively, or with --yes after a first run."
        exit 1
    fi

    banner "MPTCP tunnel — router setup"
    log "Kernel ${KVER}, ${NCPU} CPU cores"
    kernel_at_least 6 2 || warn "Kernel < 6.2: TCP Fast Open over MPTCP stays off (upgrade to save a round trip per connection)"
    load_conf || true
    conf_defaults

    configure
    validate_config
    echo
    show_plan
    if (( ! ASSUME_YES )); then
        local go=1
        ask_yn go "Apply these settings?" 1
        if (( ! go )); then warn "Nothing changed."; exit 0; fi
    fi
    save_conf

    banner "Packages"
    install_pkgs iproute2 iputils-ping curl jq openssl iptables ipset ethtool sysstat conntrack xz-utils iperf3 wireguard-tools

    banner "shadowsocks-rust"
    if [[ -x /usr/local/bin/sslocal ]] && /usr/local/bin/sslocal --version &>/dev/null; then
        log "sslocal already installed: $(/usr/local/bin/sslocal --version 2>/dev/null)"
    else
        install_ssrust sslocal
    fi

    banner "Kernel tuning"
    write_sysctl

    banner "Tunnel client config"
    write_ss_config

    banner "Boot persistence"
    install_self
    cleanup_legacy
    write_units
    setup_ufw

    banner "Routing, firewall, NIC tuning"
    ( cmd_apply )

    banner "Starting services"
    start_sslocal
    systemctl restart mptcp-watchdog
    log "mptcp-watchdog is running (failover in ~3–6 s when a line dies)"
    verify_tunnels
    persist_rules

    banner "VM health"
    check_steal

    banner "Status"
    sleep 1
    ( cmd_status )

    banner "Router ready ✅"
    echo -e "${BOLD}┌─────────────────────────────────────────────────────────────${NC}"
    echo -e "${BOLD}│${NC}  1. From a LAN device: ${CYAN}curl ifconfig.me${NC} → should print ${VPS_IP}"
    if (( ALL_VIA_VPS )); then
        echo -e "${BOLD}│${NC}     UDP too: ${CYAN}nslookup myip.opendns.com resolver1.opendns.com${NC} → ${VPS_IP}"
    fi
    echo -e "${BOLD}│${NC}  2. Health, routes, subflows: ${CYAN}sudo mptcp-router status${NC}"
    echo -e "${BOLD}│${NC}  3. Re-apply everything:      ${CYAN}sudo mptcp-router apply${NC}"
    echo -e "${BOLD}│${NC}  4. Change settings:          ${CYAN}sudo bash router.sh${NC}"
    echo -e "${BOLD}│${NC}  5. Emergency off (direct):   ${CYAN}sudo iptables -t nat -F MPTCP_REDIR${NC}"
    if (( DNS_VIA_TUNNEL )); then
        echo -e "${BOLD}│${NC}"
        echo -e "${BOLD}│${NC}  ${YELLOW}DNS:${NC} queries to outside resolvers now go through the tunnel. If LAN"
        echo -e "${BOLD}│${NC}  devices use this router (${LAN_IP}) as their DNS server, point that"
        echo -e "${BOLD}│${NC}  server's upstream at ${CYAN}${LAN_IP}#${DNS_PORT}${NC} to tunnel its lookups too."
    fi
    echo -e "${BOLD}└─────────────────────────────────────────────────────────────${NC}"
}

usage() {
    cat <<EOF
Usage: sudo bash router.sh [--yes] ["<PASSWORD>"]   install / reconfigure
       sudo mptcp-router apply      re-apply routing, firewall, tuning (runs at boot)
       sudo mptcp-router status     line health, failover routes, subflows
       mptcp-router watchdog        failover loop (started by systemd)

  -y, --yes   reuse the saved answers in ${CONF} without asking
EOF
}

main() {
    local cmd=install
    while (( $# )); do
        case $1 in
            -y|--yes)  ASSUME_YES=1 ;;
            -h|--help) usage; exit 0 ;;
            apply|status|watchdog) cmd=$1 ;;
            -*)        err "Unknown option: $1"; usage; exit 1 ;;
            *)         ARG_PASSWORD=$1 ;;
        esac
        shift
    done
    case $cmd in
        install)  cmd_install ;;
        apply)    need_root; cmd_apply ;;
        status)   need_root; cmd_status ;;
        watchdog) need_root; cmd_watchdog ;;
    esac
}

main "$@"
