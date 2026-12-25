import Foundation

/// Thread-safe box for a continuation that can be resumed synchronously from any context
/// (including `withTaskCancellationHandler`'s `onCancel` which runs on an arbitrary thread).
/// This avoids the race where `Task { await actor.method() }` in onCancel never executes
/// because the actor is being deallocated during autorelease pool drain.
private final class ContinuationBox<T, E: Error>: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<T, E>?
  private var generation: UInt64 = 0

  /// Store a continuation with its generation token.
  func store(_ c: CheckedContinuation<T, E>, generation g: UInt64) {
    lock.lock()
    continuation = c
    generation = g
    lock.unlock()
  }

  /// Resume and clear the continuation if it matches the expected generation.
  /// Returns true if it was resumed.
  @discardableResult
  func resume(throwing error: E, ifGeneration expected: UInt64) -> Bool {
    lock.lock()
    guard generation == expected, let c = continuation else {
      lock.unlock()
      return false
    }
    continuation = nil
    lock.unlock()
    c.resume(throwing: error)
    return true
  }

  /// Resume and clear the continuation unconditionally (for deinit / stop).
  /// Returns true if there was a pending continuation.
  @discardableResult
  func resumeAny(throwing error: E) -> Bool {
    lock.lock()
    guard let c = continuation else {
      lock.unlock()
      return false
    }
    continuation = nil
    lock.unlock()
    c.resume(throwing: error)
    return true
  }

  /// Resume with a value if a continuation is pending. Returns true if resumed.
  @discardableResult
  func resume(returning value: T) -> Bool {
    lock.lock()
    guard let c = continuation else {
      lock.unlock()
      return false
    }
    continuation = nil
    lock.unlock()
    c.resume(returning: value)
    return true
  }

  /// Check if a continuation is currently pending.
  var isPending: Bool {
    lock.lock()
    let pending = continuation != nil
    lock.unlock()
    return pending
  }

  /// Check if pending and matches generation.
  func isPending(generation expected: UInt64) -> Bool {
    lock.lock()
    let match = continuation != nil && generation == expected
    lock.unlock()
    return match
  }

  /// Clear without resuming (only for when generation has already moved on).
  func clear(ifGeneration expected: UInt64) {
    lock.lock()
    if generation == expected {
      continuation = nil
    }
    lock.unlock()
  }
}

/// Observable registry of slash commands the agent currently accepts. Driven
/// off ACP `available_commands_update` notifications via ChatProvider; the
/// chat-input popover (`AskAIInputView`, `AIResponseView.followUpInputView`)
/// reads from this singleton without DI plumbing because the command set is
/// effectively global across floating + detached sessions.
@MainActor
final class SlashCommandRegistry: ObservableObject {
    static let shared = SlashCommandRegistry()
    @Published var commands: [ACPBridge.AvailableCommand] = []
    private init() {}
}

/// Manages a long-lived Node.js subprocess running the ACP (Agent Client Protocol) bridge.
/// Supports two modes: bundled Anthropic API key or user's personal OAuth.
/// Communication uses JSON lines over stdin/stdout pipes.
actor ACPBridge {

  // MARK: - Types

  /// Result from a query
  struct QueryResult {
    let text: String
    let costUsd: Double
    let sessionId: String
    /// Model id the bridge actually used for this turn (e.g. "claude-sonnet-4-6",
    /// "gemini-2.5-pro", "gpt-5.4/high"). Empty string when the bridge didn't
    /// stamp one — callers should fall back to `ShortcutSettings.selectedModel`.
    let model: String
    let inputTokens: Int
    let outputTokens: Int
    let cacheReadTokens: Int
    let cacheWriteTokens: Int
    /// True when the bridge ended the query because of a user-initiated
    /// interrupt (Stop button or interrupt+send). `text` is the partial
    /// streamed-so-far response; callers should stamp a marker so it
    /// doesn't look like a phantom reply to the next user message.
    let interrupted: Bool
  }

  /// Callback for streaming text deltas
  typealias TextDeltaHandler = @Sendable (String) -> Void

  /// Callback for Fazm tool calls that need Swift execution
  typealias ToolCallHandler = @Sendable (String, String, [String: Any]) async -> String

  /// Callback for tool activity events (name, status, toolUseId?, input?)
  typealias ToolActivityHandler = @Sendable (String, String, String?, [String: Any]?) -> Void

  /// Callback for thinking text deltas
  typealias ThinkingDeltaHandler = @Sendable (String) -> Void

  /// Callback for text block boundary (new content block from API)
  typealias TextBlockBoundaryHandler = @Sendable () -> Void

  /// Callback for tool result display (toolUseId, name, output)
  typealias ToolResultDisplayHandler = @Sendable (String, String, String) -> Void

  /// Callback for auth required events (methods array, optional auth URL)
  typealias AuthRequiredHandler = @Sendable ([[String: Any]], String?) -> Void

  /// Callback for auth success
  typealias AuthSuccessHandler = @Sendable () -> Void

  /// Callback for auth timeout (reason string)
  typealias AuthTimeoutHandler = @Sendable (String) -> Void

  /// Callback for auth failed (reason string, HTTP status code)
  typealias AuthFailedHandler = @Sendable (String, Int?) -> Void

  /// Status events forwarded from the ACP SDK (compaction, tasks, tool progress)
  enum StatusEvent: Sendable {
    /// Agent is compacting context (true) or finished compacting (false)
    case compacting(Bool)
    /// Compaction boundary with token count before compaction
    case compactBoundary(trigger: String, preTokens: Int)
    /// Sub-task/agent started
    case taskStarted(taskId: String, description: String)
    /// Sub-task/agent completed/failed/stopped
    case taskNotification(taskId: String, status: String, summary: String)
    /// Tool execution progress (elapsed time)
    case toolProgress(toolUseId: String, toolName: String, elapsedTimeSeconds: Double)
    /// Collapsed summary of multiple tool calls
    case toolUseSummary(summary: String)
    /// Rate limit info from Claude API (utilization warnings & rejections)
    case rateLimit(status: String, resetsAt: Double?, rateLimitType: String?, utilization: Double?)
    /// Session/resume failed upstream — bridge created a fresh session in its place.
    /// `contextRestored` is true when the bridge was able to replay local history.
    case sessionExpired(oldSessionId: String, newSessionId: String, contextRestored: Bool, restoredMessageCount: Int, reason: String)
    /// Tool-timeout watchdog auto-canceled the in-flight ACP session. Surfaces
    /// the cancellation as a structured event so the UI can show a system card
    /// (instead of an opaque silence after the tool's `tool_result_display` error).
    case toolHangCanceled(toolName: String, toolUseId: String, durationSeconds: Double, reason: String)
    /// Subagent-liveness watchdog auto-canceled the in-flight ACP session
    /// because a `Task` subagent appears to have died silently (its `.output`
    /// file is 0 bytes and untouched for the stale threshold). Distinct from
    /// `toolHangCanceled` because the trigger and UX explanation differ.
    case taskHangCanceled(taskId: String, description: String, durationSeconds: Double, reason: String)
    /// Live, non-canceling signal that an in-flight `mcp__*` tool stopped
    /// emitting status updates past the stall threshold (the SDK→MCP forward
    /// is wedged — typical case: Playwright on a dead Chrome extension).
    /// `stalled: true` fires once on entering the silence; `stalled: false`
    /// fires when updates resume or the tool leaves the in-flight set. The
    /// UI surfaces a "<tool> is not responding… Ns" indicator and escalates
    /// Stop to a Force stop affordance. The turn is NOT canceled by this.
    case toolStalled(toolName: String, toolUseId: String, stalled: Bool, elapsedSeconds: Double)
    /// Bridge force-stop completed: `session/cancel` was sent AND the
    /// Playwright MCP subprocess(es) were SIGKILLed so the in-flight tool
    /// died instead of hanging. UI renders a system card explaining the
    /// reset and offering Retry. `killedPids` is informational.
    case toolForceStopped(toolName: String, toolUseId: String, killedPids: [Int], reason: String)
    /// New ACP session was created (`isResume == false`) or resumed (`isResume == true`).
    /// Fires BEFORE the first prompt notification, so the client can persist the
    /// sessionId immediately. Without this, errors mid-stream (rate limit, credit
    /// exhausted, network) lose the conversation because sessionId was only saved on
    /// the success path. See ChatProvider.onStatusEvent for the persistence wiring.
    case sessionStarted(sessionId: String, sessionKey: String?, isResume: Bool)
  }

  /// Callback for status events (compaction, tasks, tool progress)
  typealias StatusEventHandler = @Sendable (StatusEvent) -> Void

  /// Inbound message types (Bridge → Swift, read from stdout)
  private enum InboundMessage {
    case `init`(sessionId: String)
    case textDelta(text: String)
    case thinkingDelta(text: String)
    case textBlockBoundary
    case toolUse(callId: String, name: String, input: [String: Any])
    case toolActivity(name: String, status: String, toolUseId: String?, input: [String: Any]?)
    case toolResultDisplay(toolUseId: String, name: String, output: String)
    case result(
      text: String, sessionId: String, model: String, costUsd: Double?, inputTokens: Int, outputTokens: Int,
      cacheReadTokens: Int, cacheWriteTokens: Int, interrupted: Bool)
    case error(message: String)
    case authRequired(methods: [[String: Any]], authUrl: String?)
    case authSuccess
    case authTimeout(reason: String)
    case authFailed(reason: String, httpStatus: Int?)
    case creditExhausted(message: String)
    /// Anthropic returned `overloaded_error` (HTTP 529) — their servers are
    /// overloaded. Distinct from `creditExhausted` because the user did NOT hit
    /// a usage limit; nothing about the account is wrong, the upstream is just
    /// down. Surface as a transient retryable error, no mode switch.
    case upstreamOverloaded(message: String)
    /// Built-in (bundled API key) mode failed authentication. Bridge is signaling
    /// that the key may have been rotated or revoked. ChatProvider should refetch
    /// from `/v1/keys`, restart the bridge, and silently retry — NOT trigger OAuth.
    case builtinKeyInvalid(message: String)
    case statusChange(status: String?)
    case compactBoundary(trigger: String, preTokens: Int)
    case taskStarted(taskId: String, description: String)
    case taskNotification(taskId: String, status: String, summary: String)
    case toolProgress(toolUseId: String, toolName: String, elapsedTimeSeconds: Double)
    case toolUseSummary(summary: String)
    case rateLimit(status: String, resetsAt: Double?, rateLimitType: String?, utilization: Double?, overageStatus: String?, overageDisabledReason: String?)
    case apiRetry(httpStatus: Int?, errorType: String, attempt: Int, maxRetries: Int)
    case observerPoll
    case observerStatus(running: Bool)
    case modelsAvailable(models: [[String: Any]])
    case mcpServersAvailable(servers: [[String: Any]])
    case sessionExpired(oldSessionId: String, newSessionId: String, contextRestored: Bool, restoredMessageCount: Int, reason: String, sessionKey: String?)
    case toolHangCanceled(toolName: String, toolUseId: String, durationSeconds: Double, reason: String, sessionKey: String?)
    case taskHangCanceled(taskId: String, description: String, durationSeconds: Double, reason: String, sessionKey: String?)
    case toolStalled(toolName: String, toolUseId: String, stalled: Bool, elapsedSeconds: Double, sessionKey: String?)
    case toolForceStopped(toolName: String, toolUseId: String, killedPids: [Int], reason: String, sessionKey: String?)
    case sessionStarted(sessionId: String, sessionKey: String?, isResume: Bool)
    /// Emitted by the bridge once `preWarmSession` resolves (success or failure).
    /// Pairs with `bridge_warmup_started` (fired in Swift right before `ensureBridgeStarted()`)
    /// so we can compute the cold-start window in PostHog and confirm/refute the
    /// warmup-race hypothesis (user types before warmup is done → pre_response failure).
    case warmupComplete(durationMs: Double, sessionKeys: [String], ok: Bool, error: String?, failureStage: String?, failedSessions: [String], stderrTail: String?)
    case codexProbeResult(ok: Bool, agent: String?, authMethods: [String], currentModelId: String?, availableModels: [[String: Any]], authMode: String, error: String?)
    /// Gemini ACP backend reachability + model list (gated on FAZM_GEMINI_ENABLED).
    /// `disabled=true` when the bridge flag is off; in that case `availableModels` is empty.
    case geminiProbeResult(ok: Bool, disabled: Bool, agent: String?, authMethods: [String], currentModelId: String?, availableModels: [[String: Any]], error: String?)
    case codexLoginUrl(url: String)
    case codexLoginComplete
    case codexLoginError(error: String)
    /// Slash command list advertised by the agent, forwarded via ACP
    /// `available_commands_update`. Drives the input-field popover.
    case availableCommandsUpdate(commands: [AvailableCommand])
    /// Confirmation that `session/fork` succeeded upstream.
    case sessionForked(fromSessionId: String, toSessionId: String, fromSessionKey: String, toSessionKey: String)
    /// Approval gate parked a tool-permission request pending a user decision
    /// (FAZM_APPROVAL_MODE=destructive|always). Answer with
    /// `sendPermissionResponse(id:optionId:)`.
    case permissionRequest(request: PermissionRequest)
    /// A gated permission request resolved WITHOUT a user decision (300s
    /// timeout, interrupt, session close, or bridge shutdown flushed it as
    /// cancelled). The UI clears the approval card for `id`.
    case permissionTimeout(id: String, reason: String)
    /// Bridge auto-fell-back off a model variant the user's account lacks the
    /// entitlement for (e.g. `[1m]` 1M-context requires the paid Claude add-on).
    /// Triggers a sticky-hide of those variants in `ShortcutSettings`.
    case modelEntitlementMissing(model: String, downgradedTo: String, reason: String)
  }

  // MARK: - Configuration

  /// How the bridge authenticates with Claude
  enum BridgeMode {
    /// User's own Claude account via OAuth (strip API key)
    case personalOAuth
    /// Bundled Anthropic API key (direct API, fastest)
    case bundledKey(apiKey: String)

    var isPersonalOAuth: Bool {
      if case .personalOAuth = self { return true }
      return false
    }
  }

  /// User-configured Anthropic-compatible endpoint, if it is safe to pass to
  /// the SDK. Invalid values are ignored so a typo can't brick chat.
  static func validCustomAPIEndpoint(from defaults: UserDefaults = .standard) -> String? {
    guard let raw = defaults.string(forKey: "customApiEndpoint") else { return nil }
    return validCustomAPIEndpoint(raw)
  }

  static func validCustomAPIEndpoint(_ raw: String) -> String? {
    let endpoint = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !endpoint.isEmpty,
      let url = URL(string: endpoint),
      let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      let host = url.host,
      !host.isEmpty else {
      return nil
    }
    return endpoint
  }

  /// Max seconds to wait for ANY message from a Custom API Endpoint before
  /// treating the query as stalled. Generous on purpose: a slow local model's
  /// first token should not be cut off, so this only trips when an unreachable
  /// or misconfigured endpoint returns nothing at all. Reset on every inbound
  /// message, so a working-but-slow endpoint that keeps streaming never hits it.
  /// Mirrors the warmup-side CUSTOM_ENDPOINT_WARMUP_TIMEOUT_MS guard in the bridge.
  static let customEndpointQueryInactivityTimeout: TimeInterval = 120

  let mode: BridgeMode

  // The bridge and its tools inherit an immutable credential at launch.
  private var geminiGeneration: UInt64?
  private var missingGeminiToken = false
  private var activeQueries = 0
  private var retiring = false

  private var credentialsAreCurrent: Bool {
    !retiring && geminiGeneration == KeyService.shared.geminiCredentialGeneration
  }

  /// Let other windows finish existing turns, but never dispatch a new turn
  /// with the previous account's token or a token that was just refreshed.
  func retireIfCredentialsChanged() -> Bool {
    guard !credentialsAreCurrent else { return false }
    retiring = true
    if activeQueries == 0 { stop() }
    return true
  }

  /// Persistent auth handler called whenever auth_required arrives (even outside query)
  var onAuthRequiredGlobal: AuthRequiredHandler?
  /// Persistent auth success handler called whenever auth_success arrives (even outside query)
  var onAuthSuccessGlobal: AuthSuccessHandler?
  /// Persistent auth timeout handler called whenever auth_timeout arrives (even outside query)
  var onAuthTimeoutGlobal: AuthTimeoutHandler?
  /// Persistent auth failed handler called when token exchange is rejected (e.g. 403)
  var onAuthFailedGlobal: AuthFailedHandler?
  /// Called when the chat observer session completes a batch and new cards may be available
  var onChatObserverPoll: (() -> Void)?
  /// Called when the chat observer starts or stops processing a batch
  var onChatObserverStatusChange: ((_ running: Bool) -> Void)?
  /// Called when the ACP SDK reports available models (after session/new)
  var onModelsAvailable: ((_ models: [(modelId: String, name: String, description: String?)]) -> Void)?
  /// Called when the bridge auto-falls back off a model variant the account lacks
  /// the entitlement for (e.g. `[1m]`). Drives `ShortcutSettings`'s sticky-hide flag.
  var onModelEntitlementMissing: ((_ model: String, _ downgradedTo: String, _ reason: String) -> Void)?
  /// Called when the bridge reports codex_probe_result (Codex backend reachability + auth state)
  var onCodexProbeResult: ((_ ok: Bool, _ agent: String?, _ authMethods: [String], _ currentModelId: String?, _ availableModels: [[String: Any]], _ authMode: String, _ error: String?) -> Void)?
  /// Called when the bridge reports gemini_probe_result (Gemini ACP backend reachability + model list).
  /// `disabled=true` means FAZM_GEMINI_ENABLED is off; treat as "no gemini models" and do not surface error.
  var onGeminiProbeResult: ((_ ok: Bool, _ disabled: Bool, _ agent: String?, _ authMethods: [String], _ currentModelId: String?, _ availableModels: [[String: Any]], _ error: String?) -> Void)?
  /// Called when the bridge starts the Codex OAuth flow and needs the browser opened
  var onCodexLoginUrl: ((_ url: String) -> Void)?
  /// Called when Codex OAuth flow completes and auth.json has been written
  var onCodexLoginComplete: (() -> Void)?
  /// Called when Codex OAuth flow fails
  var onCodexLoginError: ((_ error: String) -> Void)?
  /// Global tool call handler for background sessions (chat observer) — processes tool_use even when no query is active
  var onBackgroundToolCall: ToolCallHandler?
  /// Called when the bridge finishes pre-warming sessions (success or failure).
  /// Set in ChatProvider.ensureBridgeStarted to fire `bridge_warmup_ready`.
  var onWarmupComplete: ((_ durationMs: Double, _ sessionKeys: [String], _ ok: Bool, _ error: String?, _ failureStage: String?, _ failedSessions: [String], _ stderrTail: String?) -> Void)?
  /// Called when the agent updates its slash-command list (via ACP
  /// `available_commands_update`). Drives the slash-command popover in the
  /// input fields. Scoped by sessionKey so each pop-out can render its own
  /// command set independently.
  var onAvailableCommandsUpdate: ((_ sessionKey: String?, _ commands: [AvailableCommand]) -> Void)?
  /// Called when a `session/fork` outbound succeeds. Carries both ends of the
  /// branch so the UI can pivot to the new session while keeping the source
  /// session resumable.
  var onSessionForked: ((_ fromSessionId: String, _ toSessionId: String, _ fromSessionKey: String, _ toSessionKey: String) -> Void)?
  /// Called when the bridge's approval gate parks a tool-permission request
  /// pending a user decision (permission_request event). Fires regardless of
  /// whether a query continuation is active — the card must render mid-turn.
  var onPermissionRequestGlobal: (@Sendable (_ sessionKey: String?, _ request: PermissionRequest) -> Void)?
  /// Called when a gated permission request resolved without a user decision
  /// (timeout / interrupt / session close / bridge shutdown). Clears the card.
  var onPermissionTimeoutGlobal: (@Sendable (_ id: String) -> Void)?

  /// Safety-net: called when a `.result` arrives for a sessionKey that has no
  /// active continuation AND no live-transfer alias pointing to it. Two
  /// known failure modes feed this:
  ///   1. popOut mid-turn + interrupt — a streaming bubble in a detached
  ///      window would spin forever because the in-flight `submitQuery`
  ///      that would normally finalize it is keyed under a stale name.
  ///   2. Session resume after `./run.sh` rebuild — the agent emits the
  ///      resumed turn's deltas + result under a sessionKey that doesn't
  ///      match the surface currently subscribed to that sessionId
  ///      (e.g. agent says `floating`, onboarding view subscribes via
  ///      `onboarding`). The message body would be silently dropped.
  /// `text` carries the final assistant payload so the handler can salvage
  /// it into the matching chat surface rather than just clearing flags.
  var onOrphanedResult: ((_ sessionKey: String?, _ sessionId: String, _ interrupted: Bool, _ text: String) -> Void)?

  /// One selectable option of a gated tool-permission request (ACP
  /// `PermissionOption`): allow_once / allow_always / reject_once / reject_always.
  struct PermissionOption: Equatable, Sendable {
    let optionId: String
    let kind: String
    let name: String
  }

  /// A gated tool-permission request forwarded by the bridge's approval gate
  /// (FAZM_APPROVAL_MODE=destructive|always — "Ask before file edits & shell
  /// commands"). The UI renders an approval card and answers via
  /// `sendPermissionResponse(id:optionId:)`. `id` is the bridge's gate id —
  /// opaque to Swift, echo it back verbatim.
  struct PermissionRequest: Equatable, Sendable, Identifiable {
    let id: String
    let toolCallId: String
    /// Human-readable tool description, e.g. "Run `ls /tmp`".
    let title: String
    /// ACP tool-call kind: edit | delete | move | execute | read | search | fetch | think | other
    let kind: String
    let options: [PermissionOption]

    var allowAlwaysOption: PermissionOption? { options.first { $0.kind == "allow_always" } }
    var allowOnceOption: PermissionOption? { options.first { $0.kind == "allow_once" } }
    var rejectOption: PermissionOption? { options.first { $0.kind.hasPrefix("reject") } }
  }

  /// A slash command advertised by the agent. Mirrors ACP's `AvailableCommand`
  /// schema. Rendered in the input-field popover when the user types `/`.
  struct AvailableCommand: Equatable, Sendable, Identifiable {
    let name: String          // e.g. "compact" (no leading slash)
    let description: String
    let inputHint: String?    // optional argument hint, e.g. "[focus]"

    var id: String { name }
  }

  func setChatObserverPollHandler(_ handler: @escaping @Sendable () -> Void) {
    self.onChatObserverPoll = handler
  }

  func setChatObserverStatusHandler(_ handler: @escaping @Sendable (_ running: Bool) -> Void) {
    self.onChatObserverStatusChange = handler
  }

  func setModelsAvailableHandler(_ handler: @escaping @Sendable (_ models: [(modelId: String, name: String, description: String?)]) -> Void) {
    self.onModelsAvailable = handler
  }

  func setModelEntitlementMissingHandler(_ handler: @escaping @Sendable (_ model: String, _ downgradedTo: String, _ reason: String) -> Void) {
    self.onModelEntitlementMissing = handler
  }

  func setCodexProbeResultHandler(_ handler: @escaping @Sendable (_ ok: Bool, _ agent: String?, _ authMethods: [String], _ currentModelId: String?, _ availableModels: [[String: Any]], _ authMode: String, _ error: String?) -> Void) {
    self.onCodexProbeResult = handler
  }

  func setGeminiProbeResultHandler(_ handler: @escaping @Sendable (_ ok: Bool, _ disabled: Bool, _ agent: String?, _ authMethods: [String], _ currentModelId: String?, _ availableModels: [[String: Any]], _ error: String?) -> Void) {
    self.onGeminiProbeResult = handler
  }

  func setCodexLoginHandlers(
    onUrl: @escaping @Sendable (_ url: String) -> Void,
    onComplete: @escaping @Sendable () -> Void,
    onError: @escaping @Sendable (_ error: String) -> Void
  ) {
    self.onCodexLoginUrl = onUrl
    self.onCodexLoginComplete = onComplete
    self.onCodexLoginError = onError
  }

  func setBackgroundToolCallHandler(_ handler: @escaping ToolCallHandler) {
    self.onBackgroundToolCall = handler
  }

  func setWarmupCompleteHandler(_ handler: @escaping @Sendable (_ durationMs: Double, _ sessionKeys: [String], _ ok: Bool, _ error: String?, _ failureStage: String?, _ failedSessions: [String], _ stderrTail: String?) -> Void) {
    self.onWarmupComplete = handler
  }

  func setAvailableCommandsUpdateHandler(_ handler: @escaping @Sendable (_ sessionKey: String?, _ commands: [AvailableCommand]) -> Void) {
    self.onAvailableCommandsUpdate = handler
  }

  func setSessionForkedHandler(_ handler: @escaping @Sendable (_ fromSessionId: String, _ toSessionId: String, _ fromSessionKey: String, _ toSessionKey: String) -> Void) {
    self.onSessionForked = handler
  }

  func setOrphanedResultHandler(_ handler: @escaping @Sendable (_ sessionKey: String?, _ sessionId: String, _ interrupted: Bool, _ text: String) -> Void) {
    self.onOrphanedResult = handler
  }

  func setGlobalAuthHandlers(
    onAuthRequired: AuthRequiredHandler?,
    onAuthSuccess: AuthSuccessHandler?,
    onAuthTimeout: AuthTimeoutHandler? = nil,
    onAuthFailed: AuthFailedHandler? = nil
  ) {
    self.onAuthRequiredGlobal = onAuthRequired
    self.onAuthSuccessGlobal = onAuthSuccess
    self.onAuthTimeoutGlobal = onAuthTimeout
    self.onAuthFailedGlobal = onAuthFailed
  }

  /// Register the approval-gate handlers (permission_request / permission_timeout).
  /// Mirrors `setGlobalAuthHandlers` — ChatProvider re-registers these whenever
  /// it (re)creates a bridge.
  func setPermissionHandlers(
    onRequest: (@Sendable (_ sessionKey: String?, _ request: PermissionRequest) -> Void)?,
    onTimeout: (@Sendable (_ id: String) -> Void)?
  ) {
    self.onPermissionRequestGlobal = onRequest
    self.onPermissionTimeoutGlobal = onTimeout
  }

  init(mode: BridgeMode = .personalOAuth) {
    self.mode = mode
  }

  // MARK: - State

  private var process: Process?
  private var stdinPipe: Pipe?
  private var stdoutPipe: Pipe?
  private var stderrPipe: Pipe?
  private var isRunning = false
  private var readTask: Task<Void, Never>?
  /// Incremented each time start() is called; stale termination handlers check this
  private var processGeneration: UInt64 = 0

  /// Pending messages from the bridge (legacy, for messages without sessionKey)
  private var pendingMessages: [InboundMessage] = []
  /// Lock-protected continuation box: can be resumed synchronously from onCancel without actor hop.
  /// Legacy: used for messages without sessionKey or when no per-session box exists.
  private let continuationBox = ContinuationBox<InboundMessage, Error>()
  private var messageGeneration: UInt64 = 0

  /// Per-session continuation boxes for concurrent query support
  private var sessionContinuations: [String: ContinuationBox<InboundMessage, Error>] = [:]
  /// Per-session pending message queues
  private var sessionPendingMessages: [String: [InboundMessage]] = [:]
  /// Per-session message generations (for timeout tracking)
  private var sessionMessageGenerations: [String: UInt64] = [:]
  /// Per-session interrupt flags
  private var sessionInterrupted: [String: Bool] = [:]
  /// Per-session ACP tool counts (for timeout deferral). Populated by parsing
  /// `session=<sessionKey>` out of the bridge's "Tool started/completed" stderr
  /// lines, so one busy session's tools no longer prevent OTHER sessions'
  /// `waitForMessage` from timing out. Before this was per-session, a single
  /// stuck pop-out could keep every other pop-out in `timeout deferred` for
  /// up to ~1 hour because the global activity counter masked their idleness.
  private var sessionAcpToolsRunning: [String: Int] = [:]
  /// Per-session timestamp of the most recent Tool started/completed event.
  /// Used together with `sessionAcpToolsRunning` so `hasRecentToolActivity(sessionKey:)`
  /// can answer per-session instead of leaking activity across sessions.
  private var sessionLastToolActivityAt: [String: Date] = [:]
  /// Reverse map: ACP sessionId → sessionKey. Populated from session_started
  /// and session_expired events. Used as a routing fallback in deliverMessage
  /// when an inbound message (typically a cancellation `result`) arrives
  /// without a sessionKey field — usually because the bridge unregistered the
  /// session before emitting the catch-block result. Without this fallback the
  /// per-pop-out continuation never resumes and the loading spinner spins
  /// indefinitely (the steady-state query loop has no inactivity timeout —
  /// cancellation is user-initiated via the stop button).
  private var sessionIdToKey: [String: String] = [:]

  /// Aliases that redirect lookups on an OLD session key to a NEW one. Set by
  /// `transferSession(hadInFlight: true)` so the in-flight `query()` loop —
  /// whose local `sessionKey` was captured by value at function entry —
  /// keeps consuming messages under the new key after the user pops out.
  /// Cleared in `query()`'s defer block, so a follow-up query on the OLD key
  /// (e.g. the freshly re-warmed "floating" after popOut) starts fresh.
  private var sessionKeyAliases: [String: String] = [:]

  /// Set when stderr indicates OOM so handleTermination can throw the right error
  private var lastExitWasOOM = false
  /// Set when interrupt() is called so query() can skip remaining tool calls (legacy, for non-session queries)
  private var isInterrupted = false
  /// Counts ACP tools currently running (incremented on "Tool started", decremented on "Tool completed").
  /// Kept for any future timeout-bounded callers of waitForMessage(timeout:) that
  /// want to defer their cap while tools are active. The steady-state query loop
  /// no longer enforces an inactivity timeout. (legacy)
  private var acpToolsRunning: Int = 0
  /// Timestamp of the most recent Tool started/completed event from ACP stderr.
  /// Paired with toolActivityWindow by the deferral logic in waitForMessage so
  /// brief gaps between two tool calls don't trip a premature timeout when a
  /// caller does pass a timeout.
  private var lastToolActivityAt: Date?
  /// Sliding activity window for the (timeout-bounded) deferral path in
  /// waitForMessage. 60s is comfortably longer than the typical inter-tool gap.
  private let toolActivityWindow: TimeInterval = 60

  /// Whether the bridge subprocess is alive and ready
  var isAlive: Bool { isRunning }

  deinit {
    // Resume any pending continuation to prevent "SWIFT TASK CONTINUATION MISUSE" crash.
    // The lock-protected box is safe to access from deinit (no actor hop needed).
    continuationBox.resumeAny(throwing: BridgeError.stopped)
    for (_, box) in sessionContinuations {
      box.resumeAny(throwing: BridgeError.stopped)
    }
  }

  // MARK: - Lifecycle

  /// Start the Node.js ACP bridge process
  func start() async throws {
    guard !isRunning else { return }

    // Clean up any leftover state from a previous crashed process
    readTask?.cancel()
    readTask = nil
    process = nil
    closePipes()
    pendingMessages.removeAll()
    continuationBox.resumeAny(throwing: BridgeError.stopped)
    lastExitWasOOM = false

    // Sweep any orphaned bridge / ACP / codex-acp processes left over from prior
    // app runs that crashed without graceful shutdown. Each orphan can hold ~600MB
    // of `claude` CLI + MCP servers, so this is critical hygiene before launching
    // a new bridge. Belt-and-suspenders alongside the in-bridge PPID watchdog.
    Self.sweepOrphanedBridges()

    let nodePath = Self.findNodeBinary()
    guard let nodePath else {
      throw BridgeError.nodeNotFound
    }

    let bridgePath = Self.findBridgeScript()
    guard let bridgePath else {
      throw BridgeError.bridgeScriptNotFound
    }

    let nodeExists = FileManager.default.isExecutableFile(atPath: nodePath)
    let bridgeExists = FileManager.default.fileExists(atPath: bridgePath)
    let bridgeDir = (bridgePath as NSString).deletingLastPathComponent
    let pkgJsonPath = ((bridgeDir as NSString).deletingLastPathComponent as NSString)
      .appendingPathComponent("package.json")
    let pkgJsonExists = FileManager.default.fileExists(atPath: pkgJsonPath)
    log(
      "ACPBridge: starting with node=\(nodePath) (exists=\(nodeExists)), bridge=\(bridgePath) (exists=\(bridgeExists)), package.json=\(pkgJsonExists)"
    )

    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: nodePath)
    proc.arguments = ["--max-old-space-size=256", "--max-semi-space-size=16", bridgePath]

    // Pin the bridge's working directory to the user's home, not whatever cwd
    // LaunchServices handed us (often /private/var/folders/... when launched from
    // Finder or LaunchAgent). Without this, `process.cwd()` inside the Node bridge
    // becomes a temp dir, which then leaks through as the chat workspace whenever
    // the Swift side sends a nil/empty cwd (new chat, no inherited workspace).
    proc.currentDirectoryURL = URL(fileURLWithPath: NSHomeDirectory())

    // Build the bridge launch environment (auth mode, MCP wiring, browser mode,
    // Composio token, etc.). Extracted into makeBridgeEnvironment so the in-app
    // routine scheduler (RoutineScheduler) can spawn cron-runner.mjs — which spawns
    // its own headless bridge — with byte-identical auth/MCP env. A var added there
    // for interactive chat is then automatically inherited by routines.
    let gemini = KeyService.shared.geminiCredential
    let bridgeEnv = await Self.makeBridgeEnvironment(
      mode: mode, nodePath: nodePath, interactive: true, gemini: gemini)
    guard gemini.generation == KeyService.shared.geminiCredentialGeneration else {
      throw BridgeError.agentError("Fazm account access changed. Please try again.")
    }
    geminiGeneration = gemini.generation
    missingGeminiToken = bridgeEnv["FAZM_GEMINI_ENABLED"] == "true" && bridgeEnv["GEMINI_API_KEY"] == nil
    proc.environment = bridgeEnv

    let stdin = Pipe()
    let stdout = Pipe()
    let stderr = Pipe()

    proc.standardInput = stdin
    proc.standardOutput = stdout
    proc.standardError = stderr

    self.stdinPipe = stdin
    self.stdoutPipe = stdout
    self.stderrPipe = stderr
    self.process = proc

    // Read stderr for logging and OOM detection
    stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
      let data = handle.availableData
      if !data.isEmpty, let text = String(data: data, encoding: .utf8) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        // Tool timeouts are real anomalies — capture in Sentry as errors, not just breadcrumbs
        if text.contains("Tool TIMEOUT") {
          logError("ACPBridge stderr: \(trimmed)")
        } else {
          log("ACPBridge stderr: \(trimmed)")
        }
        // Track ACP tool activity so waitForMessage doesn't time out
        // while tools are actively running inside ACP (Terminal, text_editor, etc.).
        // Parse `session=<sessionKey>` so the deferral is per-session: one busy
        // pop-out must not keep other (idle/stuck) pop-outs from timing out.
        // Bridge stderr format (acp-bridge/src/index.ts:4411, 4577):
        //   `Tool started: <name> (id=<toolId>, kind=<kind>, session=<sessionKey>) ...`
        //   `Tool completed: <name> (id=<toolId> session=<sessionKey>) status=... ...`
        // sessionKey is `floating`, `detached-<UUID>`, etc.; `?` when bridge
        // couldn't resolve it (treat as no-key → global only).
        if text.contains("Tool started") || text.contains("Tool completed") {
          let delta = text.contains("Tool started") ? 1 : -1
          let sessionKey = Self.parseSessionKey(fromStderr: text)
          Task { await self?.adjustAcpToolCount(sessionKey: sessionKey, delta: delta) }
        }
        if text.contains("FatalProcessOutOfMemory")
          || text.contains("JavaScript heap out of memory")
          || text.contains("Failed to reserve virtual memory")
          || text.contains("out of memory")
        {
          Task { await self?.markOOM() }
        }
      }
    }

    // Bump generation so stale termination handlers from previous processes are ignored
    processGeneration &+= 1
    let expectedGeneration = processGeneration

    proc.terminationHandler = { [weak self] terminatedProc in
      let code = terminatedProc.terminationStatus
      let reason = terminatedProc.terminationReason
      Task { [weak self] in
        await self?.handleTermination(
          exitCode: code, reason: reason, generation: expectedGeneration)
      }
    }

    try proc.run()
    isRunning = true
    log("ACPBridge: bridge process started (pid=\(proc.processIdentifier))")

    // Start reading stdout
    startReadingStdout()

    // Wait for the initial "init" message indicating bridge is ready
    let initMsg = try await waitForMessage(timeout: 30.0)
    if case .`init`(let sessionId) = initMsg {
      log("ACPBridge: bridge ready (sessionId=\(sessionId))")
    }
  }

  /// Restart the bridge process (stop then start)
  func restart() async throws {
    stop()
    try await start()
  }

  /// Stop the bridge process and all its child processes (MCP servers, etc.)
  func stop() {
    log("ACPBridge: stopping")
    readTask?.cancel()
    readTask = nil

    sendLine(
      """
      {"type":"stop"}
      """)
    try? stdinPipe?.fileHandleForWriting.close()

    // Kill all descendant processes recursively. The bridge spawns ACP which spawns
    // MCP servers (playwright, google-workspace, macos-use, whatsapp).
    // The ACP subprocess creates its own process group, so kill(-pid) only reaches
    // direct children — grandchildren (MCP servers) survive and become orphans.
    // We must walk the full process tree and kill every descendant.
    if let proc = process, proc.isRunning {
      let pid = proc.processIdentifier
      log("ACPBridge: killing process tree (pid=\(pid))")
      Self.killProcessTree(pid)
      proc.terminate()
    }
    process = nil
    closePipes()
    isRunning = false

    continuationBox.resumeAny(throwing: BridgeError.stopped)
  }

  /// Recursively kill a process and all its descendants (children, grandchildren, etc.)
  /// using `pgrep -P` to walk the process tree. This ensures MCP servers spawned by
  /// intermediate processes (which may create their own process groups) are cleaned up.
  static func killProcessTree(_ pid: Int32) {
    // Collect all descendant PIDs depth-first before sending any signals,
    // so we don't miss children that get re-parented to PID 1.
    var allPids: [Int32] = []

    func collectDescendants(of parentPid: Int32) {
      let pipe = Pipe()
      let proc = Process()
      proc.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
      proc.arguments = ["-P", "\(parentPid)"]
      proc.standardOutput = pipe
      proc.standardError = FileHandle.nullDevice
      try? proc.run()
      proc.waitUntilExit()

      let data = pipe.fileHandleForReading.readDataToEndOfFile()
      let output = String(data: data, encoding: .utf8) ?? ""
      for line in output.split(separator: "\n") {
        if let childPid = Int32(line.trimmingCharacters(in: .whitespaces)) {
          collectDescendants(of: childPid)
          allPids.append(childPid)
        }
      }
    }

    collectDescendants(of: pid)

    // Kill descendants bottom-up (children last, grandchildren first)
    for descendantPid in allPids {
      kill(descendantPid, SIGTERM)
    }
    // Kill the root process itself
    kill(pid, SIGTERM)
  }

  /// Find and kill orphaned ACP-related processes from previous app runs.
  /// When the Swift app crashes / is force-killed, the bridge subprocess (and its
  /// patched-acp-entry / claude / MCP descendants) get re-parented to launchd
  /// (PPID=1) and survive forever. Each orphan holds ~600MB. We sweep them here
  /// before spawning a new bridge so they don't accumulate across user sessions.
  ///
  /// The in-bridge PPID watchdog handles the "next 5s after crash" case; this
  /// handles the "user just opened the app after a prior crash" case.
  static func sweepOrphanedBridges() {
    // Match the script names of every process in our ACP subtree:
    //   - dist/index.js          → the bridge itself (Node)
    //   - patched-acp-entry.mjs  → ACP server (spawned by bridge with detached:true)
    //   - codex-acp              → third-party ACP server (Zed)
    // We deliberately do NOT match every Node process; only ones whose argv contains
    // an acp-bridge path or codex-acp binary path.
    let needles = [
      "acp-bridge/dist/index.js",
      "acp-bridge/dist/patched-acp-entry.mjs",
      "patched-acp-entry.mjs",
      "codex-acp-darwin",
      "/codex-acp",
    ]

    // Snapshot all processes with PID, PPID, and full command line.
    // CRITICAL: read pipe BEFORE waitUntilExit. ps -axo against the whole system
    // emits >16KB which overflows the default pipe buffer; if we wait first, ps
    // blocks writing, we block waiting, and the actor's start() deadlocks
    // (observed Apr 30 2026 — caused 200%+ CPU and stuck bridge launch).
    let pipe = Pipe()
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: "/bin/ps")
    proc.arguments = ["-axo", "pid=,ppid=,command="]
    proc.standardOutput = pipe
    proc.standardError = FileHandle.nullDevice
    do { try proc.run() } catch {
      log("ACPBridge: sweep — failed to run ps: \(error)")
      return
    }
    // Drain the pipe as ps writes (this also waits for EOF when ps exits).
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()

    guard let output = String(data: data, encoding: .utf8) else { return }

    let myPid = Int32(ProcessInfo.processInfo.processIdentifier)
    var orphanPids: [Int32] = []

    for rawLine in output.split(separator: "\n") {
      let line = String(rawLine).trimmingCharacters(in: .whitespaces)
      // ps format: "<pid> <ppid> <command>"
      let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
      guard parts.count == 3,
            let pid = Int32(parts[0]),
            let ppid = Int32(parts[1])
      else { continue }
      let cmd = String(parts[2])

      // Skip ourselves and our descendants — only target actual orphans.
      // PPID==1 means the original parent (a previous Fazm.app instance) is gone.
      // We also catch PPID==<dead-bridge-pid> by intersecting with needle match.
      guard ppid == 1 else { continue }
      guard pid != myPid else { continue }

      let matched = needles.contains { cmd.contains($0) }
      if matched {
        orphanPids.append(pid)
      }
    }

    if orphanPids.isEmpty {
      log("ACPBridge: sweep — no orphaned bridge processes found")
      return
    }

    log("ACPBridge: sweep — found \(orphanPids.count) orphaned process(es): \(orphanPids)")

    // Collect every descendant of every orphan first (so we can SIGKILL them all
    // in one pass at the end if SIGTERM isn't enough).
    var allTargets: [Int32] = []
    for orphanPid in orphanPids {
      // Kill the entire subtree (the orphan plus any children it spawned —
      // claude CLI, playwright-mcp, whatsapp-mcp, macos-use, google-workspace).
      killProcessTree(orphanPid)
      allTargets.append(orphanPid)
    }

    // SIGTERM-resistant orphans: the patched-acp-entry process and the underlying
    // claude CLI register their own SIGTERM handlers that try to "gracefully shut
    // down" by flushing IPC. When orphaned to launchd they have no functional
    // parent to flush to, so they hang forever instead of exiting. Wait briefly,
    // then SIGKILL anything still alive (observed Apr 30 2026 — 14 of 20 swept
    // orphans survived SIGTERM and only died on SIGKILL).
    Thread.sleep(forTimeInterval: 1.0)
    var stillAlive: [Int32] = []
    for pid in allTargets where kill(pid, 0) == 0 {
      stillAlive.append(pid)
      kill(pid, SIGKILL)
    }
    if !stillAlive.isEmpty {
      log("ACPBridge: sweep — SIGKILL escalated for \(stillAlive.count) stubborn orphan(s): \(stillAlive)")
    }
  }

  // MARK: - Authentication

  /// Tell the bridge which auth method the user chose
  func authenticate(methodId: String) {
    guard isRunning else { return }
    let msg: [String: Any] = [
      "type": "authenticate",
      "methodId": methodId,
    ]
    if let data = try? JSONSerialization.data(withJSONObject: msg),
      let jsonString = String(data: data, encoding: .utf8)
    {
      sendLine(jsonString)
    }
  }

  // MARK: - Session Transfer & Reset

  /// Re-key a session in the bridge's in-memory map so the next query under
  /// the new key finds it immediately (no resume round-trip needed).
  ///
  /// When `hadInFlight` is true, an active query is mid-flight on `fromKey`.
  /// In that case we do a "live transfer":
  ///   • Per-session continuation state (`sessionContinuations`, `sessionPendingMessages`,
  ///     `sessionMessageGenerations`, `sessionInterrupted`, `sessionAcpToolsRunning`)
  ///     is atomically re-keyed `fromKey -> toKey`. The in-flight `query()` loop
  ///     captured its sessionKey by value, so we ALSO install an alias in
  ///     `sessionKeyAliases[fromKey] = toKey` and have `waitForMessage` follow
  ///     aliases. Subsequent message deliveries (which now route to `toKey` via
  ///     the routing fallback) land in the same continuation the in-flight loop
  ///     is awaiting under `fromKey`.
  ///   • The Node bridge also re-keys its `activeQueries` map so interrupt /
  ///     close_session calls aimed at the OLD key (e.g. closeAIConversation's
  ///     cancelChat) cannot find the in-flight query and accidentally kill it.
  func transferSession(fromKey: String, toKey: String, hadInFlight: Bool = false) {
    guard isRunning else { return }

    if hadInFlight {
      // Live transfer: move per-session continuation state in lock-step with the
      // session re-key so the in-flight query loop continues to receive messages
      // under the new key. The in-flight loop polls waitForMessage(sessionKey: fromKey);
      // the alias makes that lookup resolve to toKey's queue/continuation.
      var moved: [String] = []
      if let box = sessionContinuations.removeValue(forKey: fromKey) {
        sessionContinuations[toKey] = box
        moved.append("continuation")
      }
      if let queue = sessionPendingMessages.removeValue(forKey: fromKey) {
        sessionPendingMessages[toKey] = queue
        moved.append("pending=\(queue.count)")
      }
      if let gen = sessionMessageGenerations.removeValue(forKey: fromKey) {
        sessionMessageGenerations[toKey] = gen
        moved.append("gen")
      }
      if let it = sessionInterrupted.removeValue(forKey: fromKey) {
        sessionInterrupted[toKey] = it
        moved.append("interrupted")
      }
      if let tr = sessionAcpToolsRunning.removeValue(forKey: fromKey) {
        sessionAcpToolsRunning[toKey] = tr
        moved.append("toolsRunning=\(tr)")
      }
      if let ts = sessionLastToolActivityAt.removeValue(forKey: fromKey) {
        sessionLastToolActivityAt[toKey] = ts
        moved.append("lastToolActivity")
      }
      sessionKeyAliases[fromKey] = toKey
      log("ACPBridge: live-transferred in-flight session state '\(fromKey)' -> '\(toKey)' (\(moved.joined(separator: ",")))")
    }

    let msg: [String: Any] = ["type": "transferSession", "fromKey": fromKey, "toKey": toKey, "hadInFlight": hadInFlight]
    if let data = try? JSONSerialization.data(withJSONObject: msg),
      let str = String(data: data, encoding: .utf8)
    {
      sendLine(str)
    }
  }

  /// Fork the active session under `fromKey` into a new branch under `toKey`.
  /// The branch starts at the end of the source conversation; the source
  /// session is left intact and resumable. The bridge replies with a
  /// `session_forked` event that fires `onSessionForked` so the UI can
  /// pivot to the new chat. `cwd` and `model` default to the source's
  /// values when omitted.
  func forkSession(fromKey: String, toKey: String, cwd: String? = nil, model: String? = nil) {
    guard isRunning else { return }
    var msg: [String: Any] = ["type": "forkSession", "fromSessionKey": fromKey, "toSessionKey": toKey]
    if let cwd = cwd { msg["cwd"] = cwd }
    if let model = model { msg["model"] = model }
    if let data = try? JSONSerialization.data(withJSONObject: msg),
      let str = String(data: data, encoding: .utf8)
    {
      sendLine(str)
    }
  }

  /// Invalidate a session so the next query creates a fresh one (no history).
  func resetSession(key: String) {
    guard isRunning else { return }
    let msg: [String: Any] = ["type": "resetSession", "sessionKey": key]
    if let data = try? JSONSerialization.data(withJSONObject: msg),
      let str = String(data: data, encoding: .utf8)
    {
      sendLine(str)
    }
  }

  // MARK: - Session Pre-warming

  /// Tell the bridge to pre-create ACP sessions in the background.
  /// This saves ~4s on the first query by doing session/new ahead of time.
  /// Pass multiple models to pre-warm sessions for both Opus and Sonnet in parallel.
  struct WarmupSessionConfig {
    let key: String
    let model: String
    let systemPrompt: String?
    let resume: String?
    init(key: String, model: String, systemPrompt: String? = nil, resume: String? = nil) {
      self.key = key
      self.model = model
      self.systemPrompt = systemPrompt
      self.resume = resume
    }
  }

  func warmupSession(cwd: String? = nil, sessions: [WarmupSessionConfig]) {
    guard isRunning, credentialsAreCurrent else { return }
    var dict: [String: Any] = ["type": "warmup"]
    if let cwd = cwd { dict["cwd"] = cwd }
    dict["sessions"] = sessions.map { s -> [String: Any] in
      var entry: [String: Any] = ["key": s.key, "model": s.model]
      if let sp = s.systemPrompt { entry["systemPrompt"] = sp }
      if let r = s.resume { entry["resume"] = r }
      return entry
    }
    if let data = try? JSONSerialization.data(withJSONObject: dict),
      let str = String(data: data, encoding: .utf8)
    {
      sendLine(str)
    }
  }

  // MARK: - Query

  /// Send a query to the ACP agent and stream results back.
  ///
  /// SESSION LIFECYCLE (Desktop app — not the VM/agent-cloud flow):
  /// Sessions are pre-warmed at startup via warmupSession(). The bridge reuses
  /// the same session for every subsequent query, so `systemPrompt` is ignored
  /// for the normal path. It is only applied if the session was invalidated
  /// (e.g. cwd change) and the bridge creates a new session/new internally.
  /// Pass cachedMainSystemPrompt here — never rebuild the full system prompt
  /// per-query, and never inject conversation history into it (the ACP SDK
  /// maintains conversation history natively within the session).
  ///
  /// TOKEN COUNTS: The cacheReadTokens/cacheWriteTokens returned by the bridge
  /// reflect the TOTAL across all internal tool-use rounds within this single
  /// session/prompt call. The ACP SDK handles tool use internally — there is no
  /// separate "sub-agent" spawning visible at this level.
  func query(
    prompt: String,
    systemPrompt: String,
    sessionKey: String? = nil,
    cwd: String? = nil,
    mode: String? = nil,
    model: String? = nil,
    resume: String? = nil,
    attachments: [[String: String]]? = nil,
    /// Recent local conversation history (oldest first). Only consulted when a
    /// `session/resume` attempt fails on the bridge side; bridge then prepends
    /// a recovery preamble to the prompt so context isn't silently lost. Pass
    /// only when `resume` is set, to keep the common path cheap.
    priorContext: [(role: String, text: String)]? = nil,
    onTextDelta: @escaping TextDeltaHandler,
    onToolCall: @escaping ToolCallHandler,
    onToolActivity: @escaping ToolActivityHandler,
    onThinkingDelta: @escaping ThinkingDeltaHandler = { _ in },
    onTextBlockBoundary: @escaping TextBlockBoundaryHandler = {},
    onToolResultDisplay: @escaping ToolResultDisplayHandler = { _, _, _ in },
    onAuthRequired: @escaping AuthRequiredHandler = { _, _ in },
    onAuthSuccess: @escaping AuthSuccessHandler = {},
    onStatusEvent: @escaping StatusEventHandler = { _ in }
  ) async throws -> QueryResult {
    guard isRunning else {
      throw BridgeError.notRunning
    }

    var queryDict: [String: Any] = [
      "type": "query",
      "id": UUID().uuidString,
      "prompt": prompt,
      "systemPrompt": systemPrompt,
    ]
    if let sessionKey = sessionKey {
      queryDict["sessionKey"] = sessionKey
    }
    if let cwd = cwd {
      queryDict["cwd"] = cwd
    }
    if let mode = mode {
      queryDict["mode"] = mode
    }
    if let model = model {
      queryDict["model"] = model
    }
    if let resume = resume {
      queryDict["resume"] = resume
    }
    if let attachments = attachments, !attachments.isEmpty {
      queryDict["attachments"] = attachments
    }
    // Always ship priorContext when we have it. The bridge ignores it on the happy
    // path and only consults it for recovery paths (session/resume failed, prior turn
    // returned empty text, or session was unregistered by an interrupt). After an
    // interrupt, `resume` is nil on the next prompt, so gating on `resume != nil`
    // would drop priorContext exactly when it's needed (see ChatProvider comment
    // around the priorContext computation).
    if let priorContext = priorContext, !priorContext.isEmpty {
      queryDict["priorContext"] = priorContext.map { ["role": $0.role, "text": $0.text] }
    }
    let jsonData = try JSONSerialization.data(withJSONObject: queryDict)
    guard let jsonString = String(data: jsonData, encoding: .utf8) else {
      throw BridgeError.encodingError
    }

    // Reset per-query interrupt flag
    if let sk = sessionKey {
      sessionInterrupted[sk] = false
      sessionAcpToolsRunning[sk] = 0
      sessionLastToolActivityAt[sk] = nil
      // Clear any stale messages for this session from a previous interrupted query
      if let queue = sessionPendingMessages[sk], !queue.isEmpty {
        log("ACPBridge: clearing \(queue.count) stale pending messages for session=\(sk)")
        sessionPendingMessages[sk] = nil
      }
    } else {
      isInterrupted = false
      acpToolsRunning = 0
      lastToolActivityAt = nil
      if !pendingMessages.isEmpty {
        log("ACPBridge: clearing \(pendingMessages.count) stale pending messages before new query")
        pendingMessages.removeAll()
      }
    }
    // Recheck at dispatch, after setup and any user sign-in changes. This
    // also covers onboarding bridges created outside ChatProvider.
    guard credentialsAreCurrent else {
      throw BridgeError.agentError("Fazm account access changed. Please try again.")
    }
    if missingGeminiToken, let model, ChatProvider.isGeminiModelId(model) {
      throw BridgeError.agentError("Sign in to Fazm with a verified email to use Gemini.")
    }
    activeQueries += 1
    sendLine(jsonString)

    // Clean up per-session state when this query returns (success or error).
    // Use a local closure so it also runs if this Task is cancelled.
    //
    // If a live-transfer alias is set for this key (popOut mid-flight), we
    // installed all the per-session state under the NEW key. Clean THAT up
    // and clear the alias so the freshly re-warmed old-key session starts
    // with no stale state.
    defer {
      activeQueries -= 1
      if retiring && activeQueries == 0 { stop() }
      if let sk = sessionKey {
        let aliasedKey = sessionKeyAliases[sk]
        let cleanupKey = aliasedKey ?? sk
        sessionContinuations.removeValue(forKey: cleanupKey)
        sessionPendingMessages.removeValue(forKey: cleanupKey)
        sessionMessageGenerations.removeValue(forKey: cleanupKey)
        sessionInterrupted.removeValue(forKey: cleanupKey)
        sessionAcpToolsRunning.removeValue(forKey: cleanupKey)
        sessionLastToolActivityAt.removeValue(forKey: cleanupKey)
        if aliasedKey != nil {
          sessionKeyAliases.removeValue(forKey: sk)
          loggedAliasHops.remove("\(sk)->\(cleanupKey)")
          log("ACPBridge: query defer cleared alias '\(sk)' -> '\(cleanupKey)' (popOut live-transfer ended)")
        }
      }
    }

    // No inactivity timeout on the steady-state query loop. ACP itself defines
    // no timeout (StopReason has no Timeout variant — only EndTurn/MaxTokens/
    // MaxTurnRequests/Refusal/Cancelled) and Zed's reference client awaits the
    // prompt response indefinitely. Cancellation is user-initiated via the
    // stop button. Real stuck-process protection lives elsewhere: the Claude
    // SDK's per-tool watchdog (TOOL_TIMEOUT_DEFAULT_MS = 5min non-MCP / 2min
    // MCP) synthesizes a tool failure to unblock the agent loop, and if the
    // bridge subprocess dies the JSON-RPC pipe closes and we see processExited.
    // The previous 600s cap was hurting slow models (Gemini Pro queries hit
    // exactly 600s with no output activity even when the model was working).
    //
    // EXCEPTION: a Custom API Endpoint has no upstream health signal — an
    // unreachable/misconfigured ANTHROPIC_BASE_URL (wrong host, unknown model,
    // server down) just returns nothing, and the loop below would spin forever
    // (observed in the wild: a design partner lost two weeks to a silent
    // spinner). So when, and ONLY when, a custom endpoint is configured, bound
    // each wait with an inactivity timeout. It resets on every message, so a
    // slow-but-working endpoint is fine; a total stall surfaces an actionable
    // error. First-party models (Gemini Pro etc.) are never custom endpoints,
    // so the old global-600s-cap regression cannot recur here.
    let customEndpointInactivityTimeout: TimeInterval? =
      Self.validCustomAPIEndpoint() != nil ? Self.customEndpointQueryInactivityTimeout : nil
    var messageCount = 0
    var lastMessageTime = Date()
    // Tracks whether the model called speak_response during this turn. If voice
    // is on and it never did, we synthesize a spoken summary from the final text
    // (see the .result case below). speak_response reaches us as a tool_use line
    // regardless of provider, so this catches Claude / codex / gemini uniformly.
    var spokeThisTurn = false
    while true {
      let message: InboundMessage
      do {
        message = try await (sessionKey != nil
          ? waitForMessage(sessionKey: sessionKey!, timeout: customEndpointInactivityTimeout)
          : waitForMessage(timeout: customEndpointInactivityTimeout))
      } catch BridgeError.timeout where customEndpointInactivityTimeout != nil {
        log("ACPBridge: custom API endpoint produced no output within \(Self.customEndpointQueryInactivityTimeout)s — treating as unreachable")
        throw BridgeError.customEndpointTimeout
      }
      messageCount += 1
      let gapMs = Int(Date().timeIntervalSince(lastMessageTime) * 1000)
      lastMessageTime = Date()
      if messageCount <= 3 || gapMs > 10000 || messageCount % 50 == 0 {
        log("ACPBridge: msg #\(messageCount) type=\(String(describing: message).prefix(40)) gap=\(gapMs)ms")
      }

      switch message {
      case .`init`:
        log("ACPBridge: new session started")

      case .textDelta(let text):
        onTextDelta(text)

      case .toolUse(let callId, let name, let input):
        if name == "speak_response" { spokeThisTurn = true }
        // Per-session interrupt flag takes precedence; fall back to legacy global
        let interrupted = sessionKey.flatMap { sessionInterrupted[$0] } ?? isInterrupted
        if interrupted {
          log("ACPBridge: skipping tool call \(name) (interrupted)")
          continue
        }
        let result = await onToolCall(callId, name, input)
        let resultDict: [String: Any] = [
          "type": "tool_result",
          "callId": callId,
          "result": result,
        ]
        let resultData = try JSONSerialization.data(withJSONObject: resultDict)
        if let resultString = String(data: resultData, encoding: .utf8) {
          sendLine(resultString)
        }

        let interruptedAfter = sessionKey.flatMap { sessionInterrupted[$0] } ?? isInterrupted
        if interruptedAfter {
          log("ACPBridge: interrupted during tool call, draining for result")
          // Drain per-session queue if available, else legacy
          var drainQueue: [InboundMessage] = {
            if let sk = sessionKey, let q = sessionPendingMessages[sk] {
              sessionPendingMessages[sk] = nil
              return q
            }
            let q = pendingMessages
            pendingMessages.removeAll()
            return q
          }()
          while !drainQueue.isEmpty {
            let pending = drainQueue.removeFirst()
            switch pending {
            case .result(
              let text, let sessionId, let model, let costUsd, let inputTokens, let outputTokens,
              let cacheReadTokens, let cacheWriteTokens, let interrupted):
              return QueryResult(
                text: text, costUsd: costUsd ?? 0, sessionId: sessionId, model: model,
                inputTokens: inputTokens, outputTokens: outputTokens,
                cacheReadTokens: cacheReadTokens, cacheWriteTokens: cacheWriteTokens,
                interrupted: interrupted)
            case .error(let message):
              log("ACPBridge: agent error (raw): \(message)")
              throw BridgeError.agentError(message)
            case .builtinKeyInvalid(let message):
              log("ACPBridge: builtin key invalid (drain): \(message)")
              throw BridgeError.builtinKeyInvalid(message)
            default:
              continue
            }
          }
          while true {
            let msg = try await (sessionKey != nil
              ? waitForMessage(sessionKey: sessionKey!)
              : waitForMessage())
            switch msg {
            case .result(
              let text, let sessionId, let model, let costUsd, let inputTokens, let outputTokens,
              let cacheReadTokens, let cacheWriteTokens, let interrupted):
              return QueryResult(
                text: text, costUsd: costUsd ?? 0, sessionId: sessionId, model: model,
                inputTokens: inputTokens, outputTokens: outputTokens,
                cacheReadTokens: cacheReadTokens, cacheWriteTokens: cacheWriteTokens,
                interrupted: interrupted)
            case .error(let message):
              log("ACPBridge: agent error (raw): \(message)")
              throw BridgeError.agentError(message)
            case .builtinKeyInvalid(let message):
              log("ACPBridge: builtin key invalid: \(message)")
              throw BridgeError.builtinKeyInvalid(message)
            default:
              continue
            }
          }
        }

      case .thinkingDelta(let text):
        onThinkingDelta(text)

      case .textBlockBoundary:
        onTextBlockBoundary()

      case .toolActivity(let name, let status, let toolUseId, let input):
        onToolActivity(name, status, toolUseId, input)

      case .toolResultDisplay(let toolUseId, let name, let output):
        onToolResultDisplay(toolUseId, name, output)

      case .result(
        let text, let sessionId, let model, let costUsd, let inputTokens, let outputTokens,
        let cacheReadTokens, let cacheWriteTokens, let interrupted):
        // Model-independent voice fallback: voice is on, the turn produced text,
        // but the model never called speak_response (codex/GPT and Gemini skip it
        // far more than Claude). Synthesize a spoken summary so voice works on
        // every model. Excludes background/headless sessions that should stay
        // silent (observer, onboarding graph/profile agents, the spare warmup).
        let nonSpokenKeys: Set<String> = ["observer", "graph-exploration", "profile-exploration", "spare"]
        if !interrupted, !spokeThisTurn, !text.isEmpty,
           !nonSpokenKeys.contains(sessionKey ?? ""),
           UserDefaults.standard.bool(forKey: "voiceResponseEnabled") {
          let spokenText = text
          let spokenModel = model
          Task { @MainActor in
            await ChatToolExecutor.speakModelIndependentSummary(spokenText, model: spokenModel)
          }
        }
        return QueryResult(
          text: text, costUsd: costUsd ?? 0, sessionId: sessionId, model: model,
          inputTokens: inputTokens, outputTokens: outputTokens,
          cacheReadTokens: cacheReadTokens, cacheWriteTokens: cacheWriteTokens,
          interrupted: interrupted)

      case .error(let message):
        log("ACPBridge: agent error (raw): \(message)")
        throw BridgeError.agentError(message)

      case .authRequired(let methods, let authUrl):
        onAuthRequired(methods, authUrl)

      case .authSuccess:
        onAuthSuccess()

      case .authTimeout:
        // Handled via global handler in deliverMessage(); ignore inside query loop
        break

      case .authFailed:
        // Handled via global handler in deliverMessage(); ignore inside query loop
        break

      case .creditExhausted(let message):
        log("ACPBridge: credit exhausted: \(message)")
        throw BridgeError.creditExhausted(message)

      case .upstreamOverloaded(let message):
        log("ACPBridge: upstream overloaded: \(message)")
        throw BridgeError.upstreamOverloaded(message)

      case .builtinKeyInvalid(let message):
        log("ACPBridge: builtin key invalid: \(message)")
        throw BridgeError.builtinKeyInvalid(message)

      case .statusChange(let status):
        onStatusEvent(status == "compacting" ? .compacting(true) : .compacting(false))

      case .compactBoundary(let trigger, let preTokens):
        onStatusEvent(.compactBoundary(trigger: trigger, preTokens: preTokens))

      case .taskStarted(let taskId, let description):
        onStatusEvent(.taskStarted(taskId: taskId, description: description))

      case .taskNotification(let taskId, let status, let summary):
        onStatusEvent(.taskNotification(taskId: taskId, status: status, summary: summary))

      case .toolProgress(let toolUseId, let toolName, let elapsed):
        onStatusEvent(.toolProgress(toolUseId: toolUseId, toolName: toolName, elapsedTimeSeconds: elapsed))

      case .toolUseSummary(let summary):
        onStatusEvent(.toolUseSummary(summary: summary))

      case .rateLimit(let status, let resetsAt, let rateLimitType, let utilization, _, _):
        onStatusEvent(.rateLimit(status: status, resetsAt: resetsAt, rateLimitType: rateLimitType, utilization: utilization))
        // Do NOT throw on rate_limit rejected. The bridge monitoring layer fires this as a
        // pre-check against Claude.ai's web usage, but the underlying API session may still
        // complete successfully (the session continues and may call speak_response, etc.).
        // Throwing here would exit the streaming loop prematurely, losing the response and
        // incorrectly showing the "upgrade plan" label. Let the bridge run to completion;
        // a real API-level failure will produce its own error through the normal error path.
        if status == "rejected" {
          let resetDesc = resetsAt.map { ts -> String in
            let formatter = DateFormatter()
            formatter.dateFormat = "h:mm a"
            formatter.timeZone = .current
            return formatter.string(from: Date(timeIntervalSince1970: ts))
          } ?? "soon"
          let typeLabel = rateLimitType ?? "usage limit"
          log("ACPBridge: rate limit \(typeLabel) rejected (resets \(resetDesc)) — continuing session, not throwing")
        }

      case .apiRetry(let httpStatus, let errorType, let attempt, let maxRetries):
        // Log API retry events for diagnostics; the bridge handles retry logic
        log("ACPBridge: API retry \(attempt)/\(maxRetries), httpStatus=\(httpStatus.map(String.init) ?? "nil"), error=\(errorType)")

      case .observerPoll:
        // Handled immediately in deliverMessage(); should never reach here
        break

      case .observerStatus(_):
        // Handled immediately in deliverMessage(); should never reach here
        break

      case .modelsAvailable(_):
        // Handled immediately in deliverMessage(); should never reach here
        break

      case .mcpServersAvailable(_):
        // Handled immediately in deliverMessage(); should never reach here
        break

      case .codexProbeResult:
        // Handled immediately in deliverMessage(); should never reach here
        break

      case .geminiProbeResult:
        // Handled immediately in deliverMessage(); should never reach here
        break

      case .warmupComplete:
        // Handled immediately in deliverMessage(); should never reach here
        break

      case .codexLoginUrl, .codexLoginComplete, .codexLoginError:
        // Handled immediately in deliverMessage(); should never reach here
        break

      case .sessionExpired(let oldSessionId, let newSessionId, let contextRestored, let restoredMessageCount, let reason, _):
        log("ACPBridge: session_expired old=\(oldSessionId) new=\(newSessionId) restored=\(contextRestored) count=\(restoredMessageCount)")
        onStatusEvent(.sessionExpired(oldSessionId: oldSessionId, newSessionId: newSessionId, contextRestored: contextRestored, restoredMessageCount: restoredMessageCount, reason: reason))

      case .toolHangCanceled(let toolName, let toolUseId, let durationSeconds, let reason, _):
        log("ACPBridge: tool_hang_canceled tool=\(toolName) duration=\(durationSeconds)s reason=\(reason)")
        onStatusEvent(.toolHangCanceled(toolName: toolName, toolUseId: toolUseId, durationSeconds: durationSeconds, reason: reason))

      case .taskHangCanceled(let taskId, let description, let durationSeconds, let reason, _):
        log("ACPBridge: task_hang_canceled task=\(taskId) duration=\(durationSeconds)s reason=\(reason)")
        onStatusEvent(.taskHangCanceled(taskId: taskId, description: description, durationSeconds: durationSeconds, reason: reason))

      case .toolStalled(let toolName, let toolUseId, let stalled, let elapsedSeconds, _):
        log("ACPBridge: tool_stalled tool=\(toolName) stalled=\(stalled) elapsed=\(elapsedSeconds)s")
        onStatusEvent(.toolStalled(toolName: toolName, toolUseId: toolUseId, stalled: stalled, elapsedSeconds: elapsedSeconds))

      case .toolForceStopped(let toolName, let toolUseId, let killedPids, let reason, _):
        log("ACPBridge: tool_force_stopped tool=\(toolName) killedPids=\(killedPids) reason=\(reason)")
        onStatusEvent(.toolForceStopped(toolName: toolName, toolUseId: toolUseId, killedPids: killedPids, reason: reason))

      case .sessionStarted(let sid, let evtKey, let isResume):
        log("ACPBridge: session_started \(isResume ? "(resumed)" : "(new)") sessionId=\(sid) key=\(evtKey ?? "nil")")
        onStatusEvent(.sessionStarted(sessionId: sid, sessionKey: evtKey, isResume: isResume))

      case .availableCommandsUpdate, .sessionForked, .modelEntitlementMissing,
           .permissionRequest, .permissionTimeout:
        // Handled by global callbacks in `deliverMessage`; these messages
        // never reach the per-session continuation loop. Listed explicitly
        // to keep the switch exhaustive.
        break
      }
    }
  }

  // MARK: - Streaming Input Controls

  /// Interrupt the running agent, keeping partial response.
  func interrupt() {
    guard isRunning else { return }
    isInterrupted = true
    // Also mark every active per-session query as interrupted (legacy: interrupt all)
    for key in sessionContinuations.keys {
      sessionInterrupted[key] = true
    }
    sendLine("{\"type\":\"interrupt\"}")
  }

  /// Interrupt a specific session only. Other concurrent sessions continue running.
  func interrupt(sessionKey: String) {
    guard isRunning else { return }
    sessionInterrupted[sessionKey] = true
    let dict: [String: Any] = ["type": "interrupt", "sessionKey": sessionKey]
    if let data = try? JSONSerialization.data(withJSONObject: dict),
       let json = String(data: data, encoding: .utf8) {
      sendLine(json)
    }
  }

  /// Force-stop a specific session: send `session/cancel` AND SIGKILL the
  /// wedged browser MCP subprocess(es) so the in-flight tool call actually
  /// dies instead of riding out the 300s tool watchdog. Used when the live
  /// "not responding" indicator has been showing and the user escalates from
  /// Stop to Force stop. Bridge emits a `tool_force_stopped` event back so
  /// the UI can render an explanatory card and offer Retry.
  func forceInterrupt(sessionKey: String) {
    guard isRunning else { return }
    sessionInterrupted[sessionKey] = true
    let dict: [String: Any] = ["type": "force_interrupt", "sessionKey": sessionKey]
    if let data = try? JSONSerialization.data(withJSONObject: dict),
       let json = String(data: data, encoding: .utf8) {
      sendLine(json)
    }
  }

  /// Fully tear down a session in the bridge so its underlying `claude` subprocess
  /// dies. Called by `DetachedChatWindowController.onWindowClose` to prevent the
  /// session-leak that left warm subprocesses spinning at 25-30% CPU each forever
  /// (root cause of the CPU regression reported 2026-05-14). Bridge handler at
  /// `acp-bridge/src/index.ts` issues `session/close` upstream and clears its map.
  func closeSession(sessionKey: String) {
    guard isRunning else { return }
    sessionInterrupted[sessionKey] = true
    let dict: [String: Any] = ["type": "close_session", "sessionKey": sessionKey]
    if let data = try? JSONSerialization.data(withJSONObject: dict),
       let json = String(data: data, encoding: .utf8) {
      sendLine(json)
    }
  }

  /// Cancel any active OAuth flow so the next attempt starts fresh.
  func cancelAuth() {
    guard isRunning else { return }
    sendLine("{\"type\":\"cancel_auth\"}")
  }

  /// Phase 3.2 — ask the bridge to lazy-spawn codex-acp and report its
  /// reachability + auth state + available models. The result arrives via
  /// `onCodexProbeResult`. No-op if the bridge isn't running.
  func sendCodexProbe() {
    guard isRunning else { return }
    sendLine("{\"type\":\"codex_init_probe\"}")
  }

  /// Ask the bridge to lazy-spawn gemini-cli (ACP mode) and report reachability +
  /// available models. The result arrives via `onGeminiProbeResult`. When
  /// `FAZM_GEMINI_ENABLED` is off the bridge replies with `disabled=true` and
  /// no models; the picker simply hides the Gemini half in that case.
  func sendGeminiProbe() {
    guard isRunning, credentialsAreCurrent else { return }
    sendLine("{\"type\":\"gemini_init_probe\"}")
  }

  /// Start the Codex (ChatGPT) OAuth login flow. The bridge will emit
  /// `codex_login_url` with the browser URL, then `codex_login_complete`
  /// or `codex_login_error` when done.
  func sendCodexLogin() {
    guard isRunning else { return }
    sendLine("{\"type\":\"codex_login\"}")
  }

  /// Cancel an in-progress Codex OAuth login flow.
  func sendCodexLoginCancel() {
    guard isRunning else { return }
    sendLine("{\"type\":\"codex_login_cancel\"}")
  }

  /// Disconnect the Codex backend by deleting `~/.codex/auth.json` and
  /// shutting down any running codex-acp subprocess. The bridge re-probes
  /// afterwards, so authMode flips back to "none".
  func sendCodexLogout() {
    guard isRunning else { return }
    sendLine("{\"type\":\"codex_logout\"}")
  }

  /// Answer a gated tool-permission request (approval gate). Pass an
  /// `optionId` to select one of the request's options, or nil to cancel
  /// (the agent receives `outcome: cancelled`).
  func sendPermissionResponse(id: String, optionId: String?) {
    guard isRunning else { return }
    var dict: [String: Any] = ["type": "permission_response", "id": id]
    if let optionId, !optionId.isEmpty {
      dict["optionId"] = optionId
    } else {
      dict["cancelled"] = true
    }
    if let data = try? JSONSerialization.data(withJSONObject: dict),
       let json = String(data: data, encoding: .utf8) {
      sendLine(json)
    }
  }

  // MARK: - Private

  private func sendLine(_ line: String) {
    guard let pipe = stdinPipe else { return }
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    if let data = (trimmed + "\n").data(using: .utf8) {
      do {
        try pipe.fileHandleForWriting.write(contentsOf: data)
      } catch {
        logError("ACPBridge: Failed to write to stdin pipe", error: error)
      }
    }
  }

  private func startReadingStdout() {
    guard let stdout = stdoutPipe else { return }

    readTask = Task.detached { [weak self] in
      let handle = stdout.fileHandleForReading
      var buffer = Data()

      while !Task.isCancelled {
        let chunk = handle.availableData
        if chunk.isEmpty {
          break
        }
        buffer.append(chunk)

        while let newlineIndex = buffer.firstIndex(of: UInt8(ascii: "\n")) {
          let lineData = buffer[buffer.startIndex..<newlineIndex]
          buffer = Data(buffer[buffer.index(after: newlineIndex)...])

          guard let lineStr = String(data: lineData, encoding: .utf8),
            !lineStr.trimmingCharacters(in: .whitespaces).isEmpty
          else {
            continue
          }

          if let parsed = Self.parseMessage(lineStr) {
            await self?.deliverMessage(parsed.message, sessionKey: parsed.sessionKey)
          }
        }
      }
    }
  }

  private static func parseMessage(_ json: String) -> (message: InboundMessage, sessionKey: String?)? {
    guard let data = json.data(using: .utf8),
      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
      let _ = dict["type"] as? String
    else {
      logError("ACPBridge: failed to parse message: \(json.prefix(200))")
      return nil
    }
    let sessionKey = dict["sessionKey"] as? String
    guard let inner = parseMessageInner(dict) else { return nil }
    return (inner, sessionKey)
  }

  private static func parseMessageInner(_ dict: [String: Any]) -> InboundMessage? {
    guard let type = dict["type"] as? String else { return nil }

    switch type {
    case "init":
      let sessionId = dict["sessionId"] as? String ?? ""
      return .`init`(sessionId: sessionId)

    case "text_delta":
      let text = dict["text"] as? String ?? ""
      return .textDelta(text: text)

    case "tool_use":
      let callId = dict["callId"] as? String ?? ""
      let name = dict["name"] as? String ?? ""
      let input = dict["input"] as? [String: Any] ?? [:]
      return .toolUse(callId: callId, name: name, input: input)

    case "thinking_delta":
      let text = dict["text"] as? String ?? ""
      return .thinkingDelta(text: text)

    case "text_block_boundary":
      return .textBlockBoundary

    case "tool_activity":
      let name = dict["name"] as? String ?? ""
      let status = dict["status"] as? String ?? "started"
      let toolUseId = dict["toolUseId"] as? String
      let input = dict["input"] as? [String: Any]
      return .toolActivity(name: name, status: status, toolUseId: toolUseId, input: input)

    case "tool_result_display":
      let toolUseId = dict["toolUseId"] as? String ?? ""
      let name = dict["name"] as? String ?? ""
      let output = dict["output"] as? String ?? ""
      return .toolResultDisplay(toolUseId: toolUseId, name: name, output: output)

    case "result":
      let text = dict["text"] as? String ?? ""
      let sessionId = dict["sessionId"] as? String ?? ""
      let model = dict["model"] as? String ?? ""
      let costUsd = dict["costUsd"] as? Double
      let inputTokens = dict["inputTokens"] as? Int ?? 0
      let outputTokens = dict["outputTokens"] as? Int ?? 0
      let cacheReadTokens = dict["cacheReadTokens"] as? Int ?? 0
      let cacheWriteTokens = dict["cacheWriteTokens"] as? Int ?? 0
      let interrupted = dict["interrupted"] as? Bool ?? false
      return .result(
        text: text, sessionId: sessionId, model: model, costUsd: costUsd,
        inputTokens: inputTokens, outputTokens: outputTokens,
        cacheReadTokens: cacheReadTokens, cacheWriteTokens: cacheWriteTokens,
        interrupted: interrupted)

    case "error":
      let message = dict["message"] as? String ?? "Unknown error"
      return .error(message: message)

    case "auth_required":
      let methods = dict["methods"] as? [[String: Any]] ?? []
      let authUrl = dict["authUrl"] as? String
      return .authRequired(methods: methods, authUrl: authUrl)

    case "auth_success":
      return .authSuccess

    case "auth_timeout":
      let reason = dict["reason"] as? String ?? "unknown"
      return .authTimeout(reason: reason)

    case "auth_failed":
      let reason = dict["reason"] as? String ?? "unknown"
      let httpStatus = dict["httpStatus"] as? Int
      return .authFailed(reason: reason, httpStatus: httpStatus)

    case "credit_exhausted":
      let message = dict["message"] as? String ?? "Credit balance exhausted"
      return .creditExhausted(message: message)

    case "upstream_overloaded":
      let message = dict["message"] as? String ?? "Claude is overloaded"
      return .upstreamOverloaded(message: message)

    case "builtin_key_invalid":
      let message = dict["message"] as? String ?? "Built-in API key invalid"
      return .builtinKeyInvalid(message: message)

    case "status_change":
      let status = dict["status"] as? String
      return .statusChange(status: status)

    case "compact_boundary":
      let trigger = dict["trigger"] as? String ?? "auto"
      let preTokens = dict["preTokens"] as? Int ?? 0
      return .compactBoundary(trigger: trigger, preTokens: preTokens)

    case "task_started":
      let taskId = dict["taskId"] as? String ?? ""
      let description = dict["description"] as? String ?? ""
      return .taskStarted(taskId: taskId, description: description)

    case "task_notification":
      let taskId = dict["taskId"] as? String ?? ""
      let status = dict["status"] as? String ?? ""
      let summary = dict["summary"] as? String ?? ""
      return .taskNotification(taskId: taskId, status: status, summary: summary)

    case "tool_progress":
      let toolUseId = dict["toolUseId"] as? String ?? ""
      let toolName = dict["toolName"] as? String ?? ""
      let elapsed = dict["elapsedTimeSeconds"] as? Double ?? 0
      return .toolProgress(toolUseId: toolUseId, toolName: toolName, elapsedTimeSeconds: elapsed)

    case "tool_use_summary":
      let summary = dict["summary"] as? String ?? ""
      return .toolUseSummary(summary: summary)

    case "rate_limit":
      let status = dict["status"] as? String ?? "unknown"
      let resetsAt = dict["resetsAt"] as? Double
      let rateLimitType = dict["rateLimitType"] as? String
      let utilization = dict["utilization"] as? Double
      let overageStatus = dict["overageStatus"] as? String
      let overageDisabledReason = dict["overageDisabledReason"] as? String
      return .rateLimit(status: status, resetsAt: resetsAt, rateLimitType: rateLimitType, utilization: utilization, overageStatus: overageStatus, overageDisabledReason: overageDisabledReason)

    case "api_retry":
      let httpStatus = dict["httpStatus"] as? Int
      let errorType = dict["errorType"] as? String ?? "unknown"
      let attempt = dict["attempt"] as? Int ?? 0
      let maxRetries = dict["maxRetries"] as? Int ?? 0
      return .apiRetry(httpStatus: httpStatus, errorType: errorType, attempt: attempt, maxRetries: maxRetries)

    case "observer_poll":
      return .observerPoll

    case "observer_status":
      let running = dict["running"] as? Bool ?? false
      return .observerStatus(running: running)

    case "models_available":
      let models = dict["models"] as? [[String: Any]] ?? []
      return .modelsAvailable(models: models)

    case "model_entitlement_missing":
      let model = dict["model"] as? String ?? ""
      let downgradedTo = dict["downgradedTo"] as? String ?? ""
      let reason = dict["reason"] as? String ?? "unknown"
      return .modelEntitlementMissing(model: model, downgradedTo: downgradedTo, reason: reason)

    case "mcp_servers_available":
      let servers = dict["servers"] as? [[String: Any]] ?? []
      return .mcpServersAvailable(servers: servers)

    case "session_expired":
      let oldSessionId = dict["oldSessionId"] as? String ?? ""
      let newSessionId = dict["newSessionId"] as? String ?? ""
      let contextRestored = dict["contextRestored"] as? Bool ?? false
      let restoredMessageCount = dict["restoredMessageCount"] as? Int ?? 0
      let reason = dict["reason"] as? String ?? "Previous session expired."
      let sessionKey = dict["sessionKey"] as? String
      return .sessionExpired(oldSessionId: oldSessionId, newSessionId: newSessionId, contextRestored: contextRestored, restoredMessageCount: restoredMessageCount, reason: reason, sessionKey: sessionKey)

    case "tool_hang_canceled":
      let toolName = dict["toolName"] as? String ?? "(unknown)"
      let toolUseId = dict["toolUseId"] as? String ?? ""
      let durationSeconds = dict["durationSeconds"] as? Double ?? 0
      let reason = dict["reason"] as? String ?? "Tool timed out and the turn was canceled."
      let sessionKey = dict["sessionKey"] as? String
      return .toolHangCanceled(toolName: toolName, toolUseId: toolUseId, durationSeconds: durationSeconds, reason: reason, sessionKey: sessionKey)

    case "task_hang_canceled":
      let taskId = dict["taskId"] as? String ?? ""
      let description = dict["description"] as? String ?? "(unnamed subagent task)"
      let durationSeconds = dict["durationSeconds"] as? Double ?? 0
      let reason = dict["reason"] as? String ?? "Background subagent appeared to die silently and the turn was canceled."
      let sessionKey = dict["sessionKey"] as? String
      return .taskHangCanceled(taskId: taskId, description: description, durationSeconds: durationSeconds, reason: reason, sessionKey: sessionKey)

    case "tool_stalled":
      let toolName = dict["toolName"] as? String ?? ""
      let toolUseId = dict["toolUseId"] as? String ?? ""
      let stalled = dict["stalled"] as? Bool ?? false
      let elapsedSeconds = dict["elapsedSeconds"] as? Double ?? 0
      let sessionKey = dict["sessionKey"] as? String
      return .toolStalled(toolName: toolName, toolUseId: toolUseId, stalled: stalled, elapsedSeconds: elapsedSeconds, sessionKey: sessionKey)

    case "tool_force_stopped":
      let toolName = dict["toolName"] as? String ?? ""
      let toolUseId = dict["toolUseId"] as? String ?? ""
      let killedPids = (dict["killedPids"] as? [Any] ?? []).compactMap { $0 as? Int }
      let reason = dict["reason"] as? String ?? "Force-stopped an unresponsive tool and reset the browser. Your conversation is intact."
      let sessionKey = dict["sessionKey"] as? String
      return .toolForceStopped(toolName: toolName, toolUseId: toolUseId, killedPids: killedPids, reason: reason, sessionKey: sessionKey)

    case "session_started":
      let sessionId = dict["sessionId"] as? String ?? ""
      let sessionKey = dict["sessionKey"] as? String
      let isResume = dict["isResume"] as? Bool ?? false
      return .sessionStarted(sessionId: sessionId, sessionKey: sessionKey, isResume: isResume)

    case "warmup_complete":
      let durationMs = dict["durationMs"] as? Double ?? 0
      let sessionKeys = dict["sessionKeys"] as? [String] ?? []
      let ok = dict["ok"] as? Bool ?? false
      let error = dict["error"] as? String
      let failureStage = dict["failureStage"] as? String
      let failedSessions = dict["failedSessions"] as? [String] ?? []
      let stderrTail = dict["stderrTail"] as? String
      return .warmupComplete(durationMs: durationMs, sessionKeys: sessionKeys, ok: ok, error: error, failureStage: failureStage, failedSessions: failedSessions, stderrTail: stderrTail)

    case "codex_probe_result":
      let ok = dict["ok"] as? Bool ?? false
      let agent = dict["agent"] as? String
      let authMethods = dict["authMethods"] as? [String] ?? []
      let currentModelId = dict["currentModelId"] as? String
      let availableModels = dict["availableModels"] as? [[String: Any]] ?? []
      let authMode = dict["authMode"] as? String ?? "none"
      let error = dict["error"] as? String
      return .codexProbeResult(ok: ok, agent: agent, authMethods: authMethods, currentModelId: currentModelId, availableModels: availableModels, authMode: authMode, error: error)

    case "gemini_probe_result":
      let ok = dict["ok"] as? Bool ?? false
      let disabled = dict["disabled"] as? Bool ?? false
      let agent = dict["agent"] as? String
      let authMethods = dict["authMethods"] as? [String] ?? []
      let currentModelId = dict["currentModelId"] as? String
      let availableModels = dict["availableModels"] as? [[String: Any]] ?? []
      let error = dict["error"] as? String
      return .geminiProbeResult(ok: ok, disabled: disabled, agent: agent, authMethods: authMethods, currentModelId: currentModelId, availableModels: availableModels, error: error)

    case "codex_login_url":
      let url = dict["url"] as? String ?? ""
      return .codexLoginUrl(url: url)

    case "codex_login_complete":
      return .codexLoginComplete

    case "codex_login_error":
      let error = dict["error"] as? String ?? "Unknown error"
      return .codexLoginError(error: error)

    case "available_commands_update":
      let rawCommands = dict["commands"] as? [[String: Any]] ?? []
      let parsed: [AvailableCommand] = rawCommands.compactMap { entry in
        guard let name = entry["name"] as? String, !name.isEmpty else { return nil }
        let description = entry["description"] as? String ?? ""
        let inputHint = entry["inputHint"] as? String
        return AvailableCommand(name: name, description: description, inputHint: inputHint)
      }
      return .availableCommandsUpdate(commands: parsed)

    case "session_forked":
      let fromSid = dict["fromSessionId"] as? String ?? ""
      let toSid = dict["toSessionId"] as? String ?? ""
      let fromKey = dict["fromSessionKey"] as? String ?? ""
      let toKey = dict["toSessionKey"] as? String ?? ""
      return .sessionForked(fromSessionId: fromSid, toSessionId: toSid, fromSessionKey: fromKey, toSessionKey: toKey)

    case "permission_request":
      guard let id = dict["id"] as? String, !id.isEmpty else {
        logError("ACPBridge: permission_request missing id — dropping")
        return nil
      }
      let rawOptions = dict["options"] as? [[String: Any]] ?? []
      let options: [PermissionOption] = rawOptions.compactMap { entry in
        guard let optionId = entry["optionId"] as? String, !optionId.isEmpty else { return nil }
        return PermissionOption(
          optionId: optionId,
          kind: entry["kind"] as? String ?? "",
          name: entry["name"] as? String ?? "")
      }
      return .permissionRequest(request: PermissionRequest(
        id: id,
        toolCallId: dict["toolCallId"] as? String ?? "",
        title: dict["title"] as? String ?? "",
        kind: dict["kind"] as? String ?? "other",
        options: options))

    case "permission_timeout":
      let id = dict["id"] as? String ?? ""
      let reason = dict["reason"] as? String ?? "timeout"
      return .permissionTimeout(id: id, reason: reason)

    default:
      log("ACPBridge: unknown message type: \(type)")
      return nil
    }
  }

  private func deliverMessage(_ message: InboundMessage, sessionKey: String? = nil) {
    // Maintain sessionId → sessionKey reverse map from session lifecycle events.
    // This is the source of truth for the routing fallback below — without it
    // we cannot recover when an inbound message arrives without a sessionKey.
    switch message {
    case .sessionStarted(let sid, let evtKey, _):
      if let evtKey = evtKey {
        sessionIdToKey[sid] = evtKey
      }
    case .sessionExpired(let oldSid, let newSid, _, _, _, let evtKey):
      sessionIdToKey.removeValue(forKey: oldSid)
      if let evtKey = evtKey {
        sessionIdToKey[newSid] = evtKey
      }
    default:
      break
    }

    // Routing fallback: if the bridge dropped the sessionKey from this message
    // (typically a cancellation `result` emitted from a catch block after
    // unregisterSession ran), recover the key by sessionId. The map is kept
    // alive across unregister so this lookup still works.
    var effectiveSessionKey = sessionKey
    if effectiveSessionKey == nil {
      let sid: String? = {
        switch message {
        case .result(_, let s, _, _, _, _, _, _, _): return s.isEmpty ? nil : s
        default: return nil
        }
      }()
      if let sid = sid, let recovered = sessionIdToKey[sid] {
        log("ACPBridge: deliverMessage recovered sessionKey=\(recovered) from sessionId=\(sid) (bridge dropped sessionKey field)")
        effectiveSessionKey = recovered
      }

      // Safety net for sessionless `.error`. An error raised BEFORE a session
      // exists (e.g. gemini-cli auth failing at spawn) has neither sessionKey
      // nor sessionId, so the sessionId lookup above cannot recover it. Without
      // this it lands on the legacy sessionless queue that no in-flight query
      // reads, and — because the query loop has no timeout — the caller spins
      // forever with no error ever surfaced. That silently broke Gemini for 38
      // users over 3 months.
      //
      // Rescue rule mirrors decideGeminiRoute's: only when EXACTLY ONE session
      // is waiting, so we can never misattribute a failure across concurrent
      // turns. With 0 or 2+ waiters we keep the legacy behaviour.
      if effectiveSessionKey == nil, case .error = message {
        let waiting = sessionContinuations.filter { $0.value.isPending }.map { $0.key }
        if waiting.count == 1 {
          log("ACPBridge: deliverMessage rescued sessionless error → sessionKey=\(waiting[0]) (sole waiter)")
          effectiveSessionKey = waiting[0]
        } else {
          log("ACPBridge: sessionless error with \(waiting.count) waiters — leaving on legacy queue")
        }
      }
    }
    let sessionKey = effectiveSessionKey

    // Debug: log routing for text/thinking/tool messages
    switch message {
    case .textDelta(let text):
      // Per-window streaming attribution. Each delta grows the message and forces a
      // scroll-view reflow on the shared main thread; the ResourceMonitor HOT THREAD log
      // can only see "thread-0", not which pop-out window owns the churn. Counting deltas
      // per sessionKey lets the COMPONENTS line attribute render load to a specific window.
      ResourceCounters.shared.increment("streamDeltas_\(sessionKey ?? "floating")")
      log("ACPBridge: deliverMessage textDelta sessionKey=\(sessionKey ?? "nil") text='\(text.prefix(30))'")
    case .thinkingDelta(let text):
      if text.count > 20 { // skip tiny deltas to reduce noise
        log("ACPBridge: deliverMessage thinkingDelta sessionKey=\(sessionKey ?? "nil") text='\(text.prefix(30))'")
      }
    case .toolUse(_, let name, _):
      log("ACPBridge: deliverMessage toolUse sessionKey=\(sessionKey ?? "nil") name=\(name)")
    case .result(let text, let sid, _, _, _, _, _, _, let interrupted):
      // Stream finished for this window — drop its per-window delta counter so the
      // COMPONENTS line lists only windows that are actively streaming right now.
      ResourceCounters.shared.clear("streamDeltas_\(sessionKey ?? "floating")")
      log("ACPBridge: deliverMessage result sessionKey=\(sessionKey ?? "nil") sessionId=\(sid) text='\(text.prefix(40))' interrupted=\(interrupted)")
    default:
      break
    }
    // Handle auth messages via global handlers. Auth UI state (sheets, buttons)
    // must update regardless of whether a query is in-flight. For auth_required,
    // only fire the global handler when no query is active (the query loop handles
    // it via its own callback). For auth_success/timeout/failed, ALWAYS fire the
    // global handler so the UI updates immediately, AND still deliver to the query
    // loop (which may also need to react).
    switch message {
    case .authRequired(let methods, let authUrl):
      if !continuationBox.isPending, let handler = onAuthRequiredGlobal {
        // No active query waiting — fire the global handler immediately
        handler(methods, authUrl)
        return
      }
    case .authSuccess:
      // Always fire global handler so UI clears auth sheets/buttons immediately,
      // even if a query is in-flight. The message is still delivered to the query loop below.
      onAuthSuccessGlobal?()
      if !continuationBox.isPending {
        return  // No query waiting — nothing more to deliver
      }
    case .authTimeout(let reason):
      // Always fire global handler so UI shows timeout state
      onAuthTimeoutGlobal?(reason)
      if !continuationBox.isPending {
        return
      }
    case .authFailed(let reason, let httpStatus):
      // Always fire global handler so UI shows failure state
      onAuthFailedGlobal?(reason, httpStatus)
      if !continuationBox.isPending {
        return
      }
    case .observerPoll:
      // Always handle immediately — chat observer runs independently of any active query
      log("ACPBridge: received chat observer poll, handler=\(onChatObserverPoll != nil)")
      onChatObserverPoll?()
      return
    case .observerStatus(let running):
      log("ACPBridge: chat observer status running=\(running)")
      onChatObserverStatusChange?(running)
      return
    case .modelsAvailable(let models):
      log("ACPBridge: received models_available with \(models.count) models")
      let parsed = models.compactMap { dict -> (modelId: String, name: String, description: String?)? in
        guard let modelId = dict["modelId"] as? String,
              let name = dict["name"] as? String else { return nil }
        let description = dict["description"] as? String
        return (modelId: modelId, name: name, description: description)
      }
      if !parsed.isEmpty {
        onModelsAvailable?(parsed)
      }
      return
    case .modelEntitlementMissing(let model, let downgradedTo, let reason):
      log("ACPBridge: received model_entitlement_missing model=\(model) downgradedTo=\(downgradedTo) reason=\(reason)")
      onModelEntitlementMissing?(model, downgradedTo, reason)
      return
    case .mcpServersAvailable(let servers):
      log("ACPBridge: received mcp_servers_available with \(servers.count) servers")
      let parsed = servers.compactMap { dict -> MCPServerManager.ActiveServer? in
        guard let name = dict["name"] as? String,
              let command = dict["command"] as? String else { return nil }
        let builtin = dict["builtin"] as? Bool ?? false
        return MCPServerManager.ActiveServer(name: name, command: command, builtin: builtin)
      }
      MCPServerManager.shared.updateActiveServers(parsed)
      return
    case .codexProbeResult(let ok, let agent, let authMethods, let currentModelId, let availableModels, let authMode, let error):
      log("ACPBridge: received codex_probe_result ok=\(ok) authMode=\(authMode) models=\(availableModels.count) error=\(error ?? "-")")
      onCodexProbeResult?(ok, agent, authMethods, currentModelId, availableModels, authMode, error)
      return
    case .geminiProbeResult(let ok, let disabled, let agent, let authMethods, let currentModelId, let availableModels, let error):
      log("ACPBridge: received gemini_probe_result ok=\(ok) disabled=\(disabled) models=\(availableModels.count) error=\(error ?? "-")")
      onGeminiProbeResult?(ok, disabled, agent, authMethods, currentModelId, availableModels, error)
      return
    case .warmupComplete(let durationMs, let sessionKeys, let ok, let error, let failureStage, let failedSessions, let stderrTail):
      log("ACPBridge: received warmup_complete durationMs=\(Int(durationMs)) sessions=\(sessionKeys.joined(separator: ",")) ok=\(ok) error=\(error ?? "-") stage=\(failureStage ?? "-") failed=\(failedSessions.joined(separator: ","))")
      onWarmupComplete?(durationMs, sessionKeys, ok, error, failureStage, failedSessions, stderrTail)
      return
    case .codexLoginUrl(let url):
      log("ACPBridge: received codex_login_url")
      onCodexLoginUrl?(url)
      return
    case .codexLoginComplete:
      log("ACPBridge: received codex_login_complete")
      onCodexLoginComplete?()
      return
    case .codexLoginError(let error):
      log("ACPBridge: received codex_login_error: \(error)")
      onCodexLoginError?(error)
      return
    case .availableCommandsUpdate(let commands):
      log("ACPBridge: received available_commands_update sessionKey=\(sessionKey ?? "nil") count=\(commands.count)")
      onAvailableCommandsUpdate?(sessionKey, commands)
      return
    case .permissionRequest(let request):
      log("ACPBridge: received permission_request id=\(request.id) kind=\(request.kind) title='\(request.title.prefix(60))' sessionKey=\(sessionKey ?? "nil")")
      onPermissionRequestGlobal?(sessionKey, request)
      return
    case .permissionTimeout(let id, let reason):
      log("ACPBridge: received permission_timeout id=\(id) reason=\(reason)")
      onPermissionTimeoutGlobal?(id)
      return
    case .sessionForked(let fromSid, let toSid, let fromKey, let toKey):
      log("ACPBridge: received session_forked \(fromSid) -> \(toSid) (key \(fromKey) -> \(toKey))")
      // Track the new session in our reverse map so subsequent inbound
      // messages without a sessionKey can still be routed.
      sessionIdToKey[toSid] = toKey
      onSessionForked?(fromSid, toSid, fromKey, toKey)
      return
    case .toolUse(let callId, let name, let input):
      // If a per-session query is waiting for this tool call, let it fall through
      // to the per-session routing below so the query loop handles it.
      let hasSessionWaiter = sessionKey.flatMap { sessionContinuations[$0] } != nil
          || sessionKey.flatMap { sessionPendingMessages[$0] } != nil
      if !hasSessionWaiter {
        // No per-session query waiting; use background handler (chat observer, etc.)
        if !continuationBox.isPending, let handler = onBackgroundToolCall {
          Task {
            let result = await handler(callId, name, input)
            let resultDict: [String: Any] = [
              "type": "tool_result",
              "callId": callId,
              "result": result,
            ]
            if let resultData = try? JSONSerialization.data(withJSONObject: resultDict),
               let resultString = String(data: resultData, encoding: .utf8) {
              self.sendLine(resultString)
            }
          }
          return
        }
      }
    default:
      break
    }

    // Route by sessionKey if available; otherwise fall back to legacy single queue.
    if let key = sessionKey, let box = sessionContinuations[key] {
      if !box.resume(returning: message) {
        var queue = sessionPendingMessages[key] ?? []
        queue.append(message)
        sessionPendingMessages[key] = queue
      }
      return
    }
    // If a sessionKey is present but no box exists yet, queue per-session so the
    // waiter picks it up when it registers.
    if let key = sessionKey {
      // Safety net for popOut-mid-turn orphans: a `.result` arriving for a
      // session that has NO active continuation, NO alias pointing TO it from
      // some other key, AND no waiter coming (no entry in sessionMessageGenerations)
      // is almost certainly orphaned — the in-flight submitQuery loop that was
      // supposed to finalize it has either ended or is keyed under a stale name.
      // Without this notification, the popout's streaming bubble would spin
      // forever. Fire the orphan handler so ChatProvider can clear UI state.
      if case .result(let text, let sid, _, _, _, _, _, _, let interrupted) = message {
        let hasIncomingAlias = sessionKeyAliases.values.contains(key)
        let hasGen = sessionMessageGenerations[key] != nil
        if !hasIncomingAlias && !hasGen {
          log("ACPBridge: ORPHANED result sessionKey=\(key) sessionId=\(sid) interrupted=\(interrupted) textLen=\(text.count) — no continuation, no incoming alias, no waiter generation. Firing onOrphanedResult safety net.")
          onOrphanedResult?(key, sid, interrupted, text)
          // Still queue it in case a late waiter shows up, but don't block on it.
        }
      }
      var queue = sessionPendingMessages[key] ?? []
      queue.append(message)
      sessionPendingMessages[key] = queue
      return
    }
    // No sessionKey — legacy path (auth, observer, bridge init)
    if !continuationBox.resume(returning: message) {
      pendingMessages.append(message)
    }
  }

  /// Wait for a message on a specific session's queue. Concurrent-safe.
  ///
  /// Follows `sessionKeyAliases` so an in-flight query whose loop was started
  /// before a `transferSession(hadInFlight: true)` keeps consuming messages
  /// that now route to the new key. Without this, a popOut mid-turn would
  /// orphan the in-flight loop on the old (no longer routed) queue.
  /// Tracks which (sessionKey, effectiveKey) pairs we've already logged the
  /// alias hop for, so we log once per popOut transfer instead of once per
  /// message. The in-flight loop calls waitForMessage hundreds of times during
  /// a streaming response — logging each one floods the log.
  private var loggedAliasHops: Set<String> = []

  private func waitForMessage(sessionKey: String, timeout: TimeInterval? = nil) async throws -> InboundMessage {
    let effectiveKey = sessionKeyAliases[sessionKey] ?? sessionKey
    if effectiveKey != sessionKey {
      let pairKey = "\(sessionKey)->\(effectiveKey)"
      if !loggedAliasHops.contains(pairKey) {
        loggedAliasHops.insert(pairKey)
        log("ACPBridge: waitForMessage alias '\(sessionKey)' -> '\(effectiveKey)' (logged once per transfer)")
      }
    }
    // Drain any queued pending messages first
    if var queue = sessionPendingMessages[effectiveKey], !queue.isEmpty {
      let msg = queue.removeFirst()
      sessionPendingMessages[effectiveKey] = queue.isEmpty ? nil : queue
      return msg
    }
    guard isRunning else {
      throw BridgeError.stopped
    }

    let box = sessionContinuations[effectiveKey] ?? {
      let b = ContinuationBox<InboundMessage, Error>()
      sessionContinuations[effectiveKey] = b
      return b
    }()
    let gen = (sessionMessageGenerations[effectiveKey] ?? 0) &+ 1
    sessionMessageGenerations[effectiveKey] = gen

    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        box.store(continuation, generation: gen)
        if let timeout = timeout {
          Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            // Defer timeout while ACP tool activity is ongoing.
            // We treat "tools running RIGHT NOW" OR "tool start/complete in the
            // last toolActivityWindow seconds (60s)" as ongoing activity. The
            // sliding window closes the gap-between-tools race: when one tool
            // ends a fraction of a second before the next starts, the
            // instantaneous count momentarily drops to 0, and a strict count>0
            // check would fire a premature timeout.
            // Up to 6 deferrals × 600s base = 1 hour budget when tools keep
            // running. This gives long-running operations (deep research,
            // multi-step Task sub-agents, large refactors) room to complete
            // without the conversation being killed.
            var deferrals = 0
            let maxDeferrals = 6
            while box.isPending(generation: gen), deferrals < maxDeferrals {
              let toolsRunning = await self?.getSessionAcpToolsRunning(effectiveKey) ?? 0
              // Per-session recent activity ONLY. Previously this called the
              // global `hasRecentToolActivity()`, which meant any OTHER busy
              // session prevented this session from timing out — stuck pop-outs
              // could sit for ~1 hour because other pop-outs kept firing tools.
              let recentActivity = await self?.hasRecentToolActivity(sessionKey: effectiveKey) ?? false
              guard toolsRunning > 0 || recentActivity else { break }
              deferrals += 1
              log("ACPBridge: waitForMessage[\(effectiveKey)] timeout deferred (\(deferrals)/\(maxDeferrals)) running=\(toolsRunning) recentActivity=\(recentActivity)")
              try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            }
            if box.resume(throwing: BridgeError.timeout, ifGeneration: gen) {
              log("ACPBridge: waitForMessage[\(effectiveKey)] timeout fired after \(timeout)s")
            }
          }
        }
      }
    } onCancel: {
      box.resume(throwing: CancellationError(), ifGeneration: gen)
    }
  }

  private func getSessionAcpToolsRunning(_ sessionKey: String) -> Int {
    // Per-session tracking is now instrumented from stderr (see startReadingStdout
    // stderr handler + parseSessionKey). Return ONLY the per-session count; falling
    // back to the global would re-introduce the cross-session bleed bug where one
    // busy pop-out kept all other sessions' waitForMessage from timing out.
    return sessionAcpToolsRunning[sessionKey] ?? 0
  }

  private func hasRecentToolActivity(sessionKey: String) -> Bool {
    // Per-session variant. If no per-session timestamp exists (e.g., session
    // never ran an ACP tool), return false — do NOT leak to the global window.
    guard let last = sessionLastToolActivityAt[sessionKey] else { return false }
    return Date().timeIntervalSince(last) < toolActivityWindow
  }

  /// Parses `session=<sessionKey>` from a bridge stderr line. The bridge emits
  /// this token in both `Tool started:` and `Tool completed:` log lines; see
  /// acp-bridge/src/index.ts:4411 and :4577. Returns nil when the bridge
  /// couldn't resolve a sessionKey (emits `session=?`) — those tools fall back
  /// to global-only tracking, preserving legacy non-session behavior.
  nonisolated static func parseSessionKey(fromStderr text: String) -> String? {
    guard let range = text.range(of: "session=") else { return nil }
    let after = text[range.upperBound...]
    // Token ends at `)`, space, or comma; sessionKey itself never contains those.
    let end = after.firstIndex(where: { $0 == ")" || $0 == " " || $0 == "," })
    let raw = end.map { String(after[..<$0]) } ?? String(after)
    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty || trimmed == "?" { return nil }
    return trimmed
  }

  private func waitForMessage(timeout: TimeInterval? = nil) async throws -> InboundMessage {
    if !pendingMessages.isEmpty {
      return pendingMessages.removeFirst()
    }

    // If the bridge is no longer running (e.g., stop() was called during a tool call),
    // throw immediately rather than creating a continuation that would never be resumed.
    guard isRunning else {
      throw BridgeError.stopped
    }

    messageGeneration &+= 1
    let expectedGeneration = messageGeneration

    let box = self.continuationBox
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        box.store(continuation, generation: expectedGeneration)

        if let timeout = timeout {
          Task {
            try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            // Before timing out, check if ACP tools are still running via stderr.
            // ACP's own tools (Terminal, text_editor) don't send bridge messages,
            // so waitForMessage would time out even though work is progressing.
            // Defer up to 6 times (matching the per-session waitForMessage variant,
            // total ~1 hour at 600s base) while tools are actively running OR
            // a tool start/complete fired within the last toolActivityWindow (60s).
            // The activity window closes the gap-between-tools race where one
            // tool ends just before the next starts and the instantaneous count
            // momentarily reads 0.
            var deferrals = 0
            let maxDeferrals = 6
            while box.isPending(generation: expectedGeneration),
                  (self.acpToolsRunning > 0 || self.hasRecentToolActivity()),
                  deferrals < maxDeferrals {
              deferrals += 1
              log("ACPBridge: waitForMessage timeout deferred (\(deferrals)/\(maxDeferrals)) — running=\(self.acpToolsRunning), recentActivity=\(self.hasRecentToolActivity())")
              try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
            }
            if box.resume(throwing: BridgeError.timeout, ifGeneration: expectedGeneration) {
              log("ACPBridge: waitForMessage timeout fired after \(timeout)s — no message received, bridge may be stuck")
            }
          }
        }
      }
    } onCancel: {
      // Resume the continuation synchronously when the calling Task is cancelled.
      // This runs on an arbitrary thread, NOT on the actor. Using the lock-protected
      // ContinuationBox avoids the race where `Task { await self... }` never executes
      // because the actor is being deallocated during autorelease pool drain.
      box.resume(throwing: CancellationError(), ifGeneration: expectedGeneration)
    }
  }

  private func markOOM() {
    lastExitWasOOM = true
  }

  /// Bump tool activity counters. When `sessionKey` is non-nil, also bumps the
  /// per-session counter and timestamp. The global counter+timestamp are ALWAYS
  /// bumped so the legacy `waitForMessage(timeout:)` (no-session variant) still
  /// works for the floating bar's startup/init messages.
  private func adjustAcpToolCount(sessionKey: String? = nil, delta: Int) {
    acpToolsRunning = max(0, acpToolsRunning + delta)
    lastToolActivityAt = Date()
    if let sk = sessionKey {
      let prev = sessionAcpToolsRunning[sk] ?? 0
      sessionAcpToolsRunning[sk] = max(0, prev + delta)
      sessionLastToolActivityAt[sk] = Date()
    }
  }

  private func hasRecentToolActivity() -> Bool {
    guard let last = lastToolActivityAt else { return false }
    return Date().timeIntervalSince(last) < toolActivityWindow
  }

  private func handleTermination(
    exitCode: Int32 = -1, reason: Process.TerminationReason = .exit, generation: UInt64? = nil
  ) {
    // Ignore stale termination from a previous process (fixes race where old handler closes new pipes)
    if let gen = generation, gen != processGeneration {
      log("ACPBridge: ignoring stale termination (gen=\(gen), current=\(processGeneration))")
      return
    }

    let reasonStr = reason == .uncaughtSignal ? "signal" : "exit"

    // Capture any remaining stderr before closing pipes (may reveal OOM)
    if let stderrHandle = stderrPipe?.fileHandleForReading {
      stderrHandle.readabilityHandler = nil  // Stop async handler
      let remaining = stderrHandle.availableData
      if !remaining.isEmpty, let text = String(data: remaining, encoding: .utf8) {
        log("ACPBridge stderr (final): \(text.trimmingCharacters(in: .whitespacesAndNewlines))")
        if text.contains("out of memory") || text.contains("Failed to reserve virtual memory") {
          lastExitWasOOM = true
        }
      }
    }

    // SIGABRT (134) and SIGTRAP (133/5) with uncaughtSignal are typical V8 OOM crashes
    let likelyOOM =
      lastExitWasOOM
      || (reason == .uncaughtSignal
        && (exitCode == 134 || exitCode == 133 || exitCode == 5 || exitCode == 6))
    let error: BridgeError = likelyOOM ? .outOfMemory : .processExited
    lastExitWasOOM = false

    log("ACPBridge: process terminated (code=\(exitCode), reason=\(reasonStr), error=\(error))")
    isRunning = false
    closePipes()
    continuationBox.resumeAny(throwing: error)
  }

  private func closePipes() {
    if let stdin = stdinPipe {
      try? stdin.fileHandleForWriting.close()
      try? stdin.fileHandleForReading.close()
    }
    if let stdout = stdoutPipe {
      stdout.fileHandleForReading.readabilityHandler = nil
      try? stdout.fileHandleForReading.close()
      try? stdout.fileHandleForWriting.close()
    }
    if let stderr = stderrPipe {
      stderr.fileHandleForReading.readabilityHandler = nil
      try? stderr.fileHandleForReading.close()
      try? stderr.fileHandleForWriting.close()
    }
    stdinPipe = nil
    stdoutPipe = nil
    stderrPipe = nil
  }

  // MARK: - Launch environment (shared with RoutineScheduler)

  /// The auth mode a freshly-launched bridge should use right now, given the current
  /// settings + bundled-key availability. Mirrors `ChatProvider.createBridge()` so a
  /// routine always runs on the same provider as the user's interactive chat. Keep the
  /// two in sync.
  static func currentMode() -> BridgeMode {
    // A custom endpoint means the user routes their own model/provider — never send
    // the bundled key (matches createBridge()).
    if validCustomAPIEndpoint() != nil {
      return .personalOAuth
    }
    let bridgeMode = UserDefaults.standard.string(forKey: "bridgeMode") ?? "builtin"
    if bridgeMode == "builtin" {
      let apiKey = KeyService.shared.anthropicAPIKey ?? ""
      if !apiKey.isEmpty {
        return .bundledKey(apiKey: apiKey)
      }
      // No bundled key available — fall back to personal OAuth.
      return .personalOAuth
    }
    // Personal mode: always OAuth.
    return .personalOAuth
  }

  /// Builds the complete environment for a freshly-launched bridge process, given the
  /// resolved auth `mode` and `nodePath`. Extracted from `start()` so the in-app routine
  /// scheduler can spawn cron-runner.mjs (which spawns its own headless bridge) with
  /// identical auth/MCP env — otherwise the headless routine bridge silently drifts from
  /// the interactive one whenever a new var is added here.
  /// `interactive` distinguishes the app's own bridge (true — has a UI that can
  /// answer approval prompts) from headless spawns (false — RoutineScheduler →
  /// cron-runner.mjs). Only the interactive bridge ever gets FAZM_APPROVAL_MODE;
  /// a headless bridge parked on a permission_request would hang forever.
  static func makeBridgeEnvironment(
    mode: BridgeMode, nodePath: String, interactive: Bool,
    gemini: (key: String?, baseURL: String, usesProxy: Bool, generation: UInt64)? = nil
  ) async -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env["NODE_NO_WARNINGS"] = "1"
    switch mode {
    case .personalOAuth:
      env.removeValue(forKey: "ANTHROPIC_API_KEY")
    case .bundledKey(let apiKey):
      env["ANTHROPIC_API_KEY"] = apiKey
    }

    // Ensure the directory containing node is in PATH
    let nodeDir = (nodePath as NSString).deletingLastPathComponent
    let existingPath = env["PATH"] ?? "/usr/bin:/bin"
    if !existingPath.contains(nodeDir) {
      env["PATH"] = "\(nodeDir):\(existingPath)"
    }

    // Voice Response (TTS) toggle
    let defaults = UserDefaults.standard
    if defaults.bool(forKey: "voiceResponseEnabled") {
      env["FAZM_VOICE_RESPONSE"] = "true"
    }

    // Bundle scope: "app" or "desktop-dev". The bridge uses this to namespace
    // its `/tmp/fazm-bridge-state.json` dump so dev's and prod's bridges
    // don't overwrite each other's state when both apps are running.
    env["FAZM_BUNDLE_SCOPE"] = AppPaths.bundleScope

    // Browser automation mode: "extension" (Playwright + Chrome extension, default)
    // or "managed" (Fazm-bundled browser-harness driving its own Chrome). The two
    // are mutually exclusive in acp-bridge to avoid dual-Chrome state confusion.
    let browserMode = defaults.string(forKey: "browserMode") ?? "extension"
    env["FAZM_BROWSER_MODE"] = browserMode

    // Approval gate ("Ask before file edits & shell commands"): gate destructive
    // agent tool actions behind an explicit user decision. Read at bridge spawn
    // time like FAZM_BROWSER_MODE — toggling restarts the bridge. Never inherit
    // a stray value from the app's own environment, and never set it for
    // headless bridges (no UI to answer, must not hang).
    env.removeValue(forKey: "FAZM_APPROVAL_MODE")
    if interactive {
      let approvalMode = defaults.string(forKey: "approvalMode") ?? "off"
      if approvalMode == "destructive" || approvalMode == "always" {
        env["FAZM_APPROVAL_MODE"] = approvalMode
      }
    }

    // Inherit MCP servers from ~/.claude.json (Claude Code's global config).
    // Defaults to ON for backwards compatibility, but power users with many
    // Claude Code MCP servers pay for every extra tool schema on every
    // request, so Settings > Advanced exposes a toggle. Stored as an
    // "enabled" bool (default true); the bridge env var is the inverse.
    if defaults.object(forKey: "claudeCodeMcpEnabled") != nil,
       !defaults.bool(forKey: "claudeCodeMcpEnabled") {
      env["FAZM_DISABLE_CLAUDE_CODE_MCP"] = "true"
    }

    // Assrt QA testing MCP (beta) — additive to whichever browser mode is active.
    // When enabled, the bridge registers @assrt-ai/assrt as a sibling MCP server
    // exposing assrt_test / assrt_plan / assrt_diagnose plus seed_* cookie/IDB
    // tools and Phase 3 freeform browser control. Assrt is fully standalone:
    // it owns its own Chrome on port 9755 with profile at ~/.assrt/managed-chrome
    // and never attaches to browser-harness's Chrome on 9655. Cookies are kept
    // in sync via runManagedBrowserImport(), which mirrors the import into both
    // profiles using ai_browser_profile.bulk_import --extra-dest-profile.
    if defaults.bool(forKey: "assrtEnabled") {
      env["FAZM_ASSRT_ENABLED"] = "true"
    }

    // Mirror the user's currently-selected chat model into the bridge env so
    // sibling MCP servers (notably Assrt) can pin their credential provider to
    // match. Without this, Assrt's keychain.ts would always prefer Claude OAuth
    // and 401 on Gemini-selected sessions. The bridge reads this in
    // buildMcpServers() and translates the model id to an ASSRT_PROVIDER value.
    let selectedModel = defaults.string(forKey: "shortcut_selectedModel") ?? ""
    if !selectedModel.isEmpty {
      env["FAZM_SELECTED_MODEL"] = selectedModel
    }

    // Playwright MCP extension mode — only meaningful when browserMode == "extension"
    if browserMode != "managed" {
      let useExtension =
        defaults.object(forKey: "playwrightUseExtension") == nil
        || defaults.bool(forKey: "playwrightUseExtension")
      if useExtension {
        env["PLAYWRIGHT_USE_EXTENSION"] = "true"
        if let token = defaults.string(forKey: "playwrightExtensionToken"), !token.isEmpty {
          env["PLAYWRIGHT_MCP_EXTENSION_TOKEN"] = token
        }
      }
    }

    // Custom API endpoint (allows proxying through Copilot, corporate gateways, etc.)
    // Only forward it when it's an absolute http(s) URL with a host. A malformed value
    // (missing scheme, "localhost:8766", stray text) otherwise lands in ANTHROPIC_BASE_URL
    // and makes the Anthropic SDK throw "API Error: Invalid URL" on every query, silently
    // bricking built-in chat (the retry-with-resume path can even swallow it into an empty
    // turn so the user sees no error at all). Falling back to the default keeps chat working.
    if let rawCustomEndpoint = defaults.string(forKey: "customApiEndpoint")?
      .trimmingCharacters(in: .whitespacesAndNewlines), !rawCustomEndpoint.isEmpty {
      if let customEndpoint = Self.validCustomAPIEndpoint(rawCustomEndpoint) {
        env["ANTHROPIC_BASE_URL"] = customEndpoint
        env["FAZM_CUSTOM_API_ENDPOINT"] = "true"
        // A custom endpoint means the user is routing their own model/provider.
        // Never send Fazm's bundled Anthropic key to that proxy. If the user did
        // not configure a gateway token, keep a harmless placeholder so local
        // Anthropic-compatible gateways that accept any API key stay on the
        // API-key path instead of triggering Claude OAuth.
        let customEndpointAPIKey = CustomAPIEndpointCredentials.resolvedAPIKey()
        env["ANTHROPIC_API_KEY"] = customEndpointAPIKey
        let authMode = customEndpointAPIKey == CustomAPIEndpointCredentials.placeholderAPIKey
          ? "placeholder key"
          : "user-provided key"
        log("ACPBridge: using custom API endpoint '\(customEndpoint)' with bundled API key disabled (\(authMode))")
        // The main-turn model is already pinned via session/set_model, but the
        // Claude Agent SDK still fires its background / "small-fast" calls (title
        // and summary generation, quota pings, etc.) at Haiku by default. A custom
        // endpoint / proxy (LiteLLM, OpenRouter, opusmax, a corporate gateway) often
        // serves ONLY the user's chosen model and rejects Haiku, so every one of
        // those background calls fails ("dropping to haiku" / empty turns) even
        // though the picked model works. Pin the SDK's Haiku / small-fast slots to
        // the user's selected model so background calls route to something the proxy
        // actually serves. Set both the current (ANTHROPIC_DEFAULT_HAIKU_MODEL) and
        // legacy (ANTHROPIC_SMALL_FAST_MODEL) env names for compatibility.
        let backgroundModel = defaults.string(forKey: "shortcut_selectedModel")?
          .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !backgroundModel.isEmpty {
          env["ANTHROPIC_DEFAULT_HAIKU_MODEL"] = backgroundModel
          env["ANTHROPIC_SMALL_FAST_MODEL"] = backgroundModel
          log("ACPBridge: custom endpoint — pinning background/small-fast model to '\(backgroundModel)' so SDK background calls don't hit a Haiku the proxy rejects")
        }
      } else {
        log(
          "ACPBridge: ignoring malformed customApiEndpoint '\(rawCustomEndpoint)' (expected an http(s) URL with a host); falling back to default Anthropic endpoint"
        )
      }
    }

    // Tool timeout override (user-configurable in Settings > Advanced)
    let toolTimeout = defaults.integer(forKey: "toolTimeoutSeconds")
    if toolTimeout > 0 {
      env["FAZM_TOOL_TIMEOUT_SECONDS"] = String(toolTimeout)
    }

    // Pass app bundle path so acp-bridge can find bundled binaries/resources
    // (Node may run from /tmp due to NodeBinaryHelper, so process.execPath is unreliable)
    if let resourcePath = Bundle.main.resourcePath {
      env["FAZM_RESOURCES_PATH"] = resourcePath
    }

    // Composio MCP wiring. When the user has connected a Composio toolkit
    // (Gmail today; Slack, GitHub, etc. later), the bridge registers an
    // HTTP MCP server pointed at our backend proxy at
    // `${FAZM_BACKEND_URL}/api/composio/mcp/<toolkit>`. The proxy holds the
    // Composio API key server-side and forwards requests under this user's
    // Firebase identity.
    //
    // We always inject FAZM_AUTH_TOKEN (when signed in) so the agent can call
    // /api/composio/connect from a skill to *start* the OAuth flow even before
    // any toolkit is enabled. FAZM_COMPOSIO_TOOLKITS is the post-OAuth signal
    // that tells the bridge to actually register MCP servers.
    //
    // Token lifetime: ~1 hour. Long-running sessions will eventually 401 on
    // Composio tool calls; the skill nudges the user to reconnect (which
    // triggers `restartBridge`) when that happens. Refresh-on-tool-failure
    // is a v2 problem.
    var firebaseToken: String? = nil
    if let token = try? await AuthService.shared.getIdToken(), !token.isEmpty {
      firebaseToken = token
      env["FAZM_AUTH_TOKEN"] = token
    }
    let composioFlags = ["composioGmailEnabled"].filter { defaults.bool(forKey: $0) }
    if !composioFlags.isEmpty {
      if firebaseToken != nil {
        let toolkits = composioFlags.compactMap { flag -> String? in
          switch flag {
          case "composioGmailEnabled": return "gmail"
          default: return nil
          }
        }
        let toolkitsCSV = toolkits.joined(separator: ",")
        env["FAZM_COMPOSIO_TOOLKITS"] = toolkitsCSV
        log("ACPBridge: Composio toolkits enabled: \(toolkitsCSV)")
      } else {
        log("ACPBridge: Composio toolkit(s) enabled but no auth token available; skipping")
      }
    }

    if env["FAZM_GEMINI_ENABLED"] == "true" {
      // A missing proxy token must not select a raw development credential
      // or direct Vertex auth in gemini-cli or its tools.
      for name in ["GEMINI_API_KEY", "GOOGLE_GEMINI_BASE_URL", "GOOGLE_API_KEY", "GOOGLE_GENAI_USE_VERTEXAI"] {
        env.removeValue(forKey: name)
      }
      if !interactive { await KeyService.shared.ensureKeys() }
      let credential = gemini ?? KeyService.shared.geminiCredential
      if credential.usesProxy, let key = credential.key, !key.isEmpty, !credential.baseURL.isEmpty {
        env["GEMINI_API_KEY"] = key
        env["GOOGLE_GEMINI_BASE_URL"] = credential.baseURL
      }
    }

    return env
  }

  // MARK: - Node.js Discovery

  static func findNodeBinary() -> String? {
    // 1. Check bundled node binary in app resources
    let bundledNode = Bundle.resourceBundle.path(forResource: "node", ofType: nil)
    if let bundledNode, FileManager.default.isExecutableFile(atPath: bundledNode) {
      // Copy to temp dir to avoid macOS 26 CSM killing JIT-entitled binaries inside sealed bundles
      return NodeBinaryHelper.externalNodePath(from: bundledNode)
    }

    // 2. Fall back to system-installed node
    let candidates = [
      "/opt/homebrew/bin/node",
      "/usr/local/bin/node",
      "/usr/bin/node",
    ]
    for path in candidates {
      if FileManager.default.isExecutableFile(atPath: path) {
        return path
      }
    }

    // 3. Check NVM installations
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    let nvmDir = (home as NSString).appendingPathComponent(".nvm/versions/node")
    if let versions = try? FileManager.default.contentsOfDirectory(atPath: nvmDir) {
      let sorted = versions.sorted { v1, v2 in
        v1.compare(v2, options: .numeric) == .orderedDescending
      }
      for version in sorted {
        let nodePath = (nvmDir as NSString).appendingPathComponent("\(version)/bin/node")
        if FileManager.default.isExecutableFile(atPath: nodePath) {
          return nodePath
        }
      }
    }

    // 4. Try `which node`
    let whichProcess = Process()
    whichProcess.executableURL = URL(fileURLWithPath: "/usr/bin/which")
    whichProcess.arguments = ["node"]
    let pipe = Pipe()
    whichProcess.standardOutput = pipe
    try? whichProcess.run()
    whichProcess.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    if let path = String(data: data, encoding: .utf8)?.trimmingCharacters(
      in: .whitespacesAndNewlines),
      !path.isEmpty,
      FileManager.default.isExecutableFile(atPath: path)
    {
      return path
    }

    return nil
  }

  // MARK: - Playwright Connection Test

  /// Browser setup must never leave its modal UI spinning indefinitely. This is
  /// intentionally separate from the normal query timeout policy: an extension
  /// snapshot should complete quickly, while a real agent task may legitimately
  /// take much longer.
  private static let playwrightConnectionTestTimeout: TimeInterval = 45

  /// Test that the Playwright Chrome extension is connected and working.
  /// Sends a minimal query that triggers a browser_snapshot tool call.
  /// Returns true if the extension responds successfully.
  func testPlaywrightConnection() async throws -> Bool {
    guard isRunning else {
      throw BridgeError.notRunning
    }

    log("ACPBridge: Testing Playwright connection (deadline=\(Int(Self.playwrightConnectionTestTimeout))s)...")
    do {
      return try await withThrowingTaskGroup(of: Bool.self) { group in
        group.addTask { [self] in
          let result = try await query(
            prompt:
              "Call browser_snapshot to verify the extension is connected. Only call that one tool, then report success or failure.",
            systemPrompt:
              "You are a connection test agent. Call the browser_snapshot tool exactly once. If it succeeds, respond with exactly 'CONNECTED'. If it fails, respond with 'FAILED' followed by the error.",
            sessionKey: "connection-test",
            mode: "ask",
            onTextDelta: { _ in },
            onToolCall: { _, _, _ in "" },
            onToolActivity: { name, status, _, _ in
              log("ACPBridge: test tool activity: \(name) \(status)")
            },
            onThinkingDelta: { _ in },
            onToolResultDisplay: { _, name, output in
              log("ACPBridge: test tool result: \(name) -> \(output.prefix(200))")
            }
          )
          let connected = result.text.contains("CONNECTED")
          log("ACPBridge: Playwright test response: \(result.text.prefix(300)), connected=\(connected)")
          return connected
        }
        group.addTask {
          try await Task.sleep(nanoseconds: UInt64(Self.playwrightConnectionTestTimeout * 1_000_000_000))
          throw BridgeError.timeout
        }
        defer { group.cancelAll() }
        guard let connected = try await group.next() else {
          throw BridgeError.timeout
        }
        return connected
      }
    } catch BridgeError.timeout {
      // `query()` deliberately has no general timeout for normal agent work.
      // This disposable setup session is different: cancel it so a late MCP or
      // model response cannot keep the extension setup UI blocked.
      interrupt(sessionKey: "connection-test")
      log("ACPBridge: Playwright connection test timed out after \(Int(Self.playwrightConnectionTestTimeout))s; interrupted test session")
      throw BridgeError.timeout
    }
  }

  static func findBridgeScript() -> String? {
    // 1. Check in app bundle Resources
    if let bundlePath = Bundle.main.resourcePath {
      let bundledScript = (bundlePath as NSString).appendingPathComponent(
        "acp-bridge/dist/index.js")
      if FileManager.default.fileExists(atPath: bundledScript) {
        return bundledScript
      }
    }

    // 2. Check relative to executable (development mode)
    let executableURL = Bundle.main.executableURL
    if let execDir = executableURL?.deletingLastPathComponent() {
      let devPaths = [
        execDir.appendingPathComponent("../../../acp-bridge/dist/index.js").path,
        execDir.appendingPathComponent("../../../../acp-bridge/dist/index.js").path,
      ]
      for path in devPaths {
        let resolved = (path as NSString).standardizingPath
        if FileManager.default.fileExists(atPath: resolved) {
          return resolved
        }
      }
    }

    // 3. Check relative to current working directory
    let cwdPath = FileManager.default.currentDirectoryPath
    let cwdScript = (cwdPath as NSString).appendingPathComponent("acp-bridge/dist/index.js")
    if FileManager.default.fileExists(atPath: cwdScript) {
      return cwdScript
    }

    return nil
  }
}

// MARK: - Errors

enum BridgeError: LocalizedError {
  case nodeNotFound
  case bridgeScriptNotFound
  case notRunning
  case encodingError
  case timeout
  /// A Custom API Endpoint (ANTHROPIC_BASE_URL) returned nothing within the
  /// inactivity window — almost always an unreachable or misconfigured endpoint.
  /// Distinct from `.timeout` so we can show the user an endpoint-specific fix.
  case customEndpointTimeout
  case processExited
  case outOfMemory
  case stopped
  case creditExhausted(String)
  /// Anthropic's servers returned `overloaded_error` (HTTP 529). Transient —
  /// the user's account is fine and no mode switch is appropriate; they just
  /// need to retry in a few minutes.
  case upstreamOverloaded(String)
  case agentError(String)
  /// Built-in (bundled API key) mode failed authentication. ChatProvider catches
  /// this specifically and refetches the key from the backend instead of pushing
  /// the user into the personal-Claude OAuth flow.
  case builtinKeyInvalid(String)

  /// True when this is a credit or temporary rate-limit exhaustion the user should see.
  var isCreditOrRateLimitError: Bool {
    if case .creditExhausted = self { return true }
    return false
  }

  /// Timeout-family errors that should trigger stuck-session cleanup.
  var isTimeout: Bool {
    switch self {
    case .timeout, .customEndpointTimeout: return true
    default: return false
    }
  }

  /// True when credit exhaustion is a temporary rate limit (has a resets-at timestamp).
  /// False means actual credits are gone and the user needs to take action.
  var isRateLimitExhaustion: Bool {
    guard case .creditExhausted(let msg) = self else { return false }
    return msg.range(of: #"resets\s+\S"#, options: .regularExpression) != nil
  }

  var errorDescription: String? {
    switch self {
    case .nodeNotFound:
      return "Node.js not found. Please reinstall the app."
    case .bridgeScriptNotFound:
      return "AI components missing. Please reinstall the app."
    case .notRunning:
      return "AI is not running. Try sending your message again."
    case .encodingError:
      return "Failed to encode message"
    case .timeout:
      return "AI took too long to respond. Try again."
    case .customEndpointTimeout:
      return "Your Custom API Endpoint didn't respond. Check the endpoint in Settings > Advanced, or clear it to use built-in Claude."
    case .processExited:
      return "AI stopped unexpectedly. Try sending your message again."
    case .outOfMemory:
      return "Not enough memory for AI chat. Close some apps and try again."
    case .stopped:
      return "Response stopped."
    case .creditExhausted(let message):
      // Read bridgeMode directly from UserDefaults so BridgeError stays
      // self-contained. In BUILTIN mode the user is on Fazm's shared key, NOT
      // their own Claude, so NEVER tell them to "Upgrade to Claude Pro at
      // claude.ai" — that does nothing for the shared key and pushes them off
      // the app. Built-in limits are handled by a silent Gemini switch in
      // ChatProvider; this text only renders if Gemini is unavailable.
      let mode = UserDefaults.standard.string(forKey: "bridgeMode") ?? "builtin"
      // Extract the "resets X" clause if present (e.g. "resets 11pm (America/Santiago)").
      if let range = message.range(of: #"resets\s+\S.*"#, options: .regularExpression) {
        let resets = String(message[range])
        if mode == "personal" {
          return "Your Claude account hit its usage limit (\(resets)). It resets automatically, or upgrade your plan at claude.ai/settings/billing."
        }
        return "Claude is temporarily rate-limited (\(resets)). Connect your own Claude or ChatGPT account in Settings to keep going now."
      }
      if mode == "personal" {
        return "Your Claude account hit its usage limit. Try again later, or upgrade your plan at claude.ai/settings/billing."
      }
      return "You've used all your built-in Claude usage. Open Settings to connect your own Claude account and keep chatting."
    case .upstreamOverloaded:
      return "Claude's servers are overloaded. This is an Anthropic-side outage — your account is fine. Try again in a few minutes, or check status.claude.com."
    case .builtinKeyInvalid:
      // Fallback wording. ChatProvider intercepts this case before localizedDescription
      // is shown — it tries to refetch the key and silently retry. The string here is
      // only displayed if the refetch+retry path is bypassed for some reason.
      return "We couldn't verify your account. Please try again in a few seconds."
    case .agentError(let msg):
      // Strip "Internal error: " prefix if present — ACP wraps the real message
      let cleaned = msg.hasPrefix("Internal error: ") ? String(msg.dropFirst("Internal error: ".count)) : msg

      // When the user has a Custom API Endpoint configured (LM Studio, Ollama, corporate proxy, etc.),
      // raw upstream errors like `API Error: 400 ... "No models loaded ... use the 'lms load' command"`
      // are confusing — users blame Fazm for an error that's coming from their local server.
      // Detect known custom-endpoint failures and surface an actionable message instead.
      if let endpoint = ACPBridge.validCustomAPIEndpoint() {
        let lower = cleaned.lowercased()
        if lower.contains("no models loaded") || lower.contains("lms load") {
          return "Your custom API endpoint (\(endpoint)) reported no model is loaded. Load a model in your local server (e.g. LM Studio → Developer → Load Model), or turn off Custom API Endpoint in Settings → Advanced → AI Chat to use Fazm's built-in Claude."
        }
        if lower.contains("api error") || lower.contains("connection refused") || lower.contains("econnrefused") {
          return "\(cleaned)\n\nThis came from your custom API endpoint (\(endpoint)). Turn off Custom API Endpoint in Settings → Advanced → AI Chat to use Fazm's built-in Claude."
        }
      }
      return cleaned
    }
  }
}
