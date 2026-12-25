#!/bin/bash
# Run the real credential cache with fake sign-ins and intercepted HTTP.
# This does not start Fazm or read the user's Firebase session.
set -eu -o pipefail
cd "$(dirname "$0")/.."
{
  cat Desktop/Sources/Providers/KeyService.swift
  cat <<'SWIFT'

func log(_ message: String) {}

@MainActor
final class AuthService {
    static let shared = AuthService()
    var identity: String?
    var isSignedIn: Bool { identity != nil }
    var late: CheckedContinuation<String, Never>?
    func getIdToken(forceRefresh: Bool) async throws -> String {
        if identity == "slow" {
            return await withCheckedContinuation { late = $0 }
        }
        return identity!
    }
}

final class MockAPI: URLProtocol {
    static var count = 0
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        precondition(request.url?.absoluteString == "https://fazm.invalid/v1/keys")
        let account = String(request.value(forHTTPHeaderField: "Authorization")!.dropFirst(7))
        Self.count += 1
        let expires = Int(Date().timeIntervalSince1970) + (account == "soon" ? 90 : 3600)
        let token = account == "guest" ? "" : "fzg2.\(account).\(expires).mock"
        let reply = ["gemini_proxy_token": token, "gemini_api_key": "never-use",
                     "anthropic_api_key": "", "deepgram_api_key": account, "elevenlabs_api_key": account]
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client!.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: reply))
        client!.urlProtocolDidFinishLoading(self)
    }
}

setenv("FAZM_BACKEND_URL", "https://fazm.invalid", 1)
precondition(URLProtocol.registerClass(MockAPI.self))
Task { @MainActor in
    let keys = KeyService.shared
    let auth = AuthService.shared
    auth.identity = "guest"
    await keys.fetchKeys()
    precondition(keys.geminiAPIKey == nil && keys.deepgramAPIKey == "guest")
    let guest = keys.geminiCredentialGeneration
    keys.invalidate()
    auth.identity = "one"
    async let first: Void = keys.fetchKeys()
    async let second: Void = keys.ensureKeys()
    _ = await (first, second)
    let one = keys.geminiCredential
    precondition(one.key!.contains(".one.") && one.generation != guest && one.usesProxy)
    precondition(one.baseURL == "https://fazm.invalid/v1/gemini" && MockAPI.count == 2)
    print("PASS: guest upgrade, no raw-key fallback, concurrent fetch coalescing")
    keys.invalidate()
    precondition(keys.geminiAPIKey == nil && keys.elevenlabsAPIKey == nil)
    auth.identity = "slow"
    let old = Task { @MainActor in await keys.fetchKeys() }
    while auth.late == nil { await Task.yield() }
    keys.invalidate()
    auth.identity = "two"
    await keys.fetchKeys()
    auth.late!.resume(returning: "slow")
    await old.value
    precondition(keys.geminiAPIKey!.contains(".two.") && keys.deepgramAPIKey == "two")
    precondition(MockAPI.count == 3 && keys.geminiCredentialGeneration != one.generation)
    print("PASS: switched accounts, late previous login ignored")
    keys.invalidate()
    auth.identity = "soon"
    await keys.fetchKeys()
    auth.identity = "renewed"
    await keys.ensureKeys()
    precondition(keys.geminiAPIKey!.contains(".renewed."))
    auth.identity = "guest"
    _ = await keys.refetchAnthropicKey()
    precondition(keys.geminiAPIKey == nil && keys.deepgramAPIKey == "guest")
    keys.invalidate()
    auth.identity = nil
    await keys.ensureKeys()
    precondition(keys.geminiAPIKey == nil && keys.deepgramAPIKey == nil && MockAPI.count == 6)
    print("PASS: pre-expiry refresh, revoked access, signed out")
    exit(0)
}
DispatchQueue.main.asyncAfter(deadline: .now() + 20) { exit(1) }
dispatchMain()
SWIFT
} | xcrun swift -
