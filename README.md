# TwitchCraft UltraBench

Windows x64 benchmark harness and executable packaging for TwitchCraft. The benchmark compiles an instrumented copy of the TwitchCraft source you select. Use a checkout containing the application fix to measure the updated application.

## Run the packaged executable

```powershell
.\TwitchCraft-UltraBench-Reviewed-16.exe --check
.\TwitchCraft-UltraBench-Reviewed-16.exe --full -LogTrial Targeted -Source 'C:\src\TwitchCraft'
```

`-LogTrial` selects only the named experiment. `Targeted` runs six Maximum/Heavy cases, `AllAffected` extends that set to 24, `Retention` compares 250 and 5,000 retained log entries, `Scheduling` repeats the late-start case, and `RegisteredCommand` verifies the real command handler with a simulated IRC frame and a disposable local Minecraft server. `BuildOnly` compiles without running measurements. Use `-LogResultsFolder` with a fresh absolute directory when changing the TwitchCraft build. The executable itself uses a separate cache revision from Reviewed-15.

The Minecraft trials need a prepared server JAR beside its accepted EULA and a compatible JDK. Use `-BenchmarkServerDirectory` when the server is in a custom directory. Detailed procedures are in [the harness guide](harness/READ-ME-FIRST.txt).

## Rebuild the executable

Keep a copy of the original Reviewed-15 Windows x64 executable. The repacker checks that exact input, imports its compiled launcher and verified Node executable, rebuilds both pinned dependency trees, and installs the first-party harness files from this directory. Use Python 3.12 or newer and Node.js with npm. The build requires network access to the locked registry packages and SHA-256-verified compatibility archives.

```powershell
python .\build_exe.py 'C:\path\to\original\TwitchCraft-UltraBench.exe' .\TwitchCraft-UltraBench-Reviewed-16.exe
.\TwitchCraft-UltraBench-Reviewed-16.exe --check
```

The original launcher source is required to rebuild the bootstrap from source. This repository includes the benchmark scripts, their instrumentation and tests, and the repacker. The executable carries the original verified Node executable and freshly assembled, checksummed player modules. Minecraft 26.3 (protocol 777) uses the existing compatibility forks; Minecraft 26.4 (protocol 778) uses the separately pinned upstream gameplay/protocol patches. The two stacks remain isolated because the newer fork does not support 26.3. UltraBench supports only Minecraft 26.3 and 26.4 (JDK 25); all older and unverified versions are rejected. Exact native protocol checks and loopback-only connections remain enforced.

To reproduce and test the player runtime from a source checkout (without an original executable), run `python prepare_player_runtime.py --output <new-scratch-directory>`. The script uses both lockfiles, verifies the legacy overlay archive hashes, regenerates the data index, and runs the player tests. A plain `npm ci` is not the packaged runtime. The tracked `harness/PLAYER-RUNTIME.sha256` records the original archive's provenance; the repacker generates a fresh manifest for the actual payload.

## Real command-handling workload

All automated Minecraft measurements use **eight actual TwitchCraft commands**: `!night`, `!troll TCB_Player01`, `!help`, `!playerlist`, `!tokens`, `!tokenleaderboard`, `!tokenrank`, and `!anvil TCB_Player01`. The first seven rotate in a deterministic sequence; every 64th request instead runs the actual `!anvil` handler, which clears a column and places an anvil above a simulated player. Commands come from 32 distinct prefunded viewers with separate token balances. **Neither `!mob` nor `!swarm` is used.** Offline IRC frames pass through TwitchCraft's production parser, queue, registered handlers, token system and applicable Minecraft transport. The benchmark verifies handler success and expected token spending. A shared heartbeat verifies Minecraft liveness without an extra time query after every other command. The `!night` command independently verifies actual Minecraft nighttime. The paid `!night`, `!troll`, and `!anvil` commands have native token-charge evidence; the five other commands (`!help`, `!playerlist`, `!tokens`, `!tokenleaderboard`, and `!tokenrank`) have native handler-success evidence only. The harness does not independently prove the `!troll` sound, the transient `!anvil` block, or outgoing Twitch replies, because adding more active checks during timing would distort the workload. Reported command latency ends at registered-handler completion, with night verification recorded separately outside the registered-command queue. The same workload runs in the regular 288 Minecraft cases and separate four-phase, focused IRC and spike cases. Non-command chat UI lines stay synthetic; no Twitch connection is made. Viewer/channel rate caps and global cooldowns are disabled only in the isolated instrumented build.

This replaces the original console commands and the fake `!ultrabench` handler. `!troll` deterministically plays a Minecraft sound for the simulated player, and falling anvils create some transient physics work. Player position probes run every two seconds to reduce diagnostic overhead, and validation requires new chunks delivered during timing. Reports also show server-observed travel speed and its ratio to client-reported travel, without falsely treating flight as a fixed-speed workload. Minecraft's setup profiler is stopped early when supported; its effective-settings ZIP is still required and validated. **Start a new results folder:** the old workload is not directly comparable. Strict command deadlines may fail under real handler load, and those cases must remain invalid.
