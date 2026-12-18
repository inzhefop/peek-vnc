import Foundation

/// A VNC server advertised on the local network (`_rfb._tcp`), e.g. a Mac with Screen Sharing on.
struct NearbyServer: Identifiable, Hashable {
    let id: UUID
    let name: String
    let domain: String
}

/// Discovers `_rfb._tcp` services and resolves them to a host name and port.
@MainActor
final class BonjourBrowser: NSObject, ObservableObject {
    @Published private(set) var servers: [NearbyServer] = []

    private let browser = NetServiceBrowser()
    private var services: [UUID: NetService] = [:]
    private var resolvers: [ObjectIdentifier: (NetService, CheckedContinuation<(host: String, port: Int)?, Never>)] = [:]

    func start() {
        browser.delegate = self
        browser.searchForServices(ofType: "_rfb._tcp.", inDomain: "local.")
    }

    func stop() {
        browser.stop()
    }

    func resolve(_ server: NearbyServer) async -> (host: String, port: Int)? {
        guard let service = services[server.id] else { return nil }
        // Fresh instance per resolve so concurrent resolves don't share delegate state.
        let s = NetService(domain: service.domain, type: service.type, name: service.name)
        return await withCheckedContinuation { continuation in
            resolvers[ObjectIdentifier(s)] = (s, continuation)
            s.delegate = self
            s.resolve(withTimeout: 5)
        }
    }

    private func finishResolve(_ sender: NetService, _ result: (host: String, port: Int)?) {
        guard let (_, continuation) = resolvers.removeValue(forKey: ObjectIdentifier(sender)) else { return }
        sender.stop()
        continuation.resume(returning: result)
    }
}

extension BonjourBrowser: NetServiceBrowserDelegate, NetServiceDelegate {
    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        let name = service.name, domain = service.domain
        MainActor.assumeIsolated {
            guard !services.values.contains(where: { $0.name == name && $0.domain == domain }) else { return }
            let id = UUID()
            services[id] = service
            servers.append(NearbyServer(id: id, name: name, domain: domain))
            servers.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        }
    }

    nonisolated func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        let name = service.name, domain = service.domain
        MainActor.assumeIsolated {
            guard let id = services.first(where: { $0.value.name == name && $0.value.domain == domain })?.key else { return }
            services[id] = nil
            servers.removeAll { $0.id == id }
        }
    }

    nonisolated func netServiceDidResolveAddress(_ sender: NetService) {
        MainActor.assumeIsolated {
            guard let host = sender.hostName else { return finishResolve(sender, nil) }
            // Drop the trailing dot of the FQDN ("Mac.local." → "Mac.local").
            let trimmed = host.hasSuffix(".") ? String(host.dropLast()) : host
            finishResolve(sender, (trimmed, sender.port))
        }
    }

    nonisolated func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        MainActor.assumeIsolated { finishResolve(sender, nil) }
    }
}
