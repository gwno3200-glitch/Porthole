// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 The Porthole authors. See LICENSE.
import Foundation

/// Copies what a Unity game writes to its own log (`AppData\LocalLow\<company>\<game>\Player.log`, `output_log.txt` in older ones) into Porthole's log while the game runs, as
/// `[game-log]` lines. A game that stops loading never ends, so a log read afterwards would never be there: this shows what the game itself said last (the scene it was
/// loading, the error it hit). Reads only what a file gained since the last look (at most 64 KB at a time, 1,500 lines a session). `env.PORTHOLE_GAME_LOG = 0` switches it off.
@MainActor
enum GameLogTail {
    private static var timer: DispatchSourceTimer?
    private static var state = State()
    private static let queue = DispatchQueue(label: "porthole.gamelog", qos: .utility)

    private final class State: @unchecked Sendable {
        let started = Date()
        let trace: Bool
        var nextDiscovery = 0.0, files = Set<URL>()
        var offsets: [URL: UInt64] = [:], lines = 0, announced = Set<URL>()
        init(trace: Bool = false) { self.trace = trace }
    }

    static func begin() {
        guard timer == nil, EngineOptions.value("env.PORTHOLE_GAME_LOG") != "0" else { return }
        let trace = MadeiraConfig.gameValue("env.PORTHOLE_LOAD_TRACE") ?? EngineOptions.value("env.PORTHOLE_LOAD_TRACE")
        let st = State(trace: trace == "1" || trace == "timing")
        state = st
        let root = AppModel.driveC.appendingPathComponent("users")
        let t = DispatchSource.makeTimerSource(queue: queue)
        let poll = st.trace ? 1 : 5
        t.schedule(deadline: .now() + .seconds(poll), repeating: .seconds(poll), leeway: .milliseconds(150))
        t.setEventHandler { Self.tick(st, root: root) }
        timer = t
        t.resume()
    }

    static func end() {
        timer?.cancel(); timer = nil
        let st = state
        queue.async { Self.tick(st, root: AppModel.driveC.appendingPathComponent("users"), finishing: true) }
    }

    nonisolated private static func discover(_ st: State, root: URL) {
        let fm = FileManager.default
        guard let walk = fm.enumerator(at: root, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else { return }
        let rootDepth = root.pathComponents.count
        for case let url as URL in walk {
            if url.pathComponents.count - rootDepth > 7 { walk.skipDescendants(); continue }
            let n = url.lastPathComponent
            guard n == "Player.log" || n == "output_log.txt" else { continue }
            if let d = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate,
               d >= st.started.addingTimeInterval(-2) { st.files.insert(url) }
        }
    }

    nonisolated private static func tick(_ st: State, root: URL, finishing: Bool = false) {
        guard st.lines < 1500 || st.trace else { return }
        let now = ProcessInfo.processInfo.systemUptime
        if finishing || now >= st.nextDiscovery {
            discover(st, root: root)
            st.nextDiscovery = now + (st.files.isEmpty ? 5 : 30)
        }
        for url in st.files.sorted(by: { $0.path < $1.path }) {
            guard let h = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? h.close() }
            guard let size = try? h.seekToEnd() else { continue }
            var off = st.offsets[url] ?? 0
            if size < off { off = 0; st.offsets[url] = 0 }
            let clipped = size - off > 65536
            if clipped { off = size - 65536 }
            guard size > off, (try? h.seek(toOffset: off)) != nil, let data = try? h.read(upToCount: Int(size - off)) else { continue }
            let receivedMs = ProcessInfo.processInfo.systemUptime * 1000
            let mtime = st.trace ? (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate : nil
            guard !data.isEmpty else { continue }
            let range: Range<Data.Index>
            if finishing { range = data.startIndex..<data.endIndex }
            else if let newline = data.lastIndex(of: 0x0a) { range = data.startIndex..<(newline + 1) }
            else { continue }     // leave a partial line for the next read
            st.offsets[url] = off + UInt64(range.count)
            let batch = data[range]
            let complete = clipped ? batch.drop(while: { $0 != 0x0a }) : batch
            var out: [String] = []
            if st.announced.insert(url).inserted { out.append("[game-log] following \(url.lastPathComponent)") }
            for raw in complete.split(separator: 0x0a) {
                let line = String(String(decoding: raw, as: UTF8.self).prefix(400)).trimmingCharacters(in: .whitespacesAndNewlines)
                if st.lines < 1500 {
                    st.lines += 1
                    out.append("[game-log] " + line)
                    if st.lines == 1500 { out.append("[game-log] reached the 1,500-line limit") }
                } else if !st.trace { break }
                if st.trace && (line.hasPrefix("Unloading ") || line.hasPrefix("Total: ") && line.contains("MarkObjects:")) {
                    let write = mtime.map { String(format: "%.3f", $0.timeIntervalSince1970) } ?? "unavailable"
                    let read = String(format: "%.3f", receivedMs)
                    out.append("[asset-log] observed_uptime_ms=\(read) file_last_write_unix_s=\(write) \(line)")
                }
            }
            if !out.isEmpty { Task { @MainActor [out] in out.forEach { LogStore.shared.log($0) } } }
        }
    }
}
