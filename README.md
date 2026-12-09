# mptcp — Combine Multiple Internet Lines Into One Fast Pipe

Have 2–8 internet connections at home (DSL + 4G + Starlink, …) and want your
downloads to use **all of them at once**? These 2 scripts set that up for you.

## How it works (the short version)

Your home router opens encrypted tunnels to a small server (VPS) on the
internet, which sends your traffic down **all your internet lines
simultaneously** and puts it back together at the other end. Websites, games
and everything else only see the server's address.

```
Your devices → Home router →  line 1 ─┐
                              line 2 ─┼→  VPS  → Internet
                              line 3 ─┘
```

- **TCP** (browsing, downloads, uploads, streaming) is bonded packet by
  packet: even a **single download uses the sum of your lines**.
- **Everything else** (UDP, ping, games, calls, VPN apps) goes through the
  VPS too, over one tunnel per line. Separate flows are spread over all
  lines by line speed, so many flows together use all of them, but one
  single UDP flow stays on one line. This is *all-protocol mode*, on by
  default; turn it off and non-TCP traffic goes direct out line 1 instead.
- **If a line dies**, the router notices within a few seconds and moves
  everything off it, and back when it recovers.
- **No leaks:** in all-protocol mode, if the VPS is unreachable your LAN goes
  offline rather than showing your home IP.

Built on [MPTCP](https://www.mptcp.dev/) (Linux's multipath TCP) +
[shadowsocks-rust](https://github.com/shadowsocks/shadowsocks-rust) for TCP,
and [WireGuard](https://www.wireguard.com/) for everything else. Tested on
Ubuntu with Linux kernel 6.8.

## What you need

| | Minimum | Recommended |
|---|---|---|
| **VPS** (the server) | 2 CPU cores, 2 GB RAM, close to your home | 4+ CPU cores, 4 GB RAM, 2+ Gbps port |
| **Home router** (a PC running Ubuntu) | 4 cores with AES support, 4 GB RAM | Anything modern, e.g. i5/i7, 8–16 GB RAM |
| **Both machines** | Linux kernel 5.6+, root access | Kernel 6.2+ (enables TCP Fast Open), Ubuntu 22.04/24.04 |

Check your kernel with `uname -r`. Check AES support with
`grep -m1 aes /proc/cpuinfo` (you want to see a line back — it makes
encryption ~2× cheaper).

If your VPS provider has a firewall in its control panel, open **TCP 8389**
and **UDP 51820–51827** there (the defaults; the script prints yours).

## Setup: 2 commands

**1. On the VPS:**

```bash
sudo bash vps.sh
```

It asks 3 quick questions (network interface, tunnel port, all-protocol
tunnel on/off; Enter accepts the suggestion) and prints a **password** at
the end. Copy it. That one password is all the router needs: the
all-protocol tunnel's keys are derived from it.

**2. On the home router:**

```bash
sudo bash router.sh
```

It lists your network interfaces and asks for:

1. The **VPS address**, the port and the **password** from step 1.
2. Your **LAN** interface (the home network side). Its address and subnet
   are filled in for you.
3. Your **WAN** interfaces (one per internet line), **best line first**.
   Line 1 starts every new connection, so put your lowest-latency, most
   reliable line there. Each line's address, subnet and gateway are
   detected; press Enter to accept or type a correction.
4. Whether to send **all traffic** through the VPS, and if so each line's
   download speed (used to share UDP flows fairly).
5. A few more [options](#options), each explained as it's asked.

It shows a summary and asks before changing anything. Your answers are
saved, so re-running either script later only takes Enter presses, or
`--yes` to skip the questions entirely:

```bash
sudo bash router.sh --yes
```

That's it. Both scripts also do all the speed tuning and make everything
start at boot, so a reboot just works. They're safe to re-run any time.

## Options

`router.sh` asks about these (defaults in brackets):

| Option | What it does |
|---|---|
| **Send ALL traffic through the VPS** [yes] | All-protocol mode. UDP, ping and everything else exit at the VPS too, so every device shows the VPS's IP for every protocol. Separate flows spread over all lines by the speeds you enter. Games and calls get the VPS's extra latency (small if the VPS is close). If the VPS is unreachable, the LAN goes offline instead of leaking your home IP. |
| **Block QUIC** [yes] | QUIC (HTTP/3) is UDP. Without all-protocol mode it skips the tunnel entirely; with it, one QUIC download still stays on one line. Blocking it makes browsers use TCP, which spreads even a single download over all lines. |
| **Reject IPv6 from the LAN** [yes] | The tunnels carry IPv4 only. Without this, any IPv6 your devices have bypasses them. |
| **DNS through the tunnel** [no] | Only asked when all-protocol mode is off (with it on, DNS already goes through the VPS). Your traffic exits at the VPS, but normally DNS is answered for your home line, so CDNs can pick servers far from the VPS. Queries to the router itself aren't touched. |
| **Latency shaping on line 1** [off] | A big download fills line 1's queue and adds lag. Enter its speed (e.g. `1000/500`) and CAKE keeps it smooth. Costs CPU above ~1 Gbit/s. |
| **Advanced** | Cipher, local ports, WireGuard ports, DNS upstream, routing table numbers. The defaults are fine. |

## What the scripts put on your machines

Each script installs a copy of itself, so the boot services and the
commands below keep working without the original file:

**Router**

| Command | Does |
|---|---|
| `sudo mptcp-router status` | Each line's ping to the VPS, each all-protocol tunnel's ping/handshake/traffic, routes, TCP subflows per line, services |
| `sudo mptcp-router apply` | Re-applies routing + firewall + tuning — the "turn it off and on again". Also available as `sudo /usr/local/bin/mptcp-setup.sh` |
| `sudo bash router.sh` | Change settings |

**VPS**

| Command | Does |
|---|---|
| `sudo mptcp-vps apply` | Re-applies MPTCP limits, all-protocol tunnels + NAT, NIC tuning |
| `sudo bash vps.sh` | Change settings (keeps the password unless you ask for a new one) |

Background services (managed with `systemctl`, start at boot):

| Service | Machine | Job |
|---|---|---|
| `sslocal-mptcp` | Router | The tunnel client — your traffic's front door |
| `mptcp-routing` | Router | Runs `mptcp-router apply` at boot |
| `mptcp-watchdog` | Router | Pings the VPS out of every line and through every tunnel each second; moves traffic off a dead line or tunnel within ~3–6 s and back when it recovers |
| `ssserver-mptcp` | VPS | The tunnel server — reassembles your traffic |
| `mptcp-tune` | VPS | Re-applies MPTCP limits + NIC tuning at boot |

Settings live in `/etc/mptcp/router.conf` / `vps.conf` (your answers),
`/etc/shadowsocks-rust/config.json` (tunnel password etc.) and
`/etc/sysctl.d/90-mptcp.conf` (kernel tuning). Re-running the scripts
rewrites them.

## How to check it's working

From any device on your home network:

```bash
curl ifconfig.me
```

It should print your **VPS address** (not your home address) — your TCP
traffic is going through the tunnel. In all-protocol mode, check UDP too
(works on Windows, macOS and Linux):

```bash
nslookup myip.opendns.com resolver1.opendns.com
```

The address in the answer should also be the VPS's.

On the router:

```bash
sudo mptcp-router status   # every line + tunnel should answer; subflows appear during downloads
mpstat -P ALL 1 5          # work should be spread over the CPU cores
```

Then run any speed test and compare against a single line.

## Proof it works

Real result from a home with **4 ISPs bonded** through this tunnel — Ookla
Speedtest on a home PC, with per-line traffic (`eth0/eth1/eth2…`) visible on
the dashboard underneath:

![Speedtest through the bonded tunnel: 6 ms ping, 5304.98 Mbps down, 2926.46 Mbps up](proof.jpg)

The 4 lines going in:

| | Download | Upload |
|---|---|---|
| ISP 1 | 2000 Mbps | 1000 Mbps |
| ISP 2 | 2000 Mbps | 1000 Mbps |
| ISP 3 | 1000 Mbps | 500 Mbps |
| ISP 4 | 500 Mbps | 500 Mbps |
| **Total** | **5500 Mbps** | **3000 Mbps** |

Measured through the tunnel: **5305 down / 2926 up** — that's ~96% of the
combined download and ~98% of the combined upload surviving encryption and
reassembly, at 6 ms ping. No single line here could do even half of that
alone. Your numbers will match roughly the sum of *your* lines.

## If something's wrong

| Symptom | Most likely cause | Fix |
|---|---|---|
| `curl ifconfig.me` shows home IP | Tunnel/redirect not active | `sudo mptcp-router status`, then `sudo mptcp-router apply` |
| A line shows `NO REPLY` in status | That line or its modem is down, or the gateway is wrong | Check the modem; re-run `sudo bash router.sh` to fix the gateway |
| Every line shows `NO REPLY` | VPS down, or its firewall drops ping (the watchdog needs ping) | Check the VPS; `sudo systemctl status ssserver-mptcp` there |
| Websites work but games/DNS/ping don't | All-protocol tunnels not answering (status shows tunnels `NO REPLY`) | On the VPS run the current `vps.sh` with the all-protocol tunnel on, and open UDP 51820–51827 in the provider's firewall |
| Everything stops when the VPS is down | That's the kill switch in all-protocol mode | Wait for the VPS, or re-run `sudo bash router.sh` and answer no to "Send ALL traffic through the VPS?" |
| Slower than one line alone | CPU "steal" on a virtual machine | Both scripts check this at the end; `mpstat 1 5`, if `%steal` > 5, move to a less crowded host |
| One line never carries traffic | Its address isn't on the interface, or the VPS limit is low | `sudo mptcp-router status`; on the VPS `ip mptcp limits show` should say `subflow 8` |
| Script says "No saved value" with `--yes` | First run, nothing saved yet | Run once without `--yes` |

Emergency off-switch (stops tunneling instantly, traffic goes direct):

```bash
sudo iptables -t nat -F MPTCP_REDIR   # TCP
sudo ip rule del priority 32001       # everything else (all-protocol mode)
```

Re-enable with `sudo mptcp-router apply`.

## What to expect (honestly)

- **Speed:** roughly the sum of your lines minus a few percent for
  encryption. A 1 Gbps VPS port caps you at 1 Gbps no matter what.
- **UDP and other protocols** (all-protocol mode): exit at the VPS. Many
  flows together use all lines; one single UDP flow is limited to the line
  it lands on. Games and calls get the round trip to the VPS added to their
  ping. With the mode off, they go direct on line 1 (or the next healthy line).
- **Latency:** same as your best line, roughly. Multipath can't beat physics.
  Short connections mostly ride line 1; the bonding shows on anything that
  runs for more than a moment.
- To undo everything, stop the services:
  `sudo systemctl disable --now sslocal-mptcp mptcp-routing mptcp-watchdog` (router),
  `sudo systemctl disable --now ssserver-mptcp mptcp-tune` (VPS).

## Files

| File | Runs on | Does |
|---|---|---|
| `vps.sh` | VPS | Installs + configures + tunes the server end |
| `router.sh` | Router | Installs the client, sets up bonding, routing, failover + tuning |
| [`CHANGELOG.md`](CHANGELOG.md) | — | What changed in each version |
