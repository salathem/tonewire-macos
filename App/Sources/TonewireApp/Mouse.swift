// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import AppKit

/// Knows when the mouse went down last. Whoever acts on a click can then tell what was before it.
///
/// It only looks at events that this program gets anyway, and passes all of them on.
final class Mouse {
    /// How somebody has pressed a button.
    enum Click: Equatable {
        /// With the mouse, which went down at this time. In seconds, on the clock of `now`.
        case mouse(down: TimeInterval)
        /// With the keyboard or a screen reader.
        case other
    }

    /// Of the last time that nobody has asked about yet.
    private var down: TimeInterval?
    private var monitor: Any?

    /// The clock that all events carry too.
    static var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Once, at the beginning.
    func watch() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            // Some programs make clicks without any time.
            self?.down = event.timestamp > 0 ? event.timestamp : Self.now
            return event
        }
    }

    /// Ask only while a button is acting. Every time the mouse goes down counts for one click at most.
    func takeClick() -> Click {
        defer { down = nil }
        switch NSApp?.currentEvent?.type {
        case .leftMouseUp, .leftMouseDown: return down.map(Click.mouse) ?? .other
        default: return .other
        }
    }
}
