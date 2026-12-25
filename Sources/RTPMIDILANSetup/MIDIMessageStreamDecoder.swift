import Foundation

/// Core MIDIの1パケットに含まれるMIDIバイト列を、完全なメッセージへ分ける。
///
/// Core MIDIは複数のMIDIメッセージを同じMIDIPacketへまとめることがあるが、
/// RTP-MIDIのMIDI listではメッセージ境界が必要になる。running statusと、
/// MIDIPacketをまたぐSysExもここで解決する。
struct MIDIMessageStreamDecoder {
    private var pendingTimestamp: UInt64 = 0
    private var runningStatus: UInt8?
    private var pendingStatus: UInt8?
    private var pendingData: [UInt8] = []
    private var pendingSysEx: [UInt8]?

    mutating func reset() {
        runningStatus = nil
        pendingStatus = nil
        pendingData.removeAll(keepingCapacity: true)
        pendingSysEx = nil
    }

    mutating func append(_ bytes: [UInt8]) -> [[UInt8]] {
        append(bytes, timestamp: 0).map(\.bytes)
    }

    mutating func append(_ bytes: [UInt8], timestamp: UInt64) -> [TimedMIDIMessage] {
        var messages: [TimedMIDIMessage] = []
        for byte in bytes {
            consume(byte, timestamp: timestamp, into: &messages)
        }
        return messages
    }

    private mutating func consume(_ byte: UInt8, timestamp: UInt64, into messages: inout [TimedMIDIMessage]) {
        // MIDI real-time messages may appear between any other bytes and do
        // not change running status or an in-progress SysEx.
        if byte >= 0xF8 {
            messages.append(TimedMIDIMessage(bytes: [byte], timestamp: timestamp))
            return
        }

        if pendingSysEx != nil {
            if byte < 0x80 {
                pendingSysEx?.append(byte)
                return
            }
            if byte == 0xF7 {
                pendingSysEx?.append(byte)
                if let pendingSysEx {
                    messages.append(TimedMIDIMessage(bytes: pendingSysEx, timestamp: pendingTimestamp))
                }
                self.pendingSysEx = nil
                return
            }
            if byte == 0xF0 {
                // A new SysEx start abandons an incomplete previous command.
                pendingSysEx = [byte]
                pendingTimestamp = timestamp
                pendingStatus = nil
                pendingData.removeAll(keepingCapacity: true)
                runningStatus = nil
                return
            }

            // A non-real-time status interrupts an incomplete SysEx. Preserve
            // the new status rather than inventing a terminator for the old
            // command.
            pendingSysEx = nil
        }

        if byte >= 0x80 {
            pendingTimestamp = timestamp
            beginStatus(byte)
            if byte == 0xF7 {
                // A stray EOX has no complete SysEx message to forward.
                return
            }
            if byte == 0xF4 || byte == 0xF5 || byte == 0xF6 {
                messages.append(TimedMIDIMessage(bytes: [byte], timestamp: timestamp))
            }
            return
        }

        guard let status = pendingStatus ?? runningStatus,
              let expected = dataLength(for: status) else {
            // Ignore data bytes until a valid status is received. This keeps
            // malformed input from becoming an invalid RTP-MIDI packet.
            return
        }

        if pendingStatus == nil {
            pendingTimestamp = timestamp
            pendingStatus = status
            pendingData.removeAll(keepingCapacity: true)
        }
        pendingData.append(byte)
        guard pendingData.count == expected else {
            return
        }

        messages.append(TimedMIDIMessage(bytes: [status] + pendingData, timestamp: pendingTimestamp))
        pendingStatus = nil
        pendingData.removeAll(keepingCapacity: true)
        if !isChannelVoice(status) {
            runningStatus = nil
        }
    }

    private mutating func beginStatus(_ status: UInt8) {
        pendingStatus = nil
        pendingData.removeAll(keepingCapacity: true)

        if status == 0xF0 {
            pendingSysEx = [status]
            runningStatus = nil
            return
        }

        pendingSysEx = nil
        if isChannelVoice(status) {
            runningStatus = status
            pendingStatus = status
        } else {
            runningStatus = nil
            pendingStatus = dataLength(for: status) == 0 ? nil : status
        }
    }

    private func isChannelVoice(_ status: UInt8) -> Bool {
        (0x80...0xEF).contains(status)
    }

    private func dataLength(for status: UInt8) -> Int? {
        switch status {
        case 0x80...0xEF:
            return (status & 0xE0) == 0xC0 ? 1 : 2
        case 0xF1, 0xF3:
            return 1
        case 0xF2:
            return 2
        case 0xF4, 0xF5, 0xF6, 0xF7, 0xF8...0xFF:
            return 0
        default:
            return nil
        }
    }
}
