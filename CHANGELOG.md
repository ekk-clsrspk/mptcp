# What's new in v2.1 — all-protocol mode

Until now only TCP went through the VPS. UDP (games, calls, QUIC), ping and
everything else left straight from your home line, showing your home IP.

- **Every protocol now exits at the VPS** (on by default; it's the new
  "Send ALL traffic through the VPS?" question). Websites, game servers,
  call services and ping all see the VPS's IP.
- **UDP gets combined bandwidth too.** Each line gets its own WireGuard
  tunnel to the VPS. Separate flows are shared out over all lines in
  proportion to the speeds you enter, so many flows together use every
  line. One single UDP flow stays on one line; TCP still spreads even a
  single download over all lines.
- **Dead tunnels are dropped within seconds.** The watchdog now also pings
  through every tunnel and stops sending flows into one that stops
  answering. Flows stuck on it are reset so they restart on a working one.
- **Kill switch.** If the VPS can't be reached, the LAN goes offline instead
  of quietly falling back to your home IP.
- **Nothing extra to copy.** The tunnel keys are derived from the password
  you already paste into `router.sh`.
- **Safe upgrade.** If the router can't reach the tunnels right after setup
  (VPS not updated yet, ports closed), it says so and offers to turn the mode
  off so your LAN doesn't lose UDP and DNS. With `--yes` it does that
  automatically.
- **`mptcp-router status`** shows each tunnel's ping, last handshake, traffic
  and share of flows.
- **DNS through the tunnel is automatic** in this mode (the separate option
  is only asked when the mode is off).

**To upgrade:** run `sudo bash vps.sh` on the VPS first (keep the password,
answer yes to the all-protocol tunnel, open UDP 51820–51827 if your provider
has a firewall panel), then `sudo bash router.sh` on the router.

---

# What's new in v2

The 4 old scripts are now 2, and they're faster, more reliable and easier to
run. Here's everything that changed, in plain terms.

## Easier to use

- **2 scripts instead of 4.** `vps.sh` and `router.sh` each do setup *and*
  speed tuning in one go. No more separate "optimize" step.
- **It asks, you answer.** No more editing a config block at the top of the
  script. `router.sh` lists your network interfaces, detects each line's
  address, subnet and gateway, and you just press Enter to accept.
- **It shows a summary and asks before changing anything.**
- **Your answers are saved.** Re-running later is all Enter presses, or
  `--yes` to skip the questions.
- **Re-running `vps.sh` keeps the password**, so the router keeps working.
  (Before, every run made a new password.)
- **New status command:** `sudo mptcp-router status` shows each line's ping
  to the VPS, which line is active, and how many tunnel subflows each line
  carries.

## Faster

- **All your lines work after a VPS reboot.** Before, a reboot reset the
  VPS's limit to 2 extra paths, so with 4 lines one silently stopped
  carrying traffic until you re-ran the script. Now the limit is restored
  at every boot.
- **HTTP/3 (QUIC) traffic now gets bonded too** (optional, on by default).
  YouTube, Google and Cloudflare sites use QUIC, which is UDP. It used to
  skip the tunnel and run on line 1 alone. Now browsers fall back to TCP,
  which goes through the tunnel.
- **IPv6 no longer sneaks around the tunnel** (optional, on by default).
  Devices fall back to IPv4, which is bonded.
- **No more CPU cap.** The tunnel was pinned to 8 cores on the router and 4
  on the VPS, whatever the hardware had. Now it uses every core.
- **One round trip less per connection** with TCP Fast Open (kernel 6.2+).
- **Smarter CPU spreading for network cards.** Software spreading (RPS) is
  now only used when the card doesn't spread traffic itself. Card queues are
  used to the max, and TX queues now cover every CPU. It also works on
  machines with more than 32 cores, where the old version broke.
- **Ring buffers sized to what each card supports.** The old fixed value
  was rejected outright by cards with a smaller limit.

## More reliable

- **Real failover when a line dies.** A new watchdog pings the VPS out of
  every line each second. If a line stops answering, traffic moves off it
  within ~3–6 seconds and comes back when it recovers. Before, a line could
  die "upstream" (cable to the modem still plugged in) and the router
  never noticed.
- **Line 1 going down no longer takes the whole house offline.** Before,
  DNS, games and the start of every connection only ever used line 1. Now
  they all move to the next healthy line.
- **Unplugging a line is noticed instantly** (the kernel now ignores routes
  without a cable signal).
- **Idle connections no longer get cut after 10 minutes.** The
  connection-tracking timeout was 10 minutes. After that, connections where
  the server speaks next got reset: push notifications, idle SSH, mail
  apps. Now it's 2 h 4 min, the standard minimum.
- **Re-running the setup no longer drops open connections to one line.**
  It used to wipe and re-add the multipath settings, which collapsed every
  open download onto a single line.
- **Re-running no longer wipes other firewall rules.** The tunnel's rules
  now live in their own chains. Port forwards, Docker or VPN rules on the
  router are left alone.
- **Firewall changes are applied all at once** (no brief gap where traffic
  escapes the tunnel).
- **Self-healing.** If something else reloads the firewall (e.g. `ufw
  reload`), the watchdog puts the tunnel rules back.
- **Everything is re-applied at boot**, including network-card settings
  that the old boot service missed. That was the cause of "slow only after
  a reboot".
- **The install no longer stops silently** on machines where the
  connection-tracking module wasn't loaded yet.
- **Saved firewall rules restore properly at boot** (the bypass list is now
  saved alongside them).
- **Services restart on any exit**, not just crashes, and faster (2 s).
- **The tunnel's local ports are reserved**, so a restart can't fail
  because another program happened to grab the port.

## Lower latency

- **Removed settings that added jitter:** an 8 ms network-processing window
  (back to the 2 ms default), a 50,000-packet backlog queue (now 10,000) and
  busy polling (burned CPU for microseconds).
- **Faster recovery from packet loss.** A setting meant to "tolerate
  multipath reordering" actually just delayed loss recovery on every line.
  Multipath reordering is handled elsewhere, so it's back to the default.
- **Snappier pages during big downloads.** Less unsent data sits in
  buffers, so new requests don't queue behind it.
- **Optional: DNS through the tunnel.** CDNs then pick servers near the VPS,
  which is where your traffic actually comes from.
- **Optional: latency shaping on line 1** (CAKE). Games and calls stay
  smooth while a big download fills that line.
- **Tip built in:** the setup asks you to put your lowest-latency line
  first, since line 1 carries games, calls and every connection's first
  path.

## Safer

- **Unsolicited traffic from the internet lines into your LAN is now
  blocked.** Before, the router forwarded anything.
- **The tunnel only listens on the LAN address**, not on the internet lines.
- **Password files are readable by root only** (they were readable by any
  user).
- **Downloaded binaries are checksum-verified** before installing.
- **ARM servers supported** (aarch64), not just x86.
- **Memory limit for network buffers scales with RAM.** The old fixed 2 GB
  was all of the RAM on a 2 GB VPS.
- **UFW-aware.** If UFW is on, the needed rules are added (including your
  real SSH port on the VPS). It's never switched on behind your back.

## Removed (they did nothing)

- A packet-size clamp rule on both machines. Tunnel traffic is handled
  locally, so the rule never applied.
- Forwarding + NAT on the VPS, which never forwards anything. Existing rules
  are left in place and pointed out, since other services often share them.
- A keep-alive setting with a misspelled name (`tcp_keep_alive`) that the
  tunnel silently ignored. Keep-alive is now set correctly.
- The duplicated tuning file (`91-*.conf`) that silently overrode the main
  one.

## Upgrading from the old scripts

Just run the new ones. They clean up after the old version: the
`rps-persist` service, the duplicate tuning files, the old firewall rules and
the old route that pinned the tunnel to line 1.

```bash
sudo bash vps.sh       # on the VPS — keep the existing password
sudo bash router.sh    # on the router
```
