import AppKit
import Combine
import SwiftUI

@MainActor
final class SetupModel: ObservableObject {
    @Published private(set) var services: [NetworkMIDIService] = []
    @Published private(set) var selectedA = UserDefaults.standard.string(forKey: "serviceA") ?? ""
    @Published private(set) var selectedB = UserDefaults.standard.string(forKey: "serviceB") ?? ""
    @Published private(set) var stateA: MIDISlotConnectionState = .disconnected
    @Published private(set) var stateB: MIDISlotConnectionState = .disconnected
    @Published private(set) var isSearching = false

    private let browser = MIDIServiceBrowser()
    private var connections: [MIDISlot: RTPMIDILANConnection] = [:]
    private var activity: NSObjectProtocol?
    private var searchTimeout: Task<Void, Never>?

    init() {
        // 失敗した時は、接続の時に画面へ出す。
        _ = try? SharedMIDIClient.shared.open()
        browser.onUpdate = { [weak self] services in
            Task { @MainActor in
                self?.services = services
                if !services.isEmpty {
                    self?.isSearching = false
                }
            }
        }
    }

    func search() {
        isSearching = true
        browser.search()
        searchTimeout?.cancel()
        searchTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            if !Task.isCancelled {
                self?.isSearching = false
            }
        }
    }

    func selection(for slot: MIDISlot) -> String {
        slot == .a ? selectedA : selectedB
    }

    func service(for slot: MIDISlot) -> NetworkMIDIService? {
        services.first { $0.id == selection(for: slot) }
    }

    /// 1つの接続先を使えるのは1台・1ポートだけなので、もう一方で選んだ物は出さない。
    func choices(for slot: MIDISlot) -> [NetworkMIDIService] {
        let other = selection(for: slot == .a ? .b : .a)
        return services.filter { $0.id != other }
    }

    func setSelection(_ id: String, for slot: MIDISlot) {
        guard canChangeSelection(for: slot) else {
            return
        }
        switch slot {
        case .a:
            selectedA = id
        case .b:
            selectedB = id
        }
        UserDefaults.standard.set(id, forKey: "service\(slot.rawValue)")
    }

    func disconnectAll() {
        connections.values.forEach { $0.stopAndWait() }
        connections.removeAll()
    }

    func canChangeSelection(for slot: MIDISlot) -> Bool {
        switch state(for: slot) {
        case .connecting, .connected:
            false
        case .disconnected, .failed:
            true
        }
    }

    func state(for slot: MIDISlot) -> MIDISlotConnectionState {
        slot == .a ? stateA : stateB
    }

    func connect(slot: MIDISlot) {
        guard let service = services.first(where: { $0.id == selection(for: slot) }) else {
            setState(.failed("接続先を選択してください"), for: slot)
            return
        }

        connections[slot]?.stop()
        let connection = RTPMIDILANConnection(slot: slot, service: service)
        connection.onStateChange = { [weak self, weak connection] state in
            Task { @MainActor in
                guard let self,
                      let current = self.connections[slot],
                      current === connection else {
                    return
                }
                self.setState(state, for: slot)
                if case .failed = state {
                    self.connections.removeValue(forKey: slot)
                }
            }
        }
        connections[slot] = connection
        setState(.connecting, for: slot)
        connection.connect()
    }

    func disconnect(slot: MIDISlot) {
        connections[slot]?.stop()
        connections.removeValue(forKey: slot)
        setState(.disconnected, for: slot)
    }

    private func setState(_ state: MIDISlotConnectionState, for slot: MIDISlot) {
        switch slot {
        case .a:
            stateA = state
        case .b:
            stateB = state
        }
        keepAwakeWhileConnected()
    }

    /// 画面が隠れている間もmacOSに動きを抑えられないようにする（App Napの対策）。
    private func keepAwakeWhileConnected() {
        let connected = [stateA, stateB].contains(.connected)
        if connected, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(
                options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                reason: "演奏データを送信中"
            )
        } else if !connected, let current = activity {
            ProcessInfo.processInfo.endActivity(current)
            activity = nil
        }
    }
}

struct ContentView: View {
    @ObservedObject var model: SetupModel

    private let appVersion = Bundle.main.object(
        forInfoDictionaryKey: "CFBundleShortVersionString"
    ) as? String ?? "不明"

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("RTP-MIDI LAN接続")
                            .font(.title2.weight(.semibold))
                        Text("バージョン \(appVersion)")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    Text("ネットワーク上のMIDI機器を、このMacのMIDI出力として使えるようにします")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
                Spacer()
                Button {
                    model.search()
                } label: {
                    Label(
                        model.isSearching ? "検索中…" : "接続先を検索",
                        systemImage: "magnifyingglass"
                    )
                }
                .disabled(model.isSearching)
            }

            GroupBox("見つかった接続先（\(model.services.count)件）") {
                if model.services.isEmpty {
                    Text(model.isSearching
                        ? "検索しています…"
                        : "接続先が見つかりません。受信側が動いているか、同じネットワークにつながっているかを確かめてください。\nシステム設定 > プライバシーとセキュリティ > ローカルネットワークで、このアプリを許可する必要もあります。")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 12)
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(model.services) { service in
                                ServiceRow(service: service)
                                if service.id != model.services.last?.id {
                                    Divider()
                                }
                            }
                        }
                    }
                    .frame(maxHeight: 170)
                }
            }

            Text("接続先を選んで「接続」を押します。1台の音源だけなら、Port Aだけで使えます。")
                .font(.footnote)
                .foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 10) {
                SlotConnectionRow(slot: .a, model: model)
                SlotConnectionRow(slot: .b, model: model)
            }

            Text("接続すると、音楽アプリのMIDI出力先に「RTP-MIDI A」「RTP-MIDI B」で始まる名前が表示されます。演奏が終わるまで、このアプリを終了しないでください。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(20)
        .frame(width: 620, height: 480)
        .onAppear {
            model.search()
        }
    }
}

private struct ServiceRow: View {
    let service: NetworkMIDIService

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "network")
                .foregroundStyle(.blue)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(service.name)
                    .font(.body.weight(.medium))
                Text(service.addressDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(.vertical, 7)
    }
}

private struct SlotConnectionRow: View {
    let slot: MIDISlot
    @ObservedObject var model: SetupModel

    private var selectedID: Binding<String> {
        Binding(
            get: { model.selection(for: slot) },
            set: { model.setSelection($0, for: slot) }
        )
    }

    private var state: MIDISlotConnectionState {
        model.state(for: slot)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            controls
            if case let .failed(message) = state {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(stateColor)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
            }
        }
        .padding(10)
        .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
    }

    private var controls: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Port \(slot.rawValue)")
                    .font(.headline)
                Text(slot.outputName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .frame(width: 84, alignment: .leading)

            Picker("接続先", selection: selectedID) {
                Text("未選択").tag("")
                if !selectedID.wrappedValue.isEmpty, model.service(for: slot) == nil {
                    Text("前回の接続先（見つかりません）").tag(selectedID.wrappedValue)
                }
                ForEach(model.choices(for: slot)) { service in
                    Text(service.name).tag(service.id)
                }
            }
            .labelsHidden()
            .frame(minWidth: 185, maxWidth: .infinity, alignment: .leading)
            .disabled(isPickerDisabled)
            .allowsHitTesting(!isPickerDisabled)
            .help("接続先を変更するには、先に「切断」を押してください")

            Text(state.label)
                .font(.caption)
                .foregroundStyle(stateColor)
                .lineLimit(1)
                .frame(minWidth: 72, alignment: .trailing)

            Button {
                if case .connected = state {
                    model.disconnect(slot: slot)
                } else {
                    model.connect(slot: slot)
                }
            } label: {
                Text(buttonTitle)
                    .frame(width: 58)
            }
            .disabled(isButtonDisabled)
        }
    }

    private var buttonTitle: String {
        switch state {
        case .connected:
            "切断"
        case .connecting:
            "接続中"
        default:
            "接続"
        }
    }

    private var isButtonDisabled: Bool {
        if case .connecting = state {
            return true
        }
        if case .connected = state {
            return false
        }
        return model.service(for: slot) == nil
    }

    private var isPickerDisabled: Bool {
        switch state {
        case .connecting, .connected:
            true
        case .disconnected, .failed:
            false
        }
    }

    private var stateColor: Color {
        switch state {
        case .connected:
            .green
        case .failed:
            .red
        case .connecting:
            .orange
        case .disconnected:
            .secondary
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var model: SetupModel?

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        model?.disconnectAll()
        Thread.sleep(forTimeInterval: 0.15)
    }
}

@main
struct RTPMIDILANSetupApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @StateObject private var model = SetupModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .onAppear { delegate.model = model }
        }
        .windowResizability(.contentSize)
        .commands {
            CommandGroup(after: .appInfo) {
                Button("接続先を検索") {
                    model.search()
                }
                .keyboardShortcut("r", modifiers: [.command])
            }
        }
    }
}
