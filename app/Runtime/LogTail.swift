import Foundation

/// Tails a file: watches for appends via DispatchSource,
/// reads new bytes on a background queue, splits into lines, and passes each
/// line to a callback. Callback runs on the tail's background queue, not main.
final class LogTail {
    private let path: String
    private let onLine: (String) -> Void
    private var fd: Int32 = -1
    private var source: DispatchSourceFileSystemObject?
    private var pollTimer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "com.madeira.logtail", qos: .utility)
    private var readBuffer = [UInt8](repeating: 0, count: 64 * 1024)
    private var lineBuffer = Data()
    private var scannedBytes = 0
    private var displayPaused: Bool

    func setDisplayPaused(_ paused: Bool, replay: ((String) -> Void)? = nil) {
        queue.async { [weak self] in
            guard let self, self.displayPaused != paused else { return }
            self.displayPaused = paused
            self.schedulePoll()
            if paused { self.source?.suspend() }
            else {
                if let replay { self.replayRecentLines(replay) }
                self.source?.resume()
                self.readAvailable()
            }
        }
    }

    init(path: String, displayPaused: Bool = false, onLine: @escaping (String) -> Void) {
        self.path = path
        self.displayPaused = displayPaused
        self.onLine = onLine
    }

    func start() {
        queue.async { [weak self] in
            self?.openAndWatch()
        }
    }

    func stop() {
        queue.async { [weak self] in
            if self?.displayPaused == true { self?.source?.resume(); self?.displayPaused = false }
            self?.source?.cancel()
            self?.source = nil
            self?.pollTimer?.cancel()
            self?.pollTimer = nil
            if let fd = self?.fd, fd >= 0 {
                close(fd)
                self?.fd = -1
            }
        }
    }

    private func openAndWatch() {
        // Open for reading; allow blocking but we'll read incrementally
        fd = open(path, O_RDONLY | O_NONBLOCK)
        if fd < 0 {
            // File may not exist yet — retry after delay
            queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                self?.openAndWatch()
            }
            return
        }

        // Seek to start so we get the whole log (so the UI matches the file)
        lseek(fd, 0, SEEK_SET)
        lineBuffer.removeAll(keepingCapacity: true)
        scannedBytes = 0

        // Watch for size growth via DispatchSource (kqueue under the hood)
        let s = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .delete, .rename],
            queue: queue
        )
        s.setEventHandler { [weak self] in
            self?.readAvailable()
        }
        s.setCancelHandler { [weak self] in
            if let fd = self?.fd, fd >= 0 {
                close(fd)
                self?.fd = -1
            }
        }
        s.resume()
        source = s
        if displayPaused { s.suspend() }

        // Initial drain
        readAvailable()

        // Also poll every 250ms as a backup — DispatchSource on iOS sometimes
        // misses appends across processes (Wine writes the file, we read it)
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.setEventHandler { [weak self] in self?.readAvailable() }
        pollTimer = t
        schedulePoll()
        t.resume()
    }

    private func schedulePoll() {
        // The hidden view still feeds the overlay's JIT meter, in one batch per second.
        let period: DispatchTimeInterval = displayPaused ? .seconds(1) : .milliseconds(250)
        pollTimer?.schedule(deadline: .now() + period, repeating: period,
                            leeway: .milliseconds(displayPaused ? 100 : 25))
    }

    private func replayRecentLines(_ replay: (String) -> Void) {
        guard fd >= 0 else { return }
        // Read only already consumed complete lines. pread leaves the live tail's
        // cursor in place, and replay feeds the display without recounting JIT events.
        let completeEnd = lseek(fd, 0, SEEK_CUR) - off_t(lineBuffer.count)
        guard completeEnd > 0 else { return }
        let count = Int(min(completeEnd, 128 * 1024))
        let from = completeEnd - off_t(count)
        var bytes = Data(count: count)
        let n = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, from) }
        guard n == count else { return }
        let start: Data.Index
        if from > 0 {
            guard let newline = bytes.firstIndex(of: 0x0A) else { return }
            start = bytes.index(after: newline)
        } else { start = bytes.startIndex }
        for line in bytes[start...].split(separator: 0x0A) {
            if let raw = String(data: line, encoding: .utf8) { replay(raw) }
        }
    }

    private func readAvailable() {
        guard fd >= 0 else { return }
        for _ in 0..<(displayPaused ? 4 : 8) {
            let n = readBuffer.withUnsafeMutableBytes { ptr in
                read(fd, ptr.baseAddress, ptr.count)
            }
            if n <= 0 { break }
            lineBuffer.append(contentsOf: readBuffer[..<n])
            flushLines()
        }
    }

    private func flushLines() {
        // Scan each byte once, then remove all complete lines in one move.
        var lineStart = lineBuffer.startIndex
        var scanStart = lineStart + scannedBytes
        while let newline = lineBuffer[scanStart...].firstIndex(of: 0x0A) {
            let bounds = lineStart..<newline
            if (!displayPaused || lineBuffer.withUnsafeBytes { bytes in
                let relative = (bounds.lowerBound - lineBuffer.startIndex)..<(bounds.upperBound - lineBuffer.startIndex)
                return JITPoolMeter.acceptsLogBytes(UnsafeRawBufferPointer(rebasing: bytes[relative]))
            }),
               let line = String(data: lineBuffer[bounds], encoding: .utf8),
               !line.isEmpty {
                onLine(line)
            }
            lineStart = newline + 1
            scanStart = lineStart
        }
        lineBuffer.removeSubrange(lineBuffer.startIndex..<lineStart)
        // Don't let the buffer grow unbounded if a single "line" is huge
        if lineBuffer.count > 1024 * 1024 {
            lineBuffer.removeAll(keepingCapacity: true)
        }
        scannedBytes = lineBuffer.count
    }
}
