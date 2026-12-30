// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Foundation

/// A file that says what has happened, one line for each event. For whoever has to find out later why
/// something did not work. Never more than two files of about one megabyte.
///
/// **Nobody waits for it,** and no real-time thread ever comes here. Nothing private is in it: no names of
/// streams or people, and no hardware addresses.
public final class Diary: Sendable {
    /// Two of them, the one before is `Tonewire.old.log`.
    static let limit = 1_000_000

    public let file: URL
    private var old: URL { file.deletingPathExtension().appendingPathExtension("old.log") }
    private let queue = DispatchQueue(label: "org.tonewire.diary", qos: .utility)
    private let limit: Int

    public convenience init(folder: URL) { self.init(folder: folder, limit: Self.limit) }

    init(folder: URL, limit: Int) {
        file = folder.appending(path: "Tonewire.log")
        self.limit = limit
    }

    /// Where a person looks for it.
    public static var usual: Diary {
        Diary(folder: .libraryDirectory.appending(path: "Logs/Tonewire", directoryHint: .isDirectory))
    }

    /// Returns at once. If it cannot be written, nobody is told: everything else is more important.
    public func write(_ text: String, at date: Date = Date()) {
        queue.async { [self] in
            let line = Data("\(Self.time(date))  \(text)\n".utf8)
            let folder = file.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            if let size = try? FileManager.default.attributesOfItem(
                atPath: file.path(percentEncoded: false))[.size] as? Int, size + line.count > limit
            {
                try? FileManager.default.removeItem(at: old)
                try? FileManager.default.moveItem(at: file, to: old)
            }
            guard let handle = try? FileHandle(forWritingTo: file) else {
                try? line.write(to: file)
                return
            }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: line)
            try? handle.close()
        }
    }

    /// Until everything is written. Only before the program ends.
    public func finish() { queue.sync {} }

    /// As the clock on the wall shows it, and the same in every country.
    static func time(_ date: Date) -> String {
        date.formatted(
            .iso8601.year().month().day().dateTimeSeparator(.space).time(includingFractionalSeconds: false)
                .timeZone(separator: .omitted))
    }
}
