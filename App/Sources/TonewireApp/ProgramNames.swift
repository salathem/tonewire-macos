// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import AppKit
import TonewireEngine

/// How a person calls the programs that play.
final class ProgramNames {
    private var known: [Program: String] = [:]

    /// All of them in one text, without repetitions.
    func text(_ programs: [Program]) -> String {
        var names: [String] = []
        for program in programs {
            let name = known[program] ?? Self.name(program) ?? Words.someProgram.text
            known[program] = name
            if !names.contains(name) { names.append(name) }
        }
        // Numbers of processes come back one day.
        if known.count > 100 { known = [:] }
        return names.isEmpty ? Words.someProgram.text : names.formatted(.list(type: .and))
    }

    private static func name(_ program: Program) -> String? {
        // Many programs play through a helper: `org.example.player.helper` belongs to `org.example.player`.
        var parts = program.bundle?.split(separator: ".") ?? []
        while parts.count > 2 {
            if let app = NSWorkspace.shared.urlForApplication(
                withBundleIdentifier: parts.joined(separator: "."))
            {
                return FileManager.default.displayName(atPath: app.path(percentEncoded: false)).without(
                    ".app")
            }
            parts.removeLast()
        }
        return NSRunningApplication(processIdentifier: program.process)?.localizedName
    }
}

extension String {
    fileprivate func without(_ ending: String) -> String {
        hasSuffix(ending) ? String(dropLast(ending.count)) : self
    }
}
