# Live-player revision: schema 5

Default Minecraft scenarios run separately with one and two players, expanding the default suite to 397 cases. The existing schema-4 instrumentation below remains required. Schema 5 adds the real loopback client controller in BenchPlayers.cs.txt / BenchPlayers.cjs and independent checks in BenchPlayerValidation.ps1.

Timed movement uses Mineflayer creative flight on a 128-block square at Y=300. Console teleport/setup happens before timing. Four-phase baseline/recovery retain connected hovering clients. Server presence and X/Z NBT reads corroborate client telemetry; probes add diagnostic server load. Hashes cover all player evidence and immutable player-count settings on resume. Reports separate player counts/scenarios, retain historical schema-4 evidence support, and record Node CPU/memory separately. See READ-ME-FIRST.txt for requirements, compatibility and commands.

Review fixes: raw player events must match recorded payload values; every in-window client CPU/memory sample must be finite and credible; idle/recovery positions and movement counters must stay stationary; normal and peak each need corroborated motion. Server replies may arrive before asynchronous write completion, so both times are checked against submission without imposing a false ordering. Controller reader failures are surfaced immediately and shutdown success is decided after reader drain. Client start receives elapsed monitor time; startup allows ten minutes for the full setup budget.

The reviewed v2 workload explicitly requests a numeric 32-chunk client view, allowing the server profile to cap delivery at its configured distance. The original v1 workload used Mineflayer far (12 chunks); comparison groups keep v1 and v2 separate. The ready event records the client request for independent checking.

Second review: spike slots are released at their scheduled starts (including the first slot and final in-window slot), with counts capped at 320 commands / 3240 chat lines over 120 seconds. Resume uses the same indexed identity validation as reports, including exact repetition/player-count fields. Full-suite launches hold an exclusive lock; explicit source paths do not silently fall back, and changed source paths on resume fail before modifying progress. The early Minecraft case is independently rechecked before the lengthy synthetic stage.

Third review: report trace arrays are explicitly enumerated for Windows PowerShell 5.1 and PowerShell 7. Spike/four-phase breakdowns preserve valid case aggregation. Captured process identities are deduplicated; source matrix/build/hardware contexts remain separate, with duration and source labels in output. Synthetic analysis rejects duplicate case/repetition rows and splits application fingerprints. Initial synthetic plans are staged and atomically published with their directory, preventing process interruption from exposing a planless result folder. Resume JSON reads explicitly preserve UTF-8 paths.

Fourth review: native process/host CPU and process I/O clamps explicitly use floating-point overloads. Integer clamp arguments previously rounded sample rates to whole numbers, including small I/O rates to zero. New monitor summaries carry ProcessCounterRateVersion=2. Legacy captures remain readable with a warning about sample/phase precision; their weighted app CPU average is checked against the original unrounded cumulative counters. Every raw app CPU counter/timestamp and sample rate, weighted average, coverage and pair count is now independently validated. Heartbeats require finite timestamps, successful status (including the first record), and nonnegative integral game ticks. Dispatcher probes must cover the start/end and at least 90% of the measured window, with no gap above 3.5 seconds. JVM wall/monotonic alignment is checked cumulatively within 500 ms as well as between adjacent samples.

Comprehensive audit: offline comparison requires one application build and one process counter rate version within each input matrix. Different builds can be compared across the baseline/candidate sides; their identities and counter methods are printed. Mixed inputs fail before producing pooled statistics. JVM sample schema 2 adds an atomic EventWriteFailures counter: an event-specific file error invalidates capture even if JVM sampling and JFR flushes continue. Validation examines the complete JVM trace, including the post-measurement drain. Legacy agent captures remain readable with an explicit event-loss detection limitation. Test-Comparisons.ps1 and Test-JvmAgent.ps1 exercise these paths.

Native diagnostic audit: TokenService.Award returns the applied delta. LargeTokens now expects 1 for Award(user, 1), then independently executes TrySpend and GetBalance before checking the unchanged 100-token baseline. The earlier balance expectation of 101 short-circuited later calls, falsely failed the workload and overstated attempted operation counts. The master summary now parenthesizes concatenated array entries to keep Markdown rows intact, and derives case totals from selected player counts. PROFILE-GUIDE.md reflects the current 397-case default.

Report validation uses a shared in-memory cache across the stage reports and final unattended report. Each resumed case receives a full validation before caching. Every report checks the evidence manifest, indexed hashes and validator/runtime fingerprint. Missing or changed evidence triggers fresh validation or rejection. The final report checks exact planned keys and durations in all four Minecraft indexes. Test-ReportCache.ps1 exercises this path with real saved evidence.

# Existing instrumentation details (schema 4)

# Instrumentation and interpretation

## Historical console-only automated plan

The earlier console-only plan had 248 measured performance runs: 92 synthetic (including populated 5,000-viewer SQLite and WPF rendering callbacks), 7 startup, 144 real Minecraft, 1 four-phase, 1 local IRC path, and 3 local IRC spike/recovery runs. The first real Minecraft case was included in the 144, not counted twice. The current live-player plan is 397 cases, described above and in READ-ME-FIRST.txt. Version/count references below are historical notes.


## Schema 4 additions in 1.9.27

operations.json records the actual command and Startup/Measured time basis as well as the timestamps. chat-windows.json records each scheduled second's count, first/last emission and minimum/maximum lateness; dispatcher-probes.json retains each queue time, completed latency or censored timeout. These bounded traces are serialized after timing. Commands, chat and phase boundaries are independently revalidated; correct totals alone do not pass.

The start handshake/audit/monitor record one Windows Stopwatch timestamp, epoch and frequency. Windows samples identify the actual JVM PID and birth time. Required numeric fields, sample span/order/gaps and local IRC stage/latency distributions are checked. JFR must report actual metadata readiness before timing, remain live and flush during capture. Absence of pause events is only meaningful after those checks. The source hash embedded in the Java agent detects stale source/JAR pairs; runtime version/home/executable hashes prevent mixed Java runs.

Offline analyzers verify the indexed evidence hashes and read numeric metrics from the verified reports. New helpers are included in the instrumented build fingerprint. Use fresh results: schema-3 captures lack required traces. This version was compiled and validated with short fixtures and a four-second standalone Java exercise; no fresh long Minecraft run is claimed.

## Isolation and JVM identity

The existing source-copy workflow remains intact. Only that copy gets benchmark
entry points, a stdout observer, a benchmark command registry entry and the Java
agent launch argument. The normal repository and application are not patched.
Each case gets a private app data folder and fresh seeded disposable Minecraft
world, loopback ports and a random RCON password. Only the configured server JAR
and already accepted EULA are copied; normal Twitch configuration is not copied.

The included, dependency-free Java 17 agent runs inside the JVM and writes its
PID, java.home, start epoch, input flags, server command and per-case random nonce.
Windows must independently establish its executable, ancestry back to this exact
TwitchCraft process, birth times and disposable JAR command line. The Oracle
launcher remains available to TwitchCraft's stdin/stdout lifecycle, while the
external monitor targets the actual JVM. Ambient Java option variables are
removed from that disposable child's environment only.

Every second, JVM MXBeans supply used/committed/max heap, cumulative process CPU
nanoseconds and GC counters. Windows supplies resident working set, private
committed bytes and cumulative CPU ticks for the verified PID. Native CPU sources
must agree within max(3 core-percentage points, 15% of the JVM reading), allowing
different sample boundaries and Windows counter resolution. Memory plausibility
checks require credible resident/private values relative to the JVM's committed
heap; Xmx is never treated as resident or consumed memory.

## Workload and execution proof

Payload schedules and durations are unchanged: fixed Low 1 command + 1 UI line/s,
Normal 2 + 20/s, Heavy 8 + 100/s. The four-phase payload is 0 input for 240s,
2 + 20/s for 420s, 8 + 100/s for 360s, then 180s recovery with zero new payload.
That gives 3,720 payload commands and 44,400 UI lines in the four-phase case.

An operation is due at the start of each slot: fixed t=0, 1/r, ... < duration.
All phases share one monotonic schedule. The Windows high-resolution waitable
timer is per handle; it neither spins nor calls timeBeginPeriod. No final
catch-up work is emitted outside the measured interval. A missed command/chat
deadline (>250ms), missing payload, failure, timeout or late acknowledgment makes
the case invalid, while preserving its evidence.

Each measured payload is an offline IRC frame dispatched through TwitchCraft's
real command queue and registered handler. The isolated-build hooks observe native
handler success and, for paid commands, the committed token charge. There is no
extra Minecraft success query for every payload. Only !night gets an independent
daytime query; periodic heartbeat and player-position queries provide separate
server evidence. Diagnostic/setup commands use distinct operation kinds and
do not inflate payload counts. The scheduler permits at most 16 pending
workload tasks, including tasks awaiting !night verification. Server
diagnostic requests have five-second acknowledgment timeouts; handler
completion is measured separately from Minecraft replies.

UI line counts are calls to the synthetic UI log producer, not proof of rendered
lines or genuine IRC reception. Command and chat rates are reported accordingly.
Existing instrumentation overhead includes !night verification, one-second
heartbeat/dispatcher probes, Input/Render queue probes, player-position queries
every two seconds, JVM JSON samples and low-rate JFR events. This overhead is
not zero or separately subtracted from resource measurements. The same
instrumentation is used for comparisons within this release; 1.9.25's
paused/helper-process results are not comparable.

## Continuous ticking and native tick performance

For both supported Minecraft versions, pause-when-empty-seconds=0 is verified before Java
launches. A forced loaded chunk at 0,0 is acknowledged and queried before timing.
Acknowledged time-query-gametime heartbeats must advance throughout the interval
with no >2.5s gap, and stdout must contain no pause messages. Time-set-day payloads
change daytime, not that simulation game-time counter.

TPS comes from game-time increments divided by acknowledgment timestamps.
Short windows include response jitter and can occasionally exceed 20; this is
an observed rate estimate, not a claim that the vanilla tick target increased.
Minecraft's built-in net.minecraft.server:type=Server JMX MBean supplies the
tickTimes ring and averageTickTime. The vanilla long[] uses nanoseconds (verified
against the actual 26.3 server implementation), converted to milliseconds.
Changed ring slots are observed once per sample; the initial ring is baseline.
Percentiles/overruns describe those observed slots, not an exhaustive per-tick
trace. Missing/incompatible JMX data or insufficient coverage is invalid.

The native perf diagnostic ZIP is produced before warmup/timing. Its
server.properties.txt is the source for effective view/simulation values.
Requested values remain 2/2, 12/10, 12/10, 32/32; any clamping is recorded.
This proves runtime configuration, not that player-driven chunk streaming at
those distances occurred. The same forced chunk and seed improve comparability.

## JVM GC, UI and local IRC latency

GC MXBean collection frequency/elapsed collection time and JFR top-level
jdk.GCPhasePause stop-the-world durations are separate metrics. Collection elapsed
time is not mislabeled as pause time. The JFR allocation weight is a low-rate
(one sample/s target) estimate; no samples means no estimate, not zero allocation.
Zero observed pauses are reported as zero observations when recording is valid.
Heap pressure is available as used/max percentiles; pauses >200ms are counted.
These metrics are distinct from the preserved synthetic .NET GC diagnostics.

WM_NULL measures responsiveness to a Windows message. A separate background WPF
dispatcher callback measures enqueue-to-execution delay once per second. Neither
is rendered frame time or input-to-display latency. Coverage of both is required.

All automated Minecraft scenarios, including the focused -LocalPath case,
use offline IRC frames through the real parser, queue, DispatchAsync and
registered handlers. Seven commands rotate: !night, !troll, !help,
!playerlist, !tokens, !tokenleaderboard and !tokenrank. Every 64th
request instead invokes !anvil TCB_Player01, which clears a column and
places an anvil above a real simulated player. !mob and !swarm are not
scheduled. This frequency controls the additional world-physics workload.

The isolated-build observer requires real handler success. A lightweight hook
in the successful production paid-command callback records the actual charge
without two extra cached balance lookups during each measured command. After
the timed window, independent balances for all 32 funded viewers must match
each viewer's expected spend and the individual native charge observations.
Historical per-command balance-read captures use a distinct comparison key.
An independent daytime query follows only !night; ordinary Minecraft
heartbeats establish server responsiveness for other handlers. Temporary
block placement from !anvil, sound playback and outgoing Twitch messages
are NOT independently verified. Handler completion is timed separately
from optional verification, and player position probes run every two seconds.
Measured chunk counters must increase during timing.
The disposable app disables viewer/channel rate limits and global gameplay
cooldowns only to exercise the scheduled workload. No Twitch socket,
authentication, network reader or live Twitch network delay is involved.
The 397-case suite has 288 primary Minecraft runs and 10 additional
four-phase/focused-IRC/spike Minecraft cases.

## Validity, resume and reports

validation.json distinguishes execution/graceful cleanup, payload delivery,
Minecraft processing/ticking, applied configuration and required measurements.
All must pass. Raw operations, heartbeat, JVM, process-tree, monitor and validation
evidence are hashed. Checkpoints and offline comparisons recheck hashes and
semantics. Missing data never becomes a zero or a fabricated successful case.

PERFORMANCE-REPORT.md excludes invalid cases from means and comparisons, separates
focused IRC scenarios from the other registered-handler command experiments, and shows between-repeat ranges.
Two repeats are exploratory; the report declares no statistically significant
winner. The existing startup, synthetic diagnostic and long-soak reports remain.
Power plan, RAM, CPU and host/background CPU context help identify confounders.
The separate Node.js player simulator contributes to the monitor's background
CPU estimate, not to TwitchCraft or JVM CPU. Clock-speed snapshots do not
establish thermal throttling.

## Remaining boundaries

The automated Minecraft suite has connected simulated protocol clients
that move and receive chunks, but it does not measure human interactions,
game-client graphics rendering, combat/mining or real Twitch network delay.
The original manual/live test tools remain available. No thermal sensor or
throttling proof, WPF frame rendering, genuine Twitch network latency or exact
allocation tracing is claimed. Other Minecraft versions/modded servers require compatible native
diagnostics and may fail honestly; other environments must be checked independently.

Primary background references: [Minecraft's JMX announcement](https://feedback.minecraft.net/hc/en-us/articles/360044911972-Minecraft-Java-Edition-Nether-Release),
[empty-server pause setting introduction](https://www.minecraft.net/nl-nl/article/minecraft-java-edition-1-21-2).
Actual property behavior, tick-ring units and perf report contents were checked
against the supplied installed server and disposable executions, rather than
assuming diagnostic commands or prose unit descriptions apply to every version.

Background dispatcher timeouts use a two-second deadline. The full workload and ticking probe continue. Verified timeouts are reported as a rate and suppress the case's dispatcher latency percentiles. Trace timestamps must account for the time spent waiting on a timed-out probe. A responsive WM_NULL alone cannot rule out dispatcher priority starvation. Undefined JVM GC/CPU counters invalidate required diagnostics. Test-ProcessCounters.ps1 and Test-FailureRecovery.ps1 provide optional calibration, isolated path guards, crash and full two-minute resume checks.

Synthetic diagnostics stop the allocation and GC counters at the same boundary as the workload stopwatch, before persistence verification, queue draining or percentile aggregation. Rendering retains every callback interval (the 8192-batch reservoir cap applies only to non-rendering diagnostics). The monitor resets host CPU history for each case, preserves the explicit JVM identity without rebuilding its tracking table each sample, and avoids synchronous phase beeps in unattended synthetic cases. Manual phase alerts remain enabled. These changes alter instrumentation; start a fresh benchmark rather than combine new results with older captures.

Synthetic diagnostic evidence checks operation counts against actual elapsed time and verifies Queue submissions equal accepted plus rejected items. Queue attempts/s is not completed-work throughput; accepted work must still drain successfully outside the timed interval.
