import Foundation

func feed(_ policy: inout SustainedFramePolicy, _ count: Int, fps: Double, cpu: Double = 120, joules: Double = 0.6) {
    for _ in 0..<count {
        policy.sample(seconds: 1, fps: fps, cpuPercent: cpu, joules: joules)
    }
}

var idle = SustainedFramePolicy()
feed(&idle, 10, fps: 0)
feed(&idle, 10, fps: 12, cpu: 60)
feed(&idle, 10, fps: 30)
precondition(!idle.assisting, "loading, light CPU use and target-rate gameplay stay in Eco")

var helpful = SustainedFramePolicy()
feed(&helpful, 3, fps: 15)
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
interrupted.sample(seconds: 8, fps: 24, cpuPercent: 120, joules: 5)
precondition(!interrupted.assisting, "a discontinuous timer sample cancels the trial")
feed(&interrupted, 20, fps: 15)
precondition(interrupted.assisting, "a new trial can start after regular samples return")
interrupted.stop()
precondition(!interrupted.assisting, "foreground and heat guards can immediately stop a trial")

print("PASS: sustained frame detection, FPS feedback, energy budget, cooldown and interruption")

let working = SustainedLoadPolicy.Work(cpuPercent: 103, joules: 0.35)
let idleWork = SustainedLoadPolicy.Work(cpuPercent: 25, joules: 0.08)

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
expectEnd(loads.poll(now: 1, frameAge: 0.22, work: working), .framesResumed)
precondition(!loads.boosting, "one new visible frame returns to Eco")
_ = loads.poll(now: 1.25, frameAge: 0.02, work: working)
_ = loads.poll(now: 1.5, frameAge: 0.02, work: working)
_ = loads.poll(now: 1.75, frameAge: 0.27, work: working)
precondition(!loads.boosting, "the next transition cannot bypass the cooldown")
_ = loads.interrupt(at: 2)
startLoad(&loads, from: 10)
expectEnd(loads.interrupt(at: 10.9), .interrupted)
precondition(!loads.boosting, "power, thermal and lifecycle guards can cancel immediately")

var quiet = SustainedLoadPolicy()
startLoad(&quiet)
_ = quiet.poll(now: 1, frameAge: 0.77, work: idleWork)
expectEnd(quiet.poll(now: 1.25, frameAge: 1.02, work: idleWork), .cpuIdle)

var costly = SustainedLoadPolicy()
startLoad(&costly)
_ = costly.poll(now: 1, frameAge: 0.77, work: .init(cpuPercent: 220, joules: 2.5))
expectEnd(costly.poll(now: 1.25, frameAge: 1.02, work: .init(cpuPercent: 220, joules: 2)), .energyLimit)

var long = SustainedLoadPolicy()
startLoad(&long)
for i in 0..<15 {
    _ = long.poll(now: 1 + Double(i) / 4, frameAge: 0.77 + Double(i) / 4,
                  work: .init(cpuPercent: 100, joules: 0.1))
}
expectEnd(long.poll(now: 4.75, frameAge: 4.52, work: working), .timeLimit)
_ = long.interrupt(at: 5)
for i in 0..<36 {
    _ = long.poll(now: 5.25 + Double(i) / 4, frameAge: 5 + Double(i) / 4, work: working)
}
precondition(!long.boosting, "a single unfinished load does not keep rearming")
startLoad(&long, from: 14.5)
expectEnd(long.poll(now: 17, frameAge: 2.77, work: working), .interrupted)

print("PASS: loading detection, automatic Eco restore, repeat transitions, energy and time limits, stale frames and lifecycle interruption")
