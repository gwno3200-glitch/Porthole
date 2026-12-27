// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 The Porthole authors. See LICENSE.

/// Keeps Eco on until a foreground game repeatedly misses its 30 FPS target.
/// Give the faster scheduling class a measured trial, with a CPU energy budget.
struct SustainedFramePolicy {
    private static let energyBudgetWatts = 1.4
    private static let maxCredit = 6.0

    private(set) var assisting = false
    private var credit = Self.maxCredit
    private var cooldown = 0.0
    private var slowTime = 0.0
    private var slowFrames = 0.0
    private var trialTime = 0.0
    private var trialFrames = 0.0
    private var previousFPS = 0.0
    private var noGainTime = 0.0

    func needsThreadSample(fps: Double) -> Bool {
        assisting || (5...24).contains(fps)
    }

    mutating func stop() {
        if assisting { cooldown = 15 }
        assisting = false
        slowTime = 0
        slowFrames = 0
    }

    mutating func sample(seconds: Double, fps: Double, cpuPercent: Double, joules: Double, loading: Bool = false, warm: Bool = false) {
        // Discontinuous samples include app switches and suspended timers.
        guard (0.5...2.5).contains(seconds), joules.isFinite, joules >= 0 else {
            stop()
            return
        }
        let budget = warm ? 1.2 : Self.energyBudgetWatts
        let limit = warm ? 4.0 : Self.maxCredit
        credit = min(limit, max(0, credit + budget * seconds - joules))
        cooldown = max(0, cooldown - seconds)
        if loading {
            slowTime = 0
            slowFrames = 0
            if credit == 0 { stop() }
            return
        }
        if assisting {
            guard credit > 0, fps >= 5 else { stop(); return }
            if trialTime < 3 {
                trialTime += seconds
                trialFrames += fps * seconds
                if trialTime >= 3 && trialFrames / trialTime < previousFPS + 3 { stop() }
            } else {
                noGainTime = fps < previousFPS + 2 ? noGainTime + seconds : 0
                if noGainTime >= 3 { stop() }
            }
            return
        }

        // No frames usually means loading or an inactive surface. Leave Eco
        // alone until there is sustained rendering and enough CPU work.
        guard cooldown == 0, credit >= 4, needsThreadSample(fps: fps), cpuPercent >= 80 else {
            slowTime = 0
            slowFrames = 0
            return
        }
        slowTime += seconds
        slowFrames += fps * seconds
        guard slowTime >= 2 else { return }
        previousFPS = slowFrames / slowTime
        trialTime = 0
        trialFrames = 0
        noGainTime = 0
        assisting = true
    }
}
