// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

import Darwin
import Dispatch
import Foundation
import notify
import Synchronization

/// Makes sure that only one Tonewire of this user runs: two of them would send the same sound twice.
///
/// Whoever holds a lock on a file is the one. The system lets go of it as soon as the program ends, however
/// that happens. Everything else is only a message to the one that runs.
public final class OnlyOne: Sendable {
    /// Why somebody wants to run.
    public enum Start: Sendable {
        /// Somebody has opened the app. If it already runs, that one shows its window.
        case byHand
        /// macOS starts it at login, and again after a crash. It can only do that with the one it has
        /// started. So this one always takes over.
        case byLaunchd
        /// The one that runs is about to end, and this one goes on.
        case afterwards
    }

    public enum Answer: Equatable, Sendable {
        /// It is the only one. `hadWindow`: the one before had its window open.
        case goOn(hadWindow: Bool)
        /// Another one runs.
        case leave
    }

    /// Whoever hangs for so long does not send properly any more either.
    static let patience = 10.0
    private static let askAgainAfter = 1.0
    static let successorPatience = 30.0
    /// Perhaps the one that runs is just ending.
    private static let shortPatience = 1.5

    private let file: URL
    private let name: String
    private let descriptor = Mutex<Int32?>(nil)
    private let tokens = Mutex<[Int32]>([])
    private let queue = DispatchQueue(label: "org.tonewire.only")

    /// `name` stands for all programs that must not run at the same time.
    public init(folder: URL, name: String = "org.tonewire.mac") {
        file = folder.appending(path: "running")
        // Only programs of this user may use names that begin like this.
        self.name = "user.uid.\(getuid()).\(name)"
    }

    deinit { release(hasWindow: false) }

    /// May take some seconds. If somebody else runs, that one is told what this one wants. After `goOn`
    /// nobody else gets the same answer until this program ends, or `release`.
    public func claim(
        _ start: Start, patience: Double? = nil, end: (_ process: pid_t) -> Void = { kill($0, SIGKILL) }
    ) -> Answer {
        if let hadWindow = lock() { return .goOn(hadWindow: hadWindow) }
        if start == .byHand { tell(.show) }
        let began = ContinuousClock.now
        let patience = Duration.seconds(patience ?? {
            switch start {
            case .byHand: Self.shortPatience
            case .byLaunchd: Self.patience
            case .afterwards: Self.successorPatience
            }
        }())
        var asked: ContinuousClock.Instant?
        var hasEnded = false
        while true {
            let now = ContinuousClock.now
            // More than once: perhaps the other one has just begun, and does not listen yet.
            if start == .byLaunchd, asked.map({ now - $0 > .seconds(Self.askAgainAfter) }) ?? true {
                asked = now
                tell(.handOver)
            }
            if let hadWindow = lock() { return .goOn(hadWindow: hadWindow) }
            if now - began > patience {
                guard start == .byLaunchd else { return .leave }
                // It holds the lock, so this really is its number.
                if !hasEnded, let process = holder { end(process) }
                hasEnded = true
            }
            usleep(50_000)
        }
    }

    /// Somebody else, whom `start` starts, should be the one from now on, with its window open. `false`:
    /// nobody has come, and this one is still the only one.
    public func leave(to start: () -> Bool, hasWindow: Bool = true, patience: Double = 5) -> Bool {
        release(hasWindow: hasWindow)
        let began = ContinuousClock.now
        if start() {
            while ContinuousClock.now - began < .seconds(patience) {
                usleep(100_000)
                guard lock() != nil else { return true }
                release(hasWindow: hasWindow)
            }
        }
        return lock() == nil
    }

    /// From now on both are called when another program wants it, on any thread. After `handOver` it must
    /// stop and call `release`.
    public func listen(show: @escaping @Sendable () -> Void, handOver: @escaping @Sendable () -> Void) {
        for (message, does) in [(Message.show, show), (.handOver, handOver)] {
            var token: Int32 = 0
            let status = notify_register_dispatch(full(message), &token, queue) { _ in does() }
            if status == UInt32(NOTIFY_STATUS_OK) { tokens.withLock { $0.append(token) } }
        }
    }

    /// Lets the next one go on.
    public func release(hasWindow: Bool) {
        for token in tokens.withLock({ tokens in
            defer { tokens = [] }
            return tokens
        }) { notify_cancel(token) }
        descriptor.withLock { descriptor in
            guard let old = descriptor else { return }
            Self.write(hasWindow ? "window" : "", to: old)
            // Closing alone is not always enough: a program that is just being started has a copy of it for a
            // moment.
            flock(old, LOCK_UN)
            close(old)
            descriptor = nil
        }
    }

    // MARK: - Messages

    private enum Message: String { case show, handOver }

    private func full(_ message: Message) -> String { "\(name).\(message.rawValue)" }
    private func tell(_ message: Message) { notify_post(full(message)) }

    // MARK: - The lock

    /// `nil`: somebody else has it. Otherwise whether the last one had its window open.
    private func lock() -> Bool? {
        descriptor.withLock { descriptor -> Bool? in
            if descriptor != nil { return false }
            try? FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            let new = open(file.path(percentEncoded: false), O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
            // Without a file nobody can know. Better two that send than none at all.
            guard new >= 0 else { return false }
            guard flock(new, LOCK_EX | LOCK_NB) == 0 else {
                close(new)
                return nil
            }
            let last = Self.read(new)
            Self.write("\(getpid())", to: new)
            descriptor = new
            return last == "window"
        }
    }

    private var holder: pid_t? {
        let reader = open(file.path(percentEncoded: false), O_RDONLY | O_CLOEXEC)
        guard reader >= 0 else { return nil }
        defer { close(reader) }
        return pid_t(Self.read(reader)).flatMap { $0 > 1 ? $0 : nil }
    }

    private static func read(_ descriptor: Int32) -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let count = pread(descriptor, &bytes, bytes.count, 0)
        return String(decoding: bytes.prefix(max(0, count)), as: UTF8.self)
    }

    private static func write(_ text: String, to descriptor: Int32) {
        ftruncate(descriptor, 0)
        _ = pwrite(descriptor, text, text.utf8.count, 0)
    }
}
