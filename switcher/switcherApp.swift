//
//  switcherApp.swift
//  switcher
//
//  Created by Marton Soos on 21/01/2026.
//

import SwiftUI
import AppKit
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
    var hotkeys: [HotkeyEntry] = []
    let windowManager = WindowManager()
    
    func applicationDidFinishLaunching(_ notification: Notification) {
        // 1. Create the Menu Bar Item
        statusBarItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusBarItem.button {
            button.image = NSImage(systemSymbolName: "target", accessibilityDescription: "Focus Tool")
        }
        
        setupMenu()
        loadConfig()
        startGlobalMonitor()
    }

    func setupMenu() {
        let menu = NSMenu()
        menu.addItem(NSMenuItem(title: "Status: Monitoring...", action: nil, keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        let reloadItem = NSMenuItem(title: "Reload Config", action: #selector(reloadConfigAction), keyEquivalent: "r")
        menu.addItem(reloadItem)
        menu.addItem(NSMenuItem(title: "Quit", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusBarItem.menu = menu
    }

    func startGlobalMonitor() {
        logger.info("Starting global monitor")

        // Monitor for Cmd + Opt + Shift + G
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            let currentMods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)

            for entry in self.hotkeys {
                if event.keyCode == entry.keyCode && currentMods == entry.modifiers {
                    self.windowManager.focusApp(named: entry.app, windowTitle: entry.windowTitle)
                }
            }
        }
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
