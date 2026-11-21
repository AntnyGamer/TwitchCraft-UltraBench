# TwitchCraft benchmark profiles

## Current UltraBench 1.0 automated plan

397 measured performance runs: 92 synthetic (including populated 5,000-viewer SQLite and WPF rendering callbacks), 7 startup, 288 real Minecraft heap cases, 2 four-phase, 2 local IRC path, and 6 local IRC spike/recovery runs. Every Minecraft scenario runs separately with 1 and 2 players by default. The early Minecraft case is included in the 288, not counted twice. Earlier version/count references below are historical notes.


This mapping is for TwitchCraft's current `StartingProfile` model, not generic Windows presets. Normal and LowResource are the only clean feature-isolation comparison: LowResource is Normal with exactly ONE setting changed.

Minimum means **minimum execution/resource overhead** (features disabled or throttled even when functionality is reduced). Maximum means **maximum processing pressure** where applicable, not greatest numeric setting. These are experimental combinations, not recommended streamer settings.

| Setting | Minimum overhead | Normal / LowResource | Maximum overhead | Caution |
|---|---|---|---|---|
| Low Resource Mode | ON | OFF / ON | OFF | LowResource mode changes several internal limits |
| Pause UI updates when minimized | ON | OFF / OFF (LowResource effectively ON) | OFF | Effective behavior depends on Low Resource mode |
| Minecraft visible log lines | 50 | 250 | 5000 | Max stresses WPF text rendering |
| Twitch visible log lines | 50 | 250 | 5000 | Max stresses WPF text rendering |
| Viewer roster refresh interval | 300 s | 30 s | 15 s | Supported choices confirmed from code |
| Show connection health | OFF | OFF | ON | Timer only when page visible |
| Relay non-command Twitch chat to game | OFF | ON | ON | Only meaningful with connected game |
| Relay timestamps | OFF | OFF | ON | Only meaningful with chat relay |
| Statistics tracking | OFF | ON | ON | Minimum does not write stats |
| SQLite periodic optimization | OFF | OFF | every 1 h | Hour-scale impact NOT visible in a 2-minute run |
| Automatic backups | OFF | ON | ON, every 1 h | Background effects require long server session |
| Passive token earning | OFF | ON | ON | Requires real viewers / session |
| Automatic follows and bits | OFF | ON | ON | Requires Twitch integration |
| Minigames | OFF | ON | ON | Requires actual session/activity |
| Bot responses | Essential Only | Normal | Normal | Some responses disabled in Minimum |
| Mention in bot replies | OFF | ON | ON | Only meaningful with replies |
| Exact cooldown display | OFF | ON | ON | Only meaningful with commands |
| Respond to unknown commands | OFF | OFF | ON | Only meaningful with commands |
| Max gameplay queue depth | 10 | 75 (Low Resource effective cap 35) | 1000 | Higher limits permit more queued work, not necessarily higher CPU |
| Global game cooldown | ON, 120 s | OFF | OFF | Changes throughput/acceptance, not a fair per-command comparison |
| Viewer/channel rate cap | 1/min | Unlimited | Unlimited | Changes throughput/acceptance |
| Minecraft relay rate | 1/s | Unlimited | Unlimited | Minimum drops excess work |
| Server view/simulation distance | 2 / 2 | 12 / 10 | 32 / 32 | **Changes Minecraft workload**; hold constant in comparisons intended to isolate TwitchCraft |
| RCON timeout | 1 s | 5 s | 60 s | Longer timeout only costs work on timeout; not inherently faster/slower |
| Graceful shutdown timeout | 3 s | 5 s | 60 s | Only impacts close on slow/failing shutdown |
| Empty-server shutdown | Short | Disabled | Disabled | Only matters in long sessions |

The **isolated source synthetic test** applies these settings in a temporary copy (within supported code ranges) and DOES NOT change your TwitchCraft installation or account data. All automated Minecraft command workloads intentionally override viewer/channel rate caps and the global game-command cooldown in that disposable copy, including the Minimum profile; otherwise the planned command rates would be rejected rather than measured. Several settings above cannot exert their full effects without a real Minecraft/Twitch session. The profile is a reproducible setting set, not proof that every possible setting is exercised.

For the **guided 96-run real-world matrix**, the operator must apply and verify each profile and the independent 2/4/8/16 GB Java RAM allocation. The matrix makes only *operator-verified*, not automated, claims about these settings. Keep Minecraft view/simulation distance constant when comparing TwitchCraft-only overhead; vary them separately for total-system worst-case testing.

## Additional stress scenarios worth running separately

1. 1-hour sustained workload for potential memory growth (not proof of leaks).
2. Rapid window minimize/restore cycling, UI log backlogs and recovery.
3. Variable viewer rosters (0, 500, 2,000) and visible log retention (50, 250, 5000), with same event rates.
4. Startup/exit after clean shutdown and after long session, including unexpected server failure on a disposable test world.
5. Real Twitch disconnected/reconnected and Minecraft server restart. Monitor completion and watch logs for errors.
6. Multi-user / multiplayer with constant player count and fixed world, plus server TPS via Minecraft's own tooling.
7. Long-run disk I/O and token/statistics SQLite growth (inspect separate data directory and backup outcomes).

Scenarios 2–7 are manual or require future verified integrations; they are not automatically performed by the present suite.

For guided 2/4/8/16 GB comparisons, restart the Minecraft Java server whenever
changing the declared heap size and select its new Java PID in the benchmark.
A Java process cannot change its -Xmx maximum heap while it is running.
Unselected automatic Java discovery cannot prove a heap restart, and the tool
cannot yet independently verify a chosen -Xmx setting.


### Original Minecraft profile distance requests (restored)
For the automated real-server tests, Minimum REQUESTS view/simulation 2/2,
LowResource and Normal request 12/10, and Maximum requests 32/32.
Some Minecraft server versions clamp unsupported low values; the requested
server.properties number must not be mistaken for verified effective simulation
or view distance. Real simulated players now request 32 chunks, leaving the
server profile to cap delivery. These are experimental settings, not recommendations.
The 20-minute automated four-phase sequence uses Normal at 4 GB max heap.
It is not a live Twitch-chat test.

The v1.9.23 automated Java test applies server.properties before Java starts
and verifies the requested distances, private path, RCON password, and ports.
The Minecraft server may clamp unsupported values; that effective value is
not independently measured. Do not merge 1.9.22 and 1.9.23 results.

### Version 1.9.24 audit note

An extra five-second **unmeasured** Java/application lifetime grace protects the
last external-monitor samples. A server-directory overlap check rejects any
configuration that might put the disposable world inside the original server
folder (or vice versa), both during preflight and before each Minecraft stage.
This historical release changed neither workload intensity nor its original 168 planned measurements.
