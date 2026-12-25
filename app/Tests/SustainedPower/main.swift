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
