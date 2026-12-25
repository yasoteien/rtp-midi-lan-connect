import XCTest
@testable import RTPMIDILANSetup

final class MIDIMessageStreamDecoderTests: XCTestCase {
    func testMIDIListAddsZeroDeltaBetweenMessages() {
        XCTAssertEqual(
            RTPMIDICodec.midiList(messages: [
                [0xC0, 0x49],
                [0xC1, 0x2E],
                [0x90, 60, 100],
            ]),
            [0xC0, 0x49, 0x00, 0xC1, 0x2E, 0x00, 0x90, 60, 100]
        )
    }

    func testSplitsMultipleMessagesFromOneCoreMIDIPacket() {
        var decoder = MIDIMessageStreamDecoder()

        let messages = decoder.append([
            0xC0, 0x28,
            0xC1, 0x19,
            0x90, 60, 100,
            0x91, 64, 110,
        ])

        XCTAssertEqual(
            messages,
            [
                [0xC0, 0x28],
                [0xC1, 0x19],
                [0x90, 60, 100],
                [0x91, 64, 110],
            ]
        )
    }

    func testKeepsRunningStatusAcrossPacketBoundary() {
        var decoder = MIDIMessageStreamDecoder()

        XCTAssertEqual(decoder.append([0x90, 60]), [])
        XCTAssertEqual(
            decoder.append([100, 61, 110]),
            [[0x90, 60, 100], [0x90, 61, 110]]
        )
    }

    func testKeepsSysExAcrossPacketBoundary() {
        var decoder = MIDIMessageStreamDecoder()

        XCTAssertEqual(decoder.append([0xF0, 0x41, 0x10]), [])
        XCTAssertEqual(
            decoder.append([0x42, 0xF7, 0xC0, 0x28]),
            [[0xF0, 0x41, 0x10, 0x42, 0xF7], [0xC0, 0x28]]
        )
    }

    func testRealtimeMessageDoesNotBreakChannelMessage() {
        var decoder = MIDIMessageStreamDecoder()

        XCTAssertEqual(
            decoder.append([0x90, 60, 0xF8, 100]),
            [[0xF8], [0x90, 60, 100]]
        )
    }
}
