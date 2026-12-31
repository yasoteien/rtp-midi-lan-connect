import CoreAudio
import CoreMIDI
import Darwin
import XCTest
@testable import RTPMIDILANSetup

final class ConnectionLifetimeTests: XCTestCase {
    func testMIDIClientOutlivesDestinations() throws {
        let client = try SharedMIDIClient.shared.open()
        var destination: VirtualMIDIDestination? = try VirtualMIDIDestination(name: "test") { _, _ in }
        XCTAssertNotNil(destination)
        destination = nil
        XCTAssertEqual(try SharedMIDIClient.shared.open(), client)
    }

    func testErrorsTellWhatToDo() {
        let error: Error = VirtualMIDIDestinationError.clientCreationFailed(-2)
        XCTAssertTrue(error.localizedDescription.contains("アプリを再起動してください"))
        XCTAssertTrue(error.localizedDescription.contains("-2"))
    }

    /// 画面側は stop() の直後に接続を手放す。それでも切断の知らせ（BY）は届くこと。
    func testGoodbyeIsSentWhenTheOwnerLetsGoAtOnce() throws {
        for _ in 0..<20 {
            let (control, data, port) = try receiverSockets()
            defer { close(control); close(data) }
            var connection: RTPMIDILANConnection? = RTPMIDILANConnection(
                slot: .a,
                service: NetworkMIDIService(id: "t", name: "t", host: "127.0.0.1", port: port, domain: "local.")
            )
            connection?.connect()
            for socket in [control, data] {
                let (invitation, sender) = try XCTUnwrap(receive(socket, command: "IN"))
                answer(socket, invitation, to: sender)
            }
            // 両方の返事を処理し終えると、データ側で時刻合わせが始まる。
            XCTAssertNotNil(receive(data, command: "CK"))
            connection?.stop()
            connection = nil
            XCTAssertNotNil(receive(control, command: "BY"))
        }
    }

    /// 先の予約は早めに送られ、後から来た「今すぐ」の消音は、先に送った音を追い越さない。
    func testScheduledNotesLeaveEarlyAndSilenceDoesNotOvertake() throws {
        let (control, data, port) = try receiverSockets()
        defer { close(control); close(data) }
        let connection = RTPMIDILANConnection(
            slot: .a,
            service: NetworkMIDIService(id: "t", name: "t \(port)", host: "127.0.0.1", port: port, domain: "local.")
        )
        connection.connect()
        defer { connection.stopAndWait() }
        for socket in [control, data] {
            let (invitation, sender) = try XCTUnwrap(receive(socket, command: "IN"))
            answer(socket, invitation, to: sender)
        }
        XCTAssertNotNil(receive(data, command: "CK"))

        var output = MIDIPortRef()
        XCTAssertEqual(MIDIOutputPortCreate(try SharedMIDIClient.shared.open(), "test" as CFString, &output), noErr)
        defer { MIDIPortDispose(output) }
        let destination = try XCTUnwrap((0..<MIDIGetNumberOfDestinations()).map(MIDIGetDestination).first {
            var name: Unmanaged<CFString>?
            MIDIObjectGetStringProperty($0, kMIDIPropertyName, &name)
            return (name?.takeRetainedValue() as String?)?.hasSuffix("t \(port)") == true
        })
        func send(_ bytes: [UInt8], after milliseconds: Double?) {
            var list = MIDIPacketList()
            let first = MIDIPacketListInit(&list)
            let time = milliseconds.map { mach_absolute_time() + AudioConvertNanosToHostTime(UInt64($0 * 1e6)) } ?? 0
            _ = MIDIPacketListAdd(&list, MemoryLayout<MIDIPacketList>.size, first, time, bytes.count, bytes)
            XCTAssertEqual(MIDISend(output, destination, &list), noErr)
        }
        let start = DispatchTime.now().uptimeNanoseconds
        send([0x90, 60, 100], after: 300)
        let note = try XCTUnwrap(receiveMIDI(data))
        let elapsed = Double(DispatchTime.now().uptimeNanoseconds - start) / 1e6
        XCTAssertEqual(elapsed, 70, accuracy: 40, "300ms先の音は、230ms前に送られる")
        send([0xB0, 120, 0], after: nil)
        let silence = try XCTUnwrap(receiveMIDI(data))
        XCTAssertEqual(silence.list, [0xB0, 120, 0])
        XCTAssertGreaterThanOrEqual(silence.timestamp, note.timestamp)

        // まだ送っていない音は、停止の消音の後に鳴り始めてはいけない（止める命令がもう来ない）。
        send([0x91, 64, 100], after: 320)
        send([0x92, 67, 100], after: 320)
        send([0xB1, 64, 0, 0xB1, 123, 0, 0xB1, 120, 0], after: 0)
        XCTAssertEqual(try XCTUnwrap(receiveMIDI(data)).list.first, 0xB1)
        // 消音していないチャンネルの音は残る。
        XCTAssertEqual(try XCTUnwrap(receiveMIDI(data)).list, [0x92, 67, 100])
    }

    private func receiveMIDI(_ socket: Int32) -> (timestamp: UInt32, list: [UInt8])? {
        for _ in 0..<20 {
            var bytes = [UInt8](repeating: 0, count: 1500)
            let count = recv(socket, &bytes, bytes.count, 0)
            guard count > 13 else { return nil }
            guard bytes[0] == 0x80, bytes[1] & 0x7F == 0x61 else { continue }
            return (bytes[4..<8].reduce(0) { $0 << 8 | UInt32($1) }, Array(bytes[13..<count]))
        }
        return nil
    }

    private func receiverSockets() throws -> (Int32, Int32, Int) {
        for _ in 0..<50 {
            let port = Int.random(in: 20_000...60_000)
            let pair = [port, port + 1].map(boundSocket)
            if let control = pair[0], let data = pair[1] {
                return (control, data, port)
            }
            pair.compactMap { $0 }.forEach { close($0) }
        }
        throw XCTSkip("空いているポートがない")
    }

    private func boundSocket(_ port: Int) -> Int32? {
        let socket = Darwin.socket(AF_INET, SOCK_DGRAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(port).bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var timeout = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(socket, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0 else {
            close(socket)
            return nil
        }
        return socket
    }

    private func receive(_ socket: Int32, command: String) -> ([UInt8], sockaddr_in)? {
        while true {
            var bytes = [UInt8](repeating: 0, count: 1500)
            var sender = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let count = withUnsafeMutablePointer(to: &sender) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    recvfrom(socket, &bytes, bytes.count, 0, $0, &length)
                }
            }
            guard count >= 4 else {
                return nil
            }
            if Array(bytes[2..<4]) == Array(command.utf8) {
                return (Array(bytes[..<count]), sender)
            }
        }
    }

    private func answer(_ socket: Int32, _ invitation: [UInt8], to sender: sockaddr_in) {
        let reply = [0xFF, 0xFF] + Array("OK".utf8) + invitation[4..<12] + [0, 0, 0, 1] + Array("t\0".utf8)
        var sender = sender
        _ = withUnsafePointer(to: &sender) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(socket, reply, reply.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }
}
