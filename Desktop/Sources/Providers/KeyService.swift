import Foundation
import IOKit

/// Auth transitions and network updates run on the main actor. A bridge can
/// synchronously read one coherent credential snapshot from its own actor.
final class KeyService {
    static let shared = KeyService()

    private struct Keys {
        var anthropic: String?
        var deepgram: String?
        var elevenlabs: String?
        var gemini: String?
        var generation: UInt64 = 0
    }

    private let lock = NSLock()
    private var keys = Keys()
    var anthropicAPIKey: String? { lock.withLock { keys.anthropic } }
    var deepgramAPIKey: String? { lock.withLock { keys.deepgram } }
    var elevenlabsAPIKey: String? { lock.withLock { keys.elevenlabs } }
    var geminiAPIKey: String? { lock.withLock { keys.gemini } }
    var geminiBaseURL: String { "\(backendUrl)/v1/gemini" }
    var geminiCredentialGeneration: UInt64 { lock.withLock { keys.generation } }
    var geminiCredential: (key: String?, baseURL: String, usesProxy: Bool, generation: UInt64) {
        let snapshot = lock.withLock { keys }
        return (snapshot.gemini, geminiBaseURL, snapshot.gemini != nil, snapshot.generation)
    }

    @MainActor private var refreshAfter = Date.distantPast
    @MainActor private var fetchID = UUID()
    @MainActor private var fetchTask: Task<Void, Never>?

    /// Resolve the ElevenLabs API key, waiting for KeyService if needed.
    /// Mirrors `TranscriptionService.resolveDeepgramKey` so callers have the
    /// same env-var-then-backend lookup order.
    static func resolveElevenLabsKey() async throws -> String {
        if let envKey = getenv("ELEVENLABS_API_KEY").flatMap({ String(validatingUTF8: $0) }), !envKey.isEmpty {
            return envKey
        }
        await KeyService.shared.ensureKeys()
        if let k = KeyService.shared.elevenlabsAPIKey, !k.isEmpty { return k }
        throw NSError(
            domain: "KeyService",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "ELEVENLABS_API_KEY not set"]
        )
    }

    /// Read dynamically so that KeyService.shared can be initialized before loadEnvironment()
    /// sets FAZM_BACKEND_URL via setenv(). If we cached this in init(), returning users would
    /// get an empty URL because AuthService.configure() triggers the singleton before AppState.init().
    private var backendUrl: String {
        Self.env("FAZM_BACKEND_URL").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
    private let deviceId: String

    private init() {
        self.deviceId = Self.getDeviceId()
    }

    /// Clear the previous account synchronously, before the new session can
    /// start work. Cancellation alone cannot invalidate a response already queued.
    @MainActor
    func invalidate() {
        cancelFetch()
        lock.withLock { keys = Keys(generation: keys.generation &+ 1) }
    }

    @MainActor
    private func cancelFetch() {
        fetchID = UUID()
        fetchTask?.cancel()
        fetchTask = nil
        refreshAfter = .distantPast
    }

    @MainActor
    private func pendingFetch() -> Task<Void, Never>? {
        if let fetchTask { return fetchTask }
        guard AuthService.shared.isSignedIn, !backendUrl.isEmpty, Date() >= refreshAfter else { return nil }
        let id = UUID()
        fetchID = id
        let task = Task { @MainActor [self] in
            defer { if id == fetchID { fetchTask = nil } }
            guard id == fetchID else { return }
            await fetchFromBackend(id: id)
        }
        fetchTask = task
        return task
    }

    @MainActor
    func fetchKeys() async {
        await pendingFetch()?.value
    }

    @MainActor
    @discardableResult
    func refetchAnthropicKey() async -> Bool {
        let oldKey = anthropicAPIKey
        cancelFetch()
        await fetchKeys()
        return anthropicAPIKey != oldKey
    }

    @MainActor
    func ensureKeys(timeout: TimeInterval = 10) async {
        guard let task = pendingFetch() else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await task.value }
            group.addTask { try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)) }
            await group.next()
            group.cancelAll()
        }
    }

    // Expiry here is only a refresh hint. The server verifies signatures,
    // identity and available allowance on every generation.
    static func nextRefresh(for token: String?, now: Date) -> Date {
        guard let token, !token.isEmpty else { return now.addingTimeInterval(900) }
        let fields = token.split(separator: ".", omittingEmptySubsequences: false)
        guard fields.count == 4, fields[0] == "fzg2", let expiry = Int64(fields[2]) else {
            return now.addingTimeInterval(3600)
        }
        return Date(timeIntervalSince1970: TimeInterval(expiry) - 300)
    }

    @MainActor
    private func fetchFromBackend(id: UUID) async {
        // Try up to 2 times: first with current token, then with a force-refreshed token
        for attempt in 1...2 {
            do {
                let forceRefresh = attempt > 1
                if forceRefresh {
                    log("KeyService: retrying with force-refreshed token")
                }
                let idToken = try await AuthService.shared.getIdToken(forceRefresh: forceRefresh)
                guard id == fetchID else { return }
                let authHeader = "Bearer \(idToken)"
                let url = URL(string: "\(backendUrl)/v1/keys")!
                var request = URLRequest(url: url)
                request.httpMethod = "POST"
                request.setValue(authHeader, forHTTPHeaderField: "Authorization")
                request.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
                request.timeoutInterval = 15

                let (data, response) = try await URLSession.shared.data(for: request)

                guard id == fetchID else { return }
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1

                if (status == 401 || status == 403) && attempt < 2 {
                    log("KeyService: fetch got \(status), will retry with refreshed token")
                    continue
                }

                guard status == 200 else {
                    log("KeyService: fetch failed with status \(status)")
                    return
                }

                struct KeysResponse: Decodable {
                    let anthropic_api_key: String
                    let deepgram_api_key: String
                    let elevenlabs_api_key: String?
                    let gemini_proxy_token: String?
                }

                let responseKeys = try JSONDecoder().decode(KeysResponse.self, from: data)
                func nonempty(_ value: String?) -> String? {
                    guard let value, !value.isEmpty else { return nil }
                    return value
                }
                // A missing proxy token revokes access. Never substitute a raw key.
                let token = nonempty(responseKeys.gemini_proxy_token)
                lock.withLock {
                    if keys.gemini != token { keys.generation &+= 1 }
                    keys.gemini = token
                    keys.anthropic = nonempty(responseKeys.anthropic_api_key)
                    keys.deepgram = nonempty(responseKeys.deepgram_api_key)
                    keys.elevenlabs = nonempty(responseKeys.elevenlabs_api_key)
                }
                refreshAfter = Self.nextRefresh(for: token, now: Date())
                log("KeyService: fetched keys (geminiProxy=\(token != nil))")
                return
            } catch {
                guard id == fetchID, !Task.isCancelled else { return }
                if attempt < 2 { continue }
                log("KeyService: could not fetch credentials")
            }
        }
    }

    // MARK: - Private Helpers

    private static func env(_ key: String) -> String {
        if let ptr = getenv(key) { return String(cString: ptr) }
        return ""
    }

    private static func getDeviceId() -> String {
        let platformExpert = IOServiceGetMatchingService(
            kIOMainPortDefault,
            IOServiceMatching("IOPlatformExpertDevice")
        )
        guard platformExpert != 0 else { return UUID().uuidString }
        defer { IOObjectRelease(platformExpert) }

        if let uuidCF = IORegistryEntryCreateCFProperty(
            platformExpert, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0
        )?.takeRetainedValue() as? String {
            return uuidCF
        }
        return UUID().uuidString
    }
}
