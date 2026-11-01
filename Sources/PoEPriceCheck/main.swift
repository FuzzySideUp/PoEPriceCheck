import AppKit
import PoECore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var controller: PriceCheckController!
    private var hotKey: HotKey?
    private var keyTap: KeyTap?
    private var keyTapRetry: Timer?
    /// The hotkey, cached for the key tap (it checks every key press).
    private var combo = Settings.hotKey
    private var lastFire = Date.distantPast

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            controller = try PriceCheckController()
        } catch {
            let alert = NSAlert()
            alert.messageText = "PoEPriceCheck couldn't load its game data"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        let args = CommandLine.arguments
        if let i = args.firstIndex(of: "--render-panel"), args.count > i + 2 {
            let cursor = args.count > i + 4 ? Double(args[i + 3]).flatMap { x in Double(args[i + 4]).map { CGPoint(x: x, y: $0) } } : nil
            Task {
                await controller.renderPanel(input: args[i + 1], output: args[i + 2], cursor: cursor)
                NSApp.terminate(nil)
            }
            return
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.image = NSImage(systemSymbolName: "dollarsign.circle", accessibilityDescription: "PoE Price Check")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        registerHotKey()
        installKeyTap()
        Log.info("launch: permission=\(ScreenCapturer.hasPermission) inputMonitoring=\(KeyTap.hasPermission) keyTap=\(keyTap != nil) swallowsHotkey=\(keyTap?.isActive ?? false) hotkey=\(Settings.hotKey.title) registered=\(hotKey != nil) screens=\(NSScreen.screens.map { "\($0.frame) x\($0.backingScaleFactor)" })")
        if !ScreenCapturer.hasPermission { ScreenCapturer.requestPermission() }
        // Dev hook: trigger a check without touching the keyboard.
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(remoteCheck),
                                                            name: Notification.Name("PoEPriceCheck.check"),
                                                            object: nil, suspensionBehavior: .deliverImmediately)
        controller.warmUp()
        LoginItem.sync()
        if CommandLine.arguments.contains("--selftest") { controller.selfTest() }
    }

    @objc private func remoteCheck() { fire("notification") }

    /// Carbon hotkey and the HID key tap can both see one press; only act once.
    private func fire(_ source: String) {
        guard Date().timeIntervalSince(lastFire) > 0.4 else { return }
        lastFire = Date()
        Log.info("hotkey pressed (\(source))")
        controller.trigger()
    }

    /// Key tap for when another app grabs the keyboard (GeForce NOW in Chrome fullscreen, games under CrossOver).
    private func installKeyTap() {
        if !KeyTap.hasPermission { KeyTap.requestPermission() }
        keyTap = nil
        keyTap = KeyTap(shouldSwallow: { [weak self] code, flags in
            MainActor.assumeIsolated { self.map { KeyTap.matches($0.combo, keyCode: code, flags: flags) } ?? false }
        }) { [weak self] code, flags in
            MainActor.assumeIsolated {
                guard let self else { return }
                if KeyTap.matches(Settings.hotKey, keyCode: code, flags: flags) {
                    self.fire("key tap")
                } else if KeyTap.matches(HotKey.escape, keyCode: code, flags: flags), self.controller.panel.isVisible {
                    self.controller.panel.dismiss()
                }
            }
        }
        // Permissions may be granted later (Input Monitoring to listen, Accessibility to swallow ⌃D): keep checking.
        if keyTapRetry == nil, keyTap == nil || keyTap?.isActive == false {
            keyTapRetry = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let upgrade = (self.keyTap == nil && KeyTap.hasPermission) || (self.keyTap?.isActive == false && KeyTap.canSwallow)
                    if upgrade {
                        self.installKeyTap()
                        Log.info("key tap reinstalled after permission grant: installed=\(self.keyTap != nil) swallowsHotkey=\(self.keyTap?.isActive ?? false)")
                    }
                    if self.keyTap?.isActive == true { self.keyTapRetry?.invalidate(); self.keyTapRetry = nil }
                }
            }
        }
    }

    private func registerHotKey() {
        combo = Settings.hotKey
        hotKey = nil
        hotKey = HotKey(Settings.hotKey) { [weak self] in self?.fire("carbon") }
        if hotKey == nil {
            let alert = NSAlert()
            alert.messageText = "Hotkey \(Settings.hotKey.title) is taken by another app"
            alert.informativeText = "Pick a different one from the menu bar icon › Hotkey."
            alert.runModal()
        }
    }

    // Rebuild the menu each time it opens so checkmarks are current.
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let check = NSMenuItem(title: "Price check (\(Settings.hotKey.title))", action: #selector(priceCheck), keyEquivalent: "")
        check.target = self
        menu.addItem(check)
        if !ScreenCapturer.hasPermission {
            let p = NSMenuItem(title: "⚠︎ Allow Screen Recording…", action: #selector(openPermission), keyEquivalent: "")
            p.target = self
            menu.addItem(p)
        }
        if keyTap == nil {
            let p = NSMenuItem(title: "⚠︎ Allow Input Monitoring (hotkey in Chrome fullscreen)…", action: #selector(openInputMonitoring), keyEquivalent: "")
            p.target = self
            menu.addItem(p)
        } else if keyTap?.isActive == false {
            let p = NSMenuItem(title: "Allow Accessibility (stop \(Settings.hotKey.title) reaching the game)…", action: #selector(openAccessibility), keyEquivalent: "")
            p.target = self
            menu.addItem(p)
        }
        menu.addItem(.separator())

        let auto = Settings.autoGame
        menu.addItem(submenu("Game", [("Auto (now \(Settings.game == .poe1 ? "PoE 1" : "PoE 2"))", auto, { [weak self] in self?.selectGame(nil) })]
            + Game.allCases.map { g in (g.title, !auto && g == Settings.game, { [weak self] in self?.selectGame(g) }) }))

        menu.addItem(submenu("Hotkey", HotKey.presets.map { combo in
            (combo.title, combo == Settings.hotKey, { [weak self] in Settings.hotKey = combo; self?.registerHotKey() })
        }))

        let detected = Settings.detectedLeague
        var leagueItems: [(String, Bool, () -> Void)] = [("Auto (\(detected.map { "seen in game: \($0)" } ?? "poe.ninja current"))",
                                                           Settings.league == nil, { Settings.league = nil })]
        for l in controller.knownLeagues { leagueItems.append((l, Settings.league == l, { Settings.league = l })) }
        menu.addItem(submenu("League (\(Settings.game == .poe1 ? "PoE 1" : "PoE 2"))", leagueItems))

        menu.addItem(submenu("Default min-value margin", [0.05, 0.10, 0.15, 0.20, 0.30].map { m in
            ("\(Int(m * 100))% below roll", abs(Settings.margin - m) < 0.001, { Settings.margin = m })
        }))
        menu.addItem(submenu("Listings", [("Instant buyout + in person (online)", "available"), ("Instant buyout only", "securable"),
                                          ("Online in league", "onlineleague"), ("Any", "any")].map { title, v in
            (title, Settings.status == v, { Settings.status = v })
        }))
        let zoom = UserDefaults.standard.object(forKey: "zoom") as? Double
        menu.addItem(submenu("Panel size", [("Auto", nil), ("100%", 1.0), ("125%", 1.25), ("160%", 1.6), ("200%", 2.0)].map { title, v in
            (title, zoom == v, { UserDefaults.standard.set(v, forKey: "zoom") })
        }))

        menu.addItem(.separator())
        let login = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        login.state = LoginItem.isEnabled ? .on : .off
        login.target = self
        menu.addItem(login)
        let save = NSMenuItem(title: "Save captures (for debugging)", action: #selector(toggleSave), keyEquivalent: "")
        save.state = Settings.saveCaptures ? .on : .off
        save.target = self
        menu.addItem(save)
        let open = NSMenuItem(title: "Open captures folder", action: #selector(openCaptures), keyEquivalent: "")
        open.target = self
        menu.addItem(open)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit PoEPriceCheck", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }


    private func submenu(_ title: String, _ items: [(String, Bool, () -> Void)]) -> NSMenuItem {
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let sub = NSMenu()
        for (t, on, action) in items {
            let mi = ClosureMenuItem(title: t, action: action)
            mi.state = on ? .on : .off
            sub.addItem(mi)
        }
        parent.submenu = sub
        return parent
    }

    /// nil = Auto.
    private func selectGame(_ g: Game?) {
        do {
            try controller.setGameMode(g)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Couldn't load \(g?.title ?? "game") data"
            alert.informativeText = error.localizedDescription
            alert.runModal()
            return
        }
    }

    @objc private func priceCheck() {
        // Give the menu time to close so it isn't in the capture.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.controller.trigger() }
    }

    @objc private func openPermission() {
        ScreenCapturer.requestPermission()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }

    @objc private func openAccessibility() {
        KeyTap.requestSwallowPermission()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func openInputMonitoring() {
        KeyTap.requestPermission()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")!)
    }

    @objc private func toggleSave() { Settings.saveCaptures.toggle() }
    @objc private func toggleLogin() { LoginItem.set(!LoginItem.isEnabled) }
    @objc private func openCaptures() { NSWorkspace.shared.open(Settings.capturesDirectory) }
}

final class ClosureMenuItem: NSMenuItem {
    private let closure: () -> Void
    init(title: String, action: @escaping () -> Void) {
        closure = action
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func fire() { closure() }
}

// A helper copy of the app that only OCRs one image (see OCRHelper).
if let i = CommandLine.arguments.firstIndex(of: "--ocr-helper"), CommandLine.arguments.count > i + 1 {
    exit(OCRHelper.runHelper(path: CommandLine.arguments[i + 1]))
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    withExtendedLifetime(delegate) { app.run() }
}
