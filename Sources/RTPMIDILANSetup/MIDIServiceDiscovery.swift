import Foundation
import Darwin

struct NetworkMIDIService: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let host: String
    let port: Int
    let domain: String

    var addressDescription: String {
        "\(host):\(port)"
    }
}

/// BonjourのApple MIDIサービスを検索し、接続可能なホスト一覧へ変換する。
final class MIDIServiceBrowser: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    var onUpdate: (([NetworkMIDIService]) -> Void)?

    private var browser: NetServiceBrowser?
    private var services: [String: NetService] = [:]
    private var resolved: [String: NetworkMIDIService] = [:]

    func search() {
        precondition(Thread.isMainThread)

        browser?.stop()
        for service in services.values {
            service.stop()
        }
        services.removeAll()
        resolved.removeAll()
        publish()

        let nextBrowser = NetServiceBrowser()
        nextBrowser.delegate = self
        browser = nextBrowser
        nextBrowser.searchForServices(ofType: "_apple-midi._udp.", inDomain: "local.")
    }

    func stop() {
        browser?.stop()
        browser = nil
        for service in services.values {
            service.stop()
        }
        services.removeAll()
        resolved.removeAll()
        publish()
    }

    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didFind service: NetService,
        moreComing: Bool
    ) {
        let key = serviceKey(service)
        services[key] = service
        service.delegate = self
        service.schedule(in: .main, forMode: .common)
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didRemove service: NetService,
        moreComing: Bool
    ) {
        let key = serviceKey(service)
        services.removeValue(forKey: key)
        resolved.removeValue(forKey: key)
        service.stop()
        publish()
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        let key = serviceKey(sender)
        guard let port = validPort(sender.port),
              let host = preferredHost(for: sender) else {
            return
        }

        resolved[key] = NetworkMIDIService(
            id: key,
            name: sender.name,
            host: host,
            port: port,
            domain: sender.domain
        )
        publish()
    }

    func netService(
        _ sender: NetService,
        didNotResolve errorDict: [String: NSNumber]
    ) {
        resolved.removeValue(forKey: serviceKey(sender))
        publish()
    }

    func netServiceBrowser(
        _ browser: NetServiceBrowser,
        didNotSearch errorDict: [String: NSNumber]
    ) {
        publish()
    }

    private func publish() {
        let snapshot = resolved.values.sorted {
            ($0.name, $0.host, $0.port) < ($1.name, $1.host, $1.port)
        }
        onUpdate?(snapshot)
    }

    private func serviceKey(_ service: NetService) -> String {
        "\(service.name)|\(service.type)|\(service.domain)"
    }

    private func validPort(_ port: Int) -> Int? {
        (1...Int(UInt16.max)).contains(port) ? port : nil
    }

    private func preferredHost(for service: NetService) -> String? {
        // 受信側はIPv4で待ち受けるため、解決結果にIPv4があれば優先する。
        for address in service.addresses ?? [] {
            if let ipv4 = numericIPv4Address(from: address) {
                return ipv4
            }
        }
        return service.hostName?.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    private func numericIPv4Address(from data: Data) -> String? {
        guard data.count >= MemoryLayout<sockaddr_in>.size else {
            return nil
        }

        return data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else {
                return nil
            }

            var address = baseAddress.load(as: sockaddr_in.self)
            guard address.sin_family == sa_family_t(AF_INET) else {
                return nil
            }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = withUnsafePointer(to: &address) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    getnameinfo(
                        $0,
                        socklen_t(MemoryLayout<sockaddr_in>.size),
                        &host,
                        socklen_t(host.count),
                        nil,
                        0,
                        NI_NUMERICHOST
                    )
                }
            }
            guard result == 0 else {
                return nil
            }
            let hostBytes = host.map { UInt8(bitPattern: $0) }
            return String(decoding: hostBytes.prefix { $0 != 0 }, as: UTF8.self)
        }
    }
}
