import SwiftUI
import AppKit

enum Peek: Equatable {
    case charging(percent: Int, charging: Bool)
    case track
    case accessory(Accessory)
    case sensory(Sensory.Kind, level: Float, muted: Bool)
    case output(name: String, symbol: String)
    case focus(name: String, symbol: String, on: Bool)
    /// Another app's task started, finished or needs you.
    case activity(title: String, status: String, state: LiveActivity.State)
    /// A VPN, Personal Hotspot or display connected or disconnected.
    case connection(name: String, symbol: String, on: Bool)
    /// A coin toss; `toss` tells one flip from the next so a repeat spins again.
    case coin(heads: Bool, toss: Int)

    /// Every overlay drops a line down from under the notch. (Apple-style volume/brightness floats
    /// in its own capsule instead.)
    func dropsDown(apple: Bool) -> Bool {
        switch self {
        case .sensory: !apple
        case .coin: false   // the coin lives in the wings, so the notch stays thin
        default: true
        }
    }

    var isSensory: Bool { if case .sensory = self { true } else { false } }
}

/// Pages left to right: Calendar ← Files ← Media → Weather. Swipe left from Media for Weather, right for Files.
enum NotchTab: String, CaseIterable {
    case calendar, tray, call, player, weather, activity, rings

    var symbol: String {
        switch self { case .call: "phone.fill"; case .activity: "bolt.fill"; case .rings: "target"; case .player: "music.note"; case .weather: "cloud.sun.fill"; case .tray: "tray.fill"; case .calendar: "calendar" }
    }
}

@Observable @MainActor
final class NotchUI {
    var expanded = false
    var hidden = false
    var notchSize = CGSize(width: 185, height: 32)
    var hasNotch = true
    var peek: Peek?
    var tab: NotchTab = .player
    var hovering = false
    var locked = false
    /// Settings' glass slider is being dragged: keep the notch open as a live preview.
    var previewingGlass = false
    /// Another app has a live activity up, so the Activity page exists.
    var hasActivities = false
    /// A call is going on, so the Call page exists.
    var hasCall = false
    /// An app is sharing goal rings, so the Rings page exists.
    var hasRings = false
    /// The enlarged album-art view (opened by clicking the artwork).
    var bigArt = false
    var bigArtLyrics = Prefs.d.bool(forKey: Prefs.bigArtLyrics) {
        didSet { Prefs.d.set(bigArtLyrics, forKey: Prefs.bigArtLyrics) }
    }
    /// The tray file being dragged out as a drop of water (its tile steps aside meanwhile).
    var liftedTrayItem: UUID?
    /// Where the notch's window is on screen (to place things drawn outside it).
    var panelFrame: CGRect = .zero
    /// The lock screen's enlarged album-art view.
    var lockBig = false
    /// Goes up each time the lock screen is shown, so its media can play its entrance.
    var lockShown = 0
    /// The lock screen's cover is flying between the small card and the big view: both real covers
    /// hide until it lands.
    var lockArtFlying = false
    /// Where the small card's cover is (lock window coordinates), for the cover to fly to and from.
    var lockThumb: CGRect = .zero
    /// Files are being dragged over the open notch.
    var dropTargeted = false
    /// Live horizontal offset while a swipe is in progress.
    var dragOffset: CGFloat = 0

    static let pagerWidth: CGFloat = 348
    /// Width of the lyrics column in the big-art view (fixed, so lines never re-wrap mid-animation).
    static let lyricsWidth: CGFloat = 306
    static let dropHeight: CGFloat = 26  // the line an overlay adds under the notch
    /// Tasks from other apps (Claude sessions and so on) currently listed.
    var taskCount = 0
    @ObservationIgnored var trayIsEmpty: () -> Bool = { true }
    static let maxTaskRows = 6
    static let taskRowHeight: CGFloat = 31

    /// Rows of tasks that fit on the page as it is; any more make the open notch taller.
    var freeTaskRows: Int {
        if !Prefs.d.bool(forKey: Prefs.trayEnabled) { return 3 }
        return trayIsEmpty() ? 2 : 1
    }
    private var extraTaskHeight: CGFloat {
        guard tab == .tray || tab == .activity else { return 0 }
        return CGFloat(max(0, min(taskCount, Self.maxTaskRows) - freeTaskRows)) * Self.taskRowHeight
    }

    var appleStyleSensory: Bool { Prefs.d.string(forKey: Prefs.sensoryStyle) == "apple" }

    /// The pages currently switched on, in left-to-right order.
    var pages: [NotchTab] {
        NotchTab.allCases.filter {
            ($0 != .weather || Prefs.d.bool(forKey: Prefs.weatherEnabled))
                && ($0 != .tray || Prefs.d.bool(forKey: Prefs.trayEnabled))
                && ($0 != .calendar || Prefs.d.bool(forKey: Prefs.calendarEnabled))
                // Tasks from other apps share the Files page; they only get a page of their own without it.
                && ($0 != .activity || (hasActivities && !Prefs.d.bool(forKey: Prefs.trayEnabled)))
                && ($0 != .call || hasCall)
                && ($0 != .rings || (hasRings && Prefs.d.bool(forKey: Prefs.ringsPage)))
        }
    }

    /// Size of the expanded panel, not counting the flared top corners.
    var expandedSize: CGSize {
        if bigArt { return CGSize(width: bigArtLyrics ? 620 : 420, height: notchSize.height + 270) }
        return CGSize(width: Self.pagerWidth, height: notchSize.height + 118 + extraTaskHeight)
    }
    /// The largest the open notch ever gets (sizes the window once, so it never has to resize).
    var maxExpandedSize: CGSize { CGSize(width: 620, height: notchSize.height + 270) }
    /// Width of each "wing" beside the notch when something is shown collapsed.
    var wingWidth: CGFloat { notchSize.height - 5 }  // art + ~2.5 pt each side: hugs the notch
}

@Observable @MainActor
final class AppModel {
    let ui = NotchUI()
    let player = NowPlaying()
    let weather = Weather()
    let battery = Battery()
    let connections = Connections()
    let mic = MicMute()
    let waveform = Waveform()
    let tray = FileTray()
    let accessories = Accessories()
    let lyrics = Lyrics()
    let agenda = Agenda()
    let sensory = Sensory()
    let focus = FocusWatcher()
    let output = OutputWatcher()
    let activities = Activities()
    @ObservationIgnored private(set) lazy var liquid = LiquidTray(model: self)
    let dragGhost = DragGhost()
    let trayPops = TrayPops()

    /// Takes files out of the tray: each pops in a bubble of glass (one after another, for several).
    func popOutOfTray(_ items: [TrayItem]) {
        for (i, item) in items.prefix(12).enumerated() { trayPops.pop(item, delay: Double(i) * 0.045) }
        if Prefs.d.bool(forKey: Prefs.haptics) {
            NSHapticFeedbackManager.defaultPerformer.perform(.generic, performanceTime: .now)
        }
        withAnimation(.spring(duration: 0.4, bounce: 0.2)) {
            for item in items { tray.remove(item) }
        }
    }
    @ObservationIgnored private(set) lazy var api = PergolaAPI(activities: activities)
    @ObservationIgnored private lazy var live = LiveWatcher(activities: activities)

    private var reconcileTimer: Timer?
    private var peekTask: Task<Void, Never>?
    private var coinTosses = 0

    func start() {
        player.onTrackChange = { [weak self] in
            self?.reconcileLyrics() // start the next song's lyrics lookup right away
            guard Prefs.d.bool(forKey: Prefs.trackOverlay) else { return }
            self?.showPeek(.track)
        }
        battery.onPlugChange = { [weak self] _ in
            guard let self, Prefs.d.bool(forKey: Prefs.chargingOverlay), self.allowedDuringFocus(Prefs.focusShowsBattery) else { return }
            self.showPeek(.charging(percent: self.battery.percent, charging: self.battery.charging))
        }
        connections.onChange = { [weak self] name, symbol, on in
            guard let self else { return }
            let allowed = Prefs.d.bool(forKey: Prefs.connectionOverlay) && self.allowedDuringFocus(Prefs.focusShowsAccessories)
            Log.connections.notice("connection \(name, privacy: .public) on=\(on) shown=\(allowed && !self.ui.expanded) focus=\(self.focus.active != nil) open=\(self.ui.expanded)")
            guard allowed else { return }
            self.showPeek(.connection(name: name, symbol: symbol, on: on))
        }
        connections.start()
        accessories.onConnect = { [weak self] acc in
            guard let self, Prefs.d.bool(forKey: Prefs.accessoryOverlay), self.allowedDuringFocus(Prefs.focusShowsAccessories) else { return }
            self.showPeek(.accessory(acc))
        }
        sensory.onChange = { [weak self] kind, level, muted in
            guard let self, self.allowedDuringFocus(Prefs.focusShowsSensory) else { return }
            self.showPeek(.sensory(kind, level: level, muted: muted), seconds: Prefs.d.double(forKey: Prefs.sensorySeconds))
        }
        output.onChange = { [weak self] device in
            guard let self, Prefs.d.bool(forKey: Prefs.outputOverlay), self.allowedDuringFocus(Prefs.focusShowsAccessories) else { return }
            self.showPeek(.output(name: device.name, symbol: device.symbol))
        }
        focus.onChange = { [weak self] mode, previous in
            guard let self, Prefs.d.bool(forKey: Prefs.focusOverlay), let shown = mode ?? previous else { return }
            self.showPeek(.focus(name: shown.name, symbol: shown.symbol, on: mode != nil))
        }
        activities.onAnnounce = { [weak self] a in
            guard let self, Prefs.d.bool(forKey: Prefs.activityOverlay) else { return }
            let status: String = switch a.state {
            case .done: "Done"
            case .failed: "Failed"
            case .waiting: a.detail.isEmpty ? "Needs you" : a.detail
            case .running: a.detail.isEmpty ? "Started" : a.detail
            }
            self.showPeek(.activity(title: a.title, status: status, state: a.state))
        }
        activities.onCountChange = { [weak self] count in
            guard let self else { return }
            // Goal rings live on their own page; everything else shares the Activity page.
            let rings = self.activities.items.contains(where: \.ambient)
            let taskCount = self.activities.items.count { !$0.ambient }
            let tasks = taskCount > 0
            if taskCount != self.ui.taskCount { withAnimation(Motion.content) { self.ui.taskCount = taskCount } }
            guard rings != self.ui.hasRings || tasks != self.ui.hasActivities else { return }
            withAnimation(Motion.content) {
                self.ui.hasActivities = tasks
                self.ui.hasRings = rings
                if !tasks, self.ui.tab == .activity { self.ui.tab = .player }
                if !rings, self.ui.tab == .rings { self.ui.tab = .player }
            }
        }
        // After the notch has had its first layout: changing its content while the window is still being
        // set up makes AppKit throw.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.activities.restore() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in self?.liquid.startDemoIfAsked() }
        // PERGOLA_POP_DEMO=1: the first file in the tray pops every two seconds (without being removed).
        if ProcessInfo.processInfo.environment["PERGOLA_POP_DEMO"] != nil {
            Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let first = self.tray.items.first { self.trayPops.pop(first); return }
                    // An empty tray: a stand-in file in the middle of the drop zone.
                    let w = self.ui.panelFrame.width, h = self.ui.expandedSize.height
                    self.trayPops.pop(icon: NSWorkspace.shared.icon(forFile: "/System/Applications/Notes.app"),
                                      rect: CGRect(x: w / 2 - 20, y: h - 70, width: 40, height: 40))
                }
            }
        }
        ui.trayIsEmpty = { [weak self] in self?.tray.items.isEmpty ?? true }
        api.setEnabled(Prefs.d.bool(forKey: Prefs.activitiesEnabled))
        sensory.start()
        focus.start()
        output.start()
        if Prefs.d.bool(forKey: Prefs.calendarEnabled) { agenda.start() }

        // Debug: PERGOLA_PEEK=volume|brightness|focus|output|airpods|charging|usb|claude|claude-long shows that overlay for 60 s.
        if let which = ProcessInfo.processInfo.environment["PERGOLA_PEEK"] {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                if which == "coin" { self?.flipCoin(); return }
                let peek: Peek = switch which {
                case "brightness": .sensory(.brightness, level: 0.62, muted: false)
                case "focus": .focus(name: "Do Not Disturb", symbol: "moon.fill", on: true)
                case "output": .output(name: "AirPods Pro", symbol: "airpodspro")
                case "airpods": .accessory(Accessory(id: "x", name: "Alex’s AirPods Pro", symbol: "airpodspro", left: 82, right: 79, caseLevel: 55))
                case "charging": .charging(percent: 66, charging: true)
                case "vpn": .connection(name: "VPN", symbol: "lock.shield.fill", on: true)
                case "hotspot": .connection(name: "Personal Hotspot", symbol: "personalhotspot", on: true)
                case "usb": .connection(name: "Samsung T7 Shield", symbol: "externaldrive.fill", on: true)
                case "usb-off": .connection(name: "iPhone", symbol: "iphone", on: false)
                case "claude": .activity(title: "Claude · Pergola", status: "Needs you", state: .waiting)
                case "claude-long": .activity(title: "Claude · Pergola is checking the lock screen art and the overlay line", status: "Running", state: .running)
                default: .sensory(.volume, level: 0.44, muted: false)
                }
                self?.showPeek(peek, seconds: 60)
            }
        }
        player.start()
        accessories.start()
        weather.start()
        battery.start()

        // The waveform controller decides for itself whether anything should change;
        // calling it often is cheap and never restarts a capture that is already right.
        reconcileTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconcileWaveform()
                self?.reconcileLyrics()
                self?.player.checkForRestart()
                self?.activities.prune()
                self?.live.tick()
                self?.reconcileCall()
            }
        }
    }

    /// Whether the collapsed notch should show the music wings.
    var showsMusicWings: Bool {
        Prefs.d.bool(forKey: Prefs.mediaPlayer) && player.hasTrack
            && (player.isPlaying || !Prefs.d.bool(forKey: Prefs.collapseOnPause))
    }

    /// What else is going on while a call or timer holds the closed notch. The call keeps its time
    /// on the right; this gets the left side, so music or another task isn't hidden behind it.
    enum ClockCompanion { case music, activity(LiveActivity) }
    var clockCompanion: ClockCompanion? {
        guard let clock = activities.current, clock.hasClock else { return nil }
        if showsMusicWings { return .music }
        return activities.items
            .filter { $0.id != clock.id && !$0.ambient }
            .max { $0.updated < $1.updated }
            .map { .activity($0) }
    }

    /// Whether the closed notch has wings at all (music, or another app's activity).
    var showsWings: Bool { showsMusicWings || activities.current != nil || coin != nil }
    /// A coin toss in flight or just landed: it borrows both wings for a few seconds.
    var coin: (heads: Bool, toss: Int)? {
        if case .coin(let heads, let toss) = ui.peek { (heads, toss) } else { nil }
    }

    /// Width of each wing beside the closed notch: wider while one holds a running clock, as wide as
    /// the album art when music shows, and otherwise only just wider than a task's icon and ring,
    /// so the closed notch hugs the real one.
    var closedWingWidth: CGFloat {
        if coin != nil || activities.current?.hasClock == true { return 46 }
        if showsMusicWings { return ui.wingWidth }
        return 26
    }

    private func reconcileWaveform() {
        waveform.update(
            enabled: Prefs.d.bool(forKey: Prefs.liveWaveform),
            playing: player.isPlaying,
            visible: !ui.hidden,
            pid: player.pid
        )
    }

    /// While a Focus is on, overlays switched off under Settings › Focus stay hidden.
    private func allowedDuringFocus(_ key: String) -> Bool {
        focus.active == nil || Prefs.d.bool(forKey: key)
    }

    private func reconcileLyrics() {
        guard player.hasTrack else { return }
        lyrics.load(title: player.title, artist: player.artist, album: player.album, duration: player.duration)
    }

    /// A call starting brings its page to the front (so opening the notch shows the call, like the
    /// Dynamic Island); a call ending takes the page away and never leaves the microphone muted.
    private func reconcileCall() {
        let onCall = activities.items.contains { $0.id == LiveWatcher.callID }
        guard onCall != ui.hasCall else { return }
        withAnimation(Motion.content) {
            ui.hasCall = onCall
            if onCall, !ui.expanded { ui.tab = .call }
            if !onCall, ui.tab == .call { ui.tab = .player }
        }
        if onCall { mic.refresh() } else { mic.unmuteIfNeeded() }
    }

    /// Tosses a coin under the closed notch: it spins, lands, and says which side came up.
    func flipCoin() {
        coinTosses += 1
        showPeek(.coin(heads: Bool.random(), toss: coinTosses), seconds: 3.4)
    }

    func showPeek(_ peek: Peek, seconds customSeconds: Double? = nil) {
        // Overlays belong to the closed notch; a coin toss also has a place in the open one.
        if ui.expanded { guard case .coin = peek else { return } }
        peekTask?.cancel()
        // Repeated volume presses update the level in place instead of re-animating the whole overlay.
        if ui.peek?.isSensory == true, peek.isSensory {
            withAnimation(.spring(duration: 0.25, bounce: 0)) { ui.peek = peek }
        } else {
            withAnimation(Motion.peek) { ui.peek = peek }
        }
        let seconds = max(1, customSeconds ?? Prefs.d.double(forKey: Prefs.overlaySeconds))
        peekTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard !Task.isCancelled else { return }
            withAnimation(Motion.peek) { self?.ui.peek = nil }
        }
    }
}
