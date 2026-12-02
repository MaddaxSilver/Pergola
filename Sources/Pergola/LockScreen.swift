import SwiftUI
import AppKit
import CoreImage
import IOKit.pwr_mgt

// MARK: - SkyLight (private): put a window on the lock screen

/// macOS draws the lock screen in its own "space". Apps can create a space at the lock screen's
/// level through the private SkyLight framework and move a window into it. Loaded at runtime so a
/// future macOS that removes these symbols just means no lock screen, never a crash.
enum SkyLight {
    private typealias MainConnection = @convention(c) () -> Int32
    private typealias SpaceCreate = @convention(c) (Int32, Int32, CFDictionary?) -> UInt64
    private typealias SpaceSetLevel = @convention(c) (Int32, UInt64, Int32) -> Int32
    private typealias ShowSpaces = @convention(c) (Int32, CFArray) -> Int32
    private typealias AddWindows = @convention(c) (Int32, UInt64, CFArray, Int32) -> Int32

    private static let lib = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    private static func fn<T>(_ name: String, _: T.Type) -> T? {
        guard let lib, let sym = dlsym(lib, name) else { return nil }
        return unsafeBitCast(sym, to: T.self)
    }

    /// Absolute space levels: normal desktops are 0, the lock screen is 300, 400 is above it.
    static let lockScreenLevel: Int32 = 400
    /// Just above the desktops: windows here don't slide when you swipe between desktops,
    /// but the lock screen still covers them.
    static let aboveDesktopsLevel: Int32 = 1
    private static var spaces: [Int32: UInt64] = [:]

    static var available: Bool {
        fn("SLSMainConnectionID", MainConnection.self) != nil && fn("SLSSpaceCreate", SpaceCreate.self) != nil
    }

    /// Moves `window` into a space that shows above the lock screen. Safe to call once per window.
    @discardableResult
    static func moveToLockScreen(_ window: NSWindow) -> Bool { move(window, toLevel: lockScreenLevel) }

    /// Moves `window` into a private space at `level`. One space is created per level and reused.
    @discardableResult
    static func move(_ window: NSWindow, toLevel level: Int32) -> Bool {
        guard let main = fn("SLSMainConnectionID", MainConnection.self),
              let create = fn("SLSSpaceCreate", SpaceCreate.self),
              let setLevel = fn("SLSSpaceSetAbsoluteLevel", SpaceSetLevel.self),
              let show = fn("SLSShowSpaces", ShowSpaces.self),
              let add = fn("SLSSpaceAddWindowsAndRemoveFromSpaces", AddWindows.self) else { return false }
        let cid = main()
        let space: UInt64
        if let existing = spaces[level] {
            space = existing
        } else {
            space = create(cid, 1, nil) // flag must be 1, or Finder draws desktop icons into it
            _ = setLevel(cid, space, level)
            _ = show(cid, [NSNumber(value: space)] as CFArray)
            spaces[level] = space
        }
        _ = add(cid, space, [NSNumber(value: window.windowNumber)] as CFArray, 7)
        return true
    }

    private typealias RemoveWindows = @convention(c) (Int32, CFArray, CFArray) -> Int32

    /// Takes `window` back out of the private space at `level`, so it's an ordinary window again
    /// (drawn under things like the system's drag picture). Reverse of `move`.
    static func remove(_ window: NSWindow, fromLevel level: Int32) {
        guard let space = spaces[level], let main = fn("SLSMainConnectionID", MainConnection.self),
              let remove = fn("SLSRemoveWindowsFromSpaces", RemoveWindows.self) else { return }
        _ = remove(main(), [NSNumber(value: window.windowNumber)] as CFArray, [NSNumber(value: space)] as CFArray)
    }
}

/// The lock screen's SwiftUI host. Its window is never the focused one (on the lock screen the
/// password field keeps focus), and AppKit then treated a click as only bringing the window forward
/// rather than pressing what's under it, so the album art often ignored taps.
final class LockHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

// MARK: - Controller

/// Shows Pergola's lock-screen widgets while the Mac is locked, plays the lock/unlock sounds,
/// and optionally keeps the display awake while music plays.
@MainActor
final class LockScreenController {
    private let model: AppModel
    private var window: NSWindow?
    private var delegated = false
    private var awakeAssertion: IOPMAssertionID = 0
    private var activityAssertion: IOPMAssertionID = 0
    /// When the current keep-awake period ends (set when music starts playing while locked).
    private var awakeUntil: Date?
    private var lastActivity = Date.distantPast
    private var wasPlaying = false
    /// The display was switched off on purpose (lid, power key, hot corner): don't fight that.
    private var displaysAsleep = false
    private(set) var locked = false

    init(model: AppModel) { self.model = model }

    func start() {
        // Have the wallpaper ready before the first lock, so the card's glass is there from the first frame.
        if let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main {
            WallpaperBackdrop.shared.refresh(for: screen)
        }
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didLock() }
        }
        dnc.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.didUnlock() }
        }
        // Keep-awake follows playback while locked.
        Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.updateKeepAwake(); self?.prepareArt() }
        }
        let wnc = NSWorkspace.shared.notificationCenter
        wnc.addObserver(forName: NSWorkspace.screensDidSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.displaysAsleep = true; self?.releaseKeepAwake() }
        }
        wnc.addObserver(forName: NSWorkspace.screensDidWakeNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.displaysAsleep = false; self?.updateKeepAwake() }
        }
        // Debug: PERGOLA_LOCK_DEMO=lyrics|close cycles the lyrics or the big view every 3 s in the preview.
        if let demo = ProcessInfo.processInfo.environment["PERGOLA_LOCK_DEMO"] {
            Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    if demo == "lyrics" { Prefs.d.set(!Prefs.d.bool(forKey: Prefs.lockLyrics), forKey: Prefs.lockLyrics) }
                    else { self?.model.ui.lockBig.toggle() }
                }
            }
        }
        // Debug: PERGOLA_LOCK_PREVIEW=1 shows the lock-screen layout over the desktop.
        if ProcessInfo.processInfo.environment["PERGOLA_LOCK_PREVIEW"] != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                self.model.ui.lockBig = ProcessInfo.processInfo.environment["PERGOLA_LOCK_PREVIEW"] != "card"
                self.present(preview: true)
                // Debug: PERGOLA_LOCK_STRESS=<cycles> times every frame of the lock screen's animations.
                if let raw = ProcessInfo.processInfo.environment["PERGOLA_LOCK_STRESS"], let view = self.window?.contentView {
                    FrameMeter.runLock(cycles: max(1, Int(raw) ?? 4), model: self.model, view: view)
                }
            }
        }
    }

    private func didLock() {
        locked = true
        model.ui.locked = true
        if Prefs.d.bool(forKey: Prefs.lockSound) { LockSounds.play(lock: true) }
        guard Prefs.d.bool(forKey: Prefs.lockScreen) else { return }
        model.ui.lockBig = Prefs.d.bool(forKey: Prefs.lockFullArt) // "Full Art" opens straight into the big view
        present(preview: false)
        // Anything slower waits until the lock screen is already up.
        DispatchQueue.main.async { [weak self] in
            self?.model.accessories.refreshBatteries()
            self?.updateKeepAwake()
        }
    }

    private var preparedArt: ObjectIdentifier?

    /// Makes the lock screen's versions of the current cover (the full-screen backdrop and the sharp
    /// big and small covers) while the Mac is in use, so nothing has to be drawn at the moment of locking.
    private func prepareArt() {
        guard Prefs.d.bool(forKey: Prefs.lockScreen), let art = model.player.artwork,
              preparedArt != ObjectIdentifier(art),
              let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main else { return }
        preparedArt = ObjectIdentifier(art)
        _ = LockBackdropCache.backdrop(for: art)
        let side = min(560, max(380, (screen.frame.width * 0.275).rounded()))
        _ = ArtResampler.image(art, pixels: side * screen.backingScaleFactor)
        _ = ArtResampler.image(art, pixels: 64 * screen.backingScaleFactor)
    }

    private func didUnlock() {
        locked = false
        model.ui.locked = false
        if Prefs.d.bool(forKey: Prefs.unlockSound) { LockSounds.play(lock: false) }
        releaseKeepAwake()
        awakeUntil = nil
        wasPlaying = false
        guard let window else { return }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.25
            window.animator().alphaValue = 0
        } completionHandler: {
            // Keep the window (and its space) alive; just hide it. Re-delegating is what crashes SkyLight.
            MainActor.assumeIsolated { window.orderOut(nil) }
        }
    }

    private func present(preview: Bool) {
        guard let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main else { return }
        WallpaperBackdrop.shared.refresh(for: screen)
        let w = window ?? makeWindow()
        // The preview sits just above ordinary windows, where screenshots can see it (the real one
        // is at the shielding level, which they can't).
        w.level = preview ? .statusBar : NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        w.setFrame(screen.frame, display: true)
        if !preview, !delegated {
            delegated = SkyLight.moveToLockScreen(w)
        }
        // Shown at once (no fade); the media springs in by itself, like a file landing in the tray.
        w.alphaValue = 1
        model.ui.lockShown += 1
        w.orderFrontRegardless()
    }

    private func makeWindow() -> NSWindow {
        let w = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        w.canBecomeVisibleWithoutLogin = true
        w.isReleasedWhenClosed = false
        w.ignoresMouseEvents = false
        // The window is always the whole screen. SwiftUI mustn't size it to its content: it shrank it
        // to nothing, leaving nothing on the lock screen to tap.
        let host = LockHostingView(rootView: LockScreenView().environment(model))
        host.sizingOptions = []
        w.contentView = host
        window = w
        return w
    }

    // MARK: Keep display awake

    /// While locked and playing, keeps the lock screen lit for the chosen number of minutes.
    ///
    /// macOS turns the display off about a minute after locking, on its own timer that ignores
    /// "prevent display sleep" requests. So besides holding that assertion, Pergola reports user
    /// activity every 20 s, which is what resets the lock screen's timer. A new period starts each time
    /// music starts playing; when it runs out the display is allowed to sleep normally.
    func updateKeepAwake() {
        let playing = model.player.isPlaying
        defer { wasPlaying = playing }
        guard locked, Prefs.d.bool(forKey: Prefs.lockKeepAwake), playing, !displaysAsleep else {
            releaseKeepAwake()
            if !playing { awakeUntil = nil }
            return
        }
        if awakeUntil == nil || (playing && !wasPlaying) {
            awakeUntil = Date().addingTimeInterval(max(1, Prefs.d.double(forKey: Prefs.lockKeepAwakeMinutes)) * 60)
        }
        guard let until = awakeUntil, Date() < until else { releaseKeepAwake(); return }

        if awakeAssertion == 0 {
            IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleDisplaySleep as CFString,
                                        IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                        "Pergola lock screen is showing music" as CFString, &awakeAssertion)
        }
        if Date().timeIntervalSince(lastActivity) >= 20 {
            lastActivity = Date()
            IOPMAssertionDeclareUserActivity("Pergola lock screen is showing music" as CFString,
                                             kIOPMUserActiveLocal, &activityAssertion)
        }
    }

    private func releaseKeepAwake() {
        if awakeAssertion != 0 { IOPMAssertionRelease(awakeAssertion); awakeAssertion = 0 }
        if activityAssertion != 0 { IOPMAssertionRelease(activityAssertion); activityAssertion = 0 }
        lastActivity = .distantPast
    }
}

enum LockSounds {
    @MainActor static func play(lock: Bool) {
        // Short, soft system sounds that read as "click shut" and "open".
        guard let sound = NSSound(named: lock ? "Pop" : "Tink")?.copy() as? NSSound else { return }
        sound.volume = Float(Prefs.d.double(forKey: Prefs.lockSoundVolume))
        sound.play()
    }
}

// MARK: - Views

/// Full-screen, transparent layout that sits on top of the macOS lock screen. macOS still draws the
/// clock and the password field; Pergola adds widgets under the clock and the player above the login.
struct LockScreenView: View {
    @Environment(AppModel.self) private var model
    @AppStorage(Prefs.lockLyrics) private var showLyrics = true
    /// Shared by both layouts: the cover and the glass player travel between them instead of
    /// fading, so closing the big view drops the player back into its place above the login.
    @Namespace private var lockNS
    /// The art backdrop of a big view that just closed, popping (see `BubblePop`), and where its
    /// cover was (the bubble forms around it).
    @State private var popping: (image: NSImage?, start: Date, coverShift: CGFloat)?
    /// Debug: PERGOLA_LOCK_SLOW=<factor> plays the pop in slow motion.
    private static let slow = Double(ProcessInfo.processInfo.environment["PERGOLA_LOCK_SLOW"] ?? "") ?? 1
    private static var popLength: Double { BubblePop.length * slow }
    /// The media's entrance each time the lock screen is shown.
    @State private var entered = true
    /// The cover flying between the small card and the big view (see `CoverFlight`).
    @State private var flight: CoverFlight?
    @State private var screenSize: CGSize = .zero

    var body: some View {
        let big = model.ui.lockBig && model.player.hasTrack
        ZStack {
            if let p = popping {
                // Driven frame by frame for its half second, so it always plays out in full. It
                // never takes clicks.
                TimelineView(.animation) { ctx in
                    let t = min(1, ctx.date.timeIntervalSince(p.start) / Self.popLength)
                    LockArtBackdrop(image: p.image)
                        .modifier(BubblePop(t: t))
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }
            // The bubble's glass: always here, parked until a pop plays (see `BubbleGlass`).
            BubbleGlass(start: popping?.start, slow: Self.slow)
                .ignoresSafeArea()
            // Each layout lives in its own container that stops taking clicks the moment it's on its
            // way out: a closing big view keeps fading for a while, and its invisible cover sat right
            // over the small card's, swallowing the tap that should reopen it.
            ZStack {
                if big {
                    // Closing the big view pops the art behind it like a bubble: the popping copy above
                    // takes its place in the same frame.
                    LockArtBackdrop(image: model.player.artwork)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                        .transition(.asymmetric(insertion: .opacity.animation(.easeOut(duration: 0.3)), removal: .identity))
                    LockBigArtView(ns: lockNS)
                        .scaleEffect(entered ? 1 : 0.9)
                        .opacity(entered ? 1 : 0)
                        .transition(.opacity)
                }
            }
            .allowsHitTesting(big)
            ZStack {
                if !big {
                    standard
                        .transition(.opacity)
                }
            }
            .allowsHitTesting(!big)
        }
        .overlay {
            if let f = flight {
                // Driven frame by frame, so it always flies the whole way.
                TimelineView(.animation) { ctx in
                    // Going back to the card, it heads for wherever the card's thumbnail is right now,
                    // since the card is still dropping into place too.
                    f.cover(at: ctx.date, liveTo: f.toBig || model.ui.lockThumb.width <= 0 ? nil : model.ui.lockThumb)
                }
                .allowsHitTesting(false)
            }
        }
        .onGeometryChange(for: CGSize.self) { $0.size } action: { screenSize = $0 }
        .environment(\.colorScheme, .dark)
        .animation(LockMotion.layouts, value: model.ui.lockBig)
        .onChange(of: big) { was, now in
            fly(toBig: now)
            guard was, !now else { return }
            let start = Date()
            let lyrics = LockBigArtView.lyricsShown(model, lyricsOn: showLyrics)
            popping = (model.player.artwork, start, lyrics ? -(80 + 640) / 2 : 0)
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.popLength + 0.05) {
                if popping?.start == start { popping = nil }
            }
        }
        .onChange(of: model.ui.lockShown) {
            // Like a file landing in the tray: small and clear, then springing to full size.
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { entered = false }
            DispatchQueue.main.async {
                withAnimation(.spring(duration: 0.42, bounce: 0.28)) { entered = true }
            }
        }
    }

    /// Sends the cover from the small card to the big view or back. Both real covers hide meanwhile.
    private func fly(toBig: Bool) {
        let size = screenSize
        guard size.width > 0 else { return }
        let side = min(560, max(380, (size.width * 0.275).rounded()))
        let art = LockArt.frame(for: model.player.artwork, size: side, wholeCover: true)
        let shift: CGFloat = LockBigArtView.lyricsShown(model, lyricsOn: showLyrics) ? -(80 + 640) / 2 : 0
        // The big cover sits a little smaller while paused (it eases back when music plays), so the
        // flight starts and ends at its real size, not the full one; otherwise they didn't line up.
        let playing: CGFloat = model.player.isPlaying ? 1 : 0.94
        let bigFrame = CGRect(x: size.width / 2 + shift - art.width * playing / 2, y: size.height * 0.47 - art.height * playing / 2,
                              width: art.width * playing, height: art.height * playing)
        // Where the card's cover is (or, before the card has ever been shown, where it will be).
        let thumb = model.ui.lockThumb.width > 0 ? model.ui.lockThumb
            : CGRect(x: size.width / 2 - 160, y: size.height * 0.7 - 70, width: 64, height: 64)
        let sharp = model.player.artwork.map { ArtResampler.image($0, pixels: max(art.width, art.height) * 2) }
        let f = CoverFlight(image: sharp, from: toBig ? thumb : bigFrame, to: toBig ? bigFrame : thumb, toBig: toBig,
                            fromRadius: toBig ? 13 : 12, toRadius: toBig ? 12 : 13, start: Date(),
                            length: CoverFlight.length * Self.slow,
                            glow: model.player.artwork == nil ? .black : model.player.accent, bigScale: playing)
        flight = f
        model.ui.lockArtFlying = true
        // Once it has landed exactly on the real cover, and looks exactly like it, the two swap in a
        // single frame: the real one appears as the flying one goes, so nothing can flicker.
        DispatchQueue.main.asyncAfter(deadline: .now() + f.length * CoverFlight.handOff) {
            guard flight?.start == f.start else { return }
            var swap = Transaction()
            swap.disablesAnimations = true
            withTransaction(swap) {
                flight = nil
                model.ui.lockArtFlying = false
            }
        }
    }

    /// Just the player card, in the lower part of the screen above the login.
    private var standard: some View {
        GeometryReader { geo in
            if model.player.hasTrack {
                LockPlayerCard(ns: lockNS)
                    .scaleEffect(entered ? 1 : 0.6)
                    .opacity(entered ? 1 : 0)
                    .position(x: geo.size.width / 2, y: geo.size.height * 0.7)
                    .transition(AnyTransition(.blurReplace).combined(with: .scale(scale: 0.95)))
            }
        }
        .animation(.spring(duration: 0.5, bounce: 0.15), value: model.player.hasTrack)
    }
}

struct LockGlass: ViewModifier {
    var radius: CGFloat
    /// Build the glass from the wallpaper picture (for the full-screen lock window, where real Liquid
    /// Glass can't see the wallpaper). Off for small previews elsewhere, which use real glass.
    var fromWallpaper = false
    @AppStorage(Prefs.lockGlassStyle) private var style = "clear"
    @AppStorage(Prefs.lockGlassCard) private var glassCard = true

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: radius, style: .continuous)
        let frosted = style == "frosted"
        let wallpaper = fromWallpaper && WallpaperBackdrop.shared.sharp != nil
        if glassCard {
            content
                .background {
                    if wallpaper {
                        ZStack {
                            WallpaperGlassFill(frosted: frosted)
                            // Shade so the text stays readable; frosted glass also lifts a little.
                            Color.black.opacity(frosted ? 0.22 : 0.3)
                            if frosted { Color.white.opacity(0.05) }
                        }
                        .clipShape(shape)
                    } else {
                        // Clear glass needs a whisper of shade behind the text to stay readable.
                        shape.fill(.black.opacity(frosted ? 0.04 : 0.12))
                    }
                }
                .modifier(RealGlass(enabled: !wallpaper, frosted: frosted, shape: shape))
                // Light catching the rim and the top edge, as on Apple's own glass.
                .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.5), .white.opacity(0.08), .white.opacity(0.22)],
                                                           startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
                .overlay(shape.fill(LinearGradient(colors: [.white.opacity(0.1), .clear], startPoint: .top, endPoint: .center))
                    .allowsHitTesting(false))
                // The drop shadow comes from a separate outline, cut out of the middle. A shadow on the
                // glass itself renders it off-screen, where it can't see the wallpaper and turns flat grey.
                .background {
                    shape.fill(.black)
                        .shadow(color: .black.opacity(0.28), radius: 30, y: 12)
                        .mask {
                            Rectangle().padding(-80)
                                .overlay { shape.blendMode(.destinationOut) }
                                .compositingGroup()
                        }
                        .allowsHitTesting(false)
                }
        } else {
            content.background(RoundedRectangle(cornerRadius: radius, style: .continuous).fill(.black.opacity(0.45)))
        }
    }
}

private struct RealGlass<S: Shape>: ViewModifier {
    var enabled: Bool
    var frosted: Bool
    var shape: S
    func body(content: Content) -> some View {
        if enabled { content.glassEffect(frosted ? .regular : .clear, in: shape) } else { content }
    }
}

struct LockPlayerCard: View {
    @Environment(AppModel.self) private var model
    /// When set, the cover and the card move to and from the big view's cover and player.
    var ns: Namespace.ID? = nil
    @AppStorage(Prefs.lockGlassArt) private var glassArt = true
    @AppStorage(Prefs.colorMatch) private var colorMatch = true

    private var player: NowPlaying { model.player }

    var body: some View {
        let tint = colorMatch ? player.accent : .white
        VStack(spacing: 16) {
            HStack(spacing: 14) {
                Button { model.ui.lockBig = true } label: {
                    LockArt(size: 64, radius: 13, glass: glassArt)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { model.ui.lockThumb = $0 }
                }
                .buttonStyle(PressStyle())
                .help("Show big album art")
                VStack(alignment: .leading, spacing: 2) {
                    MarqueeText(text: player.title, alignment: .leading)
                        .font(.system(size: 17, weight: .semibold))
                        .frame(height: 22)
                    Text(player.artist)
                        .font(.system(size: 14))
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)
                }
                PlayingIndicator(barCount: 6).frame(width: 26, height: 14)
            }
            ProgressBar(player: player, tint: tint)
            HStack(spacing: 44) {
                ControlButton(symbol: "backward.fill", size: 20) { player.previous() }
                ControlButton(symbol: player.isPlaying ? "pause.fill" : "play.fill", size: 30) { player.playPause() }
                ControlButton(symbol: "forward.fill", size: 20) { player.next() }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 20)
        .padding(.vertical, 18)
        .frame(width: 360)
        .modifier(LockGlass(radius: 32, fromWallpaper: true))
        .lockMatched("player", ns)
    }
}

/// Album art with an optional glassy rim and highlight.
struct LockArt: View {
    @Environment(AppModel.self) private var model
    var size: CGFloat
    var radius: CGFloat
    var glass: Bool
    /// Show the whole cover in its own shape (wider or taller covers aren't cropped to a square);
    /// `size` is then its longer side.
    var wholeCover = false
    /// A soft drop shadow under the card, as on a cover lying on the art (the enlarged view).
    var shadow = false

    /// The art's frame: square, or the cover's own proportions when it's shown whole.
    static func frame(for image: NSImage?, size: CGFloat, wholeCover: Bool) -> CGSize {
        guard wholeCover, let image, image.size.width > 0, image.size.height > 0 else { return CGSize(width: size, height: size) }
        // Within reason: a strip or a sliver would look broken, so very odd shapes are still cropped.
        let ratio = min(1.6, max(1 / 1.6, image.size.width / image.size.height))
        return ratio >= 1 ? CGSize(width: size, height: (size / ratio).rounded())
                          : CGSize(width: (size * ratio).rounded(), height: size)
    }

    var body: some View {
        let player = model.player
        let frame = Self.frame(for: player.artwork, size: size, wholeCover: wholeCover)
        ArtworkView(image: player.artwork, cornerRadius: radius)
            .frame(width: frame.width, height: frame.height)
            .animation(.spring(duration: 0.5, bounce: 0.15), value: frame)
            .overlay {
                if glass {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .strokeBorder(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.05), .white.opacity(0.25)],
                                                     startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1.2)
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(LinearGradient(colors: [.white.opacity(0.16), .clear], startPoint: .top, endPoint: .center))
                }
            }
            .background(ArtGlow(color: player.artwork == nil ? .black : player.accent, radius: radius,
                                blur: size * 0.12, y: size * 0.05, opacity: shadow ? 0 : 0.45))
            .background {
                if shadow {
                    RoundedRectangle(cornerRadius: radius, style: .continuous)
                        .fill(.black.opacity(0.45))
                        .blur(radius: 26)
                        .offset(y: 14)
                }
            }
            .opacity(model.ui.lockArtFlying ? 0 : 1)
    }
}

/// The lock screen's enlarged album-art view. The cover fills the whole screen behind everything,
/// a clock tinted from the art sits at the top, the cover itself is a card in the middle and a small
/// glass player sits under it. Two buttons left of the cover go back to the small card and toggle
/// lyrics; with lyrics on, the cover moves left and the lyrics run beside it.
struct LockBigArtView: View {
    @Environment(AppModel.self) private var model
    var ns: Namespace.ID? = nil
    @AppStorage(Prefs.lockLyrics) private var lyricsOn = true
    @AppStorage(Prefs.lockGlassArt) private var glassArt = true
    @AppStorage(Prefs.colorMatch) private var colorMatch = true

    private var player: NowPlaying { model.player }

    /// Whether lyrics sit beside the cover (they're on and the song has some, or is fetching them).
    @MainActor static func lyricsShown(_ model: AppModel, lyricsOn: Bool) -> Bool {
        lyricsOn && (model.lyrics.hasSynced || model.lyrics.plain != nil || model.lyrics.loading)
    }

    /// How the cover (and the lyrics button with it) moves when lyrics turn on or off. Going off, it
    /// waits a moment for the lyrics to clear first.
    static func lyricsMotion(on: Bool) -> Animation {
        on ? .spring(duration: 0.55, bounce: 0.12) : .spring(duration: 0.55, bounce: 0.12).delay(0.1)
    }

    var body: some View {
        GeometryReader { geo in
            // The cover card scales with the screen: about a quarter of its width.
            let side = min(560, max(380, (geo.size.width * 0.275).rounded()))
            ZStack {
                LockClock(tint: colorMatch ? player.accent : .white)
                    .fixedSize()
                    .position(x: geo.size.width / 2, y: geo.size.height * 0.155)
                content(side: side)
                    .fixedSize()
                    .position(x: geo.size.width / 2, y: geo.size.height * 0.47)
                // The art covers macOS's own battery icon, so show one in its place.
                if model.battery.hasBattery {
                    LockBattery(battery: model.battery)
                        .fixedSize()
                        .position(x: geo.size.width - 58, y: 22)
                }
            }
        }
        .foregroundStyle(.white)
    }

    /// The cover (whose middle is this view's middle), with the player hanging under it, the side
    /// buttons to its left and, with lyrics on, the lyrics beside it.
    private func content(side: CGFloat) -> some View {
        // Still loading counts as having lyrics, so the art doesn't slide to the middle and back on
        // every track change while the next song's lyrics are fetched.
        let hasLyrics = model.lyrics.hasSynced || model.lyrics.plain != nil || model.lyrics.loading
        let showLyrics = lyricsOn && hasLyrics
        let art = LockArt.frame(for: player.artwork, size: side, wholeCover: true)
        return HStack(spacing: showLyrics ? 80 : 0) {
            LockArt(size: side, radius: 12, glass: glassArt, wholeCover: true, shadow: true)
                .scaleEffect(player.isPlaying ? 1 : 0.94)
                .animation(.spring(duration: 0.55, bounce: 0.3), value: player.isPlaying)
                .frame(width: max(art.width, 340), height: art.height)
                // Hung outside the layout, so the cover alone decides where the middle is.
                .overlay(alignment: .top) {
                    LockMiniPlayer(player: player, tint: colorMatch ? player.accent : .white)
                        .frame(width: 340)
                        .lockMatched("player", ns)
                        // Placed by layout (not an offset), so the shared move knows where it really is.
                        .alignmentGuide(.top) { $0[.top] - art.height - 18 }
                }
                .overlay(alignment: .leading) {
                    sideControls
                        .offset(x: (max(art.width, 340) - art.width) / 2 - 76)
                }
            if showLyrics {
                SyncedLyricsView(lyrics: model.lyrics, player: player, fontSize: 36, visibleLines: 8)
                    .frame(width: 640, height: 600)
                    .shadow(color: .black.opacity(0.25), radius: 10)
                    // In: once the cover has mostly made room, they come into focus where they'll stay.
                    // Out: they clear first, before the cover moves back over their place.
                    .transition(.asymmetric(
                        insertion: .modifier(active: LyricsReveal(progress: 0), identity: LyricsReveal(progress: 1))
                            .animation(.smooth(duration: 0.45).delay(0.26)),
                        removal: .modifier(active: LyricsReveal(progress: 0), identity: LyricsReveal(progress: 1))
                            .animation(.easeOut(duration: 0.16))))
            }
        }
        .animation(Self.lyricsMotion(on: showLyrics), value: showLyrics)
    }

    private var sideControls: some View {
        VStack(spacing: 8) {
            // A real button: this one takes its own view away (it closes the big view), and the tap
            // gesture used for the lyrics button then swallowed the next click (the album art's).
            Button {
                // Explicitly animated: a tap here doesn't carry the root's animation, and without it
                // the big view vanished in one frame instead of the cover shrinking back into its card.
                withAnimation(LockMotion.layouts) { model.ui.lockBig = false }
            } label: {
                LockSideButton.face("arrow.down.right.and.arrow.up.left", active: false)
            }
            .buttonStyle(PressStyle())
            .help("Smaller")
            sideButton("quote.bubble.fill", active: lyricsOn, help: "Lyrics") {
                lyricsOn.toggle()
            }
        }
        .padding(5)
        .background(Capsule().fill(.black.opacity(0.22)))
        .overlay(Capsule().stroke(.white.opacity(0.12)))
    }

    private func sideButton(_ symbol: String, active: Bool, help: String, action: @escaping () -> Void) -> some View {
        LockSideButton(symbol: symbol, active: active, action: action)
            .help(help)
    }
}

/// One of the round buttons beside the big cover. A plain view that's tapped rather than a `Button`:
/// a clicked `Button` was redrawn outside the cover's motion, so it landed in its new place at once
/// while everything around it slid there.
private struct LockSideButton: View {
    var symbol: String
    var active: Bool
    var action: () -> Void
    @GestureState private var pressed = false

    /// The button's look (shared with the Smaller button, which is a real `Button`).
    static func face(_ symbol: String, active: Bool) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 18, weight: .bold))
            .foregroundStyle(active ? .black : .white.opacity(0.9))
            .frame(width: 42, height: 42)
            .background {
                // The white fills in from the middle, in the same motion as the cover.
                ZStack {
                    Circle().fill(.white.opacity(0.14))
                    Circle().fill(.white)
                        .scaleEffect(active ? 1 : 0.4)
                        .opacity(active ? 1 : 0)
                }
            }
            .contentShape(Circle())
    }

    var body: some View {
        Self.face(symbol, active: active)
            // The same squeeze as Pergola's other buttons, on its own spring.
            .animation(.spring(response: 0.22, dampingFraction: 0.6)) {
                $0.scaleEffect(pressed ? 0.84 : 1).opacity(pressed ? 0.75 : 1)
            }
            .gesture(DragGesture(minimumDistance: 0)
                .updating($pressed) { _, state, _ in state = true }
                .onEnded { value in
                    // Like a button: it counts if the pointer is let go still on it. (Only for buttons
                    // that stay on screen: one that takes its own view away leaves the gesture behind
                    // to swallow the next click, so Smaller is a real Button.)
                    if hypot(value.location.x - 21, value.location.y - 21) <= 26 { action() }
                })
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { action() }
    }
}

/// The Mac's charge, where macOS shows it in the lock screen's top-right corner.
struct LockBattery: View {
    var battery: Battery
    var body: some View {
        HStack(spacing: 6) {
            Text("\(battery.percent)%")
                .font(.system(size: 13, weight: .semibold).monospacedDigit())
                .contentTransition(.numericText())
            BatteryGlyph(percent: battery.percent, charging: battery.charging, size: 17)
        }
        .foregroundStyle(.white.opacity(0.92))
        .padding(.horizontal, 10)
        .frame(height: 26)
        .background(Capsule().fill(.black.opacity(0.18)))
        .shadow(color: .black.opacity(0.2), radius: 6)
        .animation(.smooth, value: battery.percent)
        .help(battery.charging ? "Charging" : (battery.pluggedIn ? "Plugged in" : "On battery"))
    }
}

/// The art background covers macOS's own clock, so the big view draws its own in the same spot,
/// lit in the art's colours: pale at the top, deeper at the bottom, like tinted glass.
struct LockClock: View {
    var tint: Color = .white

    var body: some View {
        let top = Color.white.mix(with: tint, by: 0.22)
        let bottom = Color.white.mix(with: tint, by: 0.5)
        TimelineView(.everyMinute) { ctx in
            VStack(spacing: -4) {
                Text(ctx.date, format: .dateTime.weekday(.abbreviated).month(.abbreviated).day())
                    .font(.system(size: 25, weight: .semibold))
                    .foregroundStyle(top.opacity(0.95))
                Text(ctx.date, format: .dateTime.hour(.defaultDigits(amPM: .omitted)).minute())
                    .font(.system(size: 124, weight: .bold))
                    .tracking(-2)
                    .foregroundStyle(LinearGradient(colors: [top, bottom], startPoint: .top, endPoint: .bottom))
                    // A thin bright edge along the top of the digits, as on glass.
                    .overlay {
                        Text(ctx.date, format: .dateTime.hour(.defaultDigits(amPM: .omitted)).minute())
                            .font(.system(size: 124, weight: .bold))
                            .tracking(-2)
                            .foregroundStyle(LinearGradient(colors: [.white.opacity(0.55), .clear], startPoint: .top, endPoint: .init(x: 0.5, y: 0.35)))
                            .blendMode(.plusLighter)
                    }
            }
            .shadow(color: .black.opacity(0.28), radius: 14, y: 4)
            .animation(.smooth(duration: 0.8), value: tint)
        }
    }
}

/// The enlarged view's backdrop: the cover itself, filling the screen, softened only a little and
/// darkened towards the edges, so it still reads as the artwork.
struct LockArtBackdrop: View {
    var image: NSImage?

    var body: some View {
        ZStack {
            Color.black
            if let image {
                // Filling, but never bigger than the space it's given: a square cover filling a wide
                // screen would otherwise come out square and push the whole lock screen out of shape.
                Color.clear
                    .overlay {
                        Image(nsImage: LockBackdropCache.backdrop(for: image))
                            .resizable()
                            .interpolation(.high)
                            .aspectRatio(contentMode: .fill)
                    }
                    .clipped()
                    .id(ObjectIdentifier(image))
                    .transition(.opacity.animation(.easeInOut(duration: 0.8)))
            }
            // A vignette, and a little more shade at the bottom for macOS's password field.
            GeometryReader { geo in
                RadialGradient(colors: [.clear, .black.opacity(0.5)], center: .center,
                               startRadius: geo.size.height * 0.3, endRadius: max(geo.size.width, geo.size.height) * 0.72)
            }
            LinearGradient(stops: [.init(color: .black.opacity(0.1), location: 0), .init(color: .clear, location: 0.3),
                                   .init(color: .clear, location: 0.7), .init(color: .black.opacity(0.35), location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
    }
}

/// Makes and keeps the lightly blurred, slightly darkened full-screen copies of covers.
@MainActor
enum LockBackdropCache {
    private static var cache: [(source: NSImage, backdrop: NSImage)] = []
    private static let context = CIContext(options: [.useSoftwareRenderer: false])

    static func backdrop(for source: NSImage) -> NSImage {
        if let hit = cache.first(where: { $0.source === source }) { return hit.backdrop }
        guard let cg = ArtResampler.image(source, pixels: 1024).cgImage(forProposedRect: nil, context: nil, hints: nil) else { return source }
        let input = CIImage(cgImage: cg)
        let soft = input.clampedToExtent()
            .applyingFilter("CIGaussianBlur", parameters: [kCIInputRadiusKey: 3.5])
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.05, kCIInputBrightnessKey: -0.2,
                                                            kCIInputContrastKey: 0.92])
            .cropped(to: input.extent)
        guard let out = context.createCGImage(soft, from: soft.extent) else { return source }
        let backdrop = NSImage(cgImage: out, size: NSSize(width: out.width, height: out.height))
        cache.append((source, backdrop))
        if cache.count > 4 { cache.removeFirst() }
        return backdrop
    }
}

/// The small glass player under the enlarged cover: the song, its progress, the controls and volume.
struct LockMiniPlayer: View {
    var player: NowPlaying
    var tint: Color

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 24, style: .continuous)
        VStack(spacing: 8) {
            ZStack {
                VStack(spacing: 1) {
                    MarqueeText(text: player.title, alignment: .center)
                        .font(.system(size: 14, weight: .semibold))
                        .frame(height: 18)
                    Text(player.artist)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)
                }
                .padding(.horizontal, 30)
                PlayingIndicator(barCount: 5)
                    .frame(width: 20, height: 11)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            ProgressBar(player: player, tint: tint)
            HStack(spacing: 0) {
                ShuffleButton(player: player, size: 15, tint: .white)
                    .opacity(player.hasModes ? 1 : 0).allowsHitTesting(player.hasModes)
                Spacer()
                ControlButton(symbol: "backward.fill", size: 19) { player.previous() }
                Spacer()
                ControlButton(symbol: player.isPlaying ? "pause.fill" : "play.fill", size: 27) { player.playPause() }
                Spacer()
                ControlButton(symbol: "forward.fill", size: 19) { player.next() }
                Spacer()
                RepeatButton(player: player, size: 15, tint: .white)
                    .opacity(player.hasModes ? 1 : 0).allowsHitTesting(player.hasModes)
            }
            LockVolumeSlider()
        }
        .padding(.horizontal, 16)
        .padding(.top, 13)
        .padding(.bottom, 10)
        .background(shape.fill(.black.opacity(0.16)))
        .glassEffect(.clear, in: shape)
        .overlay(shape.strokeBorder(LinearGradient(colors: [.white.opacity(0.35), .white.opacity(0.06), .white.opacity(0.16)],
                                                   startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1))
    }
}

extension VerticalAlignment {
    /// The vertical middle of the big album art, so the lyrics beside it centre on the art itself.
    private enum ArtMiddle: AlignmentID {
        static func defaultValue(in d: ViewDimensions) -> CGFloat { d[VerticalAlignment.center] }
    }
    static let artMiddle = VerticalAlignment(ArtMiddle.self)
}

/// System volume, styled like the progress bar: tap or drag anywhere on the track; the speaker at
/// the left mutes, the one at the right steps up. Follows changes from the volume keys too.
struct LockVolumeSlider: View {
    @State private var level: Double = Double(SystemVolume.level)
    @State private var muted = SystemVolume.muted
    @State private var controllable = SystemVolume.isControllable
    @State private var dragging = false
    @State private var hovering = false

    var body: some View {
        HStack(spacing: 12) {
            Button { muted.toggle(); SystemVolume.muted = muted } label: {
                Image(systemName: muted || level == 0 ? "speaker.slash.fill" : "speaker.fill")
                    .contentTransition(.symbolEffect(.replace))
                    .frame(width: 22)
            }
            .buttonStyle(PressStyle())
            .help(muted ? "Unmute" : "Mute")

            GeometryReader { geo in
                let shown = muted ? 0 : level
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.2))
                    Capsule().fill(.white.opacity(0.9)).frame(width: max(0, geo.size.width * shown))
                }
                .frame(height: hovering || dragging ? 8 : 5)
                .frame(maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0)
                    .onChanged { v in
                        dragging = true
                        set(min(1, max(0, v.location.x / geo.size.width)))
                    }
                    .onEnded { _ in dragging = false })
            }
            .frame(height: 18)
            .onHover { hovering = $0 }

            Button { set(min(1, level + 0.0625)) } label: {
                Image(systemName: "speaker.wave.3.fill").frame(width: 26)
            }
            .buttonStyle(PressStyle())
            .help("Louder")
        }
        .font(.system(size: 14, weight: .semibold))
        .foregroundStyle(.white.opacity(0.75))
        .opacity(controllable ? 1 : 0.35)
        .disabled(!controllable)
        .animation(.spring(response: 0.25, dampingFraction: 0.8), value: hovering || dragging)
        .animation(.smooth(duration: 0.2), value: muted)
        .task {
            // Keep in step with the volume keys and output switches while it's on screen.
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(400))
                guard !dragging else { continue }
                let l = Double(SystemVolume.level), m = SystemVolume.muted, c = SystemVolume.isControllable
                if abs(l - level) > 0.005 { withAnimation(.smooth(duration: 0.25)) { level = l } }
                if m != muted { muted = m }
                if c != controllable { controllable = c }
            }
        }
    }

    private func set(_ value: Double) {
        level = value
        if muted && value > 0 { muted = false; SystemVolume.muted = false }
        SystemVolume.level = Float(value)
    }
}

/// Lyrics coming in: faint, a touch small and low, and out of focus; they settle into place.
private struct LyricsReveal: ViewModifier {
    var progress: Double
    func body(content: Content) -> some View {
        content
            .opacity(progress)
            .blur(radius: (1 - progress) * 8)
            .scaleEffect(0.97 + 0.03 * progress, anchor: .leading)
            .offset(y: (1 - progress) * 10)
    }
}

extension View {
    /// Shares this view's place with its twin in the other lock-screen layout, when there is one.
    @ViewBuilder func lockMatched(_ id: String, _ ns: Namespace.ID?) -> some View {
        if let ns { matchedGeometryEffect(id: id, in: ns) } else { self }
    }
}

/// The big view closing: its background art pops like a file leaving the tray. The full-screen art
/// gathers in from the edges into a round bubble of clear glass in the middle of the screen, the
/// bubble swells for a moment, then bursts (the film vanishes, a soft ring flashes outward and glass
/// droplets fly off its edge) and the art is gone. About half a second in all.
private struct BubblePop: ViewModifier {
    /// 0…1 through the whole pop.
    var t: CGFloat

    /// The art pulling in from the screen's edges into the bubble.
    static let gather = 0.15
    /// The bubble's puff and its burst: a touch quicker than the tray's.
    static let swell = 0.09
    static let burst = 0.24
    /// How long a droplet flies.
    static let dropLife = 0.27
    static var length: Double { gather + swell + max(burst, dropLife + 0.04) }

    /// The droplets: which way, a little delay, how big, how fast. Fixed, so every frame draws the same.
    static let dropCount = 20
    static let drops: [(angle: CGFloat, delay: Double, size: CGFloat, speed: CGFloat)] = (0..<dropCount).map { i in
        func noise(_ x: CGFloat) -> CGFloat { let v = sin(x) * 43758.5453; return v - floor(v) }
        let f = CGFloat(i)
        return (angle: (f + noise(f * 12.99) * 0.6) / CGFloat(dropCount) * 2 * .pi, delay: Double(noise(f * 78.23)) * 0.04,
                size: 3 + 5 * noise(f * 4.71), speed: 0.6 + 0.7 * noise(f * 9.37))
    }

    /// Where everything is at `time` into the pop, on a screen of `size`.
    struct State {
        var center: CGPoint
        /// The bubble's radius now (while gathering, the circle the art still fills).
        var radius: CGFloat
        /// Its settled radius, the size its glass is built at.
        var bubble: CGFloat
        var gathered: CGFloat   // 0…1 through the gather
        var swelling: CGFloat   // 0…1 through the swell
        var bursting: CGFloat   // 0…1 through the burst
        var hasBurst: Bool
        var artScale: CGFloat
        var artOpacity: Double
    }

    static func state(time: Double, size: CGSize) -> State {
        let center = CGPoint(x: size.width / 2, y: size.height / 2)
        let full = hypot(size.width, size.height) / 2 + 20
        let R = min(size.width, size.height) * 0.27
        let g = min(1, max(0, time / gather))
        let ge = g < 0.5 ? 4 * g * g * g : 1 - pow(-2 * g + 2, 3) / 2 // ease in and out
        let s = min(1, max(0, (time - gather) / swell))
        let back = 1 + 2.2 * pow(s - 1, 3) + 1.2 * pow(s - 1, 2) // ease out, overshooting
        let b = min(1, max(0, (time - gather - swell) / burst))
        let hasBurst = time >= gather + swell
        let radius = g < 1 ? full + (R - full) * ge : R * (1 + 0.08 * back + 0.04 * b)
        return State(center: center, radius: radius, bubble: R, gathered: g, swelling: s, bursting: b, hasBurst: hasBurst,
                     artScale: 1 - 0.18 * ge, artOpacity: hasBurst ? max(0, 1 - Double(b) * 3) : 1)
    }

    func body(content: Content) -> some View {
        GeometryReader { geo in
            let st = Self.state(time: t * Self.length, size: geo.size)
            content
                .scaleEffect(st.artScale, anchor: .center)
                .mask {
                    Circle()
                        .frame(width: 2 * st.radius, height: 2 * st.radius)
                        .position(st.center)
                }
                .opacity(st.artOpacity)
        }
    }
}

/// The glass of the background art's bubble: the bubble itself, a soft flash ring and the droplets.
///
/// It's always part of the lock screen, hidden until a pop plays, and every piece is a fixed size
/// that's only moved, scaled and faded (making glass, or reshaping it, mid-animation froze the
/// screen). The bubble's glass shows only once the art has gathered to about bubble size, never
/// screen-sized.
private struct BubbleGlass: View {
    /// When the current pop started, or nil when none is playing.
    var start: Date?
    /// Slow motion, for checking (`PERGOLA_LOCK_SLOW`).
    var slow: Double

    var body: some View {
        GeometryReader { geo in
            TimelineView(.animation(minimumInterval: nil, paused: start == nil)) { ctx in
                let time = start.map { ctx.date.timeIntervalSince($0) / slow }
                pieces(time: time.flatMap { $0 <= BubblePop.length ? $0 : nil }, size: geo.size)
            }
        }
        .allowsHitTesting(false)
    }

    private func pieces(time: Double?, size: CGSize) -> some View {
        let playing = time != nil
        let tm = time ?? 0
        let st = BubblePop.state(time: tm, size: size)
        let built = st.bubble * 1.15 // the glass is built a little bigger than the settled bubble
        let scale = st.radius / built
        // Fades in as the art closes in on bubble size, and the film is gone in the first moments of the burst.
        let glassOpacity: Double = !playing ? 0 : st.hasBurst ? max(0, 1 - Double(st.bursting) * 6) : min(1, max(0, Double(1.35 - scale) / 0.35))
        return ZStack(alignment: .topLeading) {
            Color.clear
                .frame(width: 2 * built, height: 2 * built)
                .glassEffect(.clear, in: Circle())
                .overlay {
                    Circle().stroke(.white.opacity(0.35), lineWidth: 1.5)
                    // A faint crescent of light along the top left, like a soap bubble catching it.
                    Circle()
                        .trim(from: 0.55, to: 0.72)
                        .stroke(.white.opacity(0.35), style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .padding(built * 0.12)
                        .blur(radius: 1.5)
                }
                .scaleEffect(scale)
                .opacity(glassOpacity)
                .position(st.center)
            // A soft ring flashing outward as it bursts.
            Circle()
                .stroke(.white, lineWidth: 2)
                .frame(width: 2 * built, height: 2 * built)
                .scaleEffect(scale * (1 + 0.35 * st.bursting))
                .opacity(playing && st.hasBurst ? 0.55 * Double((1 - st.bursting) * (1 - st.bursting)) : 0)
                .position(st.center)
            // Glass droplets flung off the bubble's edge, slowing, falling a little and shrinking.
            ForEach(0..<BubblePop.dropCount, id: \.self) { i in
                let d = BubblePop.drops[i]
                let age = tm - BubblePop.gather - BubblePop.swell - d.delay
                let k = max(0, min(1, age / BubblePop.dropLife))
                let flying = playing && age >= 0 && age < BubblePop.dropLife
                let travel = st.bubble * 0.55 * d.speed * (1 - (1 - k) * (1 - k))
                let from = st.bubble * 1.08
                Color.clear
                    .frame(width: 2 * d.size, height: 2 * d.size)
                    .glassEffect(.clear, in: Circle())
                    .overlay { Circle().stroke(.white.opacity(0.5), lineWidth: 1) }
                    .scaleEffect(1 - 0.5 * k)
                    .opacity(flying ? 1 - k * k : 0)
                    .position(x: st.center.x + cos(d.angle) * (from + travel),
                              y: st.center.y + sin(d.angle) * (from + travel) + 50 * k * k)
            }
        }
    }
}

/// The lock screen's cover flying between the small card and the big view: it moves and resizes
/// together, settling with a little spring, its corners and shadow following along.
private struct CoverFlight {
    var image: NSImage?
    var from: CGRect
    var to: CGRect
    var toBig: Bool
    var fromRadius: CGFloat
    var toRadius: CGFloat
    var start: Date
    var length = CoverFlight.length
    /// The small cover's glow colour, and how big the big cover is right now (smaller while paused):
    /// the flight takes on the exact look of the cover it leaves and the one it lands as.
    var glow: Color = .black
    var bigScale: CGFloat = 1
    /// The same spring, and so the same timing, as the rest of the lock screen moving between its two
    /// layouts: the cover and the card it lands in arrive together. The flight lasts until the spring
    /// has really settled (a spring's last per cent takes a while), so it lands exactly.
    static var length: Double { LockMotion.duration * 1.45 }
    private static var spring: Spring { LockMotion.spring }
    /// When the real cover takes over: the flying one has landed exactly on it by then, so the swap is
    /// invisible. (Swapping while it was still ~7% short showed two covers for a moment.)
    static let handOff = 0.9

    /// The size gives a little as it seats into place (the position never overshoots).
    private static let sizeSpring = Spring(duration: 0.5, bounce: 0.12)

    func cover(at date: Date, liveTo: CGRect?) -> some View {
        let t = min(1, max(0, date.timeIntervalSince(start) / length))
        let time = t * Self.length
        // Both springs are scaled so they reach exactly 1 at the hand-off, then hold there.
        let landAt = Self.handOff * Self.length
        let e = min(1, CGFloat(Self.spring.value(target: 1.0, time: time) / Self.spring.value(target: 1.0, time: landAt)))
        let es = time >= landAt ? 1 : CGFloat(Self.sizeSpring.value(target: 1.0, time: time) / Self.sizeSpring.value(target: 1.0, time: landAt))  // how far it has resized: a touch
                                                                          // ahead, with a soft give at the end
        let to = liveTo ?? self.to
        // A gentle arc rather than a straight slide: bowed upward, as if lifted and set down.
        let a = CGPoint(x: from.midX, y: from.midY), b = CGPoint(x: to.midX, y: to.midY)
        let dx = b.x - a.x, dy = b.y - a.y, len = max(1, hypot(dx, dy))
        var n = CGPoint(x: -dy / len, y: dx / len)
        if n.y > 0 { n = CGPoint(x: -n.x, y: -n.y) }
        let bow = min(60, len * 0.12)
        let c = CGPoint(x: (a.x + b.x) / 2 + n.x * bow, y: (a.y + b.y) / 2 + n.y * bow)
        let x = (1 - e) * (1 - e) * a.x + 2 * (1 - e) * e * c.x + e * e * b.x
        let y = (1 - e) * (1 - e) * a.y + 2 * (1 - e) * e * c.y + e * e * b.y
        let w = max(1, from.width + (to.width - from.width) * es)
        let h = max(1, from.height + (to.height - from.height) * es)
        let r = fromRadius + (toRadius - fromRadius) * es
        // How far it has turned from the small cover's look into the big one's.
        let bigness = toBig ? min(1, e) : 1 - min(1, e)
        let bigWidth = toBig ? to.width : from.width
        // As it lands it takes on the look of the cover it becomes (the glass rim), so the hand-off
        // to the real one doesn't show.
        let landing = max(0, min(1, (t - 0.35) / 0.4))
        let rim = Prefs.d.bool(forKey: Prefs.lockGlassArt)
        // One picture, already at the size it ends up biggest, just scaled: nothing is redrawn as it
        // flies (resampling it at each size along the way is what made closing stutter).
        return Group {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
            } else {
                Color.gray.opacity(0.4)
            }
        }
        .frame(width: w, height: h)
        .clipShape(RoundedRectangle(cornerRadius: r, style: .continuous))
        .overlay {
            // The real covers' glass edge and top highlight, so it lands looking just like them.
            if rim {
                RoundedRectangle(cornerRadius: r, style: .continuous)
                    .strokeBorder(LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.05), .white.opacity(0.25)],
                                                 startPoint: .topLeading, endPoint: .bottomTrailing), lineWidth: 1.2)
                    .opacity(landing)
                RoundedRectangle(cornerRadius: r, style: .continuous)
                    .fill(LinearGradient(colors: [.white.opacity(0.16), .clear], startPoint: .top, endPoint: .center))
                    .opacity(landing)
            }
        }
        // The small cover's coloured glow and the big cover's deep shadow, blending from one to the
        // other along the way: the same values the real covers use, so the swap doesn't show.
        .background {
            RoundedRectangle(cornerRadius: r, style: .continuous)
                .fill(glow.opacity(0.45))
                .padding(0.12 * w * 0.25)
                .blur(radius: 0.12 * w)
                .offset(y: 0.05 * w)
                .opacity(1 - bigness)
            RoundedRectangle(cornerRadius: r, style: .continuous)
                .fill(.black.opacity(0.45))
                .blur(radius: 26 * bigScale * w / max(1, bigWidth))
                .offset(y: 14 * bigScale * w / max(1, bigWidth))
                .opacity(bigness)
        }
        .position(x: x, y: y)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// The lock screen moving between its small card and the big view: one spring for everything in it
/// (the layouts, the glass player and the flying cover), so they all arrive together. No bounce: it
/// glides in and stops, rather than overshooting its place and springing back.
enum LockMotion {
    static let duration = 0.55
    static let spring = Spring(duration: duration, bounce: 0)
    static var layouts: Animation { .spring(duration: duration, bounce: 0) }
}
