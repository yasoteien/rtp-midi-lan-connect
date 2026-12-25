import Foundation

enum RTPMIDICodec {
    static let signature: UInt16 = 0xFFFF
    static let protocolVersion: UInt32 = 2
    static let payloadType: UInt8 = 0x61
    static let maximumMIDIBytesPerPacket = 1_200

    static func invitation(token: UInt32, ssrc: UInt32, name: String) -> Data {
        control(command: 0x494E, token: token, ssrc: ssrc, name: name)
    }

    static func goodbye(token: UInt32, ssrc: UInt32) -> Data {
        var result = Data()
        appendUInt16(signature, to: &result)
        appendUInt16(0x4259, to: &result)
        appendUInt32(protocolVersion, to: &result)
        appendUInt32(token, to: &result)
        appendUInt32(ssrc, to: &result)
        return result
    }

    static func clock(
        ssrc: UInt32,
        count: UInt8,
        t1: UInt64,
        t2: UInt64 = 0,
        t3: UInt64 = 0
    ) -> Data {
        var result = Data()
        appendUInt16(signature, to: &result)
        appendUInt16(0x434B, to: &result)
        appendUInt32(ssrc, to: &result)
        result.append(count)
        result.append(contentsOf: [0, 0, 0])
        appendUInt64(t1, to: &result)
        appendUInt64(t2, to: &result)
        appendUInt64(t3, to: &result)
        return result
    }

    static func dataPacket(
        sequence: UInt16,
        timestamp: UInt32,
        ssrc: UInt32,
        midi: [UInt8]
    ) -> Data {
        precondition(!midi.isEmpty)
        precondition(midi.count <= 0x0FFF)

        var result = Data([0x80, payloadType])
        appendUInt16(sequence, to: &result)
        appendUInt32(timestamp, to: &result)
        appendUInt32(ssrc, to: &result)
        if midi.count < 16 {
            result.append(UInt8(midi.count))
        } else {
            result.append(0x80 | UInt8((midi.count >> 8) & 0x0F))
            result.append(UInt8(midi.count & 0xFF))
        }
        result.append(contentsOf: midi)
        return result
    }

    /// Encode complete MIDI messages into one RTP-MIDI command list.
    ///
    /// The first command starts immediately after the MIDI-list header. Every
    /// following command is preceded by its modified MIDI delta time. The
    /// LAN bridge receives messages from one Core MIDI timestamp at a time,
    /// so the inter-command delta is zero here.
    static func midiList(messages: [[UInt8]]) -> [UInt8] {
        precondition(!messages.isEmpty)

        var result: [UInt8] = []
        result.reserveCapacity(
            messages.reduce(0) { $0 + $1.count } + max(0, messages.count - 1)
        )
        for (index, message) in messages.enumerated() {
            precondition(!message.isEmpty)
            if index > 0 {
                result.append(0)
            }
            result.append(contentsOf: message)
        }
        return result
    }

    private static func control(
        command: UInt16,
        token: UInt32,
        ssrc: UInt32,
        name: String
    ) -> Data {
        var result = Data()
        appendUInt16(signature, to: &result)
        appendUInt16(command, to: &result)
        appendUInt32(protocolVersion, to: &result)
        appendUInt32(token, to: &result)
        appendUInt32(ssrc, to: &result)
        result.append(contentsOf: name.utf8)
        result.append(0)
        return result
    }

    private static func appendUInt16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        data.append(UInt8((value >> 24) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8(value & 0xFF))
    }

    private static func appendUInt64(_ value: UInt64, to data: inout Data) {
        appendUInt32(UInt32((value >> 32) & 0xFFFF_FFFF), to: &data)
        appendUInt32(UInt32(value & 0xFFFF_FFFF), to: &data)
    }
}
