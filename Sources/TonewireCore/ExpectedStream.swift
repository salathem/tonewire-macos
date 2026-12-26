// SPDX-License-Identifier: Apache-2.0
// Copyright 2026 The Tonewire authors

/// What a listener expects in one of its slots: from an announcement, or entered by hand
/// (SPEC section 4).
///
/// The format has no default on purpose. In the wrong one, sound is noise at full level
/// (SPEC section 2), so somebody must have named it.
public struct ExpectedStream: Equatable, Sendable {
    /// L24 or L16, never anything else.
    public let format: SampleFormat
    public let channels: Int
    /// `nil`: entered by hand, so nobody has announced a payload type.
    private let announced: Announced?

    private struct Announced: Equatable, Sendable {
        let payloadType: UInt8
        let source: UInt32
        /// The description offers no other format.
        let isOnlyFormat: Bool
    }

    /// Entered by hand. The payload type is then the one that arrives.
    ///
    /// `nil`: we cannot play that. We can play L24 and L16 with 1 to 8 channels.
    public init?(format: SampleFormat, channels: Int) {
        self.init(format, channels, nil)
    }

    /// `source` is the address that the announcement names as its source.
    ///
    /// `nil`: we cannot play that. We can play L24 and L16 with 1 to 8 channels, at 48 kHz.
    public init?(_ stream: Announcement.Stream, announcedBy source: UInt32) {
        guard stream.rate == FrameTime.rate else { return nil }
        self.init(stream.format, stream.channels, Announced(
            payloadType: stream.payloadType, source: source, isOnlyFormat: stream.offeredFormats == 1))
    }

    private init?(_ format: SampleFormat, _ channels: Int, _ announced: Announced?) {
        guard [.l24, .l16].contains(format), (1...ReceivedStream.channelLimit).contains(channels)
        else { return nil }
        self.format = format
        self.channels = channels
        self.announced = announced
    }

    /// The announcement says otherwise.
    func isUnannounced(_ payloadType: UInt8) -> Bool {
        announced.map { $0.payloadType != payloadType } ?? false
    }

    /// May this packet belong to the stream at all?
    ///
    /// Some talkers announce one payload type and send another. That is allowed only if it is clear which
    /// format is meant and who sends (SPEC section 2). The third condition, that the packets really look
    /// like this format, is up to `StreamProbe`.
    func allows(_ payloadType: UInt8, from source: UInt32) -> Bool {
        guard let announced, payloadType != announced.payloadType else { return true }
        return announced.isOnlyFormat && source == announced.source
    }
}
