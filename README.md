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
