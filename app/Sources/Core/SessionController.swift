// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 The Porthole authors. See LICENSE.
import AVFoundation
import Foundation
import SwiftUI

/// Starts and watches one game. This is the seam between our UI and the runtime: everything below `launch` is the runtime's own sequence
/// (JIT pool -> detach -> wineserver -> wine process), distilled from Madeira's launch path; everything above it is ours.
@MainActor
final class SessionController: ObservableObject {
    enum State: Equatable {
        case idle
        case enablingJIT
        case starting
        case running
        case ended
        case failed(String)
    }

    @Published private(set) var state: State = .idle
    /// A launch that failed is on the screen. Cellular data and the person's VPN, switched off for the launch, come back only when the message is dismissed (dismiss()): bringing them back
    /// runs Shortcuts, which leaves the app, and the message was gone a second after it appeared.
    var failureOnScreen: Bool { if case .failed = state { return true }; return false }
    @Published private(set) var game: Game?
    /// JIT is on AND something can answer the pool request: the flag alone stays set after StikDebug's own app list attaches and leaves (StikJITHelper.ready).
    @Published private(set) var jitEnabled = StikJITHelper.ready
    /// Why the last Enable JIT did not start, for Settings (nil when it did, or before it was tried).
    @Published var jitNote: String?
    /// While a Steam (Dock) launch runs: what Valve's client is doing, from the host's report.
    @Published private(set) var dockStatus: String?
    /// A short note about the controller shown over the game for a few seconds (automatic keyboard-and-mouse mode switching on or off).
    @Published private(set) var padNotice: String?
    func showPadNotice(_ text: String) {
        padNotice = text
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(10))
            if self?.padNotice == text { self?.padNotice = nil }
        }
    }
    /// The settings this launch uses (the game's own overrides over the global ones), and the controls it gets.
    private(set) var activeSettings = LaunchSettings.resolve(for: nil)
    /// The on-screen controls the game gets: its bind set's layout, else the default's (Universal unless chosen otherwise); nil only while the on-screen game controller is on (see BindSets.swift).
    @Published private(set) var activeTouchLayout: TouchLayout?
    /// What the in-game menu's Layout card offers: the game's default controls and each of its sets that has a touch layout, with the one in use marked.
    @Published private(set) var layoutChoices: [LayoutChoice] = []
    /// First-person look speed for the running game; the in-game menu changes it live and saves it to the game's settings.
    @Published private(set) var lookSensitivity = LaunchSettings.defaultLookSensitivity
    private var runningSince: Date?
    /// Play time is saved while the game runs, not only when it ends: most games close the whole app when they quit, and then nothing after the
    /// game's last frame ever runs. `playCheckpoint` is the moment up to which the time has been saved.
    private var playCheckpoint: Date?
    private var playTimer: Timer?
    /// True once a game's program has been started in this process. The runtime cannot be started a second time, so another game needs the app to be
    /// opened again.
    @Published private(set) var restartNeeded = false
    /// The launch failed in a way a fresh start of the app fixes (the home screen's notice then offers Close Porthole).
    @Published private(set) var restartAdvised = false
    /// The name of the game that was not started because it is a .NET Framework program and Wine Mono is not on the device (Home offers the download).
    @Published private(set) var monoNeededFor: String?
    static let minimumSteamPool = 640 << 20
    private var dockPoll: Timer?
    private var dockGame: DockGame?

    // MARK: The launch screen's state

    /// Where the launch is, from pressing Play until the game's own window is up.
    enum LaunchStep: Int { case jit, prepare, steam, signIn, load }
    @Published private(set) var launchStep: LaunchStep = .jit
    /// True once a window of the game has put a picture on screen.
    @Published private(set) var launchGameUp = false
    private var launchCensusLogged = false
    /// The person asked to look at Steam's own window instead of the launch screen.
    @Published var launchPeeking = false { didSet { if launchPeeking != oldValue { LogStore.shared.log("[launch-screen] peeking at Steam: \(launchPeeking)") } } }
    private var launchCancelled = false
    private var wineStarted = false
    private var launchWatch: Timer?
    private var launchBegan = Date()
    private var launchPresentsAtStart: UInt64 = 0
    private var launchViaSteam = false

    /// Logical Wine desktop size (the runtime aspect-fits it into the view). Games choose their own mode inside it.
    static let desktopWidth = 1280
    static let desktopHeight = 720

    /// Audio jitter cushion in ms (patches/0006): extra buffered audio so a late emulated audio thread does not glitch the sound. 0 = off.
    /// Settings > Sound: other apps' sound (music, a video on a second screen) keeps playing next to the game's. Programs from the Software section always allow it.
    static let mixAudioKey = "f4.mixAudio"
    static let audioCushionKey = "f4.audioCushionMs"
    static var audioCushionMs: Int {
        UserDefaults.standard.object(forKey: audioCushionKey) as? Int ?? 80
    }

    /// Steam games (Dock): true (default) = Madeira's own setup, on a Wine virtual desktop whose compositor view holds the game; our controls sit on top and
    /// touch is mapped through the same fitted rect. false = "single display" EXPERIMENT: no explorer, the game draws straight into our game view. In the
    /// first test of that mode the 32-bit game process crashed while starting (Wine ntdll, before any graphics), where the desktop mode always passed.
    static let dockDesktopKey = "f4.dockDesktop"
    static var dockDesktop: Bool { UserDefaults.standard.object(forKey: dockDesktopKey) as? Bool ?? true }

    /// Exact (non-"fast") shader math. Default off (it did not fix the dusk/dawn black world).
    static let preciseMathKey = "f4.preciseMath"
    static var preciseMath: Bool {
        UserDefaults.standard.object(forKey: preciseMathKey) as? Bool ?? false
    }

    var isActive: Bool {
        switch state { case .enablingJIT, .starting, .running: return true; default: return false }
    }

    /// The running game's entry as the library holds it. A program started from outside the library (an installer run, which is how a game still being developed is started)
    /// has an entry the library never stores, so edits made in the game are kept on the session's own copy instead of being dropped.
    private func updateGame(_ change: (inout Game) -> Void) {
        guard let g = game else { return }
        if AppModel.shared.games.contains(where: { $0.id == g.id }) { AppModel.shared.update(g, change) }
        else { var copy = g; change(&copy); game = copy }
    }

    /// How the on-screen controller looks, for this game and as the choice the next game starts with.
    func setVirtualPadStyle(_ style: VirtualPadStyle) {
        guard isActive, game != nil else { return }
        updateGame { $0.virtualPadStyle = style.rawValue }
        UserDefaults.standard.set(style.rawValue, forKey: VirtualPadStyle.lastKey)
        LogStore.shared.log("[pad] on-screen controller style: \(style.title)")
    }

    /// Where the on-screen controller's controls are, for this game and as the choice the next game starts with.
    func setVirtualPadLayout(_ preset: VirtualPadLayout.Preset) {
        guard isActive, game != nil else { return }
        updateGame { $0.virtualPadLayout = preset.rawValue }
        UserDefaults.standard.set(preset.rawValue, forKey: VirtualPadLayout.lastKey)
        LogStore.shared.log("[pad] on-screen controller layout: \(preset.title)")
    }

    /// The in-game menu's switch for the on-screen game controller: remembered for this game (it comes back the next time it starts).
    func setVirtualPad(_ on: Bool) {
        guard isActive, game != nil else { return }
        updateGame { $0.virtualPad = on ? true : nil; $0.ownControls = true }
        LogStore.shared.log("[pad] on-screen controller \(on ? "on" : "off") from the in-game menu")
    }

    // MARK: The controller the game is shown, while it runs

    /// The in-game menu's choice of controller: nil = Automatic, "xbox", "hid" (a DualSense next to the Xbox pad) or "keys" (keyboard and mouse). Applied at once and remembered for this game.
    /// The DualSense exists only when the session started with it (a PlayStation controller connected, or the game's Controller choice); the menu says so otherwise.
    /// The in-game menu's upscaling choice: the running game takes it live (the engine looks at the control file) and the game remembers it for its next start.
    func setUpscaling(_ new: LiveUpscaling.Live) {
        guard isActive, let g = game else { return }
        LiveUpscaling.shared.apply(new)
        updateGame {
            var e = $0.engine ?? GameEngine()
            e.upscaleFactor = new.saved
            e.upscaleMethod = new.method == .metalfx ? nil : new.method.rawValue
            e.upscaleSharpness = new.sharpness == 3 ? nil : new.sharpness
            $0.engine = e.isEmpty ? nil : e
        }
        LogStore.shared.log("[upscale] from the in-game menu: \(new.mode == .off ? "off" : new.mode == .screen ? "to the screen" : "\(new.factor)x"), \(new.method == .metalfx ? "MetalFX" : new.method == .ls1 ? "Lossless Scaling LS1" : "Lossless Scaling LS1 performance") (sharpness \(new.sharpness))")
        if let fresh = AppModel.shared.games.first(where: { $0.id == g.id }) ?? game { game = fresh }
    }

    func setPadMode(_ mode: String?) {
        guard isActive, let g = game else { return }
        updateGame {
            var e = $0.engine ?? GameEngine()
            e.controllerMode = mode; e.padAuto = nil
            $0.engine = e.isEmpty ? nil : e
        }
        LogStore.shared.log("[pad] controller choice from the in-game menu: \(mode ?? "automatic")")
        if let fresh = AppModel.shared.games.first(where: { $0.id == g.id }) ?? game {
            game = fresh
            PadInput.shared.updateLive(for: fresh)
        }
    }

    // MARK: Bind sets while the game runs

    /// Reads the game's bind sets again after a change made in the game (the editor, the set picker): the touch layout and the controller binds apply at once.
    func bindSetsChanged() {
        guard isActive, let g = game else { return }
        let fresh = AppModel.shared.games.first(where: { $0.id == g.id }) ?? g          // not in the library (an installer run): the session's own copy
        if fresh != g { game = fresh }
        if activeTouchLayout != fresh.effectiveTouchLayout { activeTouchLayout = fresh.effectiveTouchLayout }
        let choices = GameLayouts.choices(for: fresh)
        if layoutChoices != choices { layoutChoices = choices }
        PadInput.shared.updateLive(for: fresh)
    }

    /// The quick layout switch: a set of this game (or nil for its default controls) becomes the layout in use. Nothing is lost: the sets stay, so another tap goes back.
    func chooseLayout(set id: UUID?) {
        LogStore.shared.log("[binds] layout switched to \(id.flatMap { id in game?.bindSets?.first { $0.id == id }?.name } ?? "the default controls") (from the in-game menu)")
        updateGame { g in
            if let id { g.activeBindSetID = id; g.ownControls = true }
            else { g.ownControls = false; g.virtualPad = nil; g.activeBindSetID = nil }
        }
        bindSetsChanged()
    }

    /// A starter layout chosen in the game: a new set made from it and used at once (the layouts the game has are kept).
    func addLayoutSet(_ layout: TouchLayout, named title: String) {
        updateGame { GameLayouts.addSet(layout, named: title, to: &$0) }
        LogStore.shared.log("[binds] new layout \"\(title)\" made in the game from a starter")
        bindSetsChanged()
    }

    /// The on-screen editor moved, added or removed a control: keep the layout in the set in use.
    func saveLiveTouchLayout(_ layout: TouchLayout) {
        guard game != nil else { return }
        updateGame { game in
            if let active = game.activeBindSetID, var sets = game.bindSets, let i = sets.firstIndex(where: { $0.id == active }) {
                sets[i].touch = layout; sets[i].updated = Date(); game.bindSets = sets
                return
            }
            // The layout on screen was the default's (a gamepad or the person's own), not a set of this game: the first change makes this game's own copy, and the default stays as it was.
            guard game.followsDefaultControls, DefaultControls.current.touchLayout != nil else { return }
            var set = BindSet(name: "On-screen controls", touch: layout)
            var n = 2; while (game.bindSets ?? []).contains(where: { $0.name == set.name }) { set.name = "On-screen controls \(n)"; n += 1 }
            game.bindSets = (game.bindSets ?? []) + [set]; game.activeBindSetID = set.id; game.ownControls = true
        }
    }

    /// The in-game editor was opened on a game with no custom layout: make a set for it (from `template`) and use it. Nothing existing is changed.
    func createLiveLayout(from template: TouchLayout) {
        guard let g = game else { return }
        var set = BindSet(name: "On-screen controls", touch: template)
        var n = 2; while (g.bindSets ?? []).contains(where: { $0.name == set.name }) { set.name = "On-screen controls \(n)"; n += 1 }
        updateGame { $0.bindSets = ($0.bindSets ?? []) + [set]; $0.activeBindSetID = set.id }
        LogStore.shared.log("[binds] new set \"\(set.name)\" made in the game")
        bindSetsChanged()
    }

    /// Multiplies the look speed (the in-game menu's Faster / Slower) and remembers it for this game.
    func adjustLook(by factor: Double) {
        let v = min(max(lookSensitivity * factor, LaunchSettings.lookRange.lowerBound), LaunchSettings.lookRange.upperBound)
        lookSensitivity = (v * 100).rounded() / 100
        updateGame { var st = $0.settings ?? GameSettings(); st.lookSensitivity = lookSensitivity; $0.settings = st }
        LogStore.shared.log("[controls] look sensitivity \(lookSensitivity)")
    }

    /// Shown on the home screen while the app waits for JIT from another tool (JITMethod.other).
    @Published var jitWaitMessage: String?
    private var jitWaitTimer: Timer?

    func cancelJITWait() {
        jitWaitTimer?.invalidate(); jitWaitTimer = nil; jitWaitMessage = nil
        if state == .enablingJIT { state = .idle; game = nil }
    }

    func refreshJIT() { jitEnabled = StikJITHelper.ready }

    /// Milestone 0: JIT comes from the external StikDebug app, exactly as today. Milestone 1 replaces this with our own helper extension.
    func enableJIT() {
        if JITMethod.current != .inApp { enableJITThen { [weak self] in self?.refreshJIT() }; return }
        if BuiltinJIT.hasPairing {
            withTunnel { [weak self] in
                let started = BuiltinJIT.shared.start(
                    stage: { text in LogStore.shared.log("[jit] \(text)") },
                    onAttached: { [weak self] in self?.refreshJIT() },
                    report: { [weak self] message in self?.state = .failed(JITFailureHint.message(message, facts: Self.jitFacts())) })
                _ = started
            }
            return
        }
        guard StikJITHelper.isAvailable else {
            LogStore.shared.log("[jit] StikDebug was not found (neither stikdebug:// nor stikjit:// is handled by an installed app)", level: .error)
            jitNote = "StikDebug was not found. Install it and try again."
            state = .failed("StikDebug is not installed. Install it and try again.")
            return
        }
        jitNote = nil
        StikJITHelper.enableJIT { [weak self] result in
            let ok: Bool = { if case .success = result { return true } else { return false } }()   // the helper now reports a Result
            Task { @MainActor in
                self?.refreshJIT()
                if !ok { self?.state = .failed("Porthole could not open StikDebug. Check that it is installed and open it once yourself, then start the game again.") }
            }
        }
    }

    /// Games with a known problem get their small workaround (see GameFixes) right before they start.
    private static var gluedPoolsSet = false
    private static var scLayoutSet = false
    /// Games that were given engine lines (EngineLines) since Porthole opened: they stay stopped until Porthole is opened again, because the lines are read when it starts.
    private static var engineLinesAdded: Set<UUID> = []

    /// A program that cannot start without certain engine lines (Blender): adds the ones it is missing to the game's own engine text and stops this start with the reason. Nil when the
    /// game has them all, or is not one of these.
    private func engineLinesNeed(for game: Game) -> String? {
        guard let rule = EngineLines.rule(forExe: game.exe, steamAppID: game.dockAppID ?? game.steamAppID) else { return nil }
        let current = AppModel.shared.games.first { $0.id == game.id } ?? game
        let missing = EngineLines.missing(rule.lines, in: current.engine?.config)
        if missing.isEmpty && !Self.engineLinesAdded.contains(game.id) { return nil }
        if !missing.isEmpty {
            AppModel.shared.update(current) { g in
                var e = g.engine ?? GameEngine()
                e.config = EngineLines.adding(missing, to: e.config)
                g.engine = e
            }
            Self.engineLinesAdded.insert(game.id)
            LogStore.shared.log("[engine-lines] \(rule.name): added \(missing.joined(separator: "; ")); the start is stopped until Porthole is opened again")
        }
        return "\(rule.name) needs a few engine settings, and Porthole has just added them to its engine lines. They are read when Porthole opens: use Close Porthole, open it again, then start \(rule.name) again."
    }

    /// Libraries a program keeps in a side-by-side folder (Blender's blender.shared) are put next to it, and the ones the Windows layer lacks are added (SideBySide.swift).
    private func prepareSideBySide(folder: URL?) {
        guard let folder else { return }
        for line in SideBySide.prepare(folder: folder, extras: Bundle.main.resourceURL?.appendingPathComponent("Extras", isDirectory: true)) { LogStore.shared.log("[sxs] \(line)") }
    }

    private func applyKnownFixes(for game: Game) {
        let known = GameFixes.fix(forSteamAppID: game.dockAppID ?? game.steamAppID)
        // The address-space layout is decided once, when the runtime starts (virtual_ios.c ios_pa32_soft_enabled).
        if known?.paPool32 == true {
            setenv("MADEIRA_PA_POOL32_SOFT", "1", 1)
            if known?.singleProcessWeb == true { setenv("MADEIRA_ROCKSTAR_SINGLE_PROCESS", "1", 1) } else { unsetenv("MADEIRA_ROCKSTAR_SINGLE_PROCESS") }
            LogStore.shared.log("[game-fix] \(known!.title): a 32 GB-aligned pool is kept free for Chromium's allocator\(known?.singleProcessWeb == true ? ", and its web host runs single-process" : "")")
        } else { unsetenv("MADEIRA_PA_POOL32_SOFT"); unsetenv("MADEIRA_ROCKSTAR_SINGLE_PROCESS") }
        // Patch 0152: read once, when the runtime starts. The layout variable is only taken back if this fix set it (a game's own config line may be using it).
        if known?.gluedPools == true {
            setenv("MADEIRA_SC_PA_POOLS", "2", 1); setenv("MADEIRA_GLUED_MAIN", "1", 1); Self.gluedPoolsSet = true
            LogStore.shared.log("[game-fix] \(known!.title): the game's own process gets Social Club's layout for Chromium's 32 GB pools (layout 2: the emulator's arena starts 4 GB higher)")
        } else {
            unsetenv("MADEIRA_GLUED_MAIN")
            if Self.gluedPoolsSet { unsetenv("MADEIRA_SC_PA_POOLS"); Self.gluedPoolsSet = false }
        }
        // Madeira's Social Club layout (read once, when the runtime starts), for the launcher's web helper only.
        if let layout = known?.scPaPools {
            setenv("MADEIRA_SC_PA_POOLS", "\(layout)", 1); Self.scLayoutSet = true
            LogStore.shared.log("[game-fix] \(known!.title): Social Club's web helper gets Madeira's layout \(layout) for Chromium's pools")
        } else if Self.scLayoutSet { unsetenv("MADEIRA_SC_PA_POOLS"); Self.scLayoutSet = false }
        guard let fix = known, let exe = AppModel.unixURL(forWindows: game.exe) else { return }
        for path in fix.freshFolders {
            guard let url = AppModel.unixURL(forWindows: path), FileManager.default.fileExists(atPath: url.path) else { continue }
            do { try FileManager.default.removeItem(at: url); LogStore.shared.log("[game-fix] \(fix.title): cleared \(path) (state saved by an earlier run breaks the next start)") }
            catch { LogStore.shared.log("[game-fix] \(fix.title): could not clear \(path): \(error.localizedDescription)", level: .error) }
        }
        for line in GameFixes.restoreFormer(fix, in: exe.deletingLastPathComponent()) { LogStore.shared.log("[game-fix] \(fix.title): \(line)") }
        for line in GameFixes.hide(fix, in: exe.deletingLastPathComponent()) { LogStore.shared.log("[game-fix] \(fix.title): \(line)") }
        for line in GameFixes.writeTextFiles(fix, in: exe.deletingLastPathComponent()) { LogStore.shared.log("[game-fix] \(fix.title): \(line)") }
        // Wine reads this once, when the first library is loaded in this run, so it has to be set before the game starts.
        if !fix.blockLoading.isEmpty {
            setenv("WINEDLLOVERRIDES", fix.overridesValue, 1)
            LogStore.shared.log("[game-fix] \(fix.title): WINEDLLOVERRIDES=\(fix.overridesValue)")
        }
    }

    /// The game to hand to Wine for a launch without Steam: the same entry, but with the fix's own program when it names one. Only this launch changes;
    /// the Library entry (and what compatibility reports are filed under) stays as it is.
    private func programForDirectLaunch(_ game: Game, _ fix: GameFixes.Fix?) -> Game {
        guard let name = fix?.directProgram, let exe = AppModel.unixURL(forWindows: game.exe),
              let other = GameFixes.sibling(named: name, of: exe) else { return game }
        var target = game
        target.exe = GameFixes.windowsPath(replacingLastComponentOf: game.exe, with: other.lastPathComponent)
        LogStore.shared.log("[game-fix] \(fix!.title): running \(target.exe) instead of \(game.exe)")
        return target
    }

    /// The tour is over (or skipped): close it and start the game it was holding back.
    func finishTour() {
        guard let game = tourGame else { return }
        tourGame = nil
        // The tour's full-screen cover has to finish closing before the game's own cover can open.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            self?.start(game)
        }
    }

    /// Set while the first-game tour is on screen (the game starts when it ends; see GameTourView). Nothing starts underneath it.
    @Published var tourGame: Game?

    /// The game with its program found again, when the stored one is not there and the game's own folder holds a file of the same name (see ProgramRepair); nil otherwise.
    private func withProgramRepaired(_ game: Game) -> Game? {
        guard AutoFixStore.enabled, !AutoFix.isDisabled(AutoFix.programMovedRule.id), game.installer != true, !game.exe.lowercased().hasPrefix("c:\\windows\\"),
              let url = AppModel.unixURL(forWindows: game.exe), !FileManager.default.fileExists(atPath: url.path),
              let fixed = ProgramRepair.find(missing: game.exe, root: AppModel.driveC, unix: AppModel.unixURL(forWindows:), windows: AppModel.windowsPath(forRelative:)),
              fixed.caseInsensitiveCompare(game.exe) != .orderedSame else { return nil }
        var updated = game
        AppModel.shared.update(game) { $0.exe = fixed }
        updated.exe = fixed
        AutoFixStore.shared.recordProgramRepair(game, from: game.exe, to: fixed)
        return updated
    }

    /// The start of the failure shown when Steam's client files are not on this device yet (Home turns it into a button that opens Steam).
    static let steamClientMissing = "Steam\u{2019}s client files are not installed yet, and a game started through Steam needs them. Open Steam in Porthole and download them (about 73 MB, from Valve), or set this game to start directly."

    func start(_ original: Game) {
        guard !isActive else { return }
        // The start options as typed on iOS: smart punctuation makes curly quotes and dashes of them, which a Windows program does not understand (LaunchArgumentText).
        var game = original
        let plainArgs = LaunchArgumentText.plain(game.args)
        if plainArgs != game.args {
            LogStore.shared.log("[run] the start options had curly quotes or dashes from the iOS keyboard: straight ones are used")
            game.args = plainArgs
        }
        CopyCheck.shared.refresh(for: game, log: true)
        if let repaired = withProgramRepaired(game) { start(repaired); return }
        // The very first game: show how to play before the game takes over the screen, then start it (finishTour).
        if tourGame == nil, GuideCenter.shared.wantsFirstGameTour {
            GuideCenter.shared.markSeen(GuideCatalog.inGame.id)
            LogStore.shared.log("[guide] first-game tour before \(game.name)")
            tourGame = game
            return
        }
        guard !restartNeeded else {
            self.game = game
            state = .failed("Porthole has to close and open again before the next game starts. Use Close Porthole on the Home screen, then open it again.")
            return
        }
        // No game can start in a copy that can never have JIT: say so at once instead of waiting for a launch that cannot work (many reports were exactly this).
        if let blocker = InstallCheck.jitBlocker {
            LogStore.shared.log("[launch] refused: \(blocker)", level: .error)
            self.game = game
            state = .failed(blocker)
            return
        }
        if let message = engineLinesNeed(for: game) {
            self.game = game
            restartAdvised = true      // the notice offers Close Porthole
            state = .failed(message)
            return
        }
        monoNeededFor = nil
        launchCancelled = false; wineStarted = false; launchGameUp = false; launchCensusLogged = false; launchPeeking = false; launchHold = false; restartAdvised = false; launchStep = .jit; launchBegan = Date()
        launchViaSteam = game.dockAppID != nil && game.launchDirect != true && GameFixes.fix(forSteamAppID: game.dockAppID ?? game.steamAppID)?.alwaysDirect != true
        self.game = game
        activeSettings = LaunchSettings.resolve(for: game)
        let isRuina = GameFixes.isLibraryOfRuina(steamAppID: game.dockAppID ?? game.steamAppID, executable: game.exe)
        activeSettings.apply(preferBalancedStartup: isRuina)
        // Read by the audio session setup before Wine boots (WineProcessBridge.m), and applied here too in case that setup does not run again.
        let mixAudio = UserDefaults.standard.bool(forKey: Self.mixAudioKey) || game.softwareID != nil
        UserDefaults.standard.set(mixAudio, forKey: "f4.mixAudio.now")
        if UserDefaults.standard.bool(forKey: "f4.discordVoice.now") {
            // Discord voice is on (Discord branch): keep the microphone, and let the game's sound out through the same session.
            try? AVAudioSession.sharedInstance().setCategory(.playAndRecord, mode: .default, options: AVAudioSession.CategoryOptions([.defaultToSpeaker, .allowBluetoothA2DP]).union(mixAudio ? .mixWithOthers : []))
        } else {
            try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: mixAudio ? [.mixWithOthers] : [])
        }
        // Tells Windows programs (Blender's Cycles) the highest winemetal call this build has: 171 = GPU binaries built ahead of time (patch 0187). They ask before they use it.
        let slotsFile = AppModel.driveC.appendingPathComponent("windows/porthole-winemetal-slots")
        try? FileManager.default.createDirectory(at: slotsFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? "171".write(to: slotsFile, atomically: true, encoding: .utf8)
        // And the system version, which a pack's GPU binaries have to match (major.minor).
        try? SoftwareStore.systemVersion.write(to: slotsFile.deletingLastPathComponent().appendingPathComponent("porthole-ios-version"), atomically: true, encoding: .utf8)
        // A game with no controls of its own starts with the person's default (Settings > Controls).
        activeTouchLayout = game.effectiveTouchLayout
        layoutChoices = GameLayouts.choices(for: game)
        lookSensitivity = activeSettings.lookSensitivity
        // Fail early and clearly instead of starting Wine on a path that is not there.
        let isSystemPath = game.exe.lowercased().hasPrefix("c:\\windows\\")     // msiexec etc.: the prefix is created at the first launch
        // A game on the SSD is not reachable yet: its drive is connected in "Connecting your SSD" below, which checks the program itself. Only a launch through Steam does that.
        let onSSD = (game.dockAppID ?? game.steamAppID).map { ExternalLibrary.shared.isExternal($0) } ?? false
        if onSSD && !launchViaSteam {
            state = .failed("This game is on the SSD, but it starts without Steam's launcher, and only a start through Steam can reach the SSD. Move it to the device (remove it and download it again to the device) to play it.")
            return
        }
        guard isSystemPath || onSSD || (AppModel.unixURL(forWindows: game.exe).map { FileManager.default.fileExists(atPath: $0.path) } ?? false) else {
            state = .failed("Porthole cannot find this game's program (\(game.exe)). It may have been moved or deleted. Remove the game from the library and add it again with +.")
            return
        }
        applyKnownFixes(for: game)
        let fix = GameFixes.fix(forSteamAppID: game.dockAppID ?? game.steamAppID)
        if let appID = game.dockAppID, game.launchDirect != true, fix?.alwaysDirect != true {
            if refuseWithoutMono(game, program: game.exe) { return }
            startViaSteam(game, appID: appID)
            return
        }
        if fix?.alwaysDirect == true, game.dockAppID != nil, game.launchDirect != true {
            LogStore.shared.log("[game-fix] \(fix!.title): starting without Steam's launcher (\(fix!.why))")
        }
        let target = programForDirectLaunch(game, fix)
        if refuseWithoutMono(game, program: target.exe) { return }
        prepareSideBySide(folder: AppModel.unixURL(forWindows: target.exe)?.deletingLastPathComponent())
        if fix?.ownSteamIdentity == true, let id = game.dockAppID ?? game.steamAppID {
            // The runtime reads these once, for this launch only, and clears them (WineProcessBridge).
            let folder = GameFixes.windowsPath(replacingLastComponentOf: game.exe, with: "").dropLast()    // "C:\\...\\assettocorsa"
            setenv("MADEIRA_STEAM_APPID", String(id), 1)
            setenv("MADEIRA_STEAM_APPPATH", String(folder), 1)
            LogStore.shared.log("[game-fix] \(fix!.title): Steam identity app \(id), folder \(folder)")
        }
        if StikJITHelper.ready {
            launchResolved(target)
        } else {
            state = .enablingJIT
            enableJITThen { [weak self] in guard let self, !self.launchCancelled else { return }; self.launchResolved(target) }
        }
    }

    /// A .NET Framework program cannot start without Wine Mono (Wine ends it at once): ask for the download now, while nothing has started and the next try can work.
    /// Covers a Steam game started through Steam's client too, whose program is the one the game lists.
    private func refuseWithoutMono(_ game: Game, program exe: String) -> Bool {
        guard !WineMonoModel.available, let url = AppModel.unixURL(forWindows: exe), DotNetCheck.isManaged(url) else { return false }
        LogStore.shared.log("[wine-mono] \(exe) is a .NET Framework program and Wine Mono is not installed: not starting it")
        monoNeededFor = game.name
        state = .failed("\(game.name) is built on Microsoft's .NET Framework, which needs Wine Mono (about 42 MB). Download it, then start the game again.")
        return true
    }

    /// An Epic game gets its short-lived exchange code only now, after JIT is on, so it is fresh when Wine starts (the code stays out of the saved game and the log).
    /// With no connection (airplane mode, or Epic's servers out of reach) the game starts without Epic's sign-in, like Epic's own launcher's offline mode: a single-player
    /// game just runs, and one that needs Epic's online services will say it cannot reach them.
    private func launchResolved(_ target: Game) {
        // A GOG game whose build has a Galaxy client gets GOG's game services answered on 127.0.0.1:9977 for this play (Gog/GogGalaxy.swift); any other game stops an earlier one.
        GogGalaxy.shared.prepare(target)
        // An EA game needs its licence, the EA app's registry keys and environment, and the local service the EA app would provide (EA/EAInstaller.swift); any other game
        // starts with the EA app's environment cleared.
        if target.eaOfferID != nil {
            state = .starting
            Task { @MainActor in
                do {
                    try await EAInstaller.shared.prepareLaunch(target)
                } catch {
                    guard !launchCancelled else { return }
                    EAInstaller.shared.sessionEnded()
                    state = .failed((error as? LocalizedError)?.errorDescription ?? ErrorText.plain(error))
                    LogStore.shared.log("[ea-launch] failed: \((error as? EAAPIError)?.reason ?? String(describing: type(of: error)))", level: .error)
                    return
                }
                guard !launchCancelled else { EAInstaller.shared.sessionEnded(); return }
                launch(target)
            }
            return
        }
        EAInstaller.clearEnvironment()
        guard let appName = target.epicAppName else { launch(target); return }
        state = .starting
        Task { await EpicAuth.shared.probeCloudSaves(appName: appName) }      // read-only: only counts reach the log
        Task { @MainActor in
            var auth = ""
            do {
                let epicGame = EpicInstaller.shared.game(for: appName)
                auth = try await Self.withTimeout(seconds: 14) { try await EpicAuth.shared.gameArguments(appName: appName, game: epicGame) }
            } catch {
                if Self.looksOffline(error) {
                    LogStore.shared.log("[epic] no connection to Epic (\(error.localizedDescription)): starting \(target.name) without Epic's sign-in")
                } else {
                    guard !launchCancelled else { return }
                    state = .failed((error as? EpicAuthError)?.message ?? ErrorText.plain(error))
                    return
                }
            }
            guard !launchCancelled else { return }
            var run = target
            run.args = [target.epicLaunchCommand ?? "", target.args, auth].filter { !$0.isEmpty }.joined(separator: " ")
            launch(run)
        }
    }

    private struct LaunchTimeout: Error {}

    /// The sign-in code could not be fetched because the network is not there (or too slow to be of use), as opposed to Epic refusing.
    private static func looksOffline(_ error: Error) -> Bool {
        if error is LaunchTimeout || error is URLError { return true }
        if let auth = error as? EpicAuthError, case .network = auth { return true }
        return false
    }

    private static func withTimeout<T: Sendable>(seconds: Double, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask { try await Task.sleep(for: .seconds(seconds)); throw LaunchTimeout() }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    // MARK: Steam (Madeira Dock)

    /// Starts a Steam game through Valve's own client, which checks the licence. Nothing here bypasses it: without Valve's yes the game does not start.
    private func startViaSteam(_ game: Game, appID: Int) {
        func fail(_ text: String) { state = .failed(text); LogStore.shared.log("[dock] \(text)", level: .error) }
        guard MadeiraDock.enabled else { return fail("Steam launching is not built into this app. Turn on \"Run directly\" for this game.") }
        guard SteamSignIn.isSignedIn else { return fail("Sign in to Steam first (Steam panel on the home screen).") }
        guard MadeiraDock.clientInstalled else { return fail(Self.steamClientMissing) }
        // A game on the SSD is known from the catalog (it is checked after the drive is mapped, in prepareAndLaunchDock).
        guard let dockGame = MadeiraDock.games(drive: AppModel.driveC).first(where: { $0.id == appID }) ?? ExternalLibrary.shared.dockGame(appID: appID) else {
            return fail("Steam does not list \(game.name) as installed. Download it again from the Steam screen.")
        }
        if dockGame.storageID == SteamStorageLibrary.internalID {
            do { try MadeiraDock.validate(dockGame, drive: AppModel.driveC) } catch { return fail(ErrorText.plain(error)) }
        }
        self.dockGame = dockGame
        let go: () -> Void = { [weak self] in guard let self, !self.launchCancelled else { return }; self.prepareAndLaunchDock(game, dockGame) }
        if StikJITHelper.ready { state = .starting; go() }
        else { state = .enablingJIT; enableJITThen(go) }
    }

    static let cloudDownloadKey = "f4.cloudDownload"
    /// On unless the person turned it off (Settings), because Steam keeps these files for them anyway.
    static var cloudDownloadEnabled: Bool { UserDefaults.standard.object(forKey: cloudDownloadKey) as? Bool ?? true }

    /// Gives up after three minutes; whatever finished is kept (each file is written only when complete and checked).
    private func downloadCloudFiles(for dockGame: DockGame, installFolder: URL? = nil) async {
        dockStatus = "Checking your Steam Cloud files…"
        defer { dockStatus = nil }
        let appID = dockGame.id
        let report: SteamCloudReport? = await withTaskGroup(of: SteamCloudReport?.self) { group in
            group.addTask { @MainActor [weak self] in
                do {
                    return try await SteamService.shared.cloudDownload(appID: appID, driveC: AppModel.driveC, installFolder: installFolder) { done, total, name in
                        Task { @MainActor in self?.dockStatus = "Steam Cloud: \(name) (\(done) of \(total))" }
                    }
                } catch {
                    let why = (error as? SteamContentError)?.message ?? ErrorText.plain(error)
                    LogStore.shared.log("[cloud] skipped: \(why)")
                    if why.contains("could be reached") || why.contains("TLS") || why.contains("No internet") { self?.steamUnreachable = true }
                    return nil
                }
            }
            group.addTask { try? await Task.sleep(for: .seconds(180)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        if let report { LogStore.shared.log("[cloud] \(report.summary)") } else { LogStore.shared.log("[cloud] nothing downloaded (see the lines above)") }
    }

    /// Remembered when Valve's client reports that it is waiting for content the game needs (launch error 17), so the next start installs the shared apps first even if the
    /// game's depots did not name them.
    static let needsSharedAppsKey = "f4.needsSharedApps"

    /// Installs the shared Steam apps this game needs (see SteamSharedApps) with Porthole's own downloader, while its Steam connection is still open. Valve's client
    /// never starts that download itself. A failure never stops the game from starting; it only means Steam will refuse it as before.
    private func installSharedApps(for dockGame: DockGame, steamApps: URL) async {
        var wanted = Set<Int>()
        if let info = await withTaskGroup(of: SteamAppInfo?.self, body: { group -> SteamAppInfo? in
            group.addTask { try? await SteamService.shared.appInfo(dockGame.id) }
            group.addTask { try? await Task.sleep(for: .seconds(20)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }) { wanted.formUnion(SteamSharedApps.needed(by: info.depots, gameID: dockGame.id)) }
        if UserDefaults.standard.bool(forKey: Self.needsSharedAppsKey) { wanted.insert(SteamSharedApps.commonRedistributables) }
        for id in wanted.sorted() {
            guard let name = SteamSharedApps.known[id], !SteamSharedApps.isInstalled(appID: id, steamApps: steamApps) else { continue }
            LogStore.shared.log("[shared-apps] \(dockGame.id) needs \(name) (app \(id)); installing it")
            dockStatus = "Installing Steam's shared files (\(name))…"
            defer { dockStatus = nil }
            do {
                try FileManager.default.createDirectory(at: steamApps.appendingPathComponent("common", isDirectory: true), withIntermediateDirectories: true)
                _ = try await SteamService.shared.install(appID: id, name: name, steamApps: steamApps) { [weak self] progress in
                    let percent = Int(progress.fraction * 100)
                    self?.dockStatus = progress.totalBytes == 0 ? "Installing Steam's shared files (\(name))…" : "Installing Steam's shared files (\(name)): \(percent)%"
                }
                LogStore.shared.log("[shared-apps] \(name) is installed")
                UserDefaults.standard.set(false, forKey: Self.needsSharedAppsKey)
            } catch {
                LogStore.shared.log("[shared-apps] could not install \(name): \((error as? SteamContentError)?.message ?? error.localizedDescription)", level: .error)
            }
        }
    }

    /// This game's launch list straight from Steam, or nil if it does not arrive within 20 seconds.
    private func freshLaunchList(appID: Int) async -> [SteamLaunchOption]? {
        await withTaskGroup(of: [SteamLaunchOption]?.self) { group in
            group.addTask { try? await SteamService.shared.appInfo(appID).launches }
            group.addTask { try? await Task.sleep(for: .seconds(20)); return nil }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    private func prepareAndLaunchDock(_ game: Game, _ dockGame: DockGame) {
        state = .starting
        launchStep = .prepare
        prepareTask = Task { @MainActor in
            // A game on the SSD: the drive is mapped (E: and C:\MadeiraExternalLibrary, registered with Steam's client) and kept in scope until the session ends.
            var storageRoot: URL?
            var steamApps = SteamInstallPaths.steamApps(drive: AppModel.driveC)
            if dockGame.storageID != SteamStorageLibrary.internalID {
                dockStatus = "Connecting your SSD\u{2026}"
                do {
                    try await ExternalLibrary.shared.prepareSession(libraryID: dockGame.storageID)
                    guard let root = ExternalLibrary.shared.sessionAccess?.root else { throw SteamStorageError.unavailable(.disconnected) }
                    storageRoot = root
                    steamApps = try SteamStoragePath.native("steamapps", root: root)
                    try MadeiraDock.validate(dockGame, drive: AppModel.driveC, libraryRoot: root)
                } catch {
                    ExternalLibrary.shared.releaseSession(force: true)
                    dockStatus = nil
                    MadeiraDock.cleanup(); SteamStore.shared.dockEnded()
                    state = .failed(ErrorText.plain(error)); LogStore.shared.log("[storage] \(error.localizedDescription)", level: .error)
                    return
                }
                dockStatus = nil
            }
            // Which of the game's numbered launch options Valve's client is asked for. The saved library list is used when it knows the numbers; a list saved by an
            // older build does not, so then this game's list is fetched fresh while our own Steam connection is still open (it closes just below).
            var resolvedOption = SteamLaunchOption.dockDefaultKey(in: SteamStore.shared.owned.first(where: { $0.id == dockGame.id })?.launches ?? [])
            var launchOptionSource = "from the saved library"
            if resolvedOption == nil {
                if let fresh = await freshLaunchList(appID: dockGame.id), let key = SteamLaunchOption.dockDefaultKey(in: fresh) {
                    resolvedOption = key; launchOptionSource = "fresh from Steam"
                } else { launchOptionSource = "this game's launch list was not available; using the default" }
            }
            // Valve's client looks the number up in its OWN cached copy of the app's information, which can be older than ours (PEAK: ours said 0, its cache had no
            // entry 0, "Failed running app (entry for launch option 0 not found)"). If its list is readable and does not have our number, use one it has.
            let valveEntries = ValveAppInfoCache.launches(appID: dockGame.id, steamFolder: AppModel.prefix.appendingPathComponent("drive_c/Program Files (x86)/Steam", isDirectory: true))
            if let valveEntries {
                LogStore.shared.log("[dock] Valve's cached launch entries for this game: " + (valveEntries.isEmpty ? "none" : valveEntries.map { "\($0.key)=\($0.executable)[\($0.type)/\($0.oslist)/\($0.osarch)]" }.joined(separator: ", ")))
            } else { LogStore.shared.log("[dock] Valve's client has no cached information for this game yet") }
            if let valveEntries, !valveEntries.isEmpty, !valveEntries.contains(where: { $0.key == (resolvedOption ?? 0) }), let key = ValveAppInfoCache.defaultKey(in: valveEntries) {
                resolvedOption = key; launchOptionSource = "from Valve's own cached list (ours had no entry it knows)"
            }
            let launchOption = resolvedOption ?? 0
            // Steam Cloud, download only: the person's own cloud files for this game come first, while our Steam connection is still open (Valve's client, started below,
            // does not do this step when the Dock launches a game). A failure or a slow answer never stops the game from starting.
            let gameFolder = storageRoot.flatMap { try? SteamStoragePath.native(dockGame.library + "/common/" + dockGame.installDir, root: $0) }
            // A game started through Steam has no program path in the Library, so its known fix (files set aside) is applied to the install folder here.
            if let fix = GameFixes.fix(forSteamAppID: dockGame.id), !fix.textFiles.isEmpty || !fix.textLinesRemoved.isEmpty {
                let folder = gameFolder ?? SteamInstallPaths.common(drive: AppModel.driveC).appendingPathComponent(dockGame.installDir, isDirectory: true)
                for line in GameFixes.writeTextFiles(fix, in: folder) { LogStore.shared.log("[game-fix] \(fix.title): \(line)") }
            }
            if let fix = GameFixes.fix(forSteamAppID: dockGame.id), !fix.hide.isEmpty || !fix.formerlyHidden.isEmpty {
                let folder = gameFolder ?? SteamInstallPaths.common(drive: AppModel.driveC).appendingPathComponent(dockGame.installDir, isDirectory: true)
                for line in GameFixes.restoreFormer(fix, in: folder) { LogStore.shared.log("[game-fix] \(fix.title): \(line)") }
                let done = fix.hide.isEmpty ? ["unused"] : GameFixes.hide(fix, in: folder)
                for line in done where line != "unused" { LogStore.shared.log("[game-fix] \(fix.title): \(line)") }
                // A fix that quietly does nothing is hard to find: say where it looked.
                if done.isEmpty && !fix.hide.isEmpty { LogStore.shared.log("[game-fix] \(fix.title): nothing to set aside in \(folder.path) (\(fix.hide.joined(separator: ", ")))") }
            }
            prepareSideBySide(folder: gameFolder ?? SteamInstallPaths.common(drive: AppModel.driveC).appendingPathComponent(dockGame.installDir, isDirectory: true))
            steamUnreachable = false
            if Self.cloudDownloadEnabled {
                await downloadCloudFiles(for: dockGame, installFolder: gameFolder)
            }
            if launchCancelled { ExternalLibrary.shared.releaseSession(force: true); return }
            await installSharedApps(for: dockGame, steamApps: steamApps)
            if launchCancelled { ExternalLibrary.shared.releaseSession(force: true); return }
            // One sign-in at a time: this app's own Steam connection closes before Valve's client signs in.
            await SteamStore.shared.prepareForDock()
            if launchCancelled { MadeiraDock.cleanup(); SteamStore.shared.dockEnded(); ExternalLibrary.shared.releaseSession(force: true); return }
            do {
                guard let credentials = SteamSignIn.credentialsForDock() else { throw DockError.message("Sign in to Steam again.") }
                try MadeiraDock.writeHandoff(account: credentials.accountName, token: credentials.refreshToken, appID: dockGame.id)
            } catch {
                MadeiraDock.cleanup(); SteamStore.shared.dockEnded(); ExternalLibrary.shared.releaseSession(force: true)
                state = .failed(ErrorText.plain(error)); return
            }
            // The game's install record needs its language (Valve's client answers a game's "what language am I in?" from it); installs made by older builds lack it.
            if SteamManifestLanguage.ensure(appID: dockGame.id, steamApps: steamApps) { LogStore.shared.log("[dock] added the language to \(dockGame.id)'s Steam install record") }
            if SteamClientLanguage.ensure(prefix: AppModel.prefix) { LogStore.shared.log("[dock] set Steam's language in the prefix registry") }
            // Valve's client is asked for one of the game's numbered launch options. Madeira's host reads it from MADEIRA_STEAM_HOST_LAUNCH_OPTION, which configure() always sets
            // (0 unless it is given one: Factorio's options are 1, 2, 3 and 5, so 0 made Steam refuse and the host retry forever). Our own variable below is only the fallback.
            DockOffline.pendingOverride = game.settings?.steamSignIn
            MadeiraDock.configure(dockGame, launchOption: UInt32(clamping: launchOption))
            if launchOption != 0 { setenv("MADEIRA_DOCK_LAUNCH_OPTION", String(launchOption), 1) } else { unsetenv("MADEIRA_DOCK_LAUNCH_OPTION") }
            // A game whose listed program cannot run here (Rust: Easy Anti-Cheat's launcher) gets its own program started next to Valve's client instead of
            // Valve's LaunchApp (patch 0075). The host refuses anything outside the app's verified install folder.
            unsetenv("MADEIRA_DOCK_PROGRAM"); unsetenv("MADEIRA_DOCK_PROGRAM_ARGS")
            if let name = GameFixes.fix(forSteamAppID: dockGame.id)?.steamProgram, let listed = AppModel.unixURL(forWindows: game.exe),
               let own = GameFixes.sibling(named: name, of: listed) {
                let windows = GameFixes.windowsPath(replacingLastComponentOf: game.exe, with: GameFixes.windowsRelative(own, to: listed))
                setenv("MADEIRA_DOCK_PROGRAM", windows, 1)
                setenv("MADEIRA_DOCK_PROGRAM_ARGS", [GameFixes.fix(forSteamAppID: dockGame.id)?.steamProgramArgs, game.args].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " "), 1)
                LogStore.shared.log("[game-fix] \(GameFixes.fix(forSteamAppID: dockGame.id)!.title): starting \(windows) next to Steam's client instead of asking Steam to launch the game")
            }
            LogStore.shared.log("[dock] launch option \(launchOption) (\(launchOptionSource))")
            // The game's one-time installs (its Steam install script) run first, in the same session.
            DockInstallers.prepare(dockGame, drive: AppModel.driveC, prefix: AppModel.prefix, externalRoot: storageRoot)
            EngineLaunch.launcherNeedsRoom = DockInstallers.serverSync   // Porthole 0089: more room for the launcher's own libraries (RDR2 filled 896 MB)
            // Porthole 0102: and keep plain x64 programs out of the code pool (patch 0029, opt-in until now). Rockstar's launcher is a Chromium program:
            // libcef.dll is 250 MB and the launcher and its Social Club helper each load it, which no pool has room for; nothing runs from those copies.
            // An `env.MADEIRA_X64_IMAGE_DATA` line of the game (Engine options) still wins, as every env.* line does.
            if DockInstallers.serverSync {
                setenv("MADEIRA_X64_IMAGE_DATA", "1", 1)
                LogStore.shared.log("[engine] plain x64 programs stay out of the code pool (a launcher with its own service is running)")
            } else if (MadeiraConfig.get("env.MADEIRA_X64_IMAGE_DATA") ?? "").isEmpty { unsetenv("MADEIRA_X64_IMAGE_DATA") }
            // A launcher's own automatic-start service needs a service manager in the game session, which the Dock host starts when asked (DockGameSession, from Madeira:
            // the game's MADEIRA_DOCK_GAME_SCM, else the prefix's system.reg decides). Such a session also gives madsync up and runs fastsync in its place.
            var ownLines = (GameFixes.fix(forSteamAppID: dockGame.id)?.configLines ?? []).joined(separator: "\n")
            if let lines = game.engine?.config, !lines.isEmpty { ownLines += (ownLines.isEmpty ? "" : "\n") + lines }
            let scm = DockGameSession.decide(prefix: AppModel.prefix, gameConfig: ownLines.isEmpty ? nil : ownLines, thirdPartyInstalls: DockInstallers.thirdPartyInstalls)
            setenv("MADEIRA_DOCK_GAME_SCM", scm.exported, 1)
            LogStore.shared.log(scm.logLine)
            let scmServerSync = DockGameSession.serverSyncOff(scm, madsyncConfigured: DockInstallers.madsyncConfigured)
            // A 32-bit program behind a 64-bit launcher chain needs its 4 GB guest window late in the session, when the launcher's browser helper has taken most of the map;
            // ntdll holds one placeholder from the session start, and it goes only to the game's own 32-bit programs (Valve's 32-bit client service took it once).
            let installFolder = gameFolder ?? SteamInstallPaths.common(drive: AppModel.driveC).appendingPathComponent(dockGame.installDir, isDirectory: true)
            if DockGameSession.has32BitProgram(in: installFolder, machine: DockInstallers.machine) {
                setenv("MADEIRA_WOW_HOLD_WINDOWS", "1", 1)
                LogStore.shared.log("[dock-wow] the game's folder holds a 32-bit program: one guest-window placeholder is held from session start (MADEIRA_WOW_HOLD_WINDOWS=1)")
                if MadeiraConfig.flag("MADEIRA_WOW_HOLD_FOR_GAME") { setenv("MADEIRA_WOW_HOLD_FOR", dockGame.windowsInstallPath + "\\", 1) } else { unsetenv("MADEIRA_WOW_HOLD_FOR") }
            } else {
                unsetenv("MADEIRA_WOW_HOLD_WINDOWS"); unsetenv("MADEIRA_WOW_HOLD_FOR")
            }
            // A 64-bit title beside its 32-bit helpers: its memory takes donor RAM first even while a 32-bit program is in the session (env.MADEIRA_DOCK_X64_TITLE = 0 keeps the file first).
            if MadeiraConfig.flag("MADEIRA_DOCK_X64_TITLE"), DockGameSession.largestProgramMachine(in: installFolder, machine: DockInstallers.machine) == 0x8664 {
                setenv("MADEIRA_SWAP_X64_TITLE", "1", 1)
                LogStore.shared.log("[dock-wow] the game's largest program is 64-bit: its memory takes donor RAM first, then the swap file (MADEIRA_SWAP_X64_TITLE=1)")
            } else { unsetenv("MADEIRA_SWAP_X64_TITLE") }
            if DockInstallers.serverSync || scmServerSync {
                setenv("MADEIRA_MADSYNC_SESSION", "0", 1)
                LogStore.shared.log(DockInstallers.serverSync
                    ? "[dock-installers] this session runs one-time installs: madsync off for this session only (MADEIRA_MADSYNC_SESSION=0)"
                    : "[dock-game-scm] this session starts the service manager: madsync off for this session only (MADEIRA_MADSYNC_SESSION=0; env.MADEIRA_DOCK_GAME_SCM_SERVER_SYNC = 0 keeps madsync)")
                // The session runs fastsync, which leaves every object's state with the server, instead of Wine's standard sync (a job-system game sent ~33,000 waits and wakes a second).
                if scmServerSync, !DockInstallers.serverSync, getenv("MADEIRA_FASTSYNC") == nil, MadeiraConfig.flag("MADEIRA_DOCK_GAME_SCM_FASTSYNC") {
                    setenv("MADEIRA_FASTSYNC", "auto", 1)
                    LogStore.shared.log("[dock-game-scm] fastsync for this session in madsync's place (MADEIRA_FASTSYNC=auto; env.MADEIRA_DOCK_GAME_SCM_FASTSYNC = 0 keeps Wine's standard sync)")
                }
            } else { unsetenv("MADEIRA_MADSYNC_SESSION") }
            // The programs Valve's client starts are often 32-bit: they need the shared GDI handle table (Madeira's Dock setup).
            setenv("MADEIRA_GDI_SHARED_SECTION", "1", 1)
            launch(game, dock: dockGame)
        }
    }

    private var prepareTask: Task<Void, Never>?
    /// Porthole's own connection to Steam failed before the launch (the network blocks Steam, or there is none): Valve's client in the game is likely to fail the same way.
    private var steamUnreachable = false
    /// Valve's client refuses to start the game until its content is current (the launch screen then says why instead of "Signing in").
    @Published private(set) var launchHold = false
    private var dockPollStarted = Date()
    private var warnedSlowSteam = false

    private func beginDockPolling() {
        dockPoll?.invalidate()
        dockPollStarted = Date(); warnedSlowSteam = false
        dockStatus = "Waiting for Steam\u{2026}"
        dockPoll = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.dockGame != nil else { return }
                let report = MadeiraDock.pollReport()
                DockOffline.observe(report.fields)
                if let failure = report.failure {
                    self.endDockPolling()
                    LogStore.shared.log("[dock] \(failure)", level: .error)
                    self.dockStatus = failure
                    self.state = .failed(failure)
                } else if report.result == 0 {
                    self.endDockPolling(); self.dockStatus = nil
                } else if report.fields["launch-update-wait"] != nil {
                    // Valve's client says the game needs content it will not fetch on its own (its shared files). Porthole installs them at the next start.
                    UserDefaults.standard.set(true, forKey: Self.needsSharedAppsKey)
                    self.launchHold = true
                    // Valve's client will not start the game until its content is current, and it cannot download here. Say what to do: an update (a newer build is on Steam), or a repair.
                    if let id = self.dockGame?.id, let owned = SteamStore.shared.owned.first(where: { $0.id == id }), SteamStore.shared.updateAvailable(owned) {
                        self.dockStatus = "Steam says \(owned.name) needs an update. Close the game, open it under Stores > Steam and tap Update, then start it again."
                    } else {
                        self.dockStatus = "Steam is waiting for content this game needs, which it cannot download here. Close the game and start it again: Porthole will install shared files first. If it stays like this, open the game under Stores > Steam > Details and files and use Verify files (it fixes files Steam marked as damaged)."
                    }
                } else if report.fields["launch-client-error"] == "0" {
                    // Valve's client accepted the licence and started the game; what is left is the game loading (a first start can take minutes).
                    self.dockStatus = "Steam started the game. Loading\u{2026} the screen stays black until the game opens its window (first start can take a few minutes)."
                    self.launchStep = .load
                } else if report.fields["session-requested-app-entitled"] == "1" {
                    self.dockStatus = "Licence confirmed by Steam. Starting the game\u{2026}"
                    self.launchStep = .signIn
                } else if report.fields["session-authenticated-online"] == "1" {
                    self.dockStatus = "Steam is checking your licence\u{2026}"
                    self.launchStep = .signIn
                } else if report.fields["load-client-begin"] != nil {
                    self.dockStatus = "Starting Steam\u{2026}"
                    self.launchStep = .steam
                }
                // Steam's client has not signed in after a while: usually the network is blocking Steam. Say so, instead of waiting in silence.
                let waited = Date().timeIntervalSince(self.dockPollStarted)
                if waited > (self.steamUnreachable ? 12 : 40), report.fields["session-authenticated-online"] != "1", report.fields["launch-client-error"] == nil, report.failure == nil {
                    if !self.warnedSlowSteam {
                        self.warnedSlowSteam = true
                        LogStore.shared.log("[dock] Steam has not signed in after \(Int(waited)) s" + (self.steamUnreachable ? " (Porthole's own connection to Steam failed too)" : ""), level: .error)
                    }
                    self.dockStatus = "Steam hasn't signed in yet. Check your internet connection, then start the game again. Porthole keeps trying meanwhile."
                }
            }
        }
    }

    private func endDockPolling() { dockPoll?.invalidate(); dockPoll = nil }

    /// Switches JIT on with the method the person chose (Settings > JIT and connection). The app's own tunnel is brought up first for every method:
    /// it stands in for LocalDevVPN, so StikDebug and other tools can reach the device's debug service without another VPN app.
    private func enableJITThen(_ proceed: @escaping () -> Void) {
        switch JITMethod.current {
        case .inApp:
            guard BuiltinJIT.hasPairing else {
                state = .failed("In-app JIT needs a pairing file. Open Settings \u{203A} Setup guide to import one, or choose a different JIT method there.")
                return
            }
            withTunnel { [weak self] in
                let started = BuiltinJIT.shared.start(
                    stage: { text in LogStore.shared.log("[jit] \(text)") },
                    onAttached: { [weak self] in self?.refreshJIT(); proceed() },
                    report: { [weak self] message in self?.state = .failed(JITFailureHint.message(message, facts: Self.jitFacts())) })
                _ = started   // on failure `report` has already put the reason on screen; there is deliberately no silent fallback to a different mechanism
            }
        case .stikDebug:
            guard StikJITHelper.isAvailable else {
                LogStore.shared.log("[jit] StikDebug was not found (neither stikdebug:// nor stikjit:// is handled by an installed app)", level: .error)
                jitNote = "StikDebug was not found. Install it, or choose a different JIT method in Settings \u{203A} Setup guide."
                state = .failed("StikDebug is not installed. Install it, or choose a different JIT method in Settings \u{203A} Setup guide.")
                return
            }
            jitNote = nil
            withTunnel {
                StikJITHelper.enableJIT { [weak self] result in
                    let ok: Bool = { if case .success = result { return true } else { return false } }()   // the helper now reports a Result
                    Task { @MainActor in
                        guard let self else { return }
                        self.refreshJIT()
                        if ok { proceed() } else { self.state = .failed("Porthole could not open StikDebug. Check that it is installed and open it once yourself, then start the game again.") }
                    }
                }
            }
        case .other:
            withTunnel { [weak self] in self?.waitForOtherTool(proceed) }
        }
    }

    /// JITMethod.other: nothing to start; just wait for the person's own tool to switch JIT on (up to five minutes).
    private func waitForOtherTool(_ proceed: @escaping () -> Void) {
        if jit_check_debugged() { refreshJIT(); proceed(); return }
        jitWaitMessage = "Waiting for JIT. Turn it on for Porthole with your tool now, then come back to this app."
        LogStore.shared.log("[jit] waiting for another tool to enable JIT")
        let started = Date()
        jitWaitTimer?.invalidate()
        jitWaitTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                if jit_check_debugged() {
                    timer.invalidate(); self.jitWaitTimer = nil; self.jitWaitMessage = nil
                    self.refreshJIT(); LogStore.shared.log("[jit] JIT is on (set by another tool)", level: .success)
                    proceed()
                } else if Date().timeIntervalSince(started) > 300 {
                    timer.invalidate(); self.jitWaitTimer = nil; self.jitWaitMessage = nil
                    self.state = .failed("JIT was not turned on within five minutes. Try again, or pick a different JIT method in Settings \u{203A} Setup guide.")
                }
            }
        }
    }

    /// What Porthole knows about how this install reaches the device, for the words after a failed JIT (see JITFailureHint).
    private static func jitFacts() -> JITFailureHint.Facts {
        let signingProblem = TunnelDiagnostics.signingReport().contains { $0.hasPrefix("PROBLEM") }
        return JITFailureHint.Facts(ownTunnelCannotStart: !InstallCheck.hasTunnel || signingProblem,
                                    useLocalDevVPN: TunnelManager.useLocalDevVPN,
                                    vpnInterfaceUp: VPNGuard.vpnInterfaceUp())
    }

    /// Brings our own tunnel up first. If it cannot come up we carry on anyway, in case another VPN (LocalDevVPN) is already providing the tunnel.
    private func withTunnel(_ then: @escaping () -> Void) {
        Task { @MainActor in
            // Cellular data would stop the tunnel from working: ask first, and switch it off once the tunnel is up (CellularGuard).
            guard await CellularGuard.shared.confirm(for: "turn on JIT") else {
                if self.state == .enablingJIT { self.state = .idle; self.game = nil }
                return
            }
            // A VPN of the person's own would be switched off by ours: ask first, and remember to bring it back.
            guard await VPNGuard.shared.confirmPause(for: "turn on JIT", until: state == .enablingJIT ? "the game closes" : "JIT is on") else {
                CellularGuard.shared.disarm()
                if self.state == .enablingJIT { self.state = .idle; self.game = nil }
                return
            }
            do {
                LogStore.shared.log("[tunnel] starting")
                try await TunnelManager.shared.connect()
                LogStore.shared.log("[tunnel] connected", level: .success)
            } catch {
                LogStore.shared.log("[tunnel] \(error.localizedDescription) Trying anyway in case LocalDevVPN is on.", level: .error)
                // With the in-app method our own tunnel is the only way to reach the debug service, so carrying on would only fail later with a vaguer
                // message. Say what to do instead (restarting the device clears this after an update).
                if JITMethod.current == .inApp, case TunnelManager.TunnelError.refusedAtStart = error {
                    CellularGuard.shared.disarm()
                    self.state = .failed(ErrorText.plain(error))
                    return
                }
                // The other way round: this install was signed without the VPN permission, so its own tunnel can never start, and no VPN is on either. JIT would only wait
                // a minute or more and then say the device is not ready (Hub reports: 30 installs like this). Say what to do at once.
                if JITMethod.current == .inApp, JITFailureHint.shouldFailBeforeTrying(Self.jitFacts()) {
                    LogStore.shared.log("[jit] not trying: this install cannot start its own private link and no VPN is on", level: .error)
                    CellularGuard.shared.disarm()
                    self.state = .failed(JITFailureHint.noOwnTunnel)
                    return
                }
            }
            // The tunnel is up while cellular data still works; only now does cellular data go off, so the tunnel is already connected when there is no network.
            if CellularGuard.shared.armed {
                guard await CellularGuard.shared.switchOff() else {
                    self.state = .failed(CellularGuard.shared.lastProblem ?? "Porthole could not switch mobile data off for the private connection. Connect to Wi-Fi, or use LocalDevVPN instead (Settings \u{203A} JIT and connection).")
                    return
                }
            }
            then()
        }
    }

    /// Why the last start failed, for a screen that runs setups (GOG, itch.io): those runs have no launch screen, so nothing else would say. Clears the failure like dismissing it does.
    /// Nil when the session did not fail.
    func takeFailure() -> String? {
        guard case .failed(let why) = state else { return nil }
        dismiss()
        return why
    }

    func dismiss() {
        LogStore.shared.log("[session] dismiss() while \(state) (active: \(isActive))")
        let wasFailure = failureOnScreen
        if !isActive { state = .idle; game = nil; monoNeededFor = nil }
        // The VPN and cellular data a failed launch left switched off (held while the message was up).
        if wasFailure, !isActive { VPNGuard.shared.restoreIfPaused(); CellularGuard.shared.restoreIfPaused() }
    }

    /// Saves "last played" at the start and the play time once a minute, so a game that closes the whole app still counts.
    private func beginPlayCheckpoints() {
        playTimer?.invalidate()
        playCheckpoint = Date()
        if let g = game { AppModel.shared.recordPlay(g, seconds: 0) }
        playTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveCheckpoint() }
        }
    }

    private func saveCheckpoint() {
        guard let g = game, let last = playCheckpoint else { return }
        let now = Date()
        AppModel.shared.recordPlay(g, seconds: now.timeIntervalSince(last))
        playCheckpoint = now
    }

    private func endPlayCheckpoints() {
        playTimer?.invalidate(); playTimer = nil
        saveCheckpoint()
        playCheckpoint = nil
    }

    /// Closes the app on purpose (after a game, so the next one starts in a fresh process).
    func closeApp() {
        LogStore.shared.log("[session] closing the app so the next game starts fresh")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { exit(0) }
    }

    private func launch(_ game: Game, dock: DockGame? = nil) {
        state = .starting
        wineStarted = true                       // from here the runtime is committed: the launch can no longer be taken back
        restartNeeded = true
        launchStep = dock != nil ? .steam : .load
        startLaunchWatch(for: game, steam: dock != nil)
        let prefix = AppModel.prefix.path
        PrefixHealth.checkAtLaunch(template: { DockReset.templateRegistry(extract: { madeira_extract_prefix_tgz($0, $1) }) }, log: { LogStore.shared.log($0) })   // the registrations a launcher cannot do without
        // The screen size the game sees: the game's own resolution setting, else the app-wide one (Settings > Display).
        let screen = activeSettings.displaySize
        setenv("MADEIRA_SCREEN_W", String(screen.width), 1)
        setenv("MADEIRA_SCREEN_H", String(screen.height), 1)
        LogStore.shared.log("[display] screen size \(screen.text) (\(activeSettings.resolution))")
        if dock != nil {
            if activeSettings.dockDesktop {
                // Wine's explorer opens a virtual desktop and starts the Dock host in it; the host asks Valve's client to launch the game.
                setenv("MADEIRA_EXE", "explorer.exe", 1)
                setenv("MADEIRA_ARGS", MadeiraDock.launchArguments(width: screen.width, height: screen.height, installers: DockInstallers.script), 1)
                setenv("MADEIRA_DESKTOP", "1", 1)
                winios_display_mode_changed(Int32(screen.width), Int32(screen.height))
                LogStore.shared.log("[dock] display: Wine desktop (separate compositor layer)")
            } else {
                // One display: the host (or the game's one-time installers, then the host) runs directly; every game window presents into our game view.
                if let installers = DockInstallers.script {
                    setenv("MADEIRA_EXE", "C:\\windows\\system32\\cmd.exe", 1)
                    setenv("MADEIRA_ARGS", "/c call \(installers) & \(MadeiraDock.executable)", 1)
                } else {
                    setenv("MADEIRA_EXE", MadeiraDock.executable, 1)
                    setenv("MADEIRA_ARGS", "", 1)
                }
                unsetenv("MADEIRA_DESKTOP")
                LogStore.shared.log("[dock] display: single (game view)")
            }
            // The game's "Launch options": Valve's client reads them from localconfig.vdf, so they go there before it starts (nothing runs yet).
            DockLaunchOptions.apply(game.args, appID: dock!.id, drive: AppModel.prefix.appendingPathComponent("drive_c")) { LogStore.shared.log($0) }
            // Steam's per-controller-type switches (Steam Input): shown in the log, and the PlayStation one turned on when Steam's controller support is downloaded.
            SteamInputConfig.apply(drive: AppModel.prefix.appendingPathComponent("drive_c"), playStation: ControllerInput.shared.kind.isPlayStation) { LogStore.shared.log($0) }
            MadeiraDock.requestLaunch(compactPool: false)
            LogStore.shared.log("[dock] starting the host for app \(dock!.id)")
            beginDockPolling()
        } else {
            setenv("MADEIRA_EXE", game.exe, 1)
            setenv("MADEIRA_ARGS", game.args, 1)
            // A program started without Steam gets its own log file too (Documents/logs/<program>-<time>.txt). The Steam ones are named by the engine;
            // nothing called this for direct starts, so a direct run left only madeira-log.txt.
            if game.installer != true { LogStore.shared.startSessionLog(program: String(game.exe.split(separator: "\\").last ?? Substring(game.exe))) }
            if let batch = EngineLaunch.batchCommand(for: game) {
                setenv("MADEIRA_EXE", batch.exe, 1); setenv("MADEIRA_ARGS", batch.args, 1)
                LogStore.shared.log("[run] batch file through cmd.exe: \(batch.args)")
            }
            if let folder = EngineLaunch.workDir(for: game) { setenv("MADEIRA_WORKDIR", folder, 1); LogStore.shared.log("[run] working folder \(folder)") } else { unsetenv("MADEIRA_WORKDIR") }
            if game.inDesktop == true, game.installer != true, let script = AppModel.steamClientScript(exe: game.exe, extraArgs: game.args) {
                // The real Steam client is started the way Madeira's own Steam test does it: Wine's service manager first, then steam.exe with
                // the options that make it work in Wine (no sandbox, software rendering, no crash monitor).
                setenv("MADEIRA_EXE", "C:\\windows\\syswow64\\cmd.exe", 1)   // the 32-bit cmd: its session is the aarch64 + 32-bit one steam.exe needs
                setenv("MADEIRA_ARGS", "/c \(script)", 1)
                LogStore.shared.log("[steam] started through \(script) (services.exe + Steam options)")
            }
            if game.inDesktop == true {
                // Wine's desktop display: the compositor draws ordinary Windows windows (installers, launchers, tools). The program starts directly, so
                // a path with spaces is fine (only arguments are split at spaces). 32-bit programs need the shared GDI handle table.
                setenv("MADEIRA_DESKTOP", "1", 1)
                setenv("MADEIRA_GDI_SHARED_SECTION", "1", 1)
                winios_display_mode_changed(Int32(screen.width), Int32(screen.height))
                LogStore.shared.log("[run] \(game.exe) \(game.epicAppName == nil ? game.args : "<Epic launch arguments>") on the Wine desktop")
                if game.installer != true {
                    let moved = AppModel.sidelineBundledUCRT(forExe: game.exe)
                    if !moved.isEmpty { LogStore.shared.log("[fix] built-in ucrtbase used instead of the program's own copy: \(moved.count) file(s), e.g. \(moved[0])") }
                }
                if game.installer == true { UserDefaults.standard.set(game.name, forKey: "f4.installerRan") }
            } else {
                unsetenv("MADEIRA_DESKTOP")
            }
        }
        EngineLaunch.apply(for: game)   // this game's engine settings (AVX, frame generation, its own config lines ...)
        ProMotionHold.shared.frameGeneration = game.engine?.frameGeneration == true || game.engine?.losslessScaling == true
        ProMotionHold.shared.begin()
        SchedHints.begin()
        GameLogTail.begin()
        SteamOverlayBlock.apply(drive: AppModel.prefix.appendingPathComponent("drive_c")) { LogStore.shared.log($0) }
        HardwareInput.shared.beginSession()                                 // a hardware keyboard and mouse belong to the game from here
        PadInput.shared.beginSession(for: game, viaSteam: launchViaSteam)   // physical controllers for this game (before the wineserver reads MADEIRA_HIDPAD)
        // Exact shader math (patches/0004). Read once by the shader translator, so it only applies to the next launch.
        let precise = activeSettings.preciseMath
        setenv("MADEIRA_PRECISE_MATH", precise ? "1" : "0", 1)
        LogStore.shared.log("[shaders] precise math \(precise ? "ON" : "off")")
        // The graphics layer's memory census prints ~14 lines per frame batch (hundreds of thousands per session); the same report once per 10 s says
        // the same thing and costs far less CPU, log writing and parsing. (Madeira turns this on by default only for 32-bit.)
        setenv("DXMT_CENSUS_THROTTLE", "1", 1)
        // Debug: save a picture of every Windows window's contents (Files > Porthole > surfdump) to see what the program really drew.
        // Debug: Wine debug channels (e.g. +msg for window messages). Empty = Wine's default (quiet). Output goes into the log.
        if let ch = UserDefaults.standard.string(forKey: "f4.wineDebug")?.trimmingCharacters(in: .whitespaces), !ch.isEmpty {
            setenv("WINEDEBUG", ch, 1); LogStore.shared.log("[debug] WINEDEBUG=\(ch)")
            // +msg also switches on our own message trace ([f4-msg] / [f4-mouse] lines: what reaches each window procedure).
            if ch.contains("+msg") { setenv("MADEIRA_MSGTRACE", "1", 1) } else { unsetenv("MADEIRA_MSGTRACE") }
            // +sock records the first bytes of every external TCP socket's traffic (TLS record types) — the Steam connection hunt.
            if ch.contains("+sock") { setenv("MADEIRA_SOCK_WIRE", "1", 1) } else { unsetenv("MADEIRA_SOCK_WIRE") }
        } else { unsetenv("WINEDEBUG"); unsetenv("MADEIRA_MSGTRACE") }
        if UserDefaults.standard.bool(forKey: "f4.dumpSurfaces") { setenv("MADEIRA_DUMP_SURFACES", "1", 1) } else { unsetenv("MADEIRA_DUMP_SURFACES") }
        // The engine's audio keeps this much sound queued ahead (10...500 ms; 0 = no queue, the plain 10 ms beat). Older engines read MADEIRA_AUDIO_CUSHION_MS, which nothing reads now.
        unsetenv("MADEIRA_AUDIO_CUSHION_MS")
        setenv("MADEIRA_AUDIO_LEAD_MS", String(max(0, min(500, activeSettings.audioCushionMs))), 1)
        LogStore.shared.log("[audio] lead \(activeSettings.audioCushionMs) ms")
        LogStore.shared.uiPaused = true
        ws_log_quiet = 1
        PowerManager.shared.start()   // frame cap + eco, before the game draws anything

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let log = LogStore.shared
            // Give back the reserved 0x140000000 window when none of the game's programs needs it: the pool then fits in one piece (see ExecutableWindow.swift).
            // Windows system programs (installers run from C:\windows) and anything unreadable keep it, as before.
            if let exe = AppModel.unixURL(forWindows: game.exe), !game.exe.lowercased().hasPrefix("c:\\windows\\") {
                let verdict = ExecutableWindow.releaseReason(forProgram: exe)
                if GameFixes.fix(forSteamAppID: game.dockAppID ?? game.steamAppID)?.keepExeWindow == true {
                    log.log("[exe-window] kept: this game's own list needs the window held (pool-low, pool-split; GameFixes keepExeWindow) — \(verdict.text)")
                    StikJITHelper.releaseExeWindowReason = nil
                } else {
                    log.log("[exe-window] \(verdict.release ? "can be given back" : "kept"): \(verdict.text)")
                    StikJITHelper.releaseExeWindowReason = verdict.release ? verdict.text : nil
                }
            } else {
                StikJITHelper.releaseExeWindowReason = nil
                log.log("[exe-window] kept: a Windows system program")
            }
            // A fixed-base program larger than the 128 MB window (an Unreal game's 487 MB shipping exe, loading at 0x140000000 with no relocations) cannot be mapped at all unless the window is
            // widened over it: "failed to create main module ... c0000018". The engine widens it when told how far the program reaches (exe-window-mb, Madeira PR 407; Madeira's own
            // Dock launches measure the install folder the same way) and places the pool above it. A game file's own `exe-window-mb` line wins.
            var widenedWindowMB = 0
            if StikJITHelper.releaseExeWindowReason == nil {
                let folder = dock.flatMap { AppModel.unixURL(forWindows: $0.windowsInstallPath) } ?? AppModel.unixURL(forWindows: game.exe)?.deletingLastPathComponent()
                // A batch file (Steam Big Picture's big-picture.bat) names no program of its own, and a program at the top of drive C has every game on the drive in its "folder": measuring
                // that folder widened the window for another game's program (Final Fantasy Resonance's, for Big Picture). Neither is measured.
                let lower = game.exe.lowercased()
                let batch = lower.hasSuffix(".bat") || lower.hasSuffix(".cmd")
                let atDriveRoot = folder.map { $0.standardizedFileURL.path == AppModel.driveC.standardizedFileURL.path } ?? false
                if dock == nil, batch || atDriveRoot {
                    StikJITHelper.exeWindowAutoMB = 0
                    log.log("[exe-window] not measured: \(batch ? "a batch file names no program" : "the program sits at the top of drive C, so its folder holds every game")")
                } else if let folder, let need = StikJITHelper.fixedBaseWindowMB(in: folder) {
                    StikJITHelper.exeWindowAutoMB = need.mb
                    widenedWindowMB = need.mb
                    log.log("[exe-window] \(need.exe) is a fixed-base program that reaches \(need.mb) MB above 0x140000000: the executable window is widened to \(need.mb) MB for this start and the pool is placed above it")
                } else { StikJITHelper.exeWindowAutoMB = 0 }
            } else { StikJITHelper.exeWindowAutoMB = 0 }
            let poolBytes = EngineLaunch.poolBytes()
            log.log("Allocating \(poolBytes >> 20)MB JIT pool (the debugger services a BRK)...")
            guard let pool = StikJITHelper.allocatePool(poolSize: poolBytes) else {
                log.log("JIT pool allocation failed. Force-quit and relaunch.", level: .error)
                DispatchQueue.main.async {
                    ws_log_quiet = 0
                    LogStore.shared.uiPaused = false
                    self?.state = .failed("Porthole could not set aside the memory the emulator needs. Close Porthole completely (swipe it away), close other apps, open Porthole again and start the game. If it keeps happening, restart the device.")
                }
                return
            }
            // A Dock session publishes no fixed Steam identity to its guests: Valve's client gives each game its own.
            let dockLaunch = MadeiraDock.takeLaunchRequest()
            // Valve's client and the game together need about 600 MB of the JIT pool and more as the game loads. When iOS has put something in the spot the pool normally takes (it is a
            // matter of where the system placed memory in this one start of the app), the pool shrinks, and a Steam game runs out of memory a minute later. Say so now, before it starts.
            // A split pool (pool-split) is one span with a stretch in the middle that is never handed out (the main thread's stack): only the rest is room for the game.
            let usablePool = pool.size - [StikJITHelper.poolHole, StikJITHelper.poolHole2].compactMap { $0 }.reduce(0) { $0 + ($1.end - $1.off) }
            // A widened window (above) takes room from the pool for good, so what is left is all there can be: the program that needed it is not copied into the pool (x64 images
            // stay out of it), which is what the usual 640 MB covers.
            let minimumPool = widenedWindowMB > 128 ? min(Self.minimumSteamPool, 448 << 20) : Self.minimumSteamPool
            if dockLaunch.dock, usablePool < minimumPool {
                log.log("[launch] the JIT pool is only \(usablePool >> 20) MB on this start of the app (a Steam game needs about \(EngineLaunch.poolBytes() >> 20)); not starting the game", level: .error)
                StikJITHelper.detachDebugger()
                // Cellular data and the VPN come back when the message is dismissed (dismiss()): doing it now runs Shortcuts and leaves the app before the message can be read.
                DispatchQueue.main.async {
                    ws_log_quiet = 0
                    LogStore.shared.uiPaused = false
                    PowerManager.shared.stop()
                    self?.restartAdvised = true
                    self?.state = .failed("iOS left too little room for this game on this start of Porthole (\(usablePool >> 20) MB of the \(minimumPool >> 20) MB it needs). Close Porthole and open it again, then start the game: it is different each time.")
                }
                return
            }
            // The widening above can fail on a start: iOS had already put something (the heap, say) inside the range the window has to cover, and it stays 128 MB. The game's program then
            // cannot load (c0000018) whatever else happens, so say so now instead of after Valve's client has started. The placement is different on every start of the app.
            if widenedWindowMB > 128 {
                var windowMB = 128
                if let raw = getenv("WINE_IOS_EXE_WINDOW"), let size = String(cString: raw).split(separator: ":").last, let bytes = UInt64(size, radix: 16) { windowMB = Int(bytes >> 20) }
                if windowMB < widenedWindowMB {
                    log.log("[launch] the executable window could not be widened to \(widenedWindowMB) MB on this start of the app (it is \(windowMB) MB): the game's program cannot load; not starting the game", level: .error)
                    StikJITHelper.detachDebugger()
                    DispatchQueue.main.async {
                        ws_log_quiet = 0
                        LogStore.shared.uiPaused = false
                        PowerManager.shared.stop()
                        self?.restartAdvised = true
                        self?.state = .failed("iOS put something in the part of memory this game's program has to load at (it needs \(widenedWindowMB) MB there) on this start of Porthole. Close Porthole and open it again, then start the game: it is different each time.")
                    }
                    return
                }
            }
            if dockLaunch.dock { setenv("MADEIRA_DOCK_SESSION", "1", 1) } else { unsetenv("MADEIRA_DOCK_SESSION") }
            // A Dock session runs Valve's client headless, with no Chromium, so nothing claims the 8 GB address-space holdback reserved for Chromium's V8 cage.
            // The engine hands it to the allocator when the guest band runs out (virtual_ios.c ios_cage_release_on_exhaustion; off unless this is 1). Madeira's own
            // app sets it for every Dock session; Porthole did not, and Rust's band filled up (16.3 of 16.4 GB) while the holdback sat idle.
            if dockLaunch.dock { setenv("MADEIRA_CAGE_RELEASE", "1", 1) } else { unsetenv("MADEIRA_CAGE_RELEASE") }
            setenv("WINE_IOS_JIT_RX", String(format: "%lx", Int(bitPattern: pool.rx)), 1)
            setenv("WINE_IOS_JIT_RW", String(format: "%lx", Int(bitPattern: pool.rw)), 1)
            setenv("WINE_IOS_JIT_SIZE", String(format: "%lx", pool.size), 1)
            // The split / mid / low pool layouts (pool-split, pool-mid, pool-low): Madeira's own app tells the engine about them here (ContentView.swift) and Porthole never did.
            // Without WINE_IOS_JIT_HOLE the engine does not know the main thread's stack sits inside a split pool and hands that range out as image copies (the app ended
            // seconds after launch: 1.2.8, 1.2.20); without WINE_IOS_JIT_TAIL_REGION it cannot see region C, so Social Club's layout 2 (which needs the RW alias at 0x7900000000)
            // fell back to layout 1 and the web helper's Chromium pools failed (1.2.26 log 08:17).
            if let hole = StikJITHelper.poolHole { setenv("WINE_IOS_JIT_HOLE", String(format: "%lx:%lx", hole.off, hole.end), 1) } else { unsetenv("WINE_IOS_JIT_HOLE") }
            if let hole2 = StikJITHelper.poolHole2 { setenv("WINE_IOS_JIT_HOLE2", String(format: "%lx:%lx", hole2.off, hole2.end), 1) } else { unsetenv("WINE_IOS_JIT_HOLE2") }
            if let low = StikJITHelper.poolLow {
                setenv("WINE_IOS_JIT_TAIL_REGION", String(format: "%lx:%lx", low.rx, low.size), 1)
                LogStore.shared.log(String(format: "[pool-low] WINE_IOS_JIT_TAIL_REGION=%lx:%lx (%ldMB for FEX code buffers)", low.rx, low.size, low.size >> 20))
            } else { unsetenv("WINE_IOS_JIT_TAIL_REGION") }
            StikJITHelper.detachDebugger()
            // JIT is set up and the debugger has gone: if cellular data was switched off for the tunnel, switch it back on now, before the game starts
            // (leaves the app for a moment; does nothing otherwise).
            CellularGuard.restoreBlocking()
            // The person's own VPN, paused for the tunnel, comes back now too: some networks block Steam without it, and the game's Steam client signs in as the game starts.
            VPNGuard.restoreBlocking()

            log.log("Starting wineserver...")
            guard wineserver_start(prefix) == 0 else {
                DispatchQueue.main.async { self?.state = .failed("Windows support (the wineserver) did not start. Close Porthole completely and open it again. If it happens again, restart the device: iOS may be short of memory. Then send a report from Settings \u{203A} Report a problem.") }
                return
            }
            EngineLaunch.waitForWineserver()   // the server's own "ready" signal, at most the old 2 s pause
            // A server that died while starting (its log line says "[Wine] FATAL") would leave Wine waiting for ever: end the launch with the reason instead.
            guard wineserver_is_running() != 0 else {
                log.log("[launch] the wineserver stopped while starting; not starting Wine (see the [Wine] FATAL line above)", level: .error)
                DispatchQueue.main.async { self?.state = .failed("Windows support (the wineserver) stopped while it was starting, so the game was not started. Close Porthole completely and open it again. If it keeps happening and Porthole runs inside another app, that app may not allow the connection Windows support needs; install Porthole on its own, or send a report from Settings \u{203A} Report a problem.") }
                return
            }
            log.log("Starting Wine process: \(game.exe)")
            wine_exit_status_reset()
            guard wine_process_start(prefix) == 0 else {
                DispatchQueue.main.async { self?.state = .failed("The game's program could not be started. Close Porthole completely and open it again. If it happens again, send a report from Settings \u{203A} Report a problem.") }
                return
            }
            DispatchQueue.main.async {
                self?.runningSince = Date(); self?.state = .running
                if let dockGame = self?.dockGame {   // achievement pop-ups: Steam's client in the game writes each unlock into its stats file
                    SteamOverlayWatcher.shared.start(steamFolder: AppModel.prefix.appendingPathComponent("drive_c/Program Files (x86)/Steam", isDirectory: true),
                                                     isRunning: { [weak self] in self?.state == .running }) {
                        guard AchievementToastCenter.overlayOpensMenu else { return }
                        NotificationCenter.default.post(name: .steamOverlayRequested, object: nil)
                    }
                    AchievementToastCenter.shared.clear()
                    SteamAchievementWatcher.shared.start(steamFolder: AppModel.prefix.appendingPathComponent("drive_c/Program Files (x86)/Steam", isDirectory: true),
                                                         account: SteamService.shared.accountNumber, appID: dockGame.id, isRunning: { [weak self] in self?.state == .running }) { achievement in
                        AchievementToastCenter.shared.post(achievement, appID: dockGame.id)
                    }
                }
                self?.beginPlayCheckpoints()
                if let g = self?.game {
                    CompatStore.shared.sessionBegan(g)
                    AutoFixStore.shared.sessionBegan(g)
                    Telemetry.shared.onCheckpoint = { stats in Task { @MainActor in CompatStore.shared.checkpoint(stats) } }
                }
                // JIT finished long ago and the debugger has detached; the tunnel has nothing left to do, so turn it off (a few seconds after the
                // game process starts, never while JIT is still being set up).
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { TunnelManager.shared.disconnect() }
            }
            // A game that crashes on a worker thread (an access violation on a Unity or Mono thread, say) is gone, but Wine's main thread for it keeps waiting, so the process
            // never "ends" and the screen stays on the last picture. ntdll reports the crash status of the program the app started (wine_launched_process_did_exit); a few
            // seconds after it does, the session counts as over.
            var crashSeen: Date?
            while wine_process_is_running() != 0 {
                var status: UInt32 = 0
                if wine_crash_exit_status(&status) != 0 {
                    if crashSeen == nil {
                        crashSeen = Date()
                        let hex = String(status, radix: 16, uppercase: true)
                        DispatchQueue.main.async { LogStore.shared.log("[session] the game stopped with error 0x\(hex) (a crash); ending the session in 4 seconds") }
                    } else if Date().timeIntervalSince(crashSeen!) > 4 {
                        DispatchQueue.main.async { LogStore.shared.log("[session] the game's process is gone but Wine is still running; the session is over") }
                        break
                    }
                }
                Thread.sleep(forTimeInterval: 0.5)
            }
            if wine_process_is_running() == 0 {
                let code = wine_process_exit_code()
                DispatchQueue.main.async { LogStore.shared.log("[session] the program ended with exit code \(code) (0x\(String(UInt32(bitPattern: code), radix: 16, uppercase: true)))") }
            }
            DispatchQueue.main.async {
                ws_log_quiet = 0
                LogStore.shared.uiPaused = false
                PowerManager.shared.stop()
                HardwareInput.shared.endSession(); PadInput.shared.endSession(); ProMotionHold.shared.end(); SchedHints.end(); GameLogTail.end()
                AutoBackup.afterSession()
                EAInstaller.shared.sessionEnded()
                EpicInstaller.shared.sessionEnded()
                LosslessScaling.shared.sessionEnded()
                LiveUpscaling.shared.sessionEnded()
                GogGalaxy.shared.stop()
                self?.endPlayCheckpoints()
                if let g = self?.game, self?.runningSince != nil {
                    self?.runningSince = nil
                    if g.installer != true, let line = Telemetry.shared.benchmarkLine(game: g.name, settings: EngineLaunch.summary(for: g)) { LogStore.shared.log(line) }
                    if g.installer != true { CompatStore.shared.sessionEnded(g, stats: Telemetry.shared.sessionStats()) }
                    if g.installer != true { AutoFixStore.shared.sessionEnded(g) }
                }
                if self?.dockGame != nil {
                    self?.endDockPolling(); self?.dockGame = nil; self?.dockStatus = nil
                    MadeiraDock.cleanup(); SteamStore.shared.dockEnded()
                }
                winios_window_census_enable(0)   // the late restore of windows first shown minimized (PR 243) ends with the session
                self?.state = .ended
            }
        }
    }

    /// Ask the game to close (Alt+F4). The runtime cannot be restarted reliably in-process, so after a game ends the app should be relaunched.
    func requestClose() {
        winios_post_key(0x12, 1); winios_post_key(0x73, 1); winios_post_key(0x73, 0); winios_post_key(0x12, 0)
    }
}


// MARK: - The launch screen

extension SessionController {
    /// Whether the launch screen should be up: from pressing Play until the game's own window has put a picture on screen (or the launch failed).
    var launchOverlayActive: Bool {
        guard let g = game, g.installer != true, g.inDesktop != true else { return false }
        switch state {
        case .enablingJIT, .starting, .failed: return true
        case .running: return !launchGameUp
        default: return false
        }
    }

    /// What the launch screen shows right now.
    var launchData: LaunchData? {
        guard launchOverlayActive, let g = game else { return nil }
        let steam = launchViaSteam
        let plan: [(LaunchStep, String)] = steam
            ? [(.jit, "Turn on JIT"), (.prepare, "Get Steam ready"), (.steam, "Start Steam"), (.signIn, "Sign in to Steam"), (.load, "Load the game")]
            : [(.jit, "Turn on JIT"), (.load, "Start the game")]
        let current = state == .enablingJIT ? LaunchStep.jit : launchStep
        let steps = plan.map { item in
            LaunchStepData(id: "\(item.0.rawValue)", title: item.1, state: item.0.rawValue < current.rawValue ? .done : (item.0 == current ? .active : .pending))
        }
        let headline: String, detail: String
        switch current {
        case .jit:
            headline = jitWaitMessage != nil ? "Waiting for JIT" : "Turning on JIT"
            detail = jitWaitMessage ?? "JIT lets games run at full speed. Porthole switches it on through a private link on this device; the first time can take a little while."
        case .prepare:
            headline = (dockStatus ?? "Getting Steam ready").replacingOccurrences(of: "\u{2026}", with: "")
            detail = "Before Steam starts, Porthole brings down your Steam Cloud saves and installs any shared files the game needs."
        case .steam:
            headline = "Starting Steam"
            detail = "Valve's own Steam client runs inside Porthole. It checks that you own the game before it opens."
        case .signIn:
            headline = launchHold ? "Steam won't start the game yet" : "Signing in to Steam"
            detail = launchHold ? (dockStatus ?? "Steam needs this game's files to be up to date first.") : "Steam is confirming your licence for this game."
        case .load:
            headline = "Loading the game"
            detail = "The first start of a game can take a few minutes while it builds its caches. The screen stays here until the game's window appears."
        }
        var chips = [LaunchSettingChip(symbol: steam ? "shield.checkered" : "play.fill", text: steam ? "Through Steam" : "Run directly"),
                     LaunchSettingChip(symbol: "display", text: activeSettings.displaySize.text),
                     LaunchSettingChip(symbol: "bolt.fill", text: activeSettings.power.title)]
        if activeSettings.swapMB > 0 { chips.append(LaunchSettingChip(symbol: "internaldrive", text: "Swap \(activeSettings.swapMB / 1024) GB")) }
        if !InstallCheck.extraMemoryAllowed { chips.append(LaunchSettingChip(symbol: "exclamationmark.triangle.fill", text: "No extra memory")) }
        let modifiedCopy = CopyCheck.shared.has(g)
        if modifiedCopy { chips.append(LaunchSettingChip(symbol: "info.circle", text: "No support for this copy")) }
        var failure: String?
        if case .failed(let message) = state { failure = message }
        return LaunchData(gameID: g.id, name: g.name, steps: steps, headline: headline, detail: modifiedCopy ? detail + "\n\n" + CopyMarkers.note : detail, chips: chips, failure: failure, cleanCancel: !wineStarted, began: launchBegan)
    }

    var canPeekAtSteam: Bool { launchViaSteam && wineStarted && state == .running && !launchGameUp }

    /// The Cancel button. Before the game's program starts this really takes the launch back; after that there is nothing clean to undo (the runtime cannot
    /// be restarted in this process), so it stops the game by closing the app, which opens fresh next time.
    func cancelLaunch() {
        LogStore.shared.log("[launch] cancelLaunch() while \(state), wineStarted=\(wineStarted)")
        if case .failed = state { dismiss(); return }
        if wineStarted {
            LogStore.shared.log("[launch] stop requested while the game was starting: closing the app")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { exit(0) }
            return
        }
        launchCancelled = true
        prepareTask?.cancel(); prepareTask = nil
        jitWaitTimer?.invalidate(); jitWaitTimer = nil; jitWaitMessage = nil
        endDockPolling()
        if dockGame != nil { MadeiraDock.cleanup(); SteamStore.shared.dockEnded(); dockGame = nil }
        dockStatus = nil
        LogStore.shared.log("[launch] cancelled before the game started")
        ExternalLibrary.shared.releaseSession(force: true)
        state = .idle; game = nil
    }

    fileprivate func startLaunchWatch(for game: Game, steam: Bool) {
        launchWatch?.invalidate()
        guard game.installer != true, game.inDesktop != true else { launchGameUp = true; return }
        winios_window_census_enable(1)
        launchPresentsAtStart = UInt64(madeira_frame_count()) + UInt64(winios_surface_present_count())
        let folder = steam ? "c:\\program files (x86)\\steam\\steamapps\\" : Self.folderPrefix(ofWindowsPath: game.exe)
        launchWatch = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.checkLaunchWindows(folder: folder, steam: steam) }
        }
    }

    private func checkLaunchWindows(folder: String, steam: Bool) {
        guard !launchGameUp else { stopLaunchWatch(); return }
        if state == .ended || state == .idle { stopLaunchWatch(); return }
        let waited = Date().timeIntervalSince(launchBegan)
        var found = false
        var windows = [winios_census_window](repeating: winios_census_window(), count: Int(WINIOS_CENSUS_MAX))
        let count = Int(winios_window_census(&windows, Int32(windows.count)))
        for var w in windows.prefix(count) {
            let image = withUnsafePointer(to: &w.image) { $0.withMemoryRebound(to: CChar.self, capacity: Int(WINIOS_CENSUS_IMAGE)) { String(cString: $0) } }
            // A Steam game is under steamapps\common wherever its library is: the client's own (c:\program files (x86)\steam), a library on the device, or the one on an external drive
            // (c:\madeiraexternallibrary or e:), whose path never starts with the client's folder.
            let isGameImage = image.hasPrefix(folder) || (steam && image.contains("\\steamapps\\common\\"))
            if isGameImage, w.visible != 0, w.w >= 160, w.h >= 120, w.metal != 0 || w.presents > 0 { found = true; break }
        }
        // Still nothing after a minute: say which windows exist, so a path this check does not know shows in the log.
        if !found, waited > 60, !launchCensusLogged {
            launchCensusLogged = true
            let seen = windows.prefix(count).map { w -> String in
                var w = w
                let image = withUnsafePointer(to: &w.image) { $0.withMemoryRebound(to: CChar.self, capacity: Int(WINIOS_CENSUS_IMAGE)) { String(cString: $0) } }
                return "\(image) \(w.w)x\(w.h) visible=\(w.visible) metal=\(w.metal) presents=\(w.presents)"
            }
            LogStore.shared.log("[launch] after \(Int(waited)) s no game window matched (looking under \(folder)); windows: \(seen.isEmpty ? "none" : seen.joined(separator: " | "))")
        }
        // A game started directly (no Wine desktop) draws straight into our view, and the window census is not fed there. Its pictures are the signal instead:
        // the graphics layer counts every frame it presents, and a window of ours (GDI) counts its own.
        if !found, !launchViaSteam {
            let presents = UInt64(madeira_frame_count()) + UInt64(winios_surface_present_count())
            if presents >= launchPresentsAtStart + 8 { found = true }
        }
        if found || waited > 360 {
            launchGameUp = true
            LogStore.shared.log("[launch] \(found ? "the game's window is up" : "no game window seen; showing the screen anyway") after \(Int(waited)) s")
            stopLaunchWatch(keepRestoring: found)
        }
    }

    /// `keepRestoring`: the census found the game's window, which is often a splash or a launcher's window; the main window can still be shown for the first time
    /// minimized after that, so the census goes on restoring such windows (and counts nothing) until the session ends (census mode 2, PR 243).
    private func stopLaunchWatch(keepRestoring: Bool = false) {
        launchWatch?.invalidate(); launchWatch = nil
        winios_window_census_enable(keepRestoring ? 2 : 0)
    }

    nonisolated static func folderPrefix(ofWindowsPath path: String) -> String {
        var parts = path.lowercased().split(separator: "\\", omittingEmptySubsequences: false).map(String.init)
        if parts.count > 1 { parts.removeLast() }
        return parts.joined(separator: "\\") + "\\"
    }
}
