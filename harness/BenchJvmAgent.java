// Benchmark-only Java 17+ agent. No Minecraft bytecode changes or remote JMX port.
// All files live beside the disposable case, never in the normal installation.
import java.lang.instrument.Instrumentation;
import java.lang.management.*;
import java.nio.file.*;
import java.nio.charset.StandardCharsets;
import java.time.Instant;
import java.util.*;
import javax.management.*;
import com.sun.management.GarbageCollectionNotificationInfo;
import javax.management.openmbean.CompositeData;
import jdk.jfr.consumer.RecordingStream;
import jdk.jfr.FlightRecorder;
import java.util.concurrent.atomic.AtomicLong;

public final class BenchJvmAgent {
    private static Path dir;
    private static final long pid = ProcessHandle.current().pid();
    private static RecordingStream recording;
    private static long[] previousTicks;
    private static volatile boolean jfrReady, jfrClosed;
    private static final AtomicLong jfrFlushes=new AtomicLong();
    private static final AtomicLong eventWriteFailures=new AtomicLong();
    static String q(String s) {
        StringBuilder b = new StringBuilder("\"");
        for (char c : s.toCharArray()) {
            if (c == '\\' || c == '"') b.append('\\').append(c);
            else if (c < 32) b.append(String.format(Locale.ROOT, "\\u%04x", (int)c));
            else b.append(c);
        }
        return b.append('"').toString();
    }
    private static synchronized void event(String fields) {
        try { Files.writeString(dir.resolve("jvm-events.jsonl"), "{\"EpochMs\":" + System.currentTimeMillis() + ",\"Pid\":" + pid + "," + fields + "}\n",
                StandardCharsets.UTF_8, StandardOpenOption.CREATE, StandardOpenOption.APPEND); }
        catch (Exception e) {
            eventWriteFailures.incrementAndGet();
            System.err.println("ULTRABENCH event write failed: " + e);
        }
    }
    public static void premain(String ignored, Instrumentation instrumentation) throws Exception {
        String location = System.getenv("TCB_JVM_DIR"), nonce = System.getenv("TCB_JVM_NONCE");
        if (location == null || nonce == null || nonce.length() != 32)
            throw new IllegalStateException("Missing isolated JVM evidence directory/nonce");
        dir = Path.of(location); Files.createDirectories(dir);
        RuntimeMXBean runtime = ManagementFactory.getRuntimeMXBean();
        List<String> args = runtime.getInputArguments();
        String identity = "{\"SchemaVersion\":1,\"Pid\":" + pid + ",\"StartEpochMs\":" + runtime.getStartTime() +
            ",\"Nonce\":" + q(nonce) + ",\"JavaHome\":" + q(System.getProperty("java.home")) +
            ",\"JavaVersion\":" + q(System.getProperty("java.version")) + ",\"Command\":" + q(System.getProperty("sun.java.command", "")) +
            ",\"InputArguments\":[" + String.join(",", args.stream().map(BenchJvmAgent::q).toList()) + "]}";
        Files.writeString(dir.resolve("jvm-identity.tmp"), identity, StandardCharsets.UTF_8);
        Files.move(dir.resolve("jvm-identity.tmp"), dir.resolve("jvm-identity.json"), StandardCopyOption.REPLACE_EXISTING);
        for (GarbageCollectorMXBean gc : ManagementFactory.getGarbageCollectorMXBeans()) {
            if (gc instanceof NotificationEmitter emitter) emitter.addNotificationListener((notification, handback) -> {
                if (!notification.getType().equals(GarbageCollectionNotificationInfo.GARBAGE_COLLECTION_NOTIFICATION)) return;
                var info = GarbageCollectionNotificationInfo.from((CompositeData)notification.getUserData());
                event("\"Kind\":\"GCCollection\",\"Collector\":" + q(info.getGcName()) + ",\"Cause\":" + q(info.getGcCause()) +
                    ",\"CollectionDurationMs\":" + info.getGcInfo().getDuration() + ",\"UptimeMs\":" + info.getGcInfo().getEndTime());
            }, null, null);
        }
        try {
            var eventNames=FlightRecorder.getFlightRecorder().getEventTypes().stream().map(t->t.getName()).toList();
            if(!eventNames.contains("jdk.GCPhasePause") || !eventNames.contains("jdk.ObjectAllocationSample"))
                throw new IllegalStateException("Required JFR diagnostic events are unavailable");
            recording = new RecordingStream();
            recording.setMaxAge(java.time.Duration.ofSeconds(10));
            recording.enable("jdk.GCPhasePause").withoutStackTrace().withThreshold(java.time.Duration.ZERO);
            recording.enable("jdk.ObjectAllocationSample").withoutStackTrace().with("throttle", "1/s");
            recording.onEvent("jdk.GCPhasePause", e -> event("\"Kind\":\"GCPause\",\"StartEpochMs\":" + e.getStartTime().toEpochMilli() +
                ",\"DurationMs\":" + e.getDuration().toNanos()/1e6));
            recording.onEvent("jdk.ObjectAllocationSample", e -> event("\"Kind\":\"AllocationSample\",\"StartEpochMs\":" + e.getStartTime().toEpochMilli() +
                ",\"EstimatedBytes\":" + e.getLong("weight")));
            recording.onError(e -> event("\"Kind\":\"JfrError\",\"Error\":" + q(e.toString())));
            recording.onMetadata(metadata -> {
                if(!jfrReady) {
                    jfrReady=true;
                    event("\"Kind\":\"RecordingReady\",\"GcPauseEvent\":true,\"AllocationEvent\":true");
                }
            });
            recording.onFlush(() -> jfrFlushes.incrementAndGet());
            recording.onClose(() -> jfrClosed=true);
            // RecordingStream.startAsync creates a non-daemon thread which can
            // keep an otherwise finished JVM alive. Run the blocking stream on
            // our own daemon. The runner's five-second post-measurement grace
            // drains relevant events; no blocking shutdown hook is necessary.
            Thread stream = new Thread(() -> {
                try (RecordingStream current = recording) { current.start(); }
                catch (Throwable e) { event("\"Kind\":\"JfrError\",\"Error\":" + q(e.toString())); }
            }, "UltraBench JFR stream");
            stream.setDaemon(true); stream.start();
            event("\"Kind\":\"Capability\",\"Jfr\":true");
        } catch (Throwable e) { event("\"Kind\":\"Capability\",\"Jfr\":false,\"Error\":" + q(e.toString())); }
        Thread sampler = new Thread(() -> {
            while (true) {
                try { sample(); Thread.sleep(1000); }
                catch (InterruptedException stop) { return; }
                catch (Throwable e) { event("\"Kind\":\"SamplerError\",\"Error\":" + q(e.toString())); try { Thread.sleep(1000); } catch (InterruptedException stop) { return; } }
            }
        }, "UltraBench JVM sampler");
        sampler.setDaemon(true); sampler.start();
    }
    private static void sample() throws Exception {
        var heap = ManagementFactory.getMemoryMXBean().getHeapMemoryUsage();
        var os = (com.sun.management.OperatingSystemMXBean)ManagementFactory.getOperatingSystemMXBean();
        long count = 0, ms = 0;
        var collectors = ManagementFactory.getGarbageCollectorMXBeans();
        if (collectors.isEmpty()) { count=-1; ms=-1; }
        for (var gc : collectors) {
            long collections=gc.getCollectionCount(), elapsed=gc.getCollectionTime();
            // MXBean uses -1 for undefined counters: preserve that missingness.
            count = count<0 || collections<0 ? -1 : count+collections;
            ms = ms<0 || elapsed<0 ? -1 : ms+elapsed;
        }
        StringBuilder ticks = new StringBuilder("[");
        Double average = null;
        MBeanServer server = ManagementFactory.getPlatformMBeanServer();
        ObjectName name = new ObjectName("net.minecraft.server:type=Server");
        if (server.isRegistered(name)) {
            Object value = server.getAttribute(name, "tickTimes");
            average = ((Number)server.getAttribute(name, "averageTickTime")).doubleValue();
            // Vanilla's actual long[] is nanoseconds (verified against the 26.3
            // implementation); do not treat release-note prose as a unit contract.
            // Only newly changed slots are counted; the initial ring is baseline.
            if (value instanceof long[] current) {
                current=current.clone();
                if (previousTicks != null && previousTicks.length == current.length) {
                    for (int i=0; i<current.length; i++) if (current[i] > 0 && current[i] != previousTicks[i]) {
                        if (ticks.length() > 1) ticks.append(','); ticks.append(current[i]/1e6);
                    }
                }
                previousTicks = current;
            }
        }
        ticks.append(']');
        String row = "{\"SampleSchemaVersion\":2,\"EventWriteFailures\":" + eventWriteFailures.get() + ",\"EpochMs\":" + System.currentTimeMillis() + ",\"MonotonicNs\":" + System.nanoTime() + ",\"Pid\":" + pid + ",\"UptimeMs\":" + ManagementFactory.getRuntimeMXBean().getUptime() +
            ",\"ProcessCpuNs\":" + os.getProcessCpuTime() + ",\"HeapUsedBytes\":" + heap.getUsed() + ",\"HeapCommittedBytes\":" + heap.getCommitted() +
            ",\"HeapMaxBytes\":" + heap.getMax() + ",\"GcCount\":" + count + ",\"GcCollectionMs\":" + ms +
            ",\"JfrReady\":" + jfrReady + ",\"JfrClosed\":" + jfrClosed + ",\"JfrFlushes\":" + jfrFlushes.get() +
            ",\"AverageTickMs\":" + average + ",\"ObservedTickMs\":" + ticks + "}\n";
        Files.writeString(dir.resolve("jvm-samples.jsonl"), row, StandardCharsets.UTF_8, StandardOpenOption.CREATE, StandardOpenOption.APPEND);
    }
}
