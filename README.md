# netdoc

A single-file PowerShell CLI that diagnoses and fixes the most common causes of slow internet on Windows — built with cellular / mobile-hotspot connections in mind.

No installs, no dependencies, no Python or Node. One `.ps1`, one `.cmd` launcher.

---

## Why this exists

On a phone hotspot or weak WiFi, "slow internet" is almost never one thing. It's usually a combination of:

- A background process (Windows Update, OneDrive, an open browser tab) eating the scarce bandwidth.
- The wrong MTU, causing fragmentation on every transfer.
- DNS lookups going to a slow resolver.
- A genuinely degraded cellular link that comes and goes.

`netdoc` gives you a terminal-native way to **identify which one** and **fix it** without guessing.

---

## Requirements

- Windows 10 or 11
- Windows PowerShell 5.1 (built in) or PowerShell 7+
- No external packages

Some commands need an elevated terminal (admin). Those are flagged below.

---

## Install

Clone or download the repo anywhere — for example `C:\Users\<you>\netdoc`:

```cmd
git clone https://github.com/<your-user>/netdoc-cli.git C:\Users\%USERNAME%\netdoc
```

Optionally add the folder to your `PATH` so you can run `netdoc` from any shell:

```cmd
setx PATH "%PATH%;C:\Users\%USERNAME%\netdoc"
```

(Restart your terminal after `setx`.)

If you don't add it to PATH, just call it by full path:

```cmd
C:\Users\%USERNAME%\netdoc\netdoc.cmd diagnose
```

---

## Commands

| Command | Admin? | What it does |
|---|---|---|
| `diagnose` | no | Active adapter, WiFi link details, latency/jitter/loss to gateway + Cloudflare + Google, verdict |
| `dns` | no | Benchmarks Cloudflare, Google, Quad9, OpenDNS, and your current resolver; ranks by latency |
| `dns -Apply` | **yes** | Applies the fastest resolver to the active adapter and flushes the DNS cache |
| `mtu` | no | Binary-searches the optimal MTU between 1200 and 1500 by sending DF-flagged pings |
| `mtu -Apply` | **yes** | Sets the discovered MTU on the active adapter persistently |
| `hogs` | no | Top 15 processes by active TCP connection count — find the one starving your bandwidth |
| `pause-bg` | **yes** | Stops Windows Update (`wuauserv`), Delivery Optimization (`DoSvc`), BITS, and OneDrive |
| `resume-bg` | **yes** | Restarts whatever `pause-bg` stopped, using the state file |
| `monitor` | no | Pings 1.1.1.1 and 8.8.8.8 every 10s, logs avg/max/loss to `%USERPROFILE%\netdoc\monitor.csv`, colours the live output by latency band |
| `help` | no | Command reference |

Default (no argument) runs `diagnose`.

---

## Usage examples

```cmd
:: One-shot diagnostic
netdoc

:: Find the fastest DNS for your network and apply it (admin shell)
netdoc dns -Apply

:: Detect optimal MTU and apply it (admin shell)
netdoc mtu -Apply

:: Find which apps are using the most connections
netdoc hogs

:: Free up bandwidth before a big download or call (admin shell)
netdoc pause-bg
:: ... do your thing ...
netdoc resume-bg

:: Leave a log running to find when your connection is worst
netdoc monitor
```

---

## Example output

`netdoc diagnose` on an iPhone Personal Hotspot:

```
--- Active adapter ---

Name InterfaceDescription                         LinkSpeed MediaType
---- --------------------                         --------- ---------
WiFi Realtek 8811CU Wireless LAN 802.11ac USB NIC 72.2 Mbps Native 802.11


--- WiFi link ---

SSID    : iPhone
Signal  : 96%
Radio   : 802.11n
Band    : 2.4 GHz
Channel : 6
RxMbps  : 72.2
TxMbps  : 72.2


--- Latency (avg/min/max/jitter/loss) ---

Hop        Target      Avg(ms) Min(ms) Max(ms) Jitter(ms) Loss%
---        ------      ------- ------- ------- ---------- -----
Gateway    172.20.10.1       6       3      11          3     0
Cloudflare 1.1.1.1          51      19     200         37     0
Google     8.8.8.8          38      25      68         17     0


--- Verdict ---

Next: 'netdoc dns', 'netdoc mtu', 'netdoc hogs'
```

`netdoc dns`:

```
--- DNS benchmark ---

Name       IP             AvgMs LossPct
----       --             ----- -------
Current    172.20.10.1        6       0
Quad9      9.9.9.9           21       0
Google     8.8.8.8           21       0
OpenDNS    208.67.222.222    24       0
Cloudflare 1.1.1.1           29       0

Fastest: Current @ 172.20.10.1 (6 ms)
```

---

## How it works

| Component | Mechanism |
|---|---|
| Latency | `[System.Net.NetworkInformation.Ping]` direct from .NET (consistent across PowerShell 5.1 and 7+, unlike `Test-Connection` which changed return shape) |
| WiFi link details | Parsed from `netsh wlan show interfaces` |
| Gateway discovery | `Get-NetRoute -DestinationPrefix 0.0.0.0/0`, lowest metric wins |
| MTU probe | Binary search 1200–1500. Each step sends a single `ping -f -l <size>` and checks for `Reply from` without `fragmented` or `timed out`. Probe size = MTU − 28 (IP + ICMP headers) |
| DNS apply | `Set-DnsClientServerAddress` on the active interface, then `ipconfig /flushdns` |
| MTU apply | `netsh interface ipv4 set subinterface "<name>" mtu=<n> store=persistent` |
| Bandwidth hogs | `Get-NetTCPConnection -State Established` grouped by `OwningProcess` and joined with `Get-Process` for the names |
| Pause/resume | `Stop-Service` / `Start-Service` on `DoSvc`, `wuauserv`, `BITS`; `Stop-Process` for OneDrive; previous state saved to `state.json` so resume knows what to bring back |
| Monitor log | Appended to `%USERPROFILE%\netdoc\monitor.csv` with columns `timestamp,target,avg_ms,max_ms,loss_pct` for later analysis in Excel / pandas / Grafana |

---

## Files written at runtime

Inside `%USERPROFILE%\netdoc\`:

- `monitor.csv` — appended by `netdoc monitor`. Safe to delete.
- `state.json` — written by `pause-bg`, consumed and removed by `resume-bg`.

Both are excluded from the repo via `.gitignore`.

---

## Limitations and honest notes

- **It cannot fix the radio link itself.** If your cellular signal is genuinely bad, no terminal tool changes that. `monitor` will at least *prove* it's the radio.
- **MTU detection sends real pings to 8.8.8.8.** If that IP is blocked on your network the probe will fail.
- **`pause-bg` stops Windows Update.** Don't leave it paused indefinitely — security updates matter. `resume-bg` brings it back.
- **DNS apply targets the active adapter only.** If you change WiFi network, the new network's DHCP DNS takes over again — re-run `netdoc dns -Apply`.
- **Two antivirus products running at once will tax the network even with netdoc.** Pick one.
- **CGNAT is unfixable from the client side.** If your carrier double-NATs you, inbound connections and some UDP traffic just won't work — no client tool changes that.

---

## Roadmap (maybe, if useful)

- `report` subcommand to summarise `monitor.csv` (worst hour, average jitter by hour)
- IPv6-aware MTU probe
- Optional Grafana-friendly Prometheus exporter
- Pluggable list of services to pause

---

## License

MIT. See [LICENSE](LICENSE).
