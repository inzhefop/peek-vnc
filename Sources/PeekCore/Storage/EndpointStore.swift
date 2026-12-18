import Combine
import Foundation

/// Saved endpoints, persisted as JSON in Application Support.
@MainActor
public final class EndpointStore: ObservableObject {
    @Published public private(set) var endpoints: [Endpoint] = []
    @Published public private(set) var lastError: String?

    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
        load()
    }

    public static func standard() -> EndpointStore {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return EndpointStore(fileURL: base.appendingPathComponent("Peek VNC", isDirectory: true)
            .appendingPathComponent("endpoints.json"))
    }

    public func endpoint(_ id: UUID) -> Endpoint? {
        endpoints.first { $0.id == id }
    }

    /// Inserts or replaces (by id).
    public func save(_ endpoint: Endpoint) {
        if let i = endpoints.firstIndex(where: { $0.id == endpoint.id }) {
            endpoints[i] = endpoint
        } else {
            endpoints.append(endpoint)
        }
        persist()
    }

    public func delete(_ id: UUID) {
        endpoints.removeAll { $0.id == id }
        persist()
    }

    public func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        let moving = source.map { endpoints[$0] }
        let insertAt = destination - source.filter { $0 < destination }.count
        for i in source.sorted(by: >) { endpoints.remove(at: i) }
        endpoints.insert(contentsOf: moving, at: insertAt)
        persist()
    }

    public func markConnected(_ id: UUID, at date: Date = Date()) {
        guard let i = endpoints.firstIndex(where: { $0.id == id }) else { return }
        endpoints[i].lastConnected = date
        persist()
    }

    private func load() {
        guard let data = try? Data(contentsOf: fileURL) else { return }
        do {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            endpoints = try decoder.decode(StoredFile.self, from: data).endpoints
        } catch {
            lastError = "Could not read saved connections: \(error.localizedDescription)"
            // Keep the unreadable file instead of overwriting it on the next save.
            let backup = fileURL.deletingPathExtension().appendingPathExtension("corrupt.json")
            try? FileManager.default.removeItem(at: backup)
            try? FileManager.default.copyItem(at: fileURL, to: backup)
        }
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(StoredFile(version: 1, endpoints: endpoints)).write(to: fileURL, options: .atomic)
            lastError = nil
        } catch {
            lastError = "Could not save connections: \(error.localizedDescription)"
        }
    }

    private struct StoredFile: Codable {
        var version: Int
        var endpoints: [Endpoint]
    }
}
