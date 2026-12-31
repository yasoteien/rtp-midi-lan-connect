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
