import CoreMIDI
import Foundation

enum VirtualMIDIDestinationError: LocalizedError {
    case clientCreationFailed(OSStatus)
    case destinationCreationFailed(OSStatus)

    var errorDescription: String? {
        switch self {
        case let .clientCreationFailed(status):
            "MacのMIDI機能を使用できません。アプリを再起動してください（エラーコード: \(status)）"
        case let .destinationCreationFailed(status):
            "仮想MIDI出力ポートを作成できません。アプリを再起動してください（エラーコード: \(status)）"
        }
    }
}

/// アプリの起動中ずっと持ち続けるCore MIDIクライアント。
///
/// Macの MIDIServer は、使うアプリがなくなると数秒で終了する。一度つながりが切れると、
/// 同じプロセスではCore MIDIを使えないまま（-2）になり、作り直しても MIDIRestart でも戻らない。
/// 出力先を消すたびに破棄すると、A・Bを両方切断した後に接続できなくなるので、1つを持ち続ける。
final class SharedMIDIClient: @unchecked Sendable {
    static let shared = SharedMIDIClient()

    private let lock = NSLock()
    private var client = MIDIClientRef()

    /// アプリの起動時に呼び、MIDIServer とのつながりを確保する。
    func open() throws -> MIDIClientRef {
        lock.lock()
        defer { lock.unlock() }
        if client == 0 {
            let status = MIDIClientCreate("RTP-MIDI LAN接続" as CFString, nil, nil, &client)
            guard status == noErr else {
                client = 0
                throw VirtualMIDIDestinationError.clientCreationFailed(status)
            }
        }
        return client
    }
}

/// 音楽アプリなど、ほかのCore MIDIクライアントが送るMIDIを受け取る仮想出力先。
final class VirtualMIDIDestination {
    private let endpoint: MIDIEndpointRef

    init(
        name: String,
        receive: @escaping (_ bytes: [UInt8], _ timeStamp: UInt64) -> Void
    ) throws {
        var created = MIDIEndpointRef()
        let status = MIDIDestinationCreateWithBlock(
            try SharedMIDIClient.shared.open(),
            name as CFString,
            &created
        ) { packetList, _ in
            MIDI1PacketListReader.read(packetList, receive: receive)
        }
        guard status == noErr else {
            throw VirtualMIDIDestinationError.destinationCreationFailed(status)
        }
        endpoint = created
        // 0だと、Core MIDIは予約の時刻ちょうどまで渡さない。失敗しても、余裕が減るだけで音は出る。
        _ = MIDIObjectSetIntegerProperty(
            created, kMIDIPropertyAdvanceScheduleTimeMuSec, Int32(HeldMIDI.leadNanoseconds / 1000)
        )
    }

    deinit {
        _ = MIDIEndpointDispose(endpoint)
    }
}

private enum MIDI1PacketListReader {
    static func read(
        _ packetList: UnsafePointer<MIDIPacketList>,
        receive: (_ bytes: [UInt8], _ timeStamp: UInt64) -> Void
    ) {
        let packetCount = Int(packetList.pointee.numPackets)
        guard packetCount > 0 else {
            return
        }

        // MIDIPacketList is packed to 4 bytes; its first packet follows numPackets.
        let firstPacketOffset = MemoryLayout<UInt32>.size
        let firstPacket = UnsafeRawPointer(packetList)
            .advanced(by: firstPacketOffset)
            .assumingMemoryBound(to: MIDIPacket.self)
        var packet = UnsafeMutablePointer(mutating: firstPacket)

        // Core MIDI may return several packets in one callback. Preserve
        // timestamp boundaries, but hand all bytes for the same timestamp to
        // the RTP session together so simultaneous messages can share one
        // RTP-MIDI packet.
        var groupedBytes: [UInt8] = []
        var groupedTimestamp: UInt64?

        func flushGroup() {
            guard let groupedTimestamp, !groupedBytes.isEmpty else {
                return
            }
            receive(groupedBytes, groupedTimestamp)
            groupedBytes.removeAll(keepingCapacity: true)
        }

        for _ in 0..<packetCount {
            let length = Int(packet.pointee.length)
            guard length > 0 else {
                packet = MIDIPacketNext(packet)
                continue
            }

            let bytes = withUnsafePointer(to: &packet.pointee.data) { pointer in
                pointer.withMemoryRebound(to: UInt8.self, capacity: length) {
                    Array(UnsafeBufferPointer(start: $0, count: length))
                }
            }
            let timestamp = UInt64(packet.pointee.timeStamp)
            if groupedTimestamp != timestamp {
                flushGroup()
                groupedTimestamp = timestamp
            }
            groupedBytes.append(contentsOf: bytes)
            packet = MIDIPacketNext(packet)
        }
        flushGroup()
    }
}
