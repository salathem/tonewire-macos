// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation

/// Where the `Setup` is stored: one file that a person can read.
public struct SetupStore: Sendable {
    public enum Stored: Equatable, Sendable {
        case nothing
        /// There is a file, but nothing can be done with it. Somebody has to set it up again.
        case unreadable
        case setup(Setup)
    }

    /// Something could not be written.
    public struct Failure: Error {}

    public let folder: URL
    private var file: URL { folder.appending(path: "setup.json") }
    /// The one before the last change.
    private var previous: URL { folder.appending(path: "setup.previous.json") }
    private var version: URL { folder.appending(path: "announced") }
    private var newName: URL { folder.appending(path: "new-name") }

    public init(folder: URL) { self.folder = folder }

    /// In the library of this user.
    public static var usual: SetupStore {
        SetupStore(
            folder: .applicationSupportDirectory.appending(path: "Tonewire", directoryHint: .isDirectory))
    }

    public func load() -> Stored {
        do {
            return .setup(try JSONDecoder().decode(Setup.self, from: try Data(contentsOf: file)))
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            return .nothing
        } catch { return .unreadable }
    }

    /// Whatever was there before, readable or not, stays beside it as a copy.
    public func save(_ setup: Setup) throws(Failure) {
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let new = try encoder.encode(setup)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if let old = try? Data(contentsOf: file) {
                if old == new { return }
                try old.write(to: previous, options: .atomic)
            }
            // Either all of it or nothing, even if the power fails right now.
            try new.write(to: file, options: .atomic)
        } catch { throw Failure() }
    }

    /// Somebody has given a name, but the card does not have it yet. Perhaps the card is only installed
    /// later.
    var hasNewName: Bool {
        get { FileManager.default.fileExists(atPath: newName.path(percentEncoded: false)) }
        nonmutating set {
            if newValue {
                try? Data().write(to: newName)
            } else {
                try? FileManager.default.removeItem(at: newName)
            }
        }
    }

    /// The highest version that was ever announced, see `OwnStream`. In a file of its own, so that a mere
    /// restart never touches the setup. If it is lost, it nearly always works without.
    var lastVersion: UInt64 {
        get {
            (try? String(contentsOf: version, encoding: .utf8)).flatMap {
                UInt64($0.trimming { $0.isWhitespace })
            } ?? 0
        }
        nonmutating set { try? Data("\(newValue)\n".utf8).write(to: version, options: .atomic) }
    }
}

extension String {
    func trimming(_ isUnwanted: (Character) -> Bool) -> String {
        guard let first = firstIndex(where: { !isUnwanted($0) }),
            let last = lastIndex(where: { !isUnwanted($0) })
        else { return "" }
        return String(self[first...last])
    }
}
