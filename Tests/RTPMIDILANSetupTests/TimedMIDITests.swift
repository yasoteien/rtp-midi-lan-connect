import XCTest
@testable import RTPMIDILANSetup

final class TimedMIDITests: XCTestCase {
    func testHostConversionAndImmediateFallback() {
        let clock = RTPMIDIClock(startNanoseconds: 1_000_000_000, numerator: 125, denominator: 3)
        XCTAssertEqual(clock.timestamp(hostTime: 30_000_000, nowNanoseconds: 1_100_000_000), 3_500)
        XCTAssertEqual(clock.timestamp(hostTime: 0, nowNanoseconds: 1_100_000_000), 2_000)
        // 100ms遅れて受け取った音は、余裕を使い切って「今」鳴らす。
        XCTAssertEqual(clock.timestamp(hostTime: 24_000_000, nowNanoseconds: 1_100_000_000), 1_000)
        XCTAssertEqual(clock.timestamp(hostTime: 0, nowNanoseconds: 1_100_000_000, latencyTicks: 0), 1_000)
    }

    func testHeldMIDIIsReleasedEarlyAndInOrder() {
        var held = HeldMIDI()
        held.add([1], timestamp: 1, due: 1_000_000_000)
        held.add([2], timestamp: 2, due: 1_000_000_000)
        held.add([3], timestamp: 3, due: 5_000_000_000)
        held.add([4], timestamp: 0, due: 0) // 「今すぐ」は、先の予約を待たない
        XCTAssertEqual(held.release(now: 700_000_000).map(\.bytes), [[4]])
        XCTAssertEqual(held.nextRelease, 770_000_000)
        XCTAssertEqual(held.release(now: 770_000_000).map(\.bytes), [[1], [2]])
        XCTAssertEqual(held.nextRelease, 4_770_000_000)
        held.removeAll()
        XCTAssertNil(held.nextRelease)
        let clock = RTPMIDIClock(startNanoseconds: 0, numerator: 125, denominator: 3)
        XCTAssertEqual(clock.nanoseconds(hostTime: .max), .max)
    }

    func testFullWidthConversionAndRTPWrap() {
        let ticks: UInt64 = 200_000_000_000_000_000
        let ns: UInt64 = 8_333_333_333_333_333_333
        let clock = RTPMIDIClock(startNanoseconds: ns - 100_000, numerator: 125, denominator: 3)
        XCTAssertEqual(clock.timestamp(hostTime: ticks, nowNanoseconds: ns - 1), 1_001)
        let wrap = RTPMIDIClock(startNanoseconds: 0, numerator: 1, denominator: 1)
        XCTAssertEqual(wrap.timestamp(hostTime: 0, nowNanoseconds: UInt64(UInt32.max) * 100_000), 999)
    }

    func testPacketBoundariesAndPendingTimestamps() {
        let messages = [
            TimedMIDIMessage(bytes: [0x90, 60, 100], timestamp: 10),
            TimedMIDIMessage(bytes: [0xC0, 1], timestamp: 10),
            TimedMIDIMessage(bytes: [0x80, 60, 0], timestamp: 20),
            TimedMIDIMessage(bytes: [0xC0, 2], timestamp: 10),
        ]
        var pending = PendingMIDI()
        pending.append(Array(messages.prefix(2)))
        pending.append(Array(messages.suffix(2)))
        let drained = pending.drain()
        XCTAssertEqual(drained, messages)
        XCTAssertEqual(pending.drain(), [])
        let packets = MIDIPacketizer.packets(drained)
        XCTAssertEqual(packets.map(\.timestamp), [10, 20, 10])
        XCTAssertEqual(packets[0].bytes, [0x90, 60, 100, 0, 0xC0, 1])
        let clock = RTPMIDIClock(startNanoseconds: 0, numerator: 1, denominator: 1)
        XCTAssertEqual(clock.timestamp(hostTime: drained[0].timestamp, nowNanoseconds: 100_000), 1_000)
    }

    /// Macが詰まって受け取りが遅れても、余裕の範囲なら鳴らす時刻は変わらない。
    func testLateDeliveryDoesNotDelayTheNote() {
        let clock = RTPMIDIClock(startNanoseconds: 0, numerator: 1, denominator: 1)
        let host: UInt64 = 5_000_000_000
        for late: UInt64 in [0, 50_000, 30_000_000, 99_000_000] {
            XCTAssertEqual(clock.timestamp(hostTime: host, nowNanoseconds: host + late), 51_000)
        }
        // 余裕を超えた分だけ遅れる。
        XCTAssertEqual(clock.timestamp(hostTime: host, nowNanoseconds: host + 150_000_000), 51_500)
    }

    func testPendingLimit() {
        var pending = PendingMIDI()
        pending.append((0..<300).map { TimedMIDIMessage(bytes: [0xF8], timestamp: UInt64($0)) })
        let result = pending.drain()
        XCTAssertEqual(result.count, 256)
        XCTAssertEqual(result.last?.timestamp, 255)
    }

    func testSplitMessagesKeepStartTimeAndRealtimeOwnTime() {
        var decoder = MIDIMessageStreamDecoder()
        XCTAssertEqual(decoder.append([0x90, 60], timestamp: 10), [])
        XCTAssertEqual(decoder.append([0xF8, 100, 61, 90], timestamp: 20), [
            TimedMIDIMessage(bytes: [0xF8], timestamp: 20),
            TimedMIDIMessage(bytes: [0x90, 60, 100], timestamp: 10),
            TimedMIDIMessage(bytes: [0x90, 61, 90], timestamp: 20),
        ])
        XCTAssertEqual(decoder.append([0xF0, 0x41], timestamp: 30), [])
        XCTAssertEqual(decoder.append([0xF7, 0xC0, 2], timestamp: 40), [
            TimedMIDIMessage(bytes: [0xF0, 0x41, 0xF7], timestamp: 30),
            TimedMIDIMessage(bytes: [0xC0, 2], timestamp: 40),
        ])
        _ = decoder.append([0xF0, 1], timestamp: 50)
        XCTAssertEqual(decoder.append([0xF0, 2, 0xF7], timestamp: 60), [TimedMIDIMessage(bytes: [0xF0, 2, 0xF7], timestamp: 60)])
        decoder.reset()
        XCTAssertEqual(decoder.append([1, 2], timestamp: 70), [])
    }

    func testSysExAndSizeSplittingPreserveTime() {
        let limit = RTPMIDICodec.maximumMIDIBytesPerPacket
        let body = [UInt8](repeating: 0x41, count: limit * 2)
        let chunks = MIDIPacketizer.packets([TimedMIDIMessage(bytes: [0xF0] + body + [0xF7], timestamp: 123)])
        XCTAssertGreaterThan(chunks.count, 1)
        XCTAssertTrue(chunks.allSatisfy { $0.timestamp == 123 && $0.bytes.count <= limit })
        XCTAssertEqual(chunks.first?.bytes.first, 0xF0)
        XCTAssertEqual(chunks.last?.bytes.last, 0xF7)
        XCTAssertEqual(chunks.flatMap { $0.bytes.dropFirst().dropLast() }, body)
        let short = MIDIPacketizer.packets([TimedMIDIMessage](repeating: TimedMIDIMessage(bytes: [0x90, 60, 100], timestamp: 321), count: limit))
        XCTAssertGreaterThan(short.count, 1)
        XCTAssertTrue(short.allSatisfy { $0.timestamp == 321 && $0.bytes.count <= limit })
    }
}
