import Foundation
import Network

enum MIDISlot: String, CaseIterable, Identifiable, Sendable {
    case a = "A"
    case b = "B"

    var id: String { rawValue }

    var localSessionName: String {
        "RTP-MIDI LAN接続 \(rawValue)"
    }

    var outputName: String {
        "RTP-MIDI \(rawValue)"
    }
}

enum MIDISlotConnectionState: Equatable, Sendable {
    case disconnected
    case connecting
    case connected
    case failed(String)

    var label: String {
        switch self {
        case .disconnected:
            "未接続"
        case .connecting:
            "接続中…"
        case .connected:
            "接続済み"
        case .failed:
            "エラー"
        }
    }
}

/// 1スロット分のRTP-MIDI接続と、ほかのアプリに見せる仮想Core MIDI出力を管理する。
final class RTPMIDILANConnection: @unchecked Sendable {
    private enum Channel {
        case control
        case data
    }

    var onStateChange: ((MIDISlotConnectionState) -> Void)?

    let slot: MIDISlot
    let service: NetworkMIDIService

    private let queue: DispatchQueue
    private let localSSRC = UInt32.random(in: 1...UInt32.max)
    private let token = UInt32.random(in: 1...UInt32.max)
    private let clock = RTPMIDIClock(startNanoseconds: DispatchTime.now().uptimeNanoseconds)

    private var controlConnection: NWConnection?
    private var dataConnection: NWConnection?
    private var virtualDestination: VirtualMIDIDestination?
    private var handshakeTimer: DispatchSourceTimer?
    private var keepAliveTimer: DispatchSourceTimer?
    private var controlReady = false
    private var dataReady = false
    private var controlConfirmed = false
    private var dataConfirmed = false
    private var sequence = UInt16.random(in: 0...UInt16.max)
    private var pendingMIDI = PendingMIDI()
    private var heldMIDI = HeldMIDI()
    private var heldTimer: DispatchSourceTimer?
    private var lastTimestamp: UInt32?
    private var midiDecoder = MIDIMessageStreamDecoder()
    private var stopping = false
    private var lastHeard = DispatchTime.now()
    private var currentState: MIDISlotConnectionState = .disconnected

    init(slot: MIDISlot, service: NetworkMIDIService) {
        self.slot = slot
        self.service = service
        queue = DispatchQueue(
            label: "jp.retromidi.rtp-midi.\(slot.rawValue)",
            qos: .userInitiated
        )
    }

    deinit {
        handshakeTimer?.cancel()
        keepAliveTimer?.cancel()
        heldTimer?.cancel()
        controlConnection?.cancel()
        dataConnection?.cancel()
    }

    func connect() {
        queue.async { [weak self] in
            self?.start()
        }
    }

    /// 呼んだ側がすぐ手放しても、切断の知らせを送るまで自分を残す。
    func stop() {
        queue.async {
            self.stopOnQueue(report: true)
        }
    }

    /// アプリの終了時に使う。切断の知らせを送り出すまで少し待つ。
    func stopAndWait() {
        queue.sync { stopOnQueue(report: false) }
    }

    private func start() {
        guard controlConnection == nil, dataConnection == nil else {
            return
        }
        stopping = false
        controlReady = false
        dataReady = false
        controlConfirmed = false
        dataConfirmed = false
        pendingMIDI.removeAll()
        clearHeldMIDI()
        midiDecoder.reset()
        updateState(.connecting)

        do {
            virtualDestination = try VirtualMIDIDestination(
                name: "\(slot.outputName) — \(service.name)",
                receive: { [weak self] bytes, timestamp in
                    self?.queue.async { [weak self] in
                        guard let self else {
                            return
                        }
                        let due = self.clock.nanoseconds(hostTime: timestamp)
                        if due <= DispatchTime.now().uptimeNanoseconds {
                            self.heldMIDI.discard(channels: HeldMIDI.silencedChannels(bytes))
                        }
                        self.heldMIDI.add(bytes, timestamp: timestamp, due: due)
                        self.releaseHeldMIDI()
                    }
                }
            )
        } catch {
            fail(error.localizedDescription)
            return
        }

        guard let controlPort = NWEndpoint.Port(rawValue: UInt16(service.port)),
              let dataPort = NWEndpoint.Port(rawValue: UInt16(service.port + 1)) else {
            fail("接続先のポート番号が正しくありません")
            return
        }

        let host = NWEndpoint.Host(service.host)
        let control = NWConnection(host: host, port: controlPort, using: .udp)
        let data = NWConnection(host: host, port: dataPort, using: .udp)
        controlConnection = control
        dataConnection = data

        control.stateUpdateHandler = { [weak self] state in
            self?.handleConnectionState(state, channel: .control)
        }
        data.stateUpdateHandler = { [weak self] state in
            self?.handleConnectionState(state, channel: .data)
        }

        control.start(queue: queue)
        data.start(queue: queue)
        receiveLoop(control, channel: .control)
        receiveLoop(data, channel: .data)
        startHandshakeTimer()
    }

    private func handleConnectionState(
        _ state: NWConnection.State,
        channel: Channel
    ) {
        guard !stopping else {
            return
        }

        switch state {
        case .ready:
            if channel == .control {
                controlReady = true
            } else {
                dataReady = true
            }
            sendInvitationIfReady(on: channel)
        case let .failed(error):
            fail(error.localizedDescription)
        case .cancelled:
            if currentState != .disconnected {
                fail("接続が切れました")
            }
        default:
            break
        }
    }

    private func receiveLoop(_ connection: NWConnection, channel: Channel) {
        connection.receiveMessage { [weak self, weak connection] data, _, _, error in
            guard let self, !self.stopping else {
                return
            }
            if let data, !data.isEmpty {
                self.handleMessage(data, channel: channel)
            }
            if let error {
                self.fail(error.localizedDescription)
                return
            }
            if let connection {
                self.receiveLoop(connection, channel: channel)
            }
        }
    }

    private func startHandshakeTimer() {
        handshakeTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        var attempts = 0
        timer.schedule(deadline: .now(), repeating: .seconds(1))
        timer.setEventHandler { [weak self, weak timer] in
            guard let self, !self.stopping else {
                timer?.cancel()
                return
            }
            attempts += 1
            self.sendInvitationIfReady(on: .control)
            self.sendInvitationIfReady(on: .data)
            if self.controlConfirmed && self.dataConfirmed {
                timer?.cancel()
                self.startKeepAliveTimer()
            } else if attempts >= 8 {
                timer?.cancel()
                self.fail("接続先から応答がありません")
            }
        }
        handshakeTimer = timer
        timer.resume()
    }

    private func sendInvitationIfReady(on channel: Channel) {
        let ready = channel == .control ? controlReady : dataReady
        let confirmed = channel == .control ? controlConfirmed : dataConfirmed
        guard ready, !confirmed else {
            return
        }
        send(
            RTPMIDICodec.invitation(
                token: token,
                ssrc: localSSRC,
                name: slot.localSessionName
            ),
            on: channel
        )
    }

    private func handleMessage(_ data: Data, channel: Channel) {
        guard data.count >= 4 else {
            return
        }
        lastHeard = .now()

        if data[data.startIndex] == 0xFF,
           data[data.startIndex + 1] == 0xFF {
            handleControlMessage(data, channel: channel)
        }
        // このアプリはMacから送るだけなので、相手から届いたMIDIは使わない。
    }

    private func handleControlMessage(_ data: Data, channel: Channel) {
        let command = UInt16(data[data.startIndex + 2]) << 8
            | UInt16(data[data.startIndex + 3])

        switch command {
        case 0x4F4B:
            guard data.count >= 16,
                  readUInt32(data, offset: 4) == RTPMIDICodec.protocolVersion,
                  readUInt32(data, offset: 8) == token else {
                return
            }
            if channel == .control {
                controlConfirmed = true
            } else {
                dataConfirmed = true
            }
            updateState(controlConfirmed && dataConfirmed ? .connected : .connecting)
            if controlConfirmed && dataConfirmed {
                handshakeTimer?.cancel()
                startKeepAliveTimer()
                flushPendingMIDI()
            }
        case 0x4E4F:
            fail("接続を拒否されました")
        case 0x4259:
            fail("接続先から切断されました")
        case 0x434B:
            handleClock(data, channel: channel)
        default:
            break
        }
    }

    private func handleClock(_ data: Data, channel: Channel) {
        guard data.count >= 20 else {
            return
        }
        let count = data[data.startIndex + 8]
        let t1 = readUInt64(data, offset: 12)
        switch count {
        case 0:
            send(
                RTPMIDICodec.clock(
                    ssrc: localSSRC,
                    count: 1,
                    t1: t1,
                    t2: clockTimestamp()
                ),
                on: channel
            )
        case 1 where data.count >= 28:
            send(
                RTPMIDICodec.clock(
                    ssrc: localSSRC,
                    count: 2,
                    t1: t1,
                    t2: readUInt64(data, offset: 20),
                    t3: clockTimestamp()
                ),
                on: channel
            )
        default:
            break
        }
    }

    private func startKeepAliveTimer() {
        guard keepAliveTimer == nil else {
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: .seconds(20))
        timer.setEventHandler { [weak self] in
            guard let self, self.controlConfirmed, self.dataConfirmed else {
                return
            }
            // 20秒ごとの問い合わせに2回続けて返事がなければ、相手はいない。
            if DispatchTime.now().uptimeNanoseconds - self.lastHeard.uptimeNanoseconds > 45_000_000_000 {
                self.fail("接続先から応答がなくなりました")
                return
            }
            self.send(
                RTPMIDICodec.clock(
                    ssrc: self.localSSRC,
                    count: 0,
                    t1: self.clockTimestamp()
                ),
                on: .data
            )
        }
        keepAliveTimer = timer
        timer.resume()
    }

    private func releaseHeldMIDI() {
        guard !stopping else {
            return
        }
        for item in heldMIDI.release(now: DispatchTime.now().uptimeNanoseconds) {
            sendMIDI(midiDecoder.append(item.bytes, timestamp: item.timestamp))
        }
        guard let next = heldMIDI.nextRelease else {
            return
        }
        if heldTimer == nil {
            let timer = DispatchSource.makeTimerSource(flags: .strict, queue: queue)
            timer.setEventHandler { [weak self] in self?.releaseHeldMIDI() }
            heldTimer = timer
            timer.schedule(deadline: DispatchTime(uptimeNanoseconds: next), leeway: .milliseconds(1))
            timer.resume()
        } else {
            heldTimer?.schedule(deadline: DispatchTime(uptimeNanoseconds: next), leeway: .milliseconds(1))
        }
    }

    private func clearHeldMIDI() {
        heldTimer?.cancel()
        heldTimer = nil
        heldMIDI.removeAll()
    }

    private func sendMIDI(_ messages: [TimedMIDIMessage]) {
        guard !messages.isEmpty, !stopping else {
            return
        }
        guard controlConfirmed && dataConfirmed else {
            pendingMIDI.append(messages)
            return
        }
        sendMIDIImmediately(messages)
    }

    private func flushPendingMIDI() {
        let pending = pendingMIDI.drain()
        sendMIDIImmediately(pending)
    }

    private func sendMIDIImmediately(_ messages: [TimedMIDIMessage]) {
        guard let dataConnection, dataReady else {
            return
        }

        for packet in MIDIPacketizer.packets(messages) {
            sendDataPacket(packet.bytes, timestamp: packet.timestamp, on: dataConnection)
        }
    }

    private func sendDataPacket(_ midi: [UInt8], timestamp: UInt64, on dataConnection: NWConnection) {
        guard !midi.isEmpty else {
            return
        }
        var due = clock.timestamp(hostTime: timestamp, nowNanoseconds: DispatchTime.now().uptimeNanoseconds)
        // 停止の消音が、先に送った音を追い越すと鳴り残る。送った順に鳴るよう、時刻を戻さない。
        if let last = lastTimestamp, Int32(bitPattern: due &- last) < 0 {
            due = last
        }
        lastTimestamp = due
        let packet = RTPMIDICodec.dataPacket(
            sequence: sequence,
            timestamp: due,
            ssrc: localSSRC,
            midi: midi
        )
        sequence &+= 1
        dataConnection.send(content: packet, completion: .contentProcessed { [weak self] error in
            guard let self, let error, !self.stopping else {
                return
            }
            self.fail(error.localizedDescription)
        })
    }

    private func send(_ data: Data, on channel: Channel) {
        let connection = channel == .control ? controlConnection : dataConnection
        connection?.send(content: data, completion: .contentProcessed { [weak self] error in
            guard let self, let error, !self.stopping else {
                return
            }
            self.fail(error.localizedDescription)
        })
    }

    private func fail(_ message: String) {
        guard !stopping else {
            return
        }
        stopping = true
        handshakeTimer?.cancel()
        keepAliveTimer?.cancel()
        handshakeTimer = nil
        keepAliveTimer = nil
        controlConnection?.cancel()
        dataConnection?.cancel()
        controlConnection = nil
        dataConnection = nil
        virtualDestination = nil
        pendingMIDI.removeAll()
        clearHeldMIDI()
        midiDecoder.reset()
        updateState(.failed(message))
    }

    private func stopOnQueue(report: Bool) {
        guard !stopping || currentState != .disconnected else {
            return
        }
        stopping = true
        handshakeTimer?.cancel()
        keepAliveTimer?.cancel()
        handshakeTimer = nil
        keepAliveTimer = nil

        if controlConfirmed {
            send(RTPMIDICodec.goodbye(token: token, ssrc: localSSRC), on: .control)
        }
        if dataConfirmed {
            send(RTPMIDICodec.goodbye(token: token, ssrc: localSSRC), on: .data)
        }
        // 送り終える前に閉じると、切断の知らせが届かない。
        let connections = [controlConnection, dataConnection]
        queue.asyncAfter(deadline: .now() + 0.2) {
            connections.forEach { $0?.cancel() }
        }
        controlConnection = nil
        dataConnection = nil
        virtualDestination = nil
        pendingMIDI.removeAll()
        clearHeldMIDI()
        midiDecoder.reset()
        controlConfirmed = false
        dataConfirmed = false
        if report {
            updateState(.disconnected)
        }
    }

    private func updateState(_ state: MIDISlotConnectionState) {
        guard currentState != state else {
            return
        }
        currentState = state
        let callback = onStateChange
        DispatchQueue.main.async {
            callback?(state)
        }
    }

    private func clockTimestamp() -> UInt64 {
        clock.ticks(nanoseconds: DispatchTime.now().uptimeNanoseconds)
    }

    private func readUInt32(_ data: Data, offset: Int) -> UInt32 {
        UInt32(data[data.startIndex + offset]) << 24
            | UInt32(data[data.startIndex + offset + 1]) << 16
            | UInt32(data[data.startIndex + offset + 2]) << 8
            | UInt32(data[data.startIndex + offset + 3])
    }

    private func readUInt64(_ data: Data, offset: Int) -> UInt64 {
        var result: UInt64 = 0
        for index in 0..<8 {
            result = (result << 8) | UInt64(data[data.startIndex + offset + index])
        }
        return result
    }
}
