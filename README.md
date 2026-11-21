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

Keep a copy of the original Reviewed-15 Windows x64 executable. The repacker checks that exact input, imports its compiled launcher and pinned player runtime, and installs the first-party harness files from this directory. Use Python 3.12 or newer.

```powershell
python .\build_exe.py 'C:\path\to\original\TwitchCraft-UltraBench.exe' .\TwitchCraft-UltraBench-Reviewed-16.exe
.\TwitchCraft-UltraBench-Reviewed-16.exe --check
```

The original launcher source is required to rebuild the bootstrap from source. This repository includes the benchmark scripts, their instrumentation and tests, and the repacker. The executable carries the third-party runtime from the verified original package.

## Real command-handling workload

All automated Minecraft measurements now use a **deterministic eight-command mix**: `!night`, `!weather`, `!help`, `!playerlist`, `!tokens`, `!tokenleaderboard`, `!tokenrank`, and `!johnny TCB_Player01` (spawning one vindicator). **Every 64th scheduled request uses `!johnny` instead of one of the seven rotating ordinary commands, avoiding excessive persistent mob accumulation.** Neither `!mob` nor `!swarm` is used.** Offline IRC frames traverse TwitchCraft's production parser, queue, registered handlers, token handling, and (for paid gameplay commands) real Minecraft command transport. Cases require a confirmed handler success, correct token balance change and an acknowledged Minecraft verification probe. `!night` independently verifies nighttime, and `!johnny` independently verifies the growing count of live tagged vindicators; other commands' time queries verify only server responsiveness, not a specific weather outcome or outgoing Twitch-chat delivery. The mixed workload applies to all normal, heavy, four-phase, focused IRC, and chat-spike cases. Twitch network access and the non-command chat workload remain synthetic. Only the isolated copy disables command rate limits and global cooldowns.

This replaces the original direct-console commands and fake `!ultrabench` handler. The `!weather` handler randomly chooses rain or thunder, and persistent `!johnny` vindicators add real AI pressure, so those effects can influence results. **Start a new results folder:** older performance captures measure a different workload and cannot be compared directly with these captures. Strict command deadlines can fail under genuine handler overload; such cases are invalid, not silently counted as successes.
