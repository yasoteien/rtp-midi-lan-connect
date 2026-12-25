import CoreMIDI
import Foundation

enum VirtualMIDIDestinationError: Error, CustomStringConvertible {
    case clientCreationFailed(OSStatus)
    case destinationCreationFailed(OSStatus)

    var description: String {
        switch self {
        case let .clientCreationFailed(status):
            "MacのMIDI機能を使用できません（エラーコード: \(status)）"
        case let .destinationCreationFailed(status):
            "MIDI出力先を作成できません（エラーコード: \(status)）"
        }
    }
}

/// 音楽アプリなど、ほかのCore MIDIクライアントが送るMIDIを受け取る仮想出力先。
final class VirtualMIDIDestination {
    private let client: MIDIClientRef
    private let endpoint: MIDIEndpointRef

    init(
        name: String,
        receive: @escaping (_ bytes: [UInt8], _ timeStamp: UInt64) -> Void
    ) throws {
        var createdClient = MIDIClientRef()
        let clientStatus = MIDIClientCreate(
            "RTP-MIDI LAN接続" as CFString,
            nil,
            nil,
            &createdClient
        )
        guard clientStatus == noErr else {
            throw VirtualMIDIDestinationError.clientCreationFailed(clientStatus)
        }

        var createdEndpoint = MIDIEndpointRef()
        let readBlock: MIDIReadBlock = { packetList, _ in
            MIDI1PacketListReader.read(packetList, receive: receive)
        }
        let destinationStatus = MIDIDestinationCreateWithBlock(
            createdClient,
            name as CFString,
            &createdEndpoint,
            readBlock
        )
        guard destinationStatus == noErr else {
            MIDIClientDispose(createdClient)
            throw VirtualMIDIDestinationError.destinationCreationFailed(destinationStatus)
        }

        client = createdClient
        endpoint = createdEndpoint
    }

    deinit {
        _ = MIDIEndpointDispose(endpoint)
        _ = MIDIClientDispose(client)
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
