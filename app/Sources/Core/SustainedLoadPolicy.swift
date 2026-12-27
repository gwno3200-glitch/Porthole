// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 The Porthole authors. See LICENSE.

/// A stopped visible surface and sustained CPU use can signal a synchronous load.
/// Use uptime throughout so a system clock change cannot extend a boost.
struct SustainedLoadPolicy {
    /// The first frames can come from a splash. A brief resumption can also
    /// belong to the startup movie itself, rather than to interactive play.
    struct Startup {
        private static let warmup: Double = 30
        private static let stablePlayback: Double = 8
        private var firstFrame: Double?
        private var lastFrame: Double?
        private var stableSince: Double?
        private(set) var ready = false

        mutating func observe(now: Double, frame: Double) -> Bool {
            if ready { return true }
            guard frame > 0, (0..<0.18).contains(now - frame) else {
                breakCadence()
                return false
            }
            if firstFrame == nil { firstFrame = frame }
            if let lastFrame {
                // Only a new frame advances the cadence. Clock jumps and
                // missed monitor ticks cannot make a still image qualify.
                if frame == lastFrame { return false }
                if !(0...0.45).contains(frame - lastFrame) { breakCadence() }
            }
            if stableSince == nil { stableSince = frame }
            lastFrame = frame
            if let firstFrame, let stableSince {
                ready = frame - firstFrame >= Self.warmup && frame - stableSince >= Self.stablePlayback
            }
            return ready
        }

        mutating func breakCadence() {
            stableSince = nil
            lastFrame = nil
        }
    }

    enum Headroom {
        case cool, warm

        var seconds: Double { self == .cool ? 6 : 5 }
        var joules: Double { self == .cool ? 14 : 10 }
        var rechargeWatts: Double { self == .cool ? 0.45 : 0.30 }
    }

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
        case targetUnavailable = "target-unavailable"
    }

    enum Change {
        case began(followUp: Bool)
        case ended(Stop, seconds: Double, joules: Double)
    }

    private static let maxJoules = Headroom.cool.joules
    private static let minimumLoadCredit = 4.0
    private var credit = Self.maxJoules
    private var readyAt = 0.0
    private var lastTick: Double?
    private var freshTicks = 0
    private var started: Double?
    private var startingFrame: UInt64?
    private var followUp = false
    private var nextStageFrame: UInt64?
    private var spent = 0.0
    private var resumedTicks = 0

    static let followUpSeconds = 2.0
    static let followUpJoules = 4.0

    var boosting: Bool { started != nil }

    // During light thermal pressure, both kinds of assistance use the
    // existing loading credits. Keep enough for a real CPU-bound transition.
    var canStartWarmFrameAssist: Bool { credit >= Self.minimumLoadCredit + 3 }

    mutating func spendWarmFrameEnergy(_ joules: Double?) -> Bool {
        credit = joules.map { max(0, credit - $0) } ?? 0
        return credit > Self.minimumLoadCredit
    }

    func needsWork(at now: Double, frameAge: Double?, frame: UInt64? = nil) -> Bool {
        if boosting { return true }
        guard now >= readyAt, credit >= Self.minimumLoadCredit else { return false }
        return canFollowUp(frame: frame, age: frameAge) || (freshTicks >= 2 && Self.isStalled(frameAge))
    }

    mutating func poll(now: Double, frameAge: Double?, work: Work?, headroom: Headroom, frame: UInt64? = nil) -> Change? {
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
            // A loading screen can emit one frame between two long stalls.
            resumedTicks = recentFrame ? resumedTicks + 1 : 0
            if resumedTicks >= 2 { return finish(.framesResumed, at: now) }
            let secondsLimit = followUp ? Self.followUpSeconds : headroom.seconds
            let joulesLimit = followUp ? Self.followUpJoules : headroom.joules
            if now - started >= secondsLimit || credit == 0 || spent >= joulesLimit {
                // A new frame after the first stall can separate two CPU-bound
                // stages. Keep one retry for that next stage, after recharge.
                if !followUp, work.cpuPercent >= 80, let frame, let startingFrame, frame > startingFrame,
                   Self.isStalled(frameAge) {
                    nextStageFrame = frame
                }
                return finish(now - started >= secondsLimit ? .timeLimit : .energyLimit, at: now)
            }
            if work.cpuPercent < 45 { return finish(.cpuIdle, at: now) }
            return nil
        }
        credit = min(Self.maxJoules, credit + interval * headroom.rechargeWatts)
        if !canFollowUp(frame: frame, age: frameAge) { nextStageFrame = nil }
        if recentFrame {
            freshTicks = min(freshTicks + 1, 2)
            return nil
        }
        if !Self.isStalled(frameAge) { freshTicks = 0 }
        guard needsWork(at: now, frameAge: frameAge, frame: frame), let work, work.cpuPercent.isFinite,
              work.cpuPercent >= 80 else { return nil }
        started = now
        startingFrame = frame
        followUp = nextStageFrame != nil
        nextStageFrame = nil
        spent = 0
        resumedTicks = 0
        freshTicks = 0
        return .began(followUp: followUp)
    }

    mutating func interrupt(at now: Double, reason: Stop = .interrupted) -> Change? {
        lastTick = nil
        freshTicks = 0
        nextStageFrame = nil
        return finish(reason, at: now)
    }

    private mutating func finish(_ reason: Stop, at now: Double) -> Change? {
        guard let started else { return nil }
        self.started = nil
        if reason == .interrupted { credit = 0 }
        readyAt = now + 8
        return .ended(reason, seconds: max(0, now - started), joules: spent)
    }

    private func canFollowUp(frame: UInt64?, age: Double?) -> Bool {
        guard let nextStageFrame, frame == nextStageFrame, let age else { return false }
        return (0.18...18).contains(age)
    }

    private static func isStalled(_ age: Double?) -> Bool {
        // Catch the beginning of a stall. An old paused or occluded surface
        // cannot trigger a boost later just because an unrelated thread gets busy.
        age.map { (0.18...2).contains($0) } ?? false
    }
}
