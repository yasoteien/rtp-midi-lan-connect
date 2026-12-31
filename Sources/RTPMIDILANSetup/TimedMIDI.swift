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

/// 予約された時刻より早く受け取ったMIDIを、送ってよくなるまで時刻の順に持つ。
///
/// 出力先に早め受け取り（kMIDIPropertyAdvanceScheduleTimeMuSec）を設定すると、音楽アプリが送った物は
/// どれだけ先の予約でもすぐ届く。先に送り過ぎると停止や曲の移動が効くまでが長くなるので、ここで幅をそろえる。
struct HeldMIDI {
    /// 鳴らす時刻のどれだけ前に送るか。この分が、Wi-Fiの遅れを吸収する余裕に加わる。
    /// 送った音は取り消せないので、停止が効くまでの時間も同じだけ延びる。Retro MIDI Playerは250ms先まで
    /// 20msごとに予約するので、230msまでなら必ず間に合う。
    static let leadNanoseconds: UInt64 = 230_000_000

    private var items: [(due: UInt64, bytes: [UInt8], timestamp: UInt64)] = []

    /// `due` は鳴らす時刻（ns）。同じ時刻の物は届いた順のまま。
    mutating func add(_ bytes: [UInt8], timestamp: UInt64, due: UInt64) {
        let index = items.lastIndex { $0.due <= due }.map { $0 + 1 } ?? 0
        items.insert((due, bytes, timestamp), at: index)
    }

    mutating func release(now: UInt64) -> [(bytes: [UInt8], timestamp: UInt64)] {
        let ready = items.prefix { $0.due <= now + Self.leadNanoseconds }
        items.removeFirst(ready.count)
        return ready.map { ($0.bytes, $0.timestamp) }
    }

    /// 次に送る物が出る時刻（ns）。
    var nextRelease: UInt64? { items.first.map { $0.due - min($0.due, Self.leadNanoseconds) } }

    mutating func removeAll() { items.removeAll() }

    /// 「今すぐ」の All Sound Off・All Notes Off が来たチャンネル。音楽アプリが停止や曲の移動で送る。
    static func silencedChannels(_ bytes: [UInt8]) -> Set<UInt8> {
        var decoder = MIDIMessageStreamDecoder()
        return Set(decoder.append(bytes).filter { $0.count == 3 && $0[0] & 0xF0 == 0xB0 && ($0[1] == 120 || $0[1] == 123) }
            .map { $0[0] & 0x0F })
    }

    /// 消音したチャンネルの、まだ送っていない物を捨てる。残すと消音の後に鳴り始め、止める命令が来ない。
    /// アプリの予約の取り消し（MIDIFlushOutput）は、こちらが受け取った物には効かない。
    mutating func discard(channels: Set<UInt8>) {
        guard !channels.isEmpty else {
            return
        }
        items = items.compactMap { item in
            guard let first = item.bytes.first, (0x80..<0xF0).contains(first) else {
                return item // SysExとその続き
            }
            var decoder = MIDIMessageStreamDecoder()
            let kept = decoder.append(item.bytes).filter { $0[0] >= 0xF0 || !channels.contains($0[0] & 0x0F) }
            return kept.isEmpty ? nil : (item.due, Array(kept.joined()), item.timestamp)
        }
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

    func nanoseconds(hostTime: UInt64) -> UInt64 {
        // Full-width multiplication avoids overflowing host ticks * timebase numerator.
        let product = hostTime.multipliedFullWidth(by: UInt64(numerator))
        // 遠すぎる時刻は表せる一番先とみなす。
        guard product.high < UInt64(denominator) else { return .max }
        return UInt64(denominator).dividingFullWidth(product).quotient
    }

    func timestamp(hostTime: UInt64, nowNanoseconds: UInt64, latencyTicks: UInt32 = playoutLatencyTicks) -> UInt32 {
        let hostNS = nanoseconds(hostTime: hostTime)
        // 受け取りが遅れても、本来の時刻に余裕を足す。今の時刻に足すと、Macの詰まりがそのまま音の遅れになる。
        // 余裕を使い切るほど古い時刻は「すぐ鳴らす」と同じなので、それより前へは戻さない。
        let margin = UInt64(latencyTicks) * 100_000
        let oldest = nowNanoseconds > margin ? nowNanoseconds - margin : 0
        let due = hostTime == 0 ? nowNanoseconds : max(hostNS, oldest)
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
