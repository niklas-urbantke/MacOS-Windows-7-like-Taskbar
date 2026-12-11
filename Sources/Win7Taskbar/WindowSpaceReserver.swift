import AppKit
import ApplicationServices

/// Best-effort "reserved space" for the taskbar.
///
/// macOS gives no public way to carve out a Dock-style reserved strip, so instead we use the
/// Accessibility API to keep every other app's windows above the taskbar: any window whose
/// bottom edge reaches into the reserved strip gets shrunk (or nudged up). Requires the
/// "Accessibility" permission. Toggleable; the choice is remembered across launches.
///
/// One shared instance serves every screen that shows a taskbar: each window is assigned to the
/// screen it overlaps most and kept above that screen's bar (screens without a bar are left alone).
final class WindowSpaceReserver {
    /// Single instance for all taskbars (one enforcement loop, not one per screen).
    static let shared = WindowSpaceReserver()

    private let key = "reserveSpace"
    private var timer: Timer?
    private(set) var enabled = false

    /// The AX queries run here, never on the main thread: a slow or hanging app would otherwise
    /// freeze the taskbar for as long as it takes to answer (the AX default timeout is 6 s).
    private let queue = DispatchQueue(label: "de.batix.win7taskbar.spaceReserver", qos: .utility)
    private var passRunning = false                 // main thread only
    /// Apps that didn't answer in time are left alone for a while (queue only).
    private var backoff: [pid_t: Date] = [:]
    private static let appTimeout: Float = 0.3

    private init() {
        let firstRun = UserDefaults.standard.object(forKey: key) == nil
        if firstRun {
            // Default ON so the bar reserves space out of the box.
            enabled = true
            UserDefaults.standard.set(true, forKey: key)
        } else {
            enabled = UserDefaults.standard.bool(forKey: key)
        }
        if enabled {
            if firstRun {
                // Prompt for the Accessibility permission once on first launch.
                let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
                _ = AXIsProcessTrustedWithOptions(opts)
            }
            start()
        }
    }

    var isTrusted: Bool { AXIsProcessTrusted() }

    /// Enable reservation, prompting for Accessibility permission if needed.
    /// Returns false if permission is still missing (user must grant it in System Settings).
    @discardableResult
    func enable() -> Bool {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(opts)
        enabled = true
        UserDefaults.standard.set(true, forKey: key)
        if trusted { start() }
        return trusted
    }

    func disable() {
        enabled = false
        UserDefaults.standard.set(false, forKey: key)
        stop()
    }

    func toggle() -> Bool {
        if enabled { disable(); return true }
        return enable()
    }

    // MARK: - Loop

    private func start() {
        stop()
        let t = Timer(timeInterval: 0.6, repeats: true) { [weak self] _ in self?.enforce() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        enforce()
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
    }

    // MARK: - Geometry

    /// One display in AX coordinates (global, top-left origin at the primary screen, y down).
    private struct Area {
        let frame: CGRect        // the whole display
        let hasBar: Bool         // a taskbar is shown on this display
        let limit: CGFloat       // AX y of the taskbar's top edge
        let minTop: CGFloat      // AX y below the menu bar (topmost allowed window origin)
    }

    private func areas() -> [Area] {
        guard let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.main
        else { return [] }
        let ph = primary.frame.height
        let barFrames = TaskbarController.barScreens.map { $0.frame }
        return NSScreen.screens.map { s in
            let f = s.frame
            return Area(frame: CGRect(x: f.minX, y: ph - f.maxY, width: f.width, height: f.height),
                        hasBar: barFrames.contains(f),
                        limit: ph - (f.minY + Theme.barHeight),
                        minTop: ph - s.visibleFrame.maxY)
        }
    }

    /// One pass: screen geometry and the app list are read on the main thread, the AX work runs on
    /// `queue`. A new pass only starts once the previous one has finished.
    private func enforce() {
        guard !passRunning, AXIsProcessTrusted() else { return }
        let all = areas()
        guard all.contains(where: { $0.hasBar }) else { return }
        let myPID = getpid()
        let apps = NSWorkspace.shared.runningApplications
        passRunning = true
        queue.async { [weak self] in
            // activationPolicy asks LaunchServices per app, so it is read here, off the main thread too.
            let pids = apps.filter { $0.activationPolicy == .regular && $0.processIdentifier != myPID }
                .map { $0.processIdentifier }
            self?.enforce(pids: pids, areas: all)
            DispatchQueue.main.async { self?.passRunning = false }
        }
    }

    private func enforce(pids: [pid_t], areas all: [Area]) {
        let now = Date()
        backoff = backoff.filter { $0.value > now && pids.contains($0.key) }
        for pid in pids where backoff[pid] == nil {
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, Self.appTimeout)
            var value: CFTypeRef?
            let err = AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &value)
            if err == .cannotComplete {
                backoff[pid] = now.addingTimeInterval(10)   // busy or hanging: try again in 10 s
                continue
            }
            guard err == .success, let windows = value as? [AXUIElement] else { continue }

            for win in windows {
                AXUIElementSetMessagingTimeout(win, Self.appTimeout)
                clamp(win, all)
            }
        }
    }

    private func clamp(_ win: AXUIElement, _ areas: [Area]) {
        if boolAttr(win, kAXMinimizedAttribute) == true { return }
        // Only ever move/resize ordinary document windows. System overlays, panels and dialogs
        // (e.g. Spotlight, sheets) must stay untouched so we never fight the WindowServer for them.
        if let sub = stringAttr(win, kAXSubroleAttribute), sub != (kAXStandardWindowSubrole as String) { return }
        guard let pos = pointAttr(win, kAXPositionAttribute),
              let size = sizeAttr(win, kAXSizeAttribute) else { return }

        // The display the window overlaps most; leave it alone if that display has no bar.
        let rect = CGRect(origin: pos, size: size)
        func overlap(_ a: Area) -> CGFloat {
            let i = a.frame.intersection(rect)
            return i.isNull ? 0 : i.width * i.height
        }
        guard let g = areas.max(by: { overlap($0) < overlap($1) }), overlap(g) > 0, g.hasBar else { return }

        // Ignore native full-screen windows (their own space, don't touch).
        if pos.y <= g.frame.minY + 1 && size.height >= g.frame.height - 2 { return }

        let bottom = pos.y + size.height
        guard bottom > g.limit + 1 else { return }

        let newHeight = g.limit - pos.y
        if newHeight >= 120 {
            setSize(win, CGSize(width: size.width, height: newHeight))
        } else {
            let newY = max(g.minTop, g.limit - size.height)
            setPos(win, CGPoint(x: pos.x, y: newY))
            let avail = g.limit - newY
            if size.height > avail {
                setSize(win, CGSize(width: size.width, height: avail))
            }
        }
    }

    // MARK: - AX helpers

    private func pointAttr(_ el: AXUIElement, _ attr: String) -> CGPoint? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let v = ref, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero
        AXValueGetValue(v as! AXValue, .cgPoint, &pt)
        return pt
    }

    private func sizeAttr(_ el: AXUIElement, _ attr: String) -> CGSize? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let v = ref, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var sz = CGSize.zero
        AXValueGetValue(v as! AXValue, .cgSize, &sz)
        return sz
    }

    private func stringAttr(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    private func boolAttr(_ el: AXUIElement, _ attr: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success else { return nil }
        return (ref as? Bool)
    }

    private func setPos(_ el: AXUIElement, _ p: CGPoint) {
        var p = p
        if let v = AXValueCreate(.cgPoint, &p) {
            AXUIElementSetAttributeValue(el, kAXPositionAttribute as CFString, v)
        }
    }

    private func setSize(_ el: AXUIElement, _ s: CGSize) {
        var s = s
        if let v = AXValueCreate(.cgSize, &s) {
            AXUIElementSetAttributeValue(el, kAXSizeAttribute as CFString, v)
        }
    }
}
