import Foundation

func feed(_ policy: inout SustainedFramePolicy, _ count: Int, fps: Double, cpu: Double = 95, joules: Double = 0.6, loading: Bool = false) {
    for _ in 0..<count {
        policy.sample(seconds: 1, fps: fps, cpuPercent: cpu, joules: joules, loading: loading)
    }
}

var idle = SustainedFramePolicy()
feed(&idle, 10, fps: 0)
feed(&idle, 10, fps: 12, cpu: 60)
feed(&idle, 10, fps: 30)
precondition(!idle.assisting, "loading, light CPU use and target-rate gameplay stay in Eco")

var helpful = SustainedFramePolicy()
feed(&helpful, 1, fps: 15)
precondition(!helpful.assisting, "brief dips do not change QoS")
feed(&helpful, 1, fps: 15)
precondition(helpful.assisting, "a sustained missed cap starts a trial")
feed(&helpful, 20, fps: 25, joules: 1.2)
precondition(helpful.assisting, "a useful, affordable improvement can persist")
feed(&helpful, 3, fps: 15)
precondition(!helpful.assisting, "losing the improvement returns to Eco")
feed(&helpful, 10, fps: 15)
precondition(!helpful.assisting, "cooldown prevents back-to-back trials")

var noGain = SustainedFramePolicy()
feed(&noGain, 4, fps: 15)
feed(&noGain, 3, fps: 16)
precondition(!noGain.assisting, "a trial that misses the minimum FPS gain stops")

var expensive = SustainedFramePolicy()
feed(&expensive, 4, fps: 15)
feed(&expensive, 3, fps: 30, joules: 3.5)
precondition(!expensive.assisting, "energy budget can end a fast trial")

var interrupted = SustainedFramePolicy()
feed(&interrupted, 4, fps: 15)
interrupted.sample(seconds: 8, fps: 24, cpuPercent: 95, joules: 5)
precondition(!interrupted.assisting, "a discontinuous timer sample cancels the trial")
feed(&interrupted, 15, fps: 15)
precondition(!interrupted.assisting, "timer interruption still requires two measured low-FPS windows after cooldown")
feed(&interrupted, 1, fps: 15)
precondition(interrupted.assisting, "a new trial can start after regular samples return")
interrupted.stop()
precondition(!interrupted.assisting, "foreground and heat guards can immediately stop a trial")

var overlap = SustainedFramePolicy()
feed(&overlap, 5, fps: 12, loading: true)
precondition(!overlap.assisting, "loading cannot start a rendering trial")
feed(&overlap, 2, fps: 23)
precondition(overlap.assisting, "a busy window trying to sustain 30 FPS can receive assistance")
feed(&overlap, 4, fps: 0, loading: true)
precondition(overlap.assisting, "waiting for a load does not invalidate a useful rendering trial")
feed(&overlap, 3, fps: 0, joules: 3.5, loading: true)
precondition(!overlap.assisting, "overlapping assistance still obeys the energy budget")

var warmFrames = SustainedFramePolicy()
for _ in 0..<2 {
    warmFrames.sample(seconds: 1, fps: 12, cpuPercent: 95, joules: 0.3, warm: true)
}
precondition(warmFrames.assisting, "light thermal pressure permits a measured frame trial")
for _ in 0..<3 {
    warmFrames.sample(seconds: 1, fps: 25, cpuPercent: 95, joules: 3.0, warm: true)
}
precondition(!warmFrames.assisting, "warm assistance ends when its smaller energy budget is used")

var sharedEnergy = SustainedLoadPolicy()
precondition(sharedEnergy.canStartWarmFrameAssist)
precondition(sharedEnergy.spendWarmFrameEnergy(7))
precondition(sharedEnergy.canStartWarmFrameAssist)
precondition(!sharedEnergy.spendWarmFrameEnergy(3))
precondition(!sharedEnergy.canStartWarmFrameAssist, "keep the remaining credits available for a loading stall")
for i in 0...44 {
    _ = sharedEnergy.poll(now: Double(i) / 4, frameAge: 0.03, work: nil, headroom: .warm)
}
precondition(sharedEnergy.canStartWarmFrameAssist, "both consumers share the existing warm recharge rate")

print("PASS: sustained frame detection, FPS feedback, energy budget, cooldown and interruption")

var startup = SustainedLoadPolicy.Startup()
let firstFrame = 350_000.0
for quarter in 0..<120 {
    let frame = firstFrame + Double(quarter) / 4
    precondition(!startup.observe(now: frame + 0.02, frame: frame))
}
precondition(startup.observe(now: firstFrame + 30.02, frame: firstFrame + 30))
startup.breakCadence()
precondition(startup.observe(now: firstFrame + 50, frame: firstFrame + 30),
             "an already armed game remains armed after a background trip")

// An old surface can be present for a long time before a short studio logo.
// Neither the time spent on the old frame nor the six-second movie is
// enough to arm acceleration for the loading gap immediately afterward.
var delayedLogo = SustainedLoadPolicy.Startup()
precondition(!delayedLogo.observe(now: firstFrame + 0.02, frame: firstFrame))
precondition(!delayedLogo.observe(now: firstFrame + 40, frame: firstFrame))
for quarter in 0...24 {
    let frame = firstFrame + 41 + Double(quarter) / 4
    precondition(!delayedLogo.observe(now: frame + 0.02, frame: frame))
}
precondition(!delayedLogo.observe(now: firstFrame + 47.12, frame: firstFrame + 47),
             "re-observing the same frame must not advance startup")
precondition(!delayedLogo.observe(now: firstFrame + 47.54, frame: firstFrame + 47))
for quarter in 0..<32 {
    let frame = firstFrame + 49 + Double(quarter) / 4
    precondition(!delayedLogo.observe(now: frame + 0.02, frame: frame))
}
precondition(delayedLogo.observe(now: firstFrame + 57.02, frame: firstFrame + 57))

let working = SustainedLoadPolicy.Work(cpuPercent: 103, joules: 0.35)
let idleWork = SustainedLoadPolicy.Work(cpuPercent: 25, joules: 0.08)

extension SustainedLoadPolicy {
    mutating func poll(now: Double, frameAge: Double?, work: Work?) -> Change? {
        poll(now: now, frameAge: frameAge, work: work, headroom: .cool)
    }
}

func startLoad(_ policy: inout SustainedLoadPolicy, from t: Double = 0) {
    _ = policy.poll(now: t, frameAge: 0.025, work: nil)
    _ = policy.poll(now: t + 0.25, frameAge: 0.025, work: nil)
    precondition(policy.needsWork(at: t + 0.5, frameAge: 0.27))
    _ = policy.poll(now: t + 0.5, frameAge: 0.27, work: nil)
    precondition(!policy.boosting, "a stall needs measured CPU work")
    guard case .began? = policy.poll(now: t + 0.75, frameAge: 0.52, work: working) else {
        fatalError("a busy stall following visible frames should start a boost")
    }
}

func expectEnd(_ change: SustainedLoadPolicy.Change?, _ expected: SustainedLoadPolicy.Stop) {
    guard case let .ended(reason, _, _)? = change else { fatalError("boost did not end") }
    precondition(reason == expected, "unexpected end reason: \(reason)")
}

var noLoad = SustainedLoadPolicy()
for i in 0..<12 {
    _ = noLoad.poll(now: Double(i) / 4, frameAge: nil, work: working)
}
precondition(!noLoad.boosting, "an undrawn or hidden surface does not boost")
_ = noLoad.poll(now: 3, frameAge: 0.02, work: nil)
_ = noLoad.poll(now: 3.25, frameAge: 0.02, work: nil)
for i in 0..<10 {
    _ = noLoad.poll(now: 3.5 + Double(i) / 4, frameAge: 0.27 + Double(i) / 4, work: idleWork)
}
_ = noLoad.poll(now: 6, frameAge: 2.77, work: working)
precondition(!noLoad.boosting, "disk waiting and an old still frame do not boost")

var loads = SustainedLoadPolicy()
startLoad(&loads)
_ = loads.poll(now: 1, frameAge: 0.02, work: working)
_ = loads.poll(now: 1.25, frameAge: 0.27, work: working)
precondition(loads.boosting, "an isolated loading frame does not end the boost")
_ = loads.poll(now: 1.5, frameAge: 0.02, work: working)
expectEnd(loads.poll(now: 1.75, frameAge: 0.02, work: working), .framesResumed)
precondition(!loads.boosting, "continued frames restore the usual priority")
_ = loads.poll(now: 2, frameAge: 0.02, work: working)
_ = loads.poll(now: 2.25, frameAge: 0.02, work: working)
_ = loads.poll(now: 2.5, frameAge: 0.27, work: working)
precondition(!loads.boosting, "the next transition cannot bypass the cooldown")
_ = loads.interrupt(at: 2.75)
startLoad(&loads, from: 10)
expectEnd(loads.interrupt(at: 10.9), .interrupted)
precondition(!loads.boosting, "power, thermal and lifecycle guards can cancel immediately")

var quiet = SustainedLoadPolicy()
startLoad(&quiet)
expectEnd(quiet.poll(now: 1, frameAge: 0.77, work: idleWork), .cpuIdle)

var costly = SustainedLoadPolicy()
startLoad(&costly)
for i in 0..<5 {
    _ = costly.poll(now: 1 + Double(i) / 4, frameAge: 0.77 + Double(i) / 4,
                    work: .init(cpuPercent: 220, joules: 1.8), headroom: .warm)
}
precondition(costly.boosting, "a warm load may keep boosting above the old 4 joule cap")
expectEnd(costly.poll(now: 2.25, frameAge: 2.02,
                      work: .init(cpuPercent: 220, joules: 1.2), headroom: .warm), .energyLimit)

var long = SustainedLoadPolicy()
startLoad(&long)
for i in 0..<23 {
    _ = long.poll(now: 1 + Double(i) / 4, frameAge: 0.77 + Double(i) / 4,
                  work: .init(cpuPercent: 100, joules: 0.1))
}
expectEnd(long.poll(now: 6.75, frameAge: 6.52, work: working), .timeLimit)
_ = long.interrupt(at: 7)
for i in 0..<36 {
    _ = long.poll(now: 7.25 + Double(i) / 4, frameAge: 7 + Double(i) / 4, work: working)
}
precondition(!long.boosting, "a single unfinished load does not keep rearming")
startLoad(&long, from: 16.5)
expectEnd(long.poll(now: 19, frameAge: 2.77, work: working), .interrupted)

var warm = SustainedLoadPolicy()
startLoad(&warm)
for i in 0..<19 {
    _ = warm.poll(now: 1 + Double(i) / 4, frameAge: 0.77 + Double(i) / 4,
                  work: .init(cpuPercent: 100, joules: 0.1), headroom: .warm)
}
expectEnd(warm.poll(now: 5.75, frameAge: 5.52, work: working, headroom: .warm), .timeLimit)

var twoStage = SustainedLoadPolicy()
let costlyCPU = SustainedLoadPolicy.Work(cpuPercent: 96, joules: 1.05)
_ = twoStage.poll(now: 0, frameAge: 0.02, work: nil, headroom: .warm, frame: 1)
_ = twoStage.poll(now: 0.25, frameAge: 0.02, work: nil, headroom: .warm, frame: 2)
_ = twoStage.poll(now: 0.5, frameAge: 0.27, work: nil, headroom: .warm, frame: 2)
guard case .began(followUp: false)? = twoStage.poll(now: 0.75, frameAge: 0.52,
                                                    work: costlyCPU, headroom: .warm, frame: 2) else {
    fatalError("first stage must qualify as a regular load")
}
for i in 1..<10 {
    _ = twoStage.poll(now: 0.75 + Double(i) / 4, frameAge: 0.52 + Double(i) / 4,
                      work: costlyCPU, headroom: .warm, frame: 2)
}
expectEnd(twoStage.poll(now: 3.25, frameAge: 0.3, work: costlyCPU, headroom: .warm, frame: 3), .energyLimit)
for i in 1..<32 {
    _ = twoStage.poll(now: 3.25 + Double(i) / 4, frameAge: 0.3 + Double(i) / 4,
                      work: working, headroom: .warm, frame: 3)
    precondition(!twoStage.boosting, "the new phase still waits for the cooldown")
}
guard case .began(followUp: true)? = twoStage.poll(now: 11.25, frameAge: 8.3,
                                                   work: working, headroom: .warm, frame: 3) else {
    fatalError("the second phase can use the existing recharged credit")
}
for i in 1..<4 {
    _ = twoStage.poll(now: 11.25 + Double(i) / 4, frameAge: 8.3 + Double(i) / 4,
                      work: costlyCPU, headroom: .warm, frame: 3)
}
expectEnd(twoStage.poll(now: 12.25, frameAge: 0.3, work: costlyCPU, headroom: .warm, frame: 4), .energyLimit)
for i in 1...40 {
    _ = twoStage.poll(now: 12.25 + Double(i) / 4, frameAge: 0.3 + Double(i) / 4,
                      work: working, headroom: .warm, frame: 4)
    precondition(!twoStage.boosting, "a follow-up cannot itself schedule another retry")
}

print("PASS: loading detection, automatic Eco restore, repeat transitions, energy and time limits, stale frames and lifecycle interruption")
