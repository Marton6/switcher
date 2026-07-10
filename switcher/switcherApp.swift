//
//  switcherApp.swift
//  switcher
//
//  Created by Marton Soos on 21/01/2026.
//

import SwiftUI
import AppKit
import Carbon
import IOKit.hid
import os

@main
struct switcherApp: App {
    // We use an AppDelegate to handle the Menu Bar and Global Monitor
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    
    var body: some Scene {
        // Settings scene is required, but we won't show a main window
        Settings {
            EmptyView()
        }
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    let logger = Logger(subsystem: "com.martonsoos.switcher", category: "WindowManager")

    var statusBarItem: NSStatusItem!
    var statusMenuItem: NSMenuItem!
    var hotkeys: [HotkeyEntry] = []
    let windowManager = WindowManager()
    var eventTap: CFMachPort?
    var runLoopSource: CFRunLoopSource?
    var secureInputTimer: Timer?
    var lastSecureInputBlocked = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 1. Create the Menu Bar Item
        statusBarItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusBarItem.button {
            button.image = NSImage(systemSymbolName: "target", accessibilityDescription: "Focus Tool")
        }

        setupMenu()
        loadConfig()
        startEventTap()
        startSecureInputMonitoring()
    }

    func setupMenu() {
        let menu = NSMenu()
        statusMenuItem = NSMenuItem(title: "Status: Monitoring…", action: nil, keyEquivalent: "")
        menu.addItem(statusMenuItem)
        menu.addItem(NSMenuItem.separator())
        let reloadItem = NSMenuItem(title: "Reload Config", action: #selector(reloadConfigAction), keyEquivalent: "r")
        menu.addItem(reloadItem)
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusBarItem.menu = menu
    }

    func startEventTap() {
        logger.info("Starting CGEventTap")

        // Two DISTINCT permissions are required:
        //  - Input Monitoring (kTCCServiceListenEvent): so the keyboard event tap
        //    actually receives key events. Without it, tapCreate still succeeds but
        //    no events are ever delivered.
        //  - Accessibility (AXIsProcessTrusted): so WindowManager can raise windows
        //    via the AX API.
        let inputMonitoring = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        let imGranted = inputMonitoring == kIOHIDAccessTypeGranted
        logger.info("Input Monitoring rawValue=\(inputMonitoring.rawValue, privacy: .public) granted=\(imGranted, privacy: .public) (0=granted,1=denied,2=unknown)")
        if inputMonitoring != kIOHIDAccessTypeGranted {
            logger.warning("Input Monitoring not granted; event tap will receive no key events. Requesting…")
            // Prompts once, then the app must be enabled under
            // System Settings › Privacy & Security › Input Monitoring.
            IOHIDRequestAccess(kIOHIDRequestTypeListenEvent)
        }

        let axOptions = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(axOptions) {
            logger.warning("Accessibility not granted; window raising will fail until it is")
        }

        let eventMask = CGEventMask(1 << CGEventType.keyDown.rawValue)

        // The callback is a C function pointer, so we pass `self` through userInfo.
        let callback: CGEventTapCallBack = { _, type, event, userInfo in
            guard let userInfo else { return Unmanaged.passUnretained(event) }
            let delegate = Unmanaged<AppDelegate>.fromOpaque(userInfo).takeUnretainedValue()
            return delegate.handleTapEvent(type: type, event: event)
        }

        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: eventMask,
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            logger.error("Failed to create event tap — check Accessibility/Input Monitoring permissions")
            return
        }

        eventTap = tap
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    func handleTapEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // The system disables taps that time out or when secure input toggles; re-enable ours.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap = eventTap {
                logger.warning("Event tap disabled by system (\(type.rawValue)); re-enabling")
                CGEvent.tapEnable(tap: tap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else { return Unmanaged.passUnretained(event) }

        let keyCode = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
        let currentMods = Self.modifierFlags(from: event.flags)

        for entry in hotkeys {
            if keyCode == entry.keyCode && currentMods == entry.modifiers {
                DispatchQueue.main.async {
                    self.windowManager.focusApp(named: entry.app, windowTitle: entry.windowTitle)
                }
                // Swallow the event so it doesn't also reach the frontmost app
                return nil
            }
        }

        return Unmanaged.passUnretained(event)
    }

    static func modifierFlags(from flags: CGEventFlags) -> NSEvent.ModifierFlags {
        var mods: NSEvent.ModifierFlags = []
        if flags.contains(.maskCommand) { mods.insert(.command) }
        if flags.contains(.maskAlternate) { mods.insert(.option) }
        if flags.contains(.maskShift) { mods.insert(.shift) }
        if flags.contains(.maskControl) { mods.insert(.control) }
        if flags.contains(.maskSecondaryFn) { mods.insert(.function) }
        return mods
    }

    // MARK: - Secure Input Detection
    //
    // When any app enables secure event input (e.g. a focused password field),
    // macOS withholds key events from ALL event taps system-wide, so our hotkeys
    // silently stop working. There's no notification for this, so we poll and
    // reflect the state in the menu bar instead of failing invisibly.

    func startSecureInputMonitoring() {
        updateSecureInputStatus()
        let timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            self?.updateSecureInputStatus()
        }
        // Keep firing while menus are open / during tracking loops.
        RunLoop.main.add(timer, forMode: .common)
        secureInputTimer = timer
    }

    func updateSecureInputStatus() {
        let (blocked, culprit) = Self.secureInputState()

        // Only log on transitions so we don't spam every tick.
        if blocked != lastSecureInputBlocked {
            if blocked {
                logger.warning("⚠️ Secure input active — hotkeys suppressed by \(culprit ?? "an unknown app", privacy: .public)")
            } else {
                logger.info("Secure input cleared — hotkeys active again")
            }
            lastSecureInputBlocked = blocked
        }

        if blocked {
            let who = culprit ?? "another app"
            statusMenuItem.title = "⚠️ Hotkeys blocked by \(who)"
            if let button = statusBarItem.button {
                button.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill",
                                       accessibilityDescription: "Hotkeys blocked")
                button.toolTip = "Hotkeys suppressed: \(who) has secure input enabled"
            }
        } else {
            statusMenuItem.title = "Status: Monitoring"
            if let button = statusBarItem.button {
                button.image = NSImage(systemSymbolName: "target", accessibilityDescription: "Focus Tool")
                button.toolTip = nil
            }
        }
    }

    /// Returns whether secure input is active and, if so, a human-readable name
    /// for the process holding it (resolved from `kCGSSessionSecureInputPID`).
    static func secureInputState() -> (blocked: Bool, culprit: String?) {
        guard IsSecureEventInputEnabled() else { return (false, nil) }

        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              let pidNumber = session["kCGSSessionSecureInputPID"] as? Int,
              pidNumber != 0 else {
            return (true, nil)
        }

        let pid = pid_t(pidNumber)
        if let app = NSRunningApplication(processIdentifier: pid) {
            return (true, app.localizedName ?? app.bundleIdentifier ?? "PID \(pid)")
        }
        // Holder has exited without releasing — the classic "stuck" state.
        return (true, "a closed app (PID \(pid); log out to clear)")
    }

    func loadConfig() {
        let path = NSString(string: "~/.switcher.conf").expandingTildeInPath
        do {
            let content = try String(contentsOfFile: path, encoding: .utf8)
            let lines = content.components(separatedBy: .newlines)
            
            self.hotkeys = lines.compactMap { line in
                if line.isEmpty || line.starts(with: "#") { return nil }
                return ConfigLoader.parseLine(line)
            }
            print("✅ Loaded \(hotkeys.count) entries.")
        } catch {
            print("❌ Config error: \(error.localizedDescription)")
        }
    }
    
    @objc func reloadConfigAction() {
        print("🔄 Reloading configuration file...")
        loadConfig()
        
        print("✅ Reload complete.")
    }
}

// Reuse your WindowManager class from before
class WindowManager {
    let logger = Logger(subsystem: "com.martonsoos.switcher", category: "WindowManager")

    func focusApp(named appName: String, windowTitle: String? = nil) {
        logger.info("Attempting to focus app: \(appName)")
        let apps = NSWorkspace.shared.runningApplications
        guard let targetApp = apps.first(where: { $0.localizedName == appName }) else { return }

        let appRef = AXUIElementCreateApplication(targetApp.processIdentifier)
        var windowList: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(appRef, kAXWindowsAttribute as CFString, &windowList)

        if result == .success, let windows = windowList as? [AXUIElement] {
            targetApp.activate(options: .activateAllWindows)
            
            if let targetTitle = windowTitle {
                for window in windows {
                    var title: CFTypeRef?
                    AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &title)
                    if let titleString = title as? String, titleString.contains(targetTitle) {
                        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
                        return
                    }
                }
            } else if let firstWindow = windows.first {
                AXUIElementPerformAction(firstWindow, kAXRaiseAction as CFString)
            }
        }
    }
}

// MARK: - Key Code Mapping
struct KeyMap {
    static let lookup: [String: UInt16] = [
        "A": 0, "S": 1, "D": 2, "F": 3, "H": 4, "G": 5, "Z": 6, "X": 7, "C": 8, "V": 9, "B": 11,
        "Q": 12, "W": 13, "E": 14, "R": 15, "Y": 16, "T": 17, "1": 18, "2": 19, "3": 20, "4": 21,
        "6": 22, "5": 23, "9": 25, "7": 26, "8": 28, "0": 29, "O": 31, "U": 32, "I": 34, "P": 35,
        "L": 37, "J": 38, "K": 40, "N": 45, "M": 46,
        "SPACE": 49, "RETURN": 36, "TAB": 48, "ESCAPE": 53
    ]
}

// MARK: - Simple Config Parser
struct HotkeyEntry {
    let app: String
    let keyCode: UInt16
    let modifiers: NSEvent.ModifierFlags
    let windowTitle: String?
}

class ConfigLoader {
    static func parseLine(_ line: String) -> HotkeyEntry? {
        let parts = line.components(separatedBy: ", ")
        var dict: [String: String] = [:]
        
        for part in parts {
            let pair = part.components(separatedBy: "=")
            if pair.count == 2 {
                let key = pair[0].trimmingCharacters(in: .whitespaces)
                let value = pair[1].trimmingCharacters(in: .whitespaces)
                                    .trimmingCharacters(in: CharacterSet(charactersIn: "\"[]"))
                dict[key] = value
            }
        }
        
        guard let appName = dict["app"],
              let keyChar = dict["key"]?.uppercased(),
              let code = KeyMap.lookup[keyChar] else { return nil }
        
        var flags: NSEvent.ModifierFlags = []
        if let modString = dict["modifiers"] {
            if modString.contains("command") || modString.contains("cmd") { flags.insert(.command) }
            if modString.contains("option") || modString.contains("alt") { flags.insert(.option) }
            if modString.contains("shift") { flags.insert(.shift) }
            if modString.contains("control") || modString.contains("ctrl") { flags.insert(.control) }
            if modString.contains("function") || modString.contains("fn") { flags.insert(.function) }
        }
        
        return HotkeyEntry(app: appName, keyCode: code, modifiers: flags, windowTitle: dict["window"])
    }
}
