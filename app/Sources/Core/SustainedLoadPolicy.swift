// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 The Porthole authors. See LICENSE.

/// A stopped visible surface and sustained CPU use can signal a synchronous load.
/// Use uptime throughout so a system clock change cannot extend a boost.
struct SustainedLoadPolicy {
    struct Work {
        let cpuPercent: Double
        let joules: Double
    }

    enum Stop: String {
        case framesResumed = "frames-resumed"
        case cpuIdle = "cpu-idle"
        case timeLimit = "time-limit"
        case energyLimit = "energy-limit"
        case interrupted
    }

    enum Change {
        case began
        case ended(Stop, seconds: Double, joules: Double)
    }

    private static let maxJoules = 4.0
    private var credit = Self.maxJoules
    private var readyAt = 0.0
    private var lastTick: Double?
    private var freshTicks = 0
    private var started: Double?
    private var spent = 0.0
    private var quietTicks = 0

    var boosting: Bool { started != nil }

    func needsWork(at now: Double, frameAge: Double?) -> Bool {
        boosting || (freshTicks >= 2 && now >= readyAt && credit >= 3 && Self.isStalled(frameAge))
    }

    mutating func poll(now: Double, frameAge: Double?, work: Work?) -> Change? {
        defer { lastTick = now }
        if let lastTick, !(0.10...0.75).contains(now - lastTick) {
            return interrupt(at: now)
        }
        let interval = lastTick.map { now - $0 } ?? 0
        let recentFrame = frameAge.map { $0 >= 0 && $0 < 0.18 } ?? false
        if let started {
            guard let work, work.joules.isFinite, work.joules >= 0, work.cpuPercent.isFinite else {
                return finish(.interrupted, at: now)
            }
            spent += work.joules
            credit = max(0, credit - work.joules)
            if frameAge == nil { return finish(.interrupted, at: now) }
            if let frameAge, now - frameAge > started { return finish(.framesResumed, at: now) }
            if now - started >= 4 { return finish(.timeLimit, at: now) }
            if credit == 0 { return finish(.energyLimit, at: now) }
            quietTicks = work.cpuPercent < 45 ? quietTicks + 1 : 0
            if quietTicks >= 2 { return finish(.cpuIdle, at: now) }
            return nil
        }
        credit = min(Self.maxJoules, credit + interval * 0.35)
        if recentFrame {
            freshTicks = min(freshTicks + 1, 2)
            return nil
        }
        if !Self.isStalled(frameAge) { freshTicks = 0 }
        guard needsWork(at: now, frameAge: frameAge), let work, work.cpuPercent.isFinite,
              work.cpuPercent >= 80 else { return nil }
        started = now
        spent = 0
        quietTicks = 0
        freshTicks = 0
        return .began
    }

    mutating func interrupt(at now: Double) -> Change? {
        lastTick = nil
        freshTicks = 0
        return finish(.interrupted, at: now)
    }

    private mutating func finish(_ reason: Stop, at now: Double) -> Change? {
        guard let started else { return nil }
        self.started = nil
        if reason == .interrupted { credit = 0 }
        readyAt = now + 8
        return .ended(reason, seconds: max(0, now - started), joules: spent)
    }

    private static func isStalled(_ age: Double?) -> Bool {
        // Catch the beginning of a stall. An old paused or occluded surface
        // cannot trigger a boost later just because an unrelated thread gets busy.
        age.map { (0.18...2).contains($0) } ?? false
    }
}
