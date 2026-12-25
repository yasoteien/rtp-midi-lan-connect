import Darwin
import Foundation

struct TimedMIDIMessage: Equatable {
    let bytes: [UInt8]
    // Core MIDI host ticks, retained until actual network submission.
    let timestamp: UInt64
}

struct PendingMIDI {
    private var messages: [TimedMIDIMessage] = []
    mutating func append(_ incoming: [TimedMIDIMessage]) {
        messages.append(contentsOf: incoming.prefix(max(0, 256 - messages.count)))
    }
    mutating func removeAll() { messages.removeAll() }
    mutating func drain() -> [TimedMIDIMessage] {
        let result = messages
        messages.removeAll()
        return result
    }
}

struct RTPMIDIClock {
    // Core MIDIは予約された時刻ちょうどに渡してくるため、ここで足さないと余裕が生まれない。
    static let playoutLatencyTicks: UInt32 = 1_000 // 100 ms; media only, never CK.
    let startNanoseconds: UInt64
    let numerator: UInt32
    let denominator: UInt32

    init(startNanoseconds: UInt64) {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        self.init(startNanoseconds: startNanoseconds, numerator: info.numer, denominator: info.denom)
    }

    init(startNanoseconds: UInt64, numerator: UInt32, denominator: UInt32) {
        precondition(denominator > 0)
        self.startNanoseconds = startNanoseconds
        self.numerator = numerator
        self.denominator = denominator
    }

    /// 起動からの時間（100マイクロ秒単位）。32ビットに収まるのは約5日なので、時計合わせには64ビットのまま使う。
    func ticks(nanoseconds: UInt64) -> UInt64 {
        nanoseconds >= startNanoseconds ? (nanoseconds - startNanoseconds) / 100_000 : 0
    }

    func timestamp(hostTime: UInt64, nowNanoseconds: UInt64, latencyTicks: UInt32 = playoutLatencyTicks) -> UInt32 {
        // Full-width multiplication avoids overflowing host ticks * timebase numerator.
        let product = hostTime.multipliedFullWidth(by: UInt64(numerator))
        let hostNS = UInt64(denominator).dividingFullWidth(product).quotient
        let due = hostTime == 0 ? nowNanoseconds : max(hostNS, nowNanoseconds)
        let elapsed = due >= startNanoseconds ? due - startNanoseconds : 0
        return UInt32(truncatingIfNeeded: elapsed / 100_000) &+ latencyTicks
    }
}

enum MIDIPacketizer {
    static func packets(_ messages: [TimedMIDIMessage]) -> [TimedMIDIMessage] {
        // 同じCore MIDI timestampから来た短いメッセージは、RTP-MIDIの
        // modified delta=0を挟んで1つのMIDI listへまとめる。これにより、
        // 曲頭のProgram Change/CCを大量のUDP datagramへ分散させない。
        var result: [TimedMIDIMessage] = []
        var timestamp: UInt64?
        var shortMessages: [[UInt8]] = []
        var shortListLength = 0

        func flushShortMessages() {
            guard !shortMessages.isEmpty else {
                return
            }
            let midiList = RTPMIDICodec.midiList(messages: shortMessages)
            result.append(TimedMIDIMessage(bytes: midiList, timestamp: timestamp!))
            shortMessages.removeAll(keepingCapacity: true)
            shortListLength = 0
        }

        for message in messages where !message.bytes.isEmpty {
            if timestamp != message.timestamp { flushShortMessages() }
            timestamp = message.timestamp
            let bytes = message.bytes
            let chunks = sysexChunksIfNeeded(bytes)
            guard bytes.first != 0xF0 else {
                flushShortMessages()
                for chunk in chunks {
                    result.append(TimedMIDIMessage(bytes: chunk, timestamp: message.timestamp))
                }
                continue
            }

            let additionalLength = bytes.count + (shortMessages.isEmpty ? 0 : 1)
            if shortListLength + additionalLength > RTPMIDICodec.maximumMIDIBytesPerPacket {
                flushShortMessages()
            }
            shortMessages.append(bytes)
            shortListLength += bytes.count + (shortMessages.count == 1 ? 0 : 1)
        }
        flushShortMessages()
        return result
    }

    private static func sysexChunksIfNeeded(_ bytes: [UInt8]) -> [[UInt8]] {
        guard bytes.count > RTPMIDICodec.maximumMIDIBytesPerPacket,
              bytes.first == 0xF0,
              bytes.last == 0xF7 else {
            return [bytes]
        }

        let body = Array(bytes.dropFirst().dropLast())
        let chunkSize = RTPMIDICodec.maximumMIDIBytesPerPacket - 2
        guard chunkSize > 0 else {
            return [bytes]
        }

        var result: [[UInt8]] = []
        var offset = 0
        var first = true
        while offset < body.count {
            let end = min(offset + chunkSize, body.count)
            let isLast = end == body.count
            var chunk: [UInt8] = [first ? 0xF0 : 0xF7]
            chunk.append(contentsOf: body[offset..<end])
            chunk.append(isLast ? 0xF7 : 0xF0)
            result.append(chunk)
            first = false
            offset = end
        }
        return result
    }

}
