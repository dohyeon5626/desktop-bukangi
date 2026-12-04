import AppKit
import Metal
import ServiceManagement

final class AppController: NSObject, NSApplicationDelegate {
    private let device = MTLCreateSystemDefaultDevice()!
    private lazy var queue = device.makeCommandQueue()!
    private var school: [Bukangi] = []
    private let tracker = WindowTracker()
    private let loadMonitor = SystemLoadMonitor()
    private var overlays: [Overlay] = []
    private var displayLink: CADisplayLink?
    private var lastTimestamp: CFTimeInterval = 0
    private var calm = false
    private var backing: CGFloat = 2
    private var running = false
    private var statusItem: NSStatusItem!

    private enum Size: Int, CaseIterable {
        case small, medium, large
        var title: String { ["작게", "보통", "크게"][rawValue] }
        /// Body length as a fraction of the main display's width.
        var fraction: CGFloat { [0.095, 0.13, 0.17][rawValue] }
    }

    /// How many Bukangi swim at once. 1 keeps the original single shark.
    private static let countOptions = [1, 10, 50, 200]

    private var count: Int {
        get {
            if let env = ProcessInfo.processInfo.environment["BK_COUNT"], let n = Int(env), n > 0 { return min(n, 500) }
            let n = UserDefaults.standard.object(forKey: "schoolCount") as? Int ?? 1
            return max(1, min(n, 500))
        }
        set { UserDefaults.standard.set(newValue, forKey: "schoolCount"); rebuildSchool() }
    }

    private var size: Size {
        get { Size(rawValue: UserDefaults.standard.object(forKey: "bodySize") as? Int ?? Size.large.rawValue) ?? .large }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "bodySize"); applySize() }
    }

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        buildMenu()
        buildOverlays()
        tracker.refreshNow()
        rebuildSchool()
        loadMonitor.onChange = { [weak self] busy in self?.setCalm(busy) }
        loadMonitor.start()
        start()
        if let force = ProcessInfo.processInfo.environment["BK_SUMMON"], !force.isEmpty { school.forEach { $0.brain.summon() } }
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(spaceChanged),
                                                          name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        observeScreenVisibility()
    }

    private func buildOverlays() {
        overlays.forEach { $0.hide() }
        knownScreenFrames = NSScreen.screens.map(\.frame)
        let allowed = allowedScreens()
        overlays = allowed.map { Overlay(screen: $0, device: device) }
        backing = allowed.first?.backingScaleFactor ?? 2
        tracker.configure(primaryHeight: NSScreen.screens.first?.frame.height ?? 0, screens: knownScreenFrames)
        attachSlots()
        if running { overlays.forEach { $0.show() } }
        restartDisplayLink()
        rebuildDisplayMenu()
    }

    // MARK: School

    /// Adds or removes sharks until there are `count` of them, keeping the ones already swimming.
    private func rebuildSchool() {
        let want = count
        if school.count > want { school.removeLast(school.count - want) }
        while school.count < want {
            let shark = Bukangi(device: device, queue: queue)
            shark.brain.calm = calm
            school.append(shark)
        }
        attachSlots()
        applySize()
        restartDisplayLink()
        for shark in school where shark.brain.spine.isEmpty {
            shark.brain.windows = tracker.windows
            shark.brain.reset()
        }
        rebuildCountMenu()
    }

    /// Gives every shark one render layer on each display, and her brain the current screens.
    private func attachSlots() {
        overlays.forEach { $0.removeAllSlots() }
        let frames = overlays.map(\.frame)
        for shark in school {
            shark.slots = overlays.map { $0.makeSlot() }
            shark.hiddenUnderWindow = false
            shark.brain.screens = frames
        }
    }

    @objc private func screensChanged() {
        if NSScreen.screens.map(\.frame) != knownScreenFrames {
            buildOverlays()
            applySize()
        } else if running {
            overlays.forEach { $0.show() }
        }
    }

    // MARK: Displays

    private var knownScreenFrames: [CGRect] = []
    private let displayMenu = NSMenu()

    /// Displays the user turned off, by display UUID, so new displays are allowed by default.
    private var disabledDisplays: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "disabledDisplays") ?? []) }
        set { UserDefaults.standard.set(Array(newValue).sorted(), forKey: "disabledDisplays") }
    }

    private func displayUUID(_ screen: NSScreen) -> String {
        let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        let id = CGDirectDisplayID(number?.uint32Value ?? 0)
        guard let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue() else { return "\(id)" }
        return CFUUIDCreateString(nil, uuid) as String
    }

    private func allowedScreens() -> [NSScreen] {
        let disabled = disabledDisplays
        let allowed = NSScreen.screens.filter { !disabled.contains(displayUUID($0)) }
        return allowed.isEmpty ? NSScreen.screens : allowed
    }

    private func rebuildDisplayMenu() {
        displayMenu.removeAllItems()
        let allowed = Set(allowedScreens().map(displayUUID))
        for screen in NSScreen.screens {
            let id = displayUUID(screen)
            let item = NSMenuItem(title: screen.localizedName, action: #selector(toggleDisplay(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = id
            item.state = allowed.contains(id) ? .on : .off
            item.isEnabled = NSScreen.screens.count > 1
            displayMenu.addItem(item)
        }
    }

    @objc private func toggleDisplay(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? String else { return }
        var disabled = disabledDisplays
        if disabled.contains(id) {
            disabled.remove(id)
        } else {
            let stillAllowed = NSScreen.screens.map(displayUUID).filter { $0 != id && !disabled.contains($0) }
            guard !stillAllowed.isEmpty else { return }
            disabled.insert(id)
        }
        disabledDisplays = disabled
        buildOverlays()
        applySize()
    }

    @objc private func spaceChanged() {
        // Re-assert ordering so we also float over full-screen apps in their own Space.
        if running { overlays.forEach { $0.show() } }
        tracker.refreshNow()
    }

    private func applySize() {
        let main = NSScreen.screens.first?.frame ?? CGRect(x: 0, y: 0, width: 1512, height: 982)
        let single = max(120, min(main.width, main.height * 1.6) * size.fraction)
        // A school shrinks so 200 of them still leave some desktop to swim over.
        let length = school.count <= 1 ? single : max(36, single * pow(CGFloat(school.count), -0.3))
        school.forEach { $0.brain.length = length }
    }

    private func start() {
        running = true
        lastTimestamp = 0
        overlays.forEach { $0.show() }
        if !isSuspended { tracker.start() }
        restartDisplayLink()
    }

    private func stop() {
        running = false
        displayLink?.invalidate()
        displayLink = nil
        tracker.stop()
        overlays.forEach { $0.hide() }
    }

    // MARK: Display sleep & lock

    /// Why nobody can see the desktop right now (display asleep, locked, screensaver, other user).
    /// While any reason holds, rendering, window polling and the menu bar animation all stop.
    private var unseenReasons = Set<String>()
    private var isSuspended: Bool { !unseenReasons.isEmpty }

    private func observeScreenVisibility() {
        let workspace = NSWorkspace.shared.notificationCenter
        let distributed = DistributedNotificationCenter.default()
        let pairs: [(NotificationCenter, String, String, String)] = [
            (workspace, NSWorkspace.screensDidSleepNotification.rawValue, NSWorkspace.screensDidWakeNotification.rawValue, "display"),
            (workspace, NSWorkspace.sessionDidResignActiveNotification.rawValue, NSWorkspace.sessionDidBecomeActiveNotification.rawValue, "session"),
            (distributed, "com.apple.screenIsLocked", "com.apple.screenIsUnlocked", "lock"),
            (distributed, "com.apple.screensaver.didstart", "com.apple.screensaver.didstop", "screensaver"),
        ]
        for (center, off, on, reason) in pairs {
            center.addObserver(forName: Notification.Name(off), object: nil, queue: .main) { [weak self] _ in
                self?.setUnseen(reason, true)
            }
            center.addObserver(forName: Notification.Name(on), object: nil, queue: .main) { [weak self] _ in
                self?.setUnseen(reason, false)
            }
        }
    }

    private func setUnseen(_ reason: String, _ unseen: Bool) {
        let wasSuspended = isSuspended
        if unseen { unseenReasons.insert(reason) } else { unseenReasons.remove(reason) }
        guard wasSuspended != isSuspended else { return }
        if isSuspended {
            displayLink?.invalidate()
            displayLink = nil
            tracker.stop()
            loadMonitor.stop()
            iconTimer?.invalidate()
            iconTimer = nil
        } else {
            if running { tracker.start() }
            loadMonitor.start()
            lastTimestamp = 0
            restartDisplayLink()
            scheduleIconFrame()
        }
    }

    private func restartDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        guard running, !isSuspended, let view = overlays.first?.displayView else { return }
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        let fps: Float = calm || bigSchool ? 30 : 60
        fastMode = !calm && !bigSchool
        link.preferredFrameRateRange = CAFrameRateRange(minimum: fps / 2, maximum: fps, preferred: fps)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    // MARK: Frame

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        var dt = lastTimestamp == 0 ? 1.0 / 60 : now - lastTimestamp
        lastTimestamp = now
        dt = min(max(dt, 1.0 / 240), 1.0 / 20)

        let windows = tracker.windows
        let mouse = NSEvent.mouseLocation
        for shark in school {
            shark.brain.windows = windows
            shark.brain.updateMouse(mouse, dt: dt)
            shark.brain.step(dt)
        }
        adaptFrameRate(link)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for shark in school {
            applyPose(shark, dt)
            present(shark, time: now)
        }
        CATransaction.commit()
        school.forEach(emitEffects)
    }

    /// Past this many sharks every frame costs a whole core, so a big school stays at 30 fps.
    private var bigSchool: Bool { school.count > 20 }

    /// 60 fps whenever one of them can be seen, since even a slow glide steps visibly at 30. Drop
    /// to 30 only when they're all hidden under windows, very deep and blurred, or the Mac is busy.
    private var fastMode = true
    private func adaptFrameRate(_ link: CADisplayLink) {
        let want = !calm && !bigSchool && school.contains { s in
            !s.hiddenUnderWindow && (s.brain.depth < 0.8 || s.brain.excitement > 0.05)
        }
        guard want != fastMode else { return }
        fastMode = want
        let fps: Float = want ? 60 : 30
        link.preferredFrameRateRange = CAFrameRateRange(minimum: fps / 2, maximum: fps, preferred: fps)
    }

    private func applyPose(_ shark: Bukangi, _ dt: Double) {
        let brain = shark.brain
        let depths = brain.spineDepths
        let depth = depths.reduce(0, +) / Double(max(depths.count, 1))
        let h = 1 - depth
        let L = Double(brain.L)
        shark.shadowAmount += ((brain.layer == .top ? 1 : 0.6) - shark.shadowAmount) * min(1, dt * 1.5)
        shark.rig.apply(SharkPose(
            bones: brain.spine,
            angles: brain.spineAngles,
            roll: brain.roll,
            scales: brain.spineScales,
            pitches: brain.spinePitches,
            finAngles: brain.finAngles,
            finSweeps: brain.finSweeps,
            caustic: 0.14 + 0.32 * h,
            tintHead: 0.52 * pow(depths.first ?? depth, 1.2),
            tintTail: 0.52 * pow(depths.last ?? depth, 1.2),
            // The shadow fades out as she dives; deep down it would only smudge the blur.
            shadowOpacity: (0.30 - 0.10 * h + 0.10 * depth) * shark.shadowAmount * max(0, 1 - depth / 0.6),
            shadowOffset: CGVector(dx: L * (0.03 + 0.11 * h), dy: -L * (0.04 + 0.15 * h)),
            shadowSoftness: 0.25 + 0.75 * h,
            cute: brain.cute))
        shark.renderer.setBlur(BlurTechnique.level(forPixels: max(2.0, 7.0 * pow(depth, 1.4) * Double(backing))))
    }

    /// A fixed-size square around the shark and her shadow, snapped to the pixel grid. The size
    /// must stay constant: SceneKit sizes the blur pass's buffers once, so a changing viewport
    /// would stretch and crop her.
    private func renderRegion(_ shark: Bukangi) -> CGRect {
        let brain = shark.brain
        var minX = CGFloat.greatestFiniteMagnitude, maxX = -minX, minY = minX, maxY = -minX
        for p in brain.spine { minX = min(minX, p.x); maxX = max(maxX, p.x); minY = min(minY, p.y); maxY = max(maxY, p.y) }
        let L = brain.L
        let h = CGFloat(1 - brain.depth)
        let cx = (minX + maxX) / 2 + L * (0.0125 + 0.0375 * h)
        let cy = (minY + maxY) / 2 - L * (0.0175 + 0.05 * h)
        let side = (brain.length * 1.6).rounded()
        if side != shark.regionSide {
            shark.regionSide = side
            shark.renderer.resetTechniques()
        }
        let snap = { (v: CGFloat) in (v * self.backing).rounded() / self.backing }
        return CGRect(x: snap(cx - side / 2), y: snap(cy - side / 2), width: side, height: side)
    }

    /// Called inside the frame's CATransaction.
    private func present(_ shark: Bukangi, time: CFTimeInterval) {
        let brain = shark.brain
        // She only changes layers while clear of the window involved, so occlusion can switch instantly.
        let front = Set(brain.frontWindows.map(\.id))
        let region = renderRegion(shark)
        let items = brain.windows.compactMap { w -> (CGRect, CGFloat, [CGRect])? in
            front.contains(w.id) && w.frame.intersects(region) ? (w.frame, 1, w.hiddenBy) : nil
        }
        let covered = brain.windows.contains { w in
            front.contains(w.id) && w.frame.contains(region) && !w.hiddenBy.contains { $0.intersects(region) }
        }
        if covered {
            if !shark.hiddenUnderWindow {
                shark.hiddenUnderWindow = true
                shark.slots.forEach { $0.metalLayer.isHidden = true; _ = $0.place(region: .zero) }
            }
            return
        }
        shark.hiddenUnderWindow = false
        for slot in shark.slots where slot.place(region: region) {
            slot.updateMask(items)
            shark.renderer.render(region: region, into: slot.metalLayer, time: time)
        }
    }

    private func emitEffects(_ shark: Bukangi) {
        let brain = shark.brain
        let L = brain.L
        if brain.surfacedEvent {
            brain.surfacedEvent = false
            let c = brain.center
            overlays.first { $0.frame.contains(c) }?.ripple(at: c, size: L * 0.9)
        }
        for p in brain.wakePoints { overlays.first { $0.frame.contains(p) }?.wake(at: p, size: L) }
        brain.wakePoints.removeAll()
    }

    /// When the Mac is working hard, Bukangi sinks deep, slows down and renders at 30 fps.
    private func setCalm(_ calm: Bool) {
        guard calm != self.calm else { return }
        self.calm = calm
        for shark in school {
            shark.brain.calm = calm
            if calm { shark.brain.calmDown() }
        }
        restartDisplayLink()
    }

    // MARK: Menu

    private let iconFrames = (0..<StatusIcon.frameCount).map(StatusIcon.frame)
    private var iconFrame = 0
    private var iconTimer: Timer?

    /// Like RunCat: the little shark in the menu bar swims faster the busier the Mac is.
    private func scheduleIconFrame() {
        iconTimer?.invalidate()
        iconTimer = nil
        guard !isSuspended else { return }
        let fps = 5 + 17 * min(1, loadMonitor.load * 1.3)
        let timer = Timer(timeInterval: 1 / fps, repeats: false) { [weak self] _ in
            guard let self else { return }
            iconFrame = (iconFrame + 1) % iconFrames.count
            statusItem.button?.image = iconFrames[iconFrame]
            scheduleIconFrame()
        }
        timer.tolerance = 0.01
        RunLoop.main.add(timer, forMode: .common)
        iconTimer = timer
    }

    private func buildMenu() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = iconFrames[0]
        scheduleIconFrame()
        let menu = NSMenu()
        menu.autoenablesItems = false
        let title = NSMenuItem(title: "부캉이", action: nil, keyEquivalent: "")
        title.isEnabled = false
        menu.addItem(title)
        menu.addItem(.separator())

        let toggle = NSMenuItem(title: "숨기기", action: #selector(toggleVisible(_:)), keyEquivalent: "h")
        toggle.target = self
        menu.addItem(toggle)
        let call = NSMenuItem(title: "수면으로 부르기", action: #selector(summon), keyEquivalent: "s")
        call.target = self
        menu.addItem(call)

        let sizeItem = NSMenuItem(title: "크기", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        for option in Size.allCases.reversed() {
            let item = NSMenuItem(title: option.title, action: #selector(setSize(_:)), keyEquivalent: "")
            item.target = self
            item.tag = option.rawValue
            item.state = option == size ? .on : .off
            sizeMenu.addItem(item)
        }
        sizeItem.submenu = sizeMenu
        menu.addItem(sizeItem)

        let countItem = NSMenuItem(title: "마릿수", action: nil, keyEquivalent: "")
        countItem.submenu = countMenu
        menu.addItem(countItem)

        let displays = NSMenuItem(title: "디스플레이", action: nil, keyEquivalent: "")
        displays.submenu = displayMenu
        menu.addItem(displays)

        let login = NSMenuItem(title: "로그인 시 실행", action: #selector(toggleLogin(_:)), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "종료", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu
    }

    private let countMenu = NSMenu()

    private func rebuildCountMenu() {
        countMenu.removeAllItems()
        let current = school.count
        var options = Self.countOptions
        if !options.contains(current) { options.append(current); options.sort() }
        for n in options {
            let item = NSMenuItem(title: n == 1 ? "한 마리" : "\(n)마리", action: #selector(setCount(_:)), keyEquivalent: "")
            item.target = self
            item.tag = n
            item.state = n == current ? .on : .off
            countMenu.addItem(item)
        }
    }

    @objc private func setCount(_ sender: NSMenuItem) {
        count = sender.tag
    }

    @objc private func setSize(_ sender: NSMenuItem) {
        size = Size(rawValue: sender.tag) ?? .large
        sender.menu?.items.forEach { $0.state = $0.tag == sender.tag ? .on : .off }
    }

    @objc private func toggleVisible(_ sender: NSMenuItem) {
        if running { stop(); sender.title = "보이기" } else { start(); sender.title = "숨기기" }
    }

    @objc private func summon() {
        if !running { start() }
        school.forEach { $0.brain.summon() }
    }

    @objc private func toggleLogin(_ sender: NSMenuItem) {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSLog("Bukangi login item: \(error)")
        }
        sender.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }
}
