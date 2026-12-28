// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import AppKit
import TonewireEngine

/// The icon in the menu bar. **One click shows the window, at once and always.** The menu is for the other
/// button.
final class StatusIcon: NSObject {
    /// What somebody wants who clicks on it.
    enum Click { case window, menu }

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu: NSMenu
    private let symbol: (Light) -> String
    private let show: () -> Void
    private var shown: (light: Light, title: String)?

    /// - Parameters:
    ///   - menu: Its delegate fills it whenever it opens.
    ///   - symbol: The name of a picture for every light.
    ///   - show: Shows the window.
    init(_ menu: NSMenu, symbol: @escaping (Light) -> String, show: @escaping () -> Void) {
        (self.menu, self.symbol, self.show) = (menu, symbol, show)
        super.init()
        guard let button = item.button else { return }
        (button.target, button.action) = (self, #selector(press))
        button.sendAction(on: [.leftMouseUp, .rightMouseDown])
        // A screen reader has only one way to press something.
        button.setAccessibilityCustomActions([
            NSAccessibilityCustomAction(name: Words.iconMenu.text) { [weak self] in
                self?.showMenu()
                return true
            },
        ])
    }

    static func meaning(of event: NSEvent?) -> Click {
        switch event?.type {
        case .rightMouseDown, .rightMouseUp: .menu
        case .leftMouseDown, .leftMouseUp: event?.modifierFlags.contains(.control) == true ? .menu : .window
        // With the keyboard, or with a screen reader.
        default: .window
        }
    }

    @objc private func press() {
        switch Self.meaning(of: NSApp.currentEvent) {
        case .window: show()
        case .menu: showMenu()
        }
    }

    /// As long as it has a menu, macOS opens that with every click, and nobody else hears about it. So it
    /// only has one while it is open.
    private func showMenu() {
        item.menu = menu
        item.button?.performClick(nil)
        item.menu = nil
    }

    func show(_ light: Light, _ title: String) {
        guard let button = item.button, shown?.light != light || shown?.title != title else { return }
        shown = (light, title)
        button.toolTip = "Tonewire: \(title)\n\(Words.iconHint.text)"
        button.image = NSImage(
            systemSymbolName: symbol(light), accessibilityDescription: "Tonewire: \(title)")
        button.image?.isTemplate = true
    }
}

extension NSWindow {
    /// Brings it in front of everybody, wherever it is: closed, covered, in the Dock, hidden or on another
    /// desktop. If it is already there, it stays.
    ///
    /// `comeForward`: only tests do something else, because they must never take the screen from anybody.
    func present(
        comeForward: () -> Void = {
            NSApp.unhide(nil)
            NSApp.activate()
        }
    ) {
        // Not where it was last, but where somebody is now.
        collectionBehavior.insert(.moveToActiveSpace)
        if isMiniaturized { deminiaturize(nil) }
        comeForward()
        makeKeyAndOrderFront(nil)
        // Sometimes macOS does not let a program come to the front. The window should be seen all the same.
        orderFrontRegardless()
    }
}
