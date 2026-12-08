// Lumen — unlocks the XDR display's extra brightness, right on the brightness keys.
//
// Press brightness-up past 100% and it keeps going (up to 200%) with its own HUD,
// showing the percentage and an estimated nits value. Brightness-down walks it back
// to 100% and then on down through normal brightness.
//
// How the boost works:
//  1. A 1×1 pt window parked behind the notch shows a tiny bit of HDR (EDR) content.
//     macOS then raises the panel's backlight into its HDR range, leaving "headroom"
//     above SDR white.
//  2. The display's gamma table is scaled up by the boost factor so ordinary content
//     uses that headroom. Back at 100% the ColorSync gamma is restored and the window
//     removed, so normal use costs nothing.

import Cocoa
import SwiftUI
import Metal
import QuartzCore
import Carbon.HIToolbox
import ServiceManagement
import ApplicationServices

// MARK: - Settings

enum Prefs {
    static let d = UserDefaults.standard
    /// Brightness keys go past 100%.
    static var keysEnabled: Bool {
        get { d.object(forKey: "keysEnabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "keysEnabled") }
    }
    /// Current boost. 1.0 = off.
    static var boost: Double {
        get { d.object(forKey: "boost") as? Double ?? 1.0 }
        set { d.set(newValue, forKey: "boost") }
    }
    /// What ⌃⌥B switches back on to.
    static var lastBoost: Double {
        get { d.object(forKey: "lastBoost") as? Double ?? 1.5 }
        set { d.set(newValue, forKey: "lastBoost") }
    }
    static let maxBoost = 2.0
    static let boostSteps = 8.0      // key presses from 100% to 200%
    static let sdrSteps = 16.0       // same notches as macOS
    static let peakNits = 1600.0     // XDR panel HDR peak, for the nits estimate
}

// MARK: - Built-in brightness (DisplayServices, private)

enum Backlight {
    private typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
    private typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32
    private static let lib = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
    private static let getFn = dlsym(lib, "DisplayServicesGetBrightness").map { unsafeBitCast($0, to: Get.self) }
    private static let setFn = dlsym(lib, "DisplayServicesSetBrightness").map { unsafeBitCast($0, to: Set.self) }

    static var available: Bool { getFn != nil && setFn != nil }

    static func get(_ id: CGDirectDisplayID) -> Double? {
        var v: Float = 0
        guard let getFn, getFn(id, &v) == 0 else { return nil }
        return Double(v)
    }
    static func set(_ id: CGDirectDisplayID, _ v: Double) {
        _ = setFn?(id, Float(min(max(v, 0), 1)))
    }
}

// MARK: - HDR trigger window

final class EDRTrigger {
    private var window: NSWindow?
    private var layer: CAMetalLayer?
    private let device = MTLCreateSystemDefaultDevice()
    private lazy var queue = device?.makeCommandQueue()
    private(set) var visible = false

    func show(on screen: NSScreen) {
        if window == nil { build() }
        guard let window else { return }
        // top centre = behind the camera notch, so the pixel is never seen
        let f = screen.frame
        window.setFrame(NSRect(x: f.midX, y: f.maxY - 1, width: 1, height: 1), display: false)
        window.orderFrontRegardless()
        visible = true
        draw()
    }

    func hide() { window?.orderOut(nil); visible = false }

    private func build() {
        guard let device else { return }
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
                         styleMask: .borderless, backing: .buffered, defer: false)
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = false
        w.ignoresMouseEvents = true
        w.level = .screenSaver
        w.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        w.isReleasedWhenClosed = false
        w.sharingType = .none

        let l = CAMetalLayer()
        l.device = device
        l.pixelFormat = .rgba16Float
        l.colorspace = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)
        l.wantsExtendedDynamicRangeContent = true
        l.framebufferOnly = true
        l.drawableSize = CGSize(width: 2, height: 2)
        l.isOpaque = false

        let v = NSView(frame: NSRect(x: 0, y: 0, width: 1, height: 1))
        v.wantsLayer = true
        v.layer = l
        w.contentView = v
        window = w
        layer = l
    }

    /// Paints the pixel brighter than SDR white so macOS keeps EDR mode on.
    func draw() {
        guard visible, let layer, let queue, let drawable = layer.nextDrawable(),
              let cb = queue.makeCommandBuffer() else { return }
        let v = Prefs.maxBoost
        let pass = MTLRenderPassDescriptor()
        pass.colorAttachments[0].texture = drawable.texture
        pass.colorAttachments[0].loadAction = .clear
        pass.colorAttachments[0].storeAction = .store
        pass.colorAttachments[0].clearColor = MTLClearColor(red: v, green: v, blue: v, alpha: 1)
        cb.makeRenderCommandEncoder(descriptor: pass)?.endEncoding()
        cb.present(drawable)
        cb.commit()
    }
}

// MARK: - Gamma boost

final class Gamma {
    private var base: [CGDirectDisplayID: ([CGGammaValue], [CGGammaValue], [CGGammaValue])] = [:]
    private(set) var applied = 1.0

    private func table(_ id: CGDirectDisplayID) -> ([CGGammaValue], [CGGammaValue], [CGGammaValue])? {
        var r = [CGGammaValue](repeating: 0, count: 256), g = r, b = r
        var count: UInt32 = 0
        guard CGGetDisplayTransferByTable(id, 256, &r, &g, &b, &count) == .success, count > 0 else { return nil }
        let c = Int(count)
        return (Array(r[..<c]), Array(g[..<c]), Array(b[..<c]))
    }

    func forget() { base.removeAll() }

    func apply(_ id: CGDirectDisplayID, factor: Double) {
        if base[id] == nil {
            CGDisplayRestoreColorSyncSettings()   // untouched table (Night Shift / True Tone included)
            base[id] = table(id)
        }
        guard let (r0, g0, b0) = base[id] else { return }
        let f = CGGammaValue(factor)
        var r = r0.map { $0 * f }, g = g0.map { $0 * f }, b = b0.map { $0 * f }
        CGSetDisplayTransferByTable(id, UInt32(r.count), &r, &g, &b)
        applied = factor
    }

    /// True when macOS has quietly reset the table (wake, display change, Night Shift…).
    func needsReapply(_ id: CGDirectDisplayID) -> Bool {
        guard let (r0, _, _) = base[id], let (r, _, _) = table(id), let last = r0.last, let now = r.last else { return true }
        return abs(Double(now) - Double(last) * applied) > 0.01
    }

    func restore() { CGDisplayRestoreColorSyncSettings(); applied = 1; base.removeAll() }
}

// MARK: - HUD (looks like macOS's own volume/brightness HUD, plus boost notches)

final class HUDModel: ObservableObject {
    @Published var sdr = 0.0           // 0…1 system brightness
    @Published var boost = 0.0         // 0…1 of the extra range
    @Published var boosted = false
    @Published var expanded = false    // false = tucked into the notch
    var notch = CGSize(width: 200, height: 32)
}

struct HUDView: View {
    @ObservedObject var m: HUDModel
    static let sdrNotches = 16
    static let boostNotches = Int(Prefs.boostSteps)
    static let gold = Color(red: 1.0, green: 0.82, blue: 0.35)
    // measured from a recording of macOS 27's own volume HUD (points)
    static let pillHeight: CGFloat = 80
    static let pillTop: CGFloat = 5          // overlaps the notch: the notch sits inside the pill's top
    static let canvas = CGSize(width: 560, height: 110)
    static let segment: CGFloat = 11.4, segGap: CGFloat = 2

    /// Pill width for the current content (icon + notches + padding): 310 pt like the volume HUD.
    static func pillWidth(boosted: Bool) -> CGFloat {
        let bar = CGFloat(sdrNotches) * segment + CGFloat(sdrNotches - 1) * segGap
        let extra = boosted ? segGap + 6 + segGap + CGFloat(boostNotches) * segment + CGFloat(boostNotches - 1) * segGap : 0
        return 22 + 30 + 15 + bar + extra + 30.6
    }

    var body: some View {
        let open = m.expanded
        // closed: a small capsule hidden behind the camera notch
        let w = open ? Self.pillWidth(boosted: m.boosted) : m.notch.width * 0.55
        let h = open ? Self.pillHeight : max(m.notch.height * 0.8, 20)
        let shape = RoundedRectangle(cornerRadius: h / 2, style: .continuous)
        ZStack(alignment: .top) {
            shape.fill(.black)
                .overlay(shape.strokeBorder(.white.opacity(0.2), lineWidth: 1))
                .frame(width: w, height: h)
                .overlay(alignment: .leading) {
                    content
                        .opacity(open ? 1 : 0)
                        .blur(radius: open ? 0 : 10)
                        .scaleEffect(open ? 1 : 0.85, anchor: .leading)
                }
                .clipShape(shape)
                .offset(y: open ? Self.pillTop : 2)
        }
        .frame(width: Self.canvas.width, height: Self.canvas.height, alignment: .top)
    }

    private var content: some View {
        HStack(spacing: 0) {
            Image(systemName: "sun.max.fill")
                .font(.system(size: 30, weight: .regular))
                .foregroundStyle(m.boosted ? Self.gold : .white)
                .frame(width: 30, alignment: .center)
                .padding(.trailing, 15)
            HStack(spacing: Self.segGap) {
                notches(Self.sdrNotches, level: m.sdr, on: .white)
                if m.boosted {
                    Spacer().frame(width: 6)
                    notches(Self.boostNotches, level: m.boost, on: Self.gold)
                        .transition(.opacity)
                }
            }
        }
        .padding(.leading, 22).padding(.trailing, 30.6)
        .padding(.top, 4)            // a touch below centre, like the volume HUD
        .fixedSize()
    }

    private func notches(_ n: Int, level: Double, on: Color) -> some View {
        let lit = Int((level * Double(n)).rounded())
        return HStack(spacing: Self.segGap) {
            ForEach(0..<n, id: \.self) { i in
                Rectangle()
                    .fill(i < lit ? on : on.opacity(0.28))
                    .frame(width: Self.segment, height: 3)
            }
        }
    }
}

/// Springs out of the notch like the Dynamic Island, and tucks back in when done.
final class HUD {
    let model = HUDModel()
    private var panel: NSPanel?
    private var hideWork: DispatchWorkItem?
    private var closeWork: DispatchWorkItem?
    static let pop = Animation.spring(response: 0.3, dampingFraction: 0.86)
    static let tuck = Animation.spring(response: 0.28, dampingFraction: 1)

    func show(on screen: NSScreen) {
        if panel == nil {
            let p = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.ignoresMouseEvents = true
            p.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.cursorWindow)) - 1)   // above the menu bar's notch mask, like the system HUD
            p.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            p.isReleasedWhenClosed = false
            p.contentView = NSHostingView(rootView: HUDView(m: model))
            panel = p
        }
        guard let panel else { return }
        model.notch = Self.notchSize(screen)
        let f = screen.frame, c = HUDView.canvas
        panel.setFrame(NSRect(x: f.midX - c.width / 2, y: f.maxY - c.height, width: c.width, height: c.height), display: false)

        closeWork?.cancel()
        let onScreen = panel.isVisible && panel.occlusionState.contains(.visible)
        if !onScreen || !model.expanded {
            model.expanded = false
            DispatchQueue.main.async { withAnimation(Self.pop) { self.model.expanded = true } }
        }
        panel.orderFrontRegardless()

        hideWork?.cancel()
        let w = DispatchWorkItem { [weak self] in
            guard let self else { return }
            withAnimation(Self.tuck) { self.model.expanded = false }
            let c = DispatchWorkItem { [weak self] in self?.panel?.orderOut(nil) }
            self.closeWork = c
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: c)
        }
        hideWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: w)
    }

    /// The camera housing's size; a small pill at the top edge on Macs without one.
    static func notchSize(_ s: NSScreen) -> CGSize {
        let top = s.safeAreaInsets.top
        if top > 0, let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea {
            return CGSize(width: s.frame.width - l.width - r.width, height: top)
        }
        return CGSize(width: 120, height: 10)
    }
}

// MARK: - App

@MainActor final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let trigger = EDRTrigger()
    private let gamma = Gamma()
    private let hud = HUD()
    private var timer: Timer?
    private var ramp: Timer?
    private var hotKey: EventHotKeyRef?
    fileprivate var tap: CFMachPort?

    private let keysItem = NSMenuItem(title: "Brightness Keys Go Past 100%", action: #selector(toggleKeys), keyEquivalent: "")
    private let toggleItem = NSMenuItem(title: "", action: #selector(toggleBoost), keyEquivalent: "")
    private let slider = NSSlider(value: 1, minValue: 1, maxValue: Prefs.maxBoost, target: nil, action: nil)
    private let boostLabel = NSTextField(labelWithString: "")
    private let infoItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private let accessItem = NSMenuItem(title: "Allow Brightness Keys (Accessibility)…", action: #selector(askAccess), keyEquivalent: "")
    private let loginItem = NSMenuItem(title: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")

    /// The built-in XDR panel (the only one with real HDR headroom).
    var screen: NSScreen? {
        NSScreen.screens.first { CGDisplayIsBuiltin(id(of: $0)) != 0 && $0.maximumPotentialExtendedDynamicRangeColorComponentValue > 1 }
    }
    func id(of s: NSScreen) -> CGDirectDisplayID {
        (s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    /// No App Nap: a napping Lumen answers the key tap seconds late, macOS gives up on it, and the HUD never shows.
    private var noNap: NSObjectProtocol?

    func applicationDidFinishLaunching(_ n: Notification) {
        lumenLog("started")
        noNap = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                      reason: "Brightness keys must be answered instantly")
        buildMenu()
        registerHotKey()

        let nc = NotificationCenter.default, wc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        wc.addObserver(self, selector: #selector(screensChanged), name: NSWorkspace.screensDidWakeNotification, object: nil)
        wc.addObserver(self, selector: #selector(screensChanged), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        // the key tap can go deaf after sleep or a screen lock while still reporting "enabled": rebuild it
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification, NSWorkspace.sessionDidBecomeActiveNotification] {
            wc.addObserver(self, selector: #selector(rebuildTap), name: name, object: nil)
        }
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(rebuildTap),
                                                            name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil)

        if let i = CommandLine.arguments.firstIndex(of: "--hud-snapshot"), i + 1 < CommandLine.arguments.count {
            hudSnapshot(CommandLine.arguments[i + 1]); return
        }

        // keep a saved boost only if the screen is still at full brightness
        if let s = screen, (Backlight.get(id(of: s)) ?? 0) < 0.999 { Prefs.boost = 1 }
        setBoost(Prefs.boost, animated: false, showHUD: false)

        if !AXIsProcessTrusted() { askAccess() }
        installTap()
        startWatchdog()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in self?.tick() }
        timer?.tolerance = 1
    }

    func applicationWillTerminate(_ n: Notification) {
        gamma.restore()
        trigger.hide()
    }

    // MARK: boost engine

    private var boosted: Bool { Prefs.boost > 1.001 }

    /// Largest boost the panel can show right now without clipping.
    private var ceiling: Double {
        guard let s = screen else { return Prefs.maxBoost }
        let h = s.maximumExtendedDynamicRangeColorComponentValue
        return h > 1.05 ? min(Prefs.maxBoost, Double(h)) : Prefs.maxBoost
    }

    func setBoost(_ value: Double, animated: Bool = true, showHUD: Bool = true) {
        let v = min(max(value, 1), Prefs.maxBoost)
        Prefs.boost = v
        if v > 1.001 { Prefs.lastBoost = v }
        guard let s = screen else { updateMenu(); return }
        let d = id(of: s)

        if v > 1.001 {
            let wasOn = trigger.visible
            trigger.show(on: s)
            // let macOS raise the backlight into EDR before scaling the picture up
            rampGamma(d, to: v, delay: wasOn ? 0 : 0.2, duration: animated ? (wasOn ? 0.15 : 0.3) : 0)
        } else if trigger.visible || gamma.applied > 1.001 {
            rampGamma(d, to: 1, delay: 0, duration: animated ? 0.15 : 0) { [weak self] in
                guard let self, !self.boosted else { return }
                self.gamma.restore()
                self.trigger.hide()
            }
        }
        if showHUD { showHUDNow() }
        updateMenu()
    }

    private func rampGamma(_ d: CGDirectDisplayID, to target: Double, delay: Double, duration: Double, done: (() -> Void)? = nil) {
        ramp?.invalidate()
        let start = gamma.applied
        guard duration > 0 || delay > 0 else { gamma.apply(d, factor: target); done?(); return }
        let begin = Date().addingTimeInterval(delay)
        ramp = Timer.scheduledTimer(withTimeInterval: 1.0 / 60, repeats: true) { [weak self] t in
            guard let self else { t.invalidate(); return }
            let p = duration > 0 ? min(1, max(0, Date().timeIntervalSince(begin) / duration)) : (Date() >= begin ? 1 : 0)
            guard Date() >= begin else { return }
            let e = p * p * (3 - 2 * p)
            self.gamma.apply(d, factor: start + (target - start) * e)
            if p >= 1 { t.invalidate(); done?() }
        }
    }

    private func tick() {
        guard boosted, let s = screen else { return }
        trigger.draw()
        let d = id(of: s)
        if ramp?.isValid != true, gamma.needsReapply(d) {
            gamma.forget()            // pick up a new Night Shift / True Tone table
            gamma.apply(d, factor: Prefs.boost)
        }
    }

    @objc private func screensChanged() {
        gamma.forget()
        if boosted { setBoost(Prefs.boost, animated: false, showHUD: false) }
        else if gamma.applied > 1.001 || trigger.visible { gamma.restore(); trigger.hide() }
    }

    // MARK: brightness keys

    /// Returns true when the key press was handled here (and should be swallowed).
    func brightnessKey(up: Bool, fine: Bool) -> Bool {
        guard Prefs.keysEnabled, Backlight.available, let s = screen else { return false }
        // only the built-in screen; let macOS handle it when the pointer is on another display
        if let mouse = NSScreen.screens.first(where: { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }), mouse != s {
            return false
        }
        let d = id(of: s)
        guard let sys = Backlight.get(d) else { return false }
        let sdrStep = 1 / Prefs.sdrSteps / (fine ? 4 : 1)
        let bStep = (Prefs.maxBoost - 1) / Prefs.boostSteps / (fine ? 4 : 1)

        if up {
            if boosted || sys >= 0.999 {
                if sys < 0.999 { Backlight.set(d, 1) }
                setBoost(min(ceiling, snap(Prefs.boost + bStep, bStep, from: 1)))
            } else {
                Backlight.set(d, min(1, snap(sys + sdrStep, sdrStep)))
                showHUDNow()
            }
        } else {
            if boosted {
                setBoost(max(1, snap(Prefs.boost - bStep, bStep, from: 1)))
            } else {
                Backlight.set(d, max(0, snap(sys - sdrStep, sdrStep)))
                showHUDNow()
            }
        }
        return true
    }

    private func snap(_ v: Double, _ step: Double, from origin: Double = 0) -> Double {
        origin + ((v - origin) / step).rounded() * step
    }

    private func showHUDNow() {
        guard let s = screen else { return }
        let sys = Backlight.get(id(of: s)) ?? 1
        let m = hud.model
        let on = boosted
        withAnimation(HUD.pop) {
            m.boosted = on
            m.sdr = on ? 1 : sys
            m.boost = on ? (Prefs.boost - 1) / (Prefs.maxBoost - 1) : 0
        }
        hud.show(on: s)
    }

    private var tapSource: CFRunLoopSource?

    @objc func rebuildTap() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.rebuildTapNow() }
    }

    func rebuildTapNow() {
        if let t = tap {
            CGEvent.tapEnable(tap: t, enable: false)
            if let src = tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), src, .commonModes) }
            CFMachPortInvalidate(t)
        }
        tap = nil; tapSource = nil
        installTap()
    }

    private var watchdog: Any?
    /// The tap can go deaf (still "enabled", gets nothing). A plain listen-only monitor still sees the key
    /// when that happens, because nobody swallowed it: then rebuild the tap and show the HUD for macOS's step.
    func startWatchdog() {
        watchdog = NSEvent.addGlobalMonitorForEvents(matching: .systemDefined) { [weak self] ns in
            guard ns.subtype.rawValue == 8 else { return }
            let code = (ns.data1 & 0xFFFF0000) >> 16
            guard code == NX_KEYTYPE_BRIGHTNESS_UP || code == NX_KEYTYPE_BRIGHTNESS_DOWN,
                  ((ns.data1 & 0xFF00) >> 8) == 0xA else { return }
            let seen = ProcessInfo.processInfo.systemUptime
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
                guard let self, lastTapSeen < seen - 0.5 else { return }
                lumenLog("key tap missed a brightness key; rebuilding it")
                self.rebuildTapNow()
                if Prefs.keysEnabled, self.screen != nil { self.showHUDNowPublic() }
            }
        }
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                if let t = self?.tap, !CGEvent.tapIsEnabled(tap: t) { lumenLog("tap was disabled; re-enabling"); CGEvent.tapEnable(tap: t, enable: true) }
            }
        }
    }

    func showHUDNowPublic() { showHUDNow() }

    fileprivate func installTap() {
        guard tap == nil else { return }
        guard AXIsProcessTrusted() else {
            // try again until Accessibility is granted
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.installTap() }
            updateMenu()
            return
        }
        let mask = CGEventMask(1 << 14)   // NX_SYSDEFINED (media + brightness keys)
        guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                        eventsOfInterest: mask, callback: tapCallback,
                                        userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            NSLog("Lumen: could not create event tap")
            return
        }
        tap = t
        let src = CFMachPortCreateRunLoopSource(nil, t, 0)
        tapSource = src
        CFRunLoopAddSource(CFRunLoopGetMain(), src, .commonModes)
        CGEvent.tapEnable(tap: t, enable: true)
        updateMenu()
    }

    // MARK: menu

    private func buildMenu() {
        let menu = NSMenu()
        menu.delegate = self
        keysItem.target = self
        menu.addItem(keysItem)
        toggleItem.target = self
        toggleItem.keyEquivalent = "b"
        toggleItem.keyEquivalentModifierMask = [.control, .option]
        menu.addItem(toggleItem)

        menu.addItem(.separator())
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 250, height: 44))
        boostLabel.frame = NSRect(x: 18, y: 24, width: 220, height: 16)
        boostLabel.font = .systemFont(ofSize: 12, weight: .medium)
        boostLabel.textColor = .secondaryLabelColor
        slider.frame = NSRect(x: 16, y: 4, width: 220, height: 20)
        slider.target = self
        slider.action = #selector(sliderMoved)
        slider.isContinuous = true
        row.addSubview(boostLabel); row.addSubview(slider)
        let sliderItem = NSMenuItem(); sliderItem.view = row
        menu.addItem(sliderItem)
        infoItem.isEnabled = false
        menu.addItem(infoItem)

        menu.addItem(.separator())
        accessItem.target = self
        menu.addItem(accessItem)
        loginItem.target = self
        menu.addItem(loginItem)
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Lumen", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        item.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) { updateMenu() }

    private func updateMenu() {
        keysItem.state = Prefs.keysEnabled ? .on : .off
        toggleItem.title = boosted ? "Turn Off Extra Brightness" : "Turn On Extra Brightness"
        let img = NSImage(systemSymbolName: boosted ? "sun.max.fill" : "sun.max", accessibilityDescription: "Lumen")
        img?.isTemplate = true
        item.button?.image = img
        slider.doubleValue = Prefs.boost
        boostLabel.stringValue = String(format: "Extra brightness  %.0f%%", Prefs.boost * 100)
        accessItem.isHidden = tap != nil
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
        if let s = screen {
            infoItem.title = boosted
                ? String(format: "HDR headroom %.2f×", s.maximumExtendedDynamicRangeColorComponentValue)
                : "Standard brightness"
        } else {
            infoItem.title = "No XDR display found"
        }
    }

    @objc private func toggleKeys() { Prefs.keysEnabled.toggle(); updateMenu() }

    @objc fileprivate func toggleBoost() {
        if boosted { setBoost(1) }
        else {
            if let s = screen { Backlight.set(id(of: s), 1) }
            setBoost(Prefs.lastBoost)
        }
    }

    @objc private func sliderMoved() {
        let v = (slider.doubleValue * 20).rounded() / 20
        if v > 1.001, let s = screen, (Backlight.get(id(of: s)) ?? 1) < 0.999 { Backlight.set(id(of: s), 1) }
        setBoost(v, animated: false, showHUD: false)
    }

    @objc private func askAccess() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(opts) {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }

    @objc private func toggleLogin() {
        let svc = SMAppService.mainApp
        do { if svc.status == .enabled { try svc.unregister() } else { try svc.register() } }
        catch { NSLog("Lumen login item: \(error)") }
        updateMenu()
    }

    // ⌃⌥B toggles from anywhere (Carbon hot key: no permission needed)
    private func registerHotKey() {
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, ctx in
            let me = Unmanaged<App>.fromOpaque(ctx!).takeUnretainedValue()
            DispatchQueue.main.async { me.toggleBoost() }
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), nil)
        let hk = EventHotKeyID(signature: OSType(0x4C554D4E), id: 1)  // 'LUMN'
        RegisterEventHotKey(UInt32(kVK_ANSI_B), UInt32(controlKey | optionKey), hk, GetApplicationEventTarget(), 0, &hotKey)
    }

    // `Lumen --hud-snapshot out.png`: render the HUD (boosted, 150%) for design checks.
    private func hudSnapshot(_ path: String) {
        let m = HUDModel()
        let boost = CommandLine.arguments.contains("--normal") ? 0.0 : 0.5
        m.boosted = boost > 0; m.sdr = boost > 0 ? 1 : 0.5; m.boost = boost
        m.expanded = !CommandLine.arguments.contains("--closed")
        let v = HUDView(m: m).padding(30).background(Color(red: 0.12, green: 0.14, blue: 0.2))
        let r = ImageRenderer(content: v); r.scale = 2
        if let img = r.nsImage, let tiff = img.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
           let png = rep.representation(using: .png, properties: [:]) {
            try? png.write(to: URL(fileURLWithPath: path))
        }
        exit(0)
    }
}

// MARK: - Event tap

private let NX_KEYTYPE_BRIGHTNESS_UP = 2
private let NX_KEYTYPE_BRIGHTNESS_DOWN = 3
/// Small log at ~/Library/Logs/Lumen.log (the unified log drops Lumen's NSLogs).
func lumenLog(_ msg: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Lumen.log")
    let line = "\(Date()) \(msg)\n"
    if let h = try? FileHandle(forWritingTo: url) { h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close() }
    else { try? line.write(to: url, atomically: true, encoding: .utf8) }
}

private var lastDownHandled = false
/// when the tap last saw a brightness key (the watchdog compares this with what a plain monitor sees)
private var lastTapSeen = 0.0

private func tapCallback(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, ctx: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    // the tap's run loop source is on the main run loop
    MainActor.assumeIsolated { handleTap(type: type, event: event, ctx: ctx) }
}

@MainActor private func handleTap(type: CGEventType, event: CGEvent, ctx: UnsafeMutableRawPointer?) -> Unmanaged<CGEvent>? {
    let app = Unmanaged<App>.fromOpaque(ctx!).takeUnretainedValue()
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        lumenLog("tap disabled by \(type == .tapDisabledByTimeout ? "timeout" : "user input"); re-enabling")
        if let t = app.tap { CGEvent.tapEnable(tap: t, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    guard type.rawValue == 14, let ns = NSEvent(cgEvent: event), ns.subtype.rawValue == 8 else {
        return Unmanaged.passUnretained(event)
    }
    let code = (ns.data1 & 0xFFFF0000) >> 16
    guard code == NX_KEYTYPE_BRIGHTNESS_UP || code == NX_KEYTYPE_BRIGHTNESS_DOWN else {
        return Unmanaged.passUnretained(event)
    }
    let down = ((ns.data1 & 0xFF00) >> 8) == 0xA
    lastTapSeen = ProcessInfo.processInfo.systemUptime
    if !down {
        // swallow the key-up too when we own the key
        return lastDownHandled ? nil : Unmanaged.passUnretained(event)
    }
    let fine = ns.modifierFlags.contains(.option) && ns.modifierFlags.contains(.shift)
    let handled = app.brightnessKey(up: code == NX_KEYTYPE_BRIGHTNESS_UP, fine: fine)
    lastDownHandled = handled
    return handled ? nil : Unmanaged.passUnretained(event)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = App()
    app.delegate = delegate
    app.setActivationPolicy(.accessory)
    app.run()
}
