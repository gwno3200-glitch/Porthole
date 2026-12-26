// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 The Porthole authors. See LICENSE.
import Foundation
import UIKit
import Metal
import os

/// One reading of how the phone and the game are doing.
struct TelemetrySample {
    var time = Date()
    var fps = 0.0            // presents per second over the last interval
    var lowFPS = 0.0         // reciprocal of the average of the slowest 1% of recent present intervals
    var cpuPercent = 0.0     // all of this app's threads; 100 = one full core
    var threads = 0
    var footprintMB = 0.0    // what iOS counts against the app (phys_footprint)
    var availableMB = 0.0    // memory left before iOS would terminate the app
    var gpuMB = 0.0          // Metal allocations
    var thermal = "cool"
    var battery: Double?     // 0...1
    var drainPerHour: Double?// percentage points per hour since the game started
    var lowPowerMode = false
    var mode = ""
    var gpuBusyPercent: Double?   // share of the last second the GPU was busy; nil = not measured (only while the full readout is shown)
    var gpuFrameMs: Double?       // GPU time per presented frame
    var inputLagMs: Double?       // an estimate of the lag a press has (InputLagEstimate: the game's frames and the screen delay); nil until both are measured
    var gameFrameMs: Double?      // the game's own frame time, from the pictures it puts on the screen (PresentTimer)
    var screenDelayMs: Double?    // from the game asking for a picture to the picture being on the screen (PresentTimer)
    var topThreadPercent: Double? // the busiest thread, 100 = one full core: a game held back by one thread while the total stays low
    var engine = EngineStats()    // swap file, memory split and page-in rate, from the log (only while the full readout is shown)

    var frameMs: Double { fps > 0 ? 1000 / fps : 0 }

    var compact: String {
        String(format: "%.0f fps | %.0f%% cpu | %.1f GB | %@", fps, cpuPercent, footprintMB / 1024, thermal)
            + (battery.map { String(format: " | %.0f%%", $0 * 100) } ?? "")
    }

    var full: String {
        var lines = [String(format: "FPS %.0f (low %.0f)   frame %.1f ms", fps, lowFPS, frameMs)]
        lines.append(String(format: "CPU %.0f%% on %d threads", cpuPercent, threads))
        lines.append(String(format: "App mem %.2f GB   free %.2f GB   GPU %.2f GB", footprintMB / 1024, availableMB / 1024, gpuMB / 1024))
        var heat = "Heat: \(thermal)"
        if let battery {
            heat += String(format: "   Battery %.0f%%", battery * 100)
            if let drainPerHour { heat += String(format: " (%@%.0f%%/h)", drainPerHour > 0 ? "-" : "+", abs(drainPerHour)) }
        }
        if lowPowerMode { heat += "   Low Power Mode" }
        lines.append(heat)
        if let gpuBusyPercent {
            lines.append(String(format: "GPU busy %.0f%%", gpuBusyPercent) + (gpuFrameMs.map { String(format: " (%.1f ms a frame)", $0) } ?? "") + (topThreadPercent.map { String(format: "   busiest thread %.0f%%", $0) } ?? ""))
        } else if let topThreadPercent { lines.append(String(format: "Busiest thread %.0f%%", topThreadPercent)) }
        if let used = engine.swapFileUsedMB, let cap = engine.swapFileCapMB, cap > 0 {
            let percent = Double(used) / Double(cap) * 100
            var swap = String(format: "Swap file %.2f of %.2f GB (%.0f%%)", Double(used) / 1024, Double(cap) / 1024, percent)
            if percent >= 90 { swap += "  FULL SOON" }
            lines.append(swap)
            var detail = ""
            if let backed = engine.swapBackedMB { detail += String(format: "in swap %.2f GB", Double(backed) / 1024) }
            if let peak = engine.swapPeakMB { detail += String(format: "%@peak %.2f GB", detail.isEmpty ? "" : "   ", Double(peak) / 1024) }
            if let refused = engine.swapRefused, refused > 0 { detail += "   refused \(refused)" }
            if let coverage = engine.swapCoverage { detail += "   covers \(coverage)" }
            if !detail.isEmpty { lines.append(detail) }
        }
        if engine.compressedMB != nil || engine.readMBPerSecond != nil {
            var memory = ""
            if let c = engine.compressedMB { memory += String(format: "Compressed %.2f GB", Double(c) / 1024) }
            if let e = engine.externalMB { memory += String(format: "%@file-backed %.2f GB", memory.isEmpty ? "" : "   ", Double(e) / 1024) }
            if let r = engine.readMBPerSecond { memory += String(format: "%@paging in %.1f MB/s", memory.isEmpty ? "" : "   ", r) }
            if !memory.isEmpty { lines.append(memory) }
        }
        lines.append("Mode: \(mode)")
        return lines.joined(separator: "\n")
    }

    var csvLine: String {
        let f = Self.iso(time)
        return String(format: "%@,%.1f,%.1f,%.0f,%d,%.0f,%.0f,%.0f,%@,%@,%@,%d,%@",
                      f, fps, lowFPS, cpuPercent, threads, footprintMB, availableMB, gpuMB, thermal,
                      battery.map { String(format: "%.3f", $0) } ?? "", drainPerHour.map { String(format: "%.1f", $0) } ?? "",
                      lowPowerMode ? 1 : 0, mode)
    }
    /// "2026-10-07T13:58:26Z" from the C library. An ISO8601DateFormatter made every second here went through ICU, which crashed (a read of unmapped memory inside
    /// SimpleDateFormat) in the middle of a game on 2026-10-07; the same thing had already happened after a game ended (see SaveBackup.fileStamp).
    static func iso(_ date: Date) -> String {
        var t = time_t(date.timeIntervalSince1970), parts = tm()
        gmtime_r(&t, &parts)
        var buffer = [CChar](repeating: 0, count: 32)
        strftime(&buffer, buffer.count, "%Y-%m-%dT%H:%M:%SZ", &parts)
        return String(cString: buffer)
    }
    static let csvHeader = "time,fps,fps_low,cpu_pct,threads,app_mb,free_mb,gpu_mb,thermal,battery,drain_pct_per_hour,low_power,mode"
}

/// Samples once a second while a game runs. Shown in the HUD, logged every 15 s, and appended every 5 s to `Documents/telemetry.csv`
/// (visible in the Files app) so a whole session can be looked at afterwards.
final class Telemetry {
    static let shared = Telemetry()
    private(set) var latest = TelemetrySample()
    var onSample: ((TelemetrySample) -> Void)?
    /// A sentence for the person when the game is close to running out of memory (see `checkAlerts`).
    var onAlert: ((String) -> Void)?
    private var alertsShown = 0, lastAlert = Date.distantPast, lastEngine = EngineStats()

    private var timer: Timer?
    private var lastPresents: UInt64 = 0
    private var lastTick = Date()
    private var lastResources: porthole_process_resources?
    private var lastThreadCount = 0
    private var traceWasActive = false
    private var traceThroughMs = 0.0
    private var tracePresents: UInt64 = 0
    private var traceOpenStall: UInt64 = 0
    private var traceStallStage = 0
    private var sustainedPresents: UInt64?
    private var frameGaps = [madeira_frame_gap](repeating: madeira_frame_gap(), count: 32)
    private var frameIntervals = [UInt32](repeating: 0, count: 2048)
    private var lastLowFPS = 0.0
    private var ticks = 0
    // Whole-session tallies for compatibility reports (see CompatStore).
    private var sessionFPS: [Double] = []
    private var sessionHeat = 0
    private var sessionStart = Date()
    /// Called about once a minute while sampling, with the session so far.
    var onCheckpoint: ((CompatSessionStats) -> Void)?
    private var startBattery: (level: Double, time: Date)?
    private let device = MTLCreateSystemDefaultDevice()
    /// The full HUD and the opt-in trace use GPU completion handlers.
    static var detailWanted = false
    private var gpuMeterOn = false, lastGPUBusy = 0.0, lastGPUBuffers: UInt64 = 0
    private let csvURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("telemetry.csv")
    // Memory over the session, for the `[mem-summary]` line and the pressure log (0.50.120).
    private var peakFootprintMB = 0.0, peakGPUMB = 0.0, minFreeMB = Double.greatestFiniteMagnitude
    private var secondsBelow1GB = 0, secondsBelow500MB = 0
    private var pressureEvents = 0, relieved = 0
    private var inRedZone = false
    private var pressureSource: DispatchSourceMemoryPressure?

    func start() {
        guard timer == nil else { return }
        Task { @MainActor in CPUClampMonitor.shared.start() }
        UIDevice.current.isBatteryMonitoringEnabled = true
        lastPresents = madeira_frame_count(); lastTick = Date(); lastLowFPS = 0; ticks = 0
        lastResources = Self.processResources()
        lastThreadCount = 0
        traceWasActive = UIApplication.shared.applicationState == .active
        traceThroughMs = lastResources?.wall_ms ?? ProcessInfo.processInfo.systemUptime * 1000
        tracePresents = madeira_shown_frame_count()
        traceOpenStall = 0
        traceStallStage = 0
        sustainedPresents = nil
        sessionFPS = []; sessionHeat = 0; sessionStart = Date()
        let level = Double(UIDevice.current.batteryLevel)
        startBattery = level >= 0 ? (level, Date()) : nil
        prepareCSV()
        peakFootprintMB = 0; peakGPUMB = 0; minFreeMB = .greatestFiniteMagnitude
        secondsBelow1GB = 0; secondsBelow500MB = 0; pressureEvents = 0; relieved = 0; inRedZone = false
        alertsShown = 0; lastAlert = .distantPast; lastEngine = EngineStats()
        watchMemoryPressure()
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.sample() }
    }

    /// iOS tells an app when memory runs short (warning, then critical) well before it ends the app. Before 0.50.120 nothing here listened.
    /// What happens: one `[mem-pressure]` line with the numbers, and the host's malloc caches (freed memory it kept for itself) go back to
    /// the system. That touches no game memory. The guest's own memory is the engine's (swap tier, video budget), not changed here.
    private func watchMemoryPressure() {
        pressureSource?.cancel()
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical, .normal], queue: .main)
        source.setEventHandler { [weak self] in
            guard let self, let source = self.pressureSource else { return }
            let event = source.data
            let name = event.contains(.critical) ? "CRITICAL" : event.contains(.warning) ? "warning" : "back to normal"
            self.pressureEvents += event.contains(.normal) ? 0 : 1
            var freed = 0
            if !event.contains(.normal) { freed = Int(malloc_zone_pressure_relief(nil, 0)); self.relieved += freed }
            LogStore.shared.log(String(format: "[mem-pressure] %@: app %.0f MB, free %.0f MB, gpu %.0f MB; malloc gave back %d MB",
                                       name, Self.footprintMB(), Double(os_proc_available_memory()) / 1_048_576,
                                       Double(self.device?.currentAllocatedSize ?? 0) / 1_048_576, freed >> 20))
        }
        source.resume()
        pressureSource = source
    }

    /// The memory over the run so far. Written when the run ends and once a minute while it goes on, so a run that iOS ends still leaves its latest figures in the log
    /// (the Last time card reads the newest one).
    private func memorySummaryText() -> String {
        String(format: "[mem-summary] %d min: peak app %.0f MB, peak gpu %.0f MB, least free %.0f MB; %d s under 1 GB free, %d s under 500 MB; %d pressure events, malloc gave back %d MB",
               ticks / 60, peakFootprintMB, peakGPUMB, minFreeMB == .greatestFiniteMagnitude ? 0 : minFreeMB,
               secondsBelow1GB, secondsBelow500MB, pressureEvents, relieved >> 20)
    }

    func stop() {
        timer?.invalidate(); timer = nil; if gpuMeterOn { madeira_gpu_meter_enable(0); gpuMeterOn = false }
        Task { @MainActor in CPUClampMonitor.shared.stop() }
        pressureSource?.cancel(); pressureSource = nil
        if ticks > 0 { LogStore.shared.log(memorySummaryText()) }
    }

    private func sample() {
        let now = Date(), presents = madeira_frame_count()
        let seconds = now.timeIntervalSince(lastTick)
        let fps = seconds > 0 && presents >= lastPresents ? Double(presents - lastPresents) / seconds : 0
        lastPresents = presents; lastTick = now
        var s = TelemetrySample()
        s.time = now; s.fps = fps
        let detailWanted = Self.detailWanted
        // The HUD can start sampling while the Wine worker is still applying
        // the game's settings. Read its trace mode once per sample.
        let traceMode = winios_load_trace_active()
        let tracePower = traceMode == 2
        let resources = Self.processResources()
        let delta = Self.processDelta(previous: lastResources, current: resources)
        lastResources = resources
        let needsThreadUsage = detailWanted || delta == nil
        var threadCPU: Double?, topCPU: Double?
        if needsThreadUsage || ticks % 15 == 0 {
            let cpu = Self.threads(measureUsage: needsThreadUsage)
            lastThreadCount = cpu.count
            threadCPU = cpu.total
            topCPU = cpu.busiest
        }
        s.cpuPercent = delta.map { 100 * $0.cpu_ms / $0.wall_ms } ?? threadCPU ?? 0
        s.threads = lastThreadCount
        let logPacing = (ticks + 1) % 15 == 0
        if detailWanted || logPacing { measureFramePacing(log: logPacing) }
        s.lowFPS = lastLowFPS
        let memory = Self.memory()
        s.footprintMB = memory.footprint
        s.availableMB = Double(os_proc_available_memory()) / 1_048_576
        s.gpuMB = Double(device?.currentAllocatedSize ?? 0) / 1_048_576
        let power = PowerManager.shared
        if power.chosen == .sustained {
            let shown = madeira_shown_frame_count()
            if let before = sustainedPresents, shown >= before, let delta {
                let elapsed = delta.wall_ms / 1000
                let underPressure = MainActor.assumeIsolated {
                    let monitor = CPUClampMonitor.shared
                    return monitor.state == .clamped || monitor.pressure >= 10
                }
                power.observeSustainedFrames(seconds: elapsed, fps: Double(shown - before) / elapsed,
                                             cpuPercent: s.cpuPercent, joules: Double(delta.energy_nj) / 1e9,
                                             cpuUnderPressure: underPressure)
            } else {
                power.observeSustainedFrames(seconds: 0, fps: 0, cpuPercent: 0, joules: 0, cpuUnderPressure: true)
            }
            sustainedPresents = shown
        } else {
            sustainedPresents = nil
        }
        s.thermal = power.thermalName
        s.mode = "\(power.effective.title), \(power.effective.detail)" + (power.effective != power.chosen ? " (forced: hot)" : "")
        s.lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        let level = Double(UIDevice.current.batteryLevel)
        if level >= 0 {
            s.battery = level
            if let start = startBattery, now.timeIntervalSince(start.time) >= 120 {
                s.drainPerHour = (start.level - level) * 100 / (now.timeIntervalSince(start.time) / 3600)
            }
        }
        if detailWanted || tracePower {
            if !gpuMeterOn { madeira_gpu_meter_enable(1); gpuMeterOn = true; lastGPUBusy = madeira_gpu_meter_busy_seconds(); lastGPUBuffers = madeira_gpu_meter_cmdbufs() }
            else {
                let busy = madeira_gpu_meter_busy_seconds(), buffers = madeira_gpu_meter_cmdbufs()
                let used = max(0, busy - lastGPUBusy)
                if buffers > lastGPUBuffers {
                    s.gpuBusyPercent = min(100, used / max(0.001, seconds) * 100)
                    if fps > 0 { s.gpuFrameMs = used * 1000 / (fps * seconds) }
                }
                lastGPUBusy = busy; lastGPUBuffers = buffers
            }
        } else if gpuMeterOn {
            madeira_gpu_meter_enable(0)
            gpuMeterOn = false
        }
        if detailWanted {
            s.topThreadPercent = topCPU
            s.engine = EngineStats.read(from: LogStore.shared.logFileURL)
        }
        if traceMode != 0 { logLoadTrace(s, resources: resources, delta: delta, compressed: memory.compressed, recordPower: tracePower) }
        if PresentTimer.shared.isRunning {
            // With frame generation making pictures, a game frame is more than one picture, and the engine says how fast the game itself draws.
            let (generating, perFrame, gameFPS) = MainActor.assumeIsolated { () -> (Bool, Int, Double?) in
                let ls = LosslessScaling.shared, st = ls.engineStatus()
                guard ls.live.enabled, st["state"] == "generating" else { return (false, 1, nil) }
                return (true, 1 + ls.live.generated, st["game"].flatMap { Double($0) }.flatMap { $0 > 0 ? $0 : nil })
            }
            s.gameFrameMs = gameFPS.map { 1000 / $0 } ?? PresentTimer.shared.frameMs(picturesPerFrame: perFrame)
            s.screenDelayMs = PresentTimer.shared.screenMs(picturesPerFrame: perFrame)
            s.inputLagMs = InputLagEstimate.milliseconds(frameMs: s.gameFrameMs, screenMs: s.screenDelayMs, readMs: InputLagMeter.shared.medianToReadMs, generating: generating)
            if ticks % 10 == 0, let lag = s.inputLagMs, let frame = s.gameFrameMs, let screen = s.screenDelayMs {
                LogStore.shared.log(String(format: "[latency] game frame %.0f ms%@, a picture from the game asking for it to the screen %.0f ms%@%@: estimated input lag %.0f ms", frame, gameFPS != nil ? " (from the engine)" : "", screen,
                                           generating ? String(format: ", %d pictures a frame", perFrame) : "", InputLagMeter.shared.medianToReadMs.map { String(format: ", the controller read in %.0f ms", $0) } ?? "", lag))
            }
        }
        latest = s
        peakFootprintMB = max(peakFootprintMB, s.footprintMB); peakGPUMB = max(peakGPUMB, s.gpuMB)
        if s.availableMB > 0 {
            minFreeMB = min(minFreeMB, s.availableMB)
            if s.availableMB < 1024 { secondsBelow1GB += 1 }
            if s.availableMB < 500 { secondsBelow500MB += 1 }
            // the red zone is entered below 400 MB free and left above 700 MB, so the log shows episodes, not a flicker
            if !inRedZone, s.availableMB < 400 { inRedZone = true; LogStore.shared.log(String(format: "[mem-pressure] red zone: only %.0f MB free, app %.0f MB, gpu %.0f MB", s.availableMB, s.footprintMB, s.gpuMB)) }
            else if inRedZone, s.availableMB > 700 { inRedZone = false; LogStore.shared.log(String(format: "[mem-pressure] red zone over: %.0f MB free", s.availableMB)) }
        }
        checkAlerts(s, now: now)
        if fps > 0, sessionFPS.count < 20_000 { sessionFPS.append(fps) }
        sessionHeat = max(sessionHeat, Self.heatLevel(s.thermal))
        ticks += 1
        if ticks % 60 == 0 { onCheckpoint?(sessionStats()) }
        if ticks % 5 == 0 { appendCSV(s.csvLine) }
        if ticks % 60 == 0 { LogStore.shared.log(memorySummaryText()) }
        if ticks % 15 == 0 { LogStore.shared.log("[telemetry] " + s.compact + String(format: " | free %.0f MB | gpu %.0f MB | %@", s.availableMB, s.gpuMB, s.mode)) }
        onSample?(s)
    }

    private func logLoadTrace(_ s: TelemetrySample, resources: porthole_process_resources?,
                              delta: porthole_process_resources?, compressed: Double?, recordPower: Bool) {
        let nowMs = resources?.wall_ms ?? ProcessInfo.processInfo.systemUptime * 1000
        let active = UIApplication.shared.applicationState == .active
        if active && traceWasActive {
            let last = madeira_last_visible_present()
            let lastMs = Double(last.when_ns) / 1e6
            let age = nowMs - lastMs
            let stage = age >= 6000 ? 2 : age >= 1500 ? 1 : 0
            if last.when_ns != 0, stage > 0, last.when_ns != traceOpenStall || stage > traceStallStage {
                traceOpenStall = last.when_ns
                traceStallStage = stage
                var thread = porthole_load_thread_sample()
                let status = porthole_load_qos_sample(last.pid, last.tid, &thread)
                LogStore.shared.log(String(format: "[present-stall] start_ms=%.3f observed_ms=%.3f age_ms=%.0f pid=%04x tid=%04x cpu_pct=%.0f owner_host_tid=%llu owner_cpu_ms=%.1f owner_state=%d owner_status=%d",
                                           lastMs, nowMs, age, last.pid, last.tid, s.cpuPercent,
                                           thread.host_tid, thread.cpu_ms, thread.run_state, status))
            }
            let after = traceThroughMs
            let count = Int(frameGaps.withUnsafeMutableBufferPointer {
                madeira_frame_gaps($0.baseAddress, Int32($0.count), after)
            })
            for gap in frameGaps.prefix(count).reversed() {
                LogStore.shared.log(String(format: "[present-gap] start_ms=%.3f end_ms=%.3f duration_ms=%.3f (last visible layer)",
                                           gap.start_ms, gap.end_ms, gap.end_ms - gap.start_ms))
            }
            if count > 0 { traceThroughMs = max(traceThroughMs, frameGaps[0].end_ms) }
        }
        traceThroughMs = max(traceThroughMs, nowMs)
        traceWasActive = active
        guard recordPower else { return }
        let shown = madeira_shown_frame_count()
        let presents = shown >= tracePresents ? shown - tracePresents : 0
        tracePresents = shown
        let counters = delta.map {
            String(format: "dt_ms=%.1f cpu_pct=%.1f cpu_W=%.3f",
                   $0.wall_ms, s.cpuPercent, Double($0.energy_nj) / $0.wall_ms / 1e6)
                + " read_B=\($0.disk_read_bytes) page_ins=\($0.page_ins)"
        } ?? "process_counters=unavailable"
        let gpu = s.gpuBusyPercent.map { String(format: "%.1f", $0) } ?? "unavailable"
        let battery = s.battery.map { String(format: "%.1f", $0 * 100) } ?? "unavailable"
        let batteryState: String
        switch UIDevice.current.batteryState {
        case .unplugged: batteryState = "unplugged"
        case .charging: batteryState = "charging"
        case .full: batteryState = "full"
        default: batteryState = "unknown"
        }
        let compressedMB = compressed.map { String(format: "%.1f", $0) } ?? "unavailable"
        let frame = String(format: "uptime_ms=%.3f app_mb=%.1f", nowMs, s.footprintMB)
        LogStore.shared.log("[load-trace] \(frame) active=\(active ? 1 : 0) \(counters) presents=\(presents) gpu_busy_pct=\(gpu)"
                            + " compressed_mb=\(compressedMB) thermal=\(s.thermal) battery_pct=\(battery) power=\(batteryState)")
    }

    private static func processResources() -> porthole_process_resources? {
        var reading = porthole_process_resources()
        return porthole_read_process_resources(&reading) == 0 ? reading : nil
    }

    private static func processDelta(previous: porthole_process_resources?, current: porthole_process_resources?) -> porthole_process_resources? {
        guard let p = previous, var c = current,
              c.wall_ms > p.wall_ms, c.cpu_ms >= p.cpu_ms, c.energy_nj >= p.energy_nj,
              c.disk_read_bytes >= p.disk_read_bytes, c.page_ins >= p.page_ins else { return nil }
        c.wall_ms -= p.wall_ms
        c.cpu_ms -= p.cpu_ms
        c.energy_nj -= p.energy_nj
        c.disk_read_bytes -= p.disk_read_bytes
        c.page_ins -= p.page_ins
        return c
    }

    private func measureFramePacing(log: Bool) {
        let count = Int(frameIntervals.withUnsafeMutableBufferPointer { buffer in
            madeira_frame_times_us(buffer.baseAddress, Int32(buffer.count), 30_000, nil)
        })
        guard count >= 100 else { lastLowFPS = 0; return }
        let ordered = frameIntervals.prefix(count).sorted()
        let slowest = ordered.suffix((count + 99) / 100)
        let slowUs = Double(slowest.reduce(UInt64(0)) { $0 + UInt64($1) }) / Double(slowest.count)
        lastLowFPS = slowUs > 0 ? 1_000_000 / slowUs : 0
        if log {
            let totalUs = ordered.reduce(UInt64(0)) { $0 + UInt64($1) }
            let meanUs = Double(totalUs) / Double(count)
            guard meanUs > 0 else { return }
            let p95 = Double(ordered[(count * 95 + 99) / 100 - 1]) / 1000
            LogStore.shared.log(String(format: "[frame-pacing] last visible layer: %d intervals | %.2f fps | mean %.2f ms | p95 %.2f ms | 1%% low %.2f fps",
                                       count, 1_000_000 / meanUs, meanUs / 1000, p95, lastLowFPS))
        }
    }

    /// Tells the person, on screen, what is about to go wrong: the swap file nearly full, or the device nearly out of memory. Until 0.50.285 this was only a log line and
    /// "FULL SOON" in the expanded readout, so a stutter or a closed game came with no explanation. At most 4 times a session and 4 minutes apart.
    private func checkAlerts(_ s: TelemetrySample, now: Date) {
        if Self.detailWanted { lastEngine = s.engine }
        else if ticks % 10 == 5 { lastEngine = EngineStats.read(from: LogStore.shared.logFileURL) }
        guard alertsShown < 4, now.timeIntervalSince(lastAlert) > 240, ticks > 30 else { return }
        let swapOn = (lastEngine.swapFileCapMB ?? 0) > 0
        var text: String?
        if let used = lastEngine.swapFileUsedMB, let cap = lastEngine.swapFileCapMB, cap > 0, Double(used) / Double(cap) >= 0.92 {
            text = "Swap is almost full. If the game stutters or closes, raise Swap in this game's settings."
        } else if inRedZone {
            text = swapOn ? "Memory is almost full. Close other apps, or raise Swap in this game's settings."
                          : "Memory is almost full. Close other apps. If this keeps happening, turn on Swap in this game's settings."
        }
        guard let text else { return }
        alertsShown += 1; lastAlert = now
        LogStore.shared.log("[mem-alert] shown to the person: \(text)")
        onAlert?(text)
    }

    // MARK: This session, for compatibility reports

    private static let heatNames = ["cool", "warm", "hot", "critical"]
    private static func heatLevel(_ name: String) -> Int {
        switch name { case "warm": 1; case "hot": 2; case "very hot": 3; default: 0 }
    }

    /// Average and slowest-5% frame rate over the seconds in which the game drew anything, how long it ran, and how hot the phone got.
    func sessionStats() -> CompatSessionStats {
        let sorted = sessionFPS.sorted()
        let average = sorted.isEmpty ? nil : sorted.reduce(0, +) / Double(sorted.count)
        let low = sorted.isEmpty ? nil : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.05))]
        return CompatSessionStats(fpsAvg: average.map { ($0 * 10).rounded() / 10 }, fpsLow: low.map { ($0 * 10).rounded() / 10 },
                                  minutes: Int(Date().timeIntervalSince(sessionStart) / 60), thermal: Self.heatNames[sessionHeat], samples: sorted.count)
    }

    /// One line per run for comparing builds and settings (the benchmark games): the same numbers every time, with the build and the graphics choices in effect. Nil when the game drew nothing.
    func benchmarkLine(game: String, settings: String) -> String? {
        guard !sessionFPS.isEmpty else { return nil }
        let sorted = sessionFPS.sorted()
        func low(_ share: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * share))] }
        let average = sorted.reduce(0, +) / Double(sorted.count)
        let info = Bundle.main.infoDictionary
        let build = "\(info?["CFBundleShortVersionString"] as? String ?? "?") (\(info?["CFBundleVersion"] as? String ?? "?"))"
        return String(format: "[benchmark] game=\"%@\" build=%@ engine=%@ seconds=%d fps-avg=%.1f fps-1pct-low=%.1f fps-5pct-low=%.1f fps-min=%.1f peak-app-mb=%.0f peak-gpu-mb=%.0f least-free-mb=%.0f heat=%@ | %@",
                      game, build, CompatEngine.id, Int(Date().timeIntervalSince(sessionStart)), average, low(0.01), low(0.05), sorted[0], peakFootprintMB, peakGPUMB,
                      minFreeMB == .greatestFiniteMagnitude ? 0 : minFreeMB, Self.heatNames[sessionHeat], settings)
    }

    // MARK: Measurements

    private static func footprintMB() -> Double { memory().footprint }

    private static func memory() -> (footprint: Double, compressed: Double?) {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        guard kr == KERN_SUCCESS else { return (0, nil) }
        return (Double(info.phys_footprint) / 1_048_576, Double(info.compressed) / 1_048_576)
    }

    private static func threads(measureUsage: Bool) -> (total: Double?, count: Int, busiest: Double?) {
        var list: thread_act_array_t?
        var count: mach_msg_type_number_t = 0
        guard task_threads(mach_task_self_, &list, &count) == KERN_SUCCESS, let list else { return (nil, 0, nil) }
        defer { vm_deallocate(mach_task_self_, vm_address_t(UInt(bitPattern: list)), vm_size_t(Int(count) * MemoryLayout<thread_t>.stride)) }
        var total = 0.0, top = 0.0
        for index in 0..<Int(count) {
            let thread = list[index]
            defer { mach_port_deallocate(mach_task_self_, thread) }
            guard measureUsage else { continue }
            var info = thread_basic_info()
            var size = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<natural_t>.size)
            let kr = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(size)) { thread_info(thread, thread_flavor_t(THREAD_BASIC_INFO), $0, &size) }
            }
            if kr == KERN_SUCCESS, info.flags & TH_FLAGS_IDLE == 0 {
                let percent = Double(info.cpu_usage) / Double(TH_USAGE_SCALE) * 100
                total += percent
                top = max(top, percent)
            }
        }
        return (measureUsage ? total : nil, Int(count), measureUsage ? top : nil)
    }

    // MARK: CSV

    private func prepareCSV() {
        let fm = FileManager.default
        if let size = (try? fm.attributesOfItem(atPath: csvURL.path))?[.size] as? Int, size > 2_000_000 {
            let old = csvURL.deletingPathExtension().appendingPathExtension("prev.csv")
            try? fm.removeItem(at: old); try? fm.moveItem(at: csvURL, to: old)
        }
        if !fm.fileExists(atPath: csvURL.path) { try? (TelemetrySample.csvHeader + "\n").write(to: csvURL, atomically: true, encoding: .utf8) }
        appendCSV("# session start \(TelemetrySample.iso(Date()))")
    }

    private func appendCSV(_ line: String) {
        guard let handle = try? FileHandle(forWritingTo: csvURL), let data = (line + "\n").data(using: .utf8) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd(); try? handle.write(contentsOf: data)
    }
}
