import Foundation

/// One request a gadget sends to Muse, followed through Muse's chat
/// event stream (`muse_turn.py`). Create a `MuseTurn` before sending
/// the request, feed it every event from `LinkSession.subscribeChat`,
/// and acknowledge it with the send response. Events that arrive
/// before the acknowledgement are held and returned by `acknowledge`.
/// Events from other chats, other requests, and earlier turns (see
/// `ReplayScope`) are dropped.
enum TurnEvent: Equatable {
    case agentStatus(activityCode: String?, activityText: String?)
    case reply(Reply)
    case taskFinished
}

/// One assistant message answering the request, as it stands after the
/// latest event. `text` is the best current text; `streamed` is the
/// deltas alone. `bound` is true once the message is proven to answer
/// this request. Control characters are removed, except tab/newline.
struct Reply: Equatable, Sendable {
    var messageID: String
    var text: String = ""
    var streamed: String = ""
    var done: Bool = false
    var bound: Bool = false
}

enum MuseTurnConstants {
    /// Silence after which a turn without a terminal task status
    /// counts as answered.
    static let replyQuietSeconds: TimeInterval = 3.0
    /// Silence after which an unanswered follow-up stops holding the
    /// turn open.
    static let detailReplyQuietSeconds: TimeInterval = 30.0
    /// Wait after a terminal task with blank replies, for reordered
    /// text to arrive.
    static let emptyReplyGraceSeconds: TimeInterval = 1.0

    static let activityCodes: Set<String> = [
        "working", "responding", "idle", "online", "thinking", "researching",
        "planning", "listening", "speaking", "processing", "generating", "executing",
    ]
    static let terminalTaskStatuses: Set<String> = [
        "completed", "failed", "errored", "cancelled", "canceled",
    ]
    static let statusEvents: Set<String> = ["agent.status", "task.status"]
    static let messageEvents: Set<String> = [
        "delta.message_start", "delta.text_append", "delta.message_done", "message.assistant",
    ]
    static let maxIDBytes = 512
    static let maxPendingEvents = 64
    static let maxTextBytes = 64 * 1024
    static let maxMessages = 32
    static let maxObservedIDs = 256
    static let maxIgnoredMessages = 256
    static let canonicalRowPrefix = "assistant-msg-"
}

func stripControlCharacters(_ text: String) -> String {
    // C0 and C1 controls except tab and newline.
    String(text.unicodeScalars.filter { scalar in
        let value = scalar.value
        if value == 0x09 || value == 0x0A { return true }
        return !(value <= 0x08 || (0x0B...0x1F).contains(value)
            || (0x7F...0x9F).contains(value))
    }.map(Character.init))
}

/// The id a message is known by, whichever form names it: without the
/// canonical rows' `assistant-msg-` prefix. `nil` if it isn't one
/// (the prefix alone names no message).
func bareMessageID(_ messageID: String?) -> String? {
    guard let messageID, !messageID.isEmpty else { return nil }
    if messageID.hasPrefix(MuseTurnConstants.canonicalRowPrefix) {
        let rest = String(messageID.dropFirst(MuseTurnConstants.canonicalRowPrefix.count))
        return rest.isEmpty ? nil : rest
    }
    return messageID
}

/// A row's reply text: its non-empty text blocks, never commentary.
func replyTexts(_ content: JSONValue?) -> [String] {
    guard let items = content?.arrayValue else { return [] }
    return items.compactMap { item in
        guard item.string("type") == "text",
              let text = item.string("text"), !text.isEmpty
        else { return nil }
        if let recipient = item.string("recipient"),
           recipient.trimmingCharacters(in: .whitespaces).lowercased() == "commentary" {
            return nil
        }
        return text
    }
}

func assistantRows(_ value: JSONValue?) -> [JSONValue] {
    guard let messages = value?["messages"].arrayValue else { return [] }
    return messages.filter { $0.string("role") == "assistant" }
}

/// The transcript's text for `messageID`: a transcript string as it is,
/// else its own row's reply text ("" for a row with none); `nil` when
/// there's no row of the message it can read.
func ownTranscriptText(_ value: JSONValue?, messageID: String) -> String? {
    if let text = value?.stringValue { return text }
    guard let wanted = bareMessageID(messageID) else { return nil }
    let own = assistantRows(value).filter { bareMessageID($0.string("id")) == wanted }
    guard let last = own.last, last["content"].arrayValue != nil else { return nil }
    return replyTexts(last["content"]).joined(separator: "\n")
}

/// A finished message's public text, or `nil` when the event doesn't
/// say. An empty `display_text` or transcript is Muse emptying the
/// message's public view on purpose: "", never other text in its
/// place. Without `display_text`, the transcript; `content` only when
/// the transcript has no row for the message.
func finalReplyText(payload: JSONValue, messageID: String) -> String? {
    if let display = payload.string("display_text") {
        return display
    }
    if let text = ownTranscriptText(payload["transcript"], messageID: messageID) {
        return text
    }
    if let content = payload.string("content"), !content.isEmpty {
        return content
    }
    return nil
}

func updateReply(_ reply: Reply, name: String, payload: JSONValue) throws -> Reply {
    var text = reply.text
    var streamed = reply.streamed
    var done = reply.done
    if name == "delta.text_append", !done, let deltaText = payload.string("text"),
       !deltaText.isEmpty {
        let delta = stripControlCharacters(deltaText)
        text += delta
        streamed += delta
    }
    // Once a reply is done, only its row (message.assistant) changes
    // it. A row not ready yet can show a draft, never empty one or
    // change one that's done.
    if name == "message.assistant" || (name == "delta.message_done" && !done) {
        let ready = name == "delta.message_done" || payload.bool("display_text_ready") != false
        if let completedText = finalReplyText(payload: payload, messageID: reply.messageID),
           ready || (!completedText.isEmpty && !done) {
            text = stripControlCharacters(completedText)
        }
        if ready { done = true }
    }
    let updated = Reply(
        messageID: reply.messageID, text: text, streamed: streamed,
        done: done, bound: reply.bound)
    if text.utf8.count > MuseTurnConstants.maxTextBytes
        || streamed.utf8.count > MuseTurnConstants.maxTextBytes {
        throw TransportError.invalidResponse("Muse returned more than 64 KiB of reply text")
    }
    return updated
}

/// Chat IDs retired by earlier turns on one connection, bounded.
/// Share one scope across the turns of a gadget that owns its chat.
final class ReplayScope: @unchecked Sendable {
    struct Identifier: Hashable {
        var kind: String // "message" or "task"
        var value: String
    }

    private let limit: Int
    private let lock = NSLock()
    private(set) var ids: Set<Identifier> = []
    private var order: [Identifier] = []

    init(limit: Int = 2048) {
        self.limit = limit
    }

    static func eventIDs(_ event: JSONValue, includeParents: Bool = true) throws -> Set<Identifier> {
        guard let payload = event["payload"].objectValue else { return [] }
        var result: Set<Identifier> = []
        var keys = ["message_id", "id", "task_id"]
        if includeParents { keys += ["reply_to_message_id", "parent_message_id"] }
        var values: [(String, String?)] = keys.map { ($0, payload[$0]?.stringValue) }
        values.append(("message_id", event.string("message_id")))
        for (key, value) in values {
            guard let value, !value.isEmpty else { continue }
            if value.utf8.count > MuseTurnConstants.maxIDBytes {
                throw TransportError.invalidResponse("Muse returned an oversized chat identifier")
            }
            result.insert(Identifier(
                kind: key == "task_id" ? "task" : "message",
                value: bareMessageID(value) ?? value))
        }
        return result
    }

    func retire(_ identifiers: some Collection<Identifier>) {
        lock.lock()
        defer { lock.unlock() }
        for identifier in identifiers where !ids.contains(identifier) {
            ids.insert(identifier)
            order.append(identifier)
        }
        while order.count > limit {
            ids.remove(order.removeFirst())
        }
    }

    func containsAny(_ identifiers: Set<Identifier>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !ids.isDisjoint(with: identifiers)
    }

    /// Retire the user message of a request no turn will follow.
    func retireRequest(_ response: JSONValue) throws {
        retire(try acknowledgedMessageIDs(response).map {
            Identifier(kind: "message", value: $0)
        })
    }

    /// Retire the IDs of an event seen on `sessionID` while no turn
    /// was open.
    func observeIdle(_ event: JSONValue, sessionID: String?) throws {
        guard event.string("type") == "event",
              event["payload"].objectValue != nil,
              let sessionID,
              (event["payload"].string("session_id") ?? event.string("session_id")) == sessionID,
              let name = event.string("event"),
              MuseTurnConstants.statusEvents.contains(name)
                || MuseTurnConstants.messageEvents.contains(name)
        else { return }
        retire(try Self.eventIDs(event))
    }
}

func acknowledgedMessageIDs(_ response: JSONValue) throws -> Set<String> {
    let result = response["result"].objectValue != nil ? response["result"] : response
    guard result.objectValue != nil else {
        throw TransportError.invalidResponse("Muse returned an invalid chat acknowledgement")
    }
    var userIDs: Set<String> = []
    for key in ["message_id", "reply_to_message_id"] {
        if let value = result.string(key), !value.isEmpty {
            userIDs.insert(value)
        }
    }
    guard !userIDs.isEmpty else {
        throw TransportError.invalidResponse("Muse chat acknowledgement omitted the user message ID")
    }
    return userIDs
}

/// Follows one request. `sessionID` is the chat the request goes to;
/// `nil` learns it from the acknowledgement. `ownsChat` means the
/// gadget owns that chat, so every event on it belongs to the current
/// turn and the acknowledgement must confirm the chat as a thread.
final class MuseTurn: @unchecked Sendable {
    private(set) var sessionID: String?
    let ownsChat: Bool
    private(set) var acknowledged = false
    private(set) var busy = false
    private(set) var taskFinished = false
    private(set) var activityCode: String?
    private(set) var lastActivity: TimeInterval

    private let replayScope: ReplayScope?
    private let ignoreParentlessUntil: TimeInterval
    private let clock: () -> TimeInterval
    private let lock = NSRecursiveLock()

    private var userIDs: Set<String> = []
    private var repliesByKey: [String: Reply] = [:]
    private var replyOrder: [String] = []
    private var pending: [JSONValue] = []
    private var pendingTextBytes = 0
    private var observedIDs: Set<ReplayScope.Identifier> = []
    private var runningTaskIDs: Set<String> = []
    private var unansweredFollowUpIDs: Set<String> = []
    private var followUpTaskIDs: Set<String> = []
    private var ignoredMessages: [String] = [] // insertion-ordered set
    private var replyKeys: [String: String] = [:] // bare id -> key in repliesByKey

    init(sessionID: String? = nil, ownsChat: Bool = false,
         replayScope: ReplayScope? = nil, ignoreParentlessUntil: TimeInterval = 0,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }) {
        self.sessionID = sessionID
        self.ownsChat = ownsChat
        self.replayScope = replayScope
        self.ignoreParentlessUntil = ignoreParentlessUntil
        self.clock = clock
        self.lastActivity = clock()
    }

    /// Every assistant message bound to the request, in arrival order.
    var replies: [Reply] {
        lock.lock()
        defer { lock.unlock() }
        return replyOrder.compactMap { repliesByKey[$0] }
    }

    /// Bind the turn to the user message in Muse's acknowledgement;
    /// returns the held events. With `followUp`, the acknowledged
    /// message joins the earlier ones.
    @discardableResult
    func acknowledge(_ response: JSONValue, followUp: Bool = false) throws -> [TurnEvent] {
        lock.lock()
        defer { lock.unlock() }
        let newUserIDs = try acknowledgedMessageIDs(response)
        if ownsChat, newUserIDs.contains(where: { $0.utf8.count > MuseTurnConstants.maxIDBytes }) {
            throw TransportError.invalidResponse("Muse returned an oversized chat identifier")
        }
        let result = response["result"].objectValue != nil ? response["result"] : response
        if followUp {
            userIDs.formUnion(newUserIDs)
            unansweredFollowUpIDs.formUnion(newUserIDs)
            taskFinished = false
            lastActivity = clock()
        } else {
            userIDs = newUserIDs
        }
        let acknowledgedSession = result.string("session_id")
        if ownsChat {
            guard let sessionID, acknowledgedSession == sessionID,
                  result.bool("is_thread") == true
            else {
                throw TransportError.invalidResponse(
                    "Muse did not acknowledge the gadget's dedicated side chat")
            }
        }
        if sessionID == nil, let acknowledgedSession {
            sessionID = acknowledgedSession
        }
        acknowledged = true
        let held = pending
        pending = []
        pendingTextBytes = 0
        var events: [TurnEvent] = []
        for event in held {
            events.append(contentsOf: try feed(event))
        }
        return events
    }

    /// Hold events until `acknowledge` binds one more user message.
    func expectFollowUp() {
        lock.lock()
        defer { lock.unlock() }
        acknowledged = false
    }

    /// Read one raw chat event; returns what it means for this request.
    @discardableResult
    func feed(_ event: JSONValue) throws -> [TurnEvent] {
        lock.lock()
        defer { lock.unlock() }
        guard event.string("type") == "event",
              let payload = event["payload"].objectValue
        else { return [] }
        let payloadValue = JSONValue.object(payload)
        let eventSession = payloadValue.string("session_id") ?? event.string("session_id")
        if ownsChat {
            guard let sessionID, eventSession == sessionID else { return [] }
            let identifiers = try ReplayScope.eventIDs(event)
            if let replayScope {
                let ownIDs = try ReplayScope.eventIDs(event, includeParents: false)
                if replayScope.containsAny(ownIDs) { return [] }
                let parents = identifiers.subtracting(ownIDs)
                let authorizedParents = Set(userIDs.map {
                    ReplayScope.Identifier(kind: "message", value: $0)
                })
                if acknowledged,
                   replayScope.containsAny(parents.subtracting(authorizedParents)) {
                    return []
                }
            }
            observedIDs.formUnion(identifiers)
            if observedIDs.count > MuseTurnConstants.maxObservedIDs {
                throw TransportError.invalidResponse(
                    "Muse returned too many activity identifiers for one turn")
            }
        }
        if let eventSession, let sessionID, eventSession != sessionID {
            return []
        }
        if !acknowledged {
            guard pending.count < MuseTurnConstants.maxPendingEvents else {
                throw TransportError.invalidResponse(
                    "too many chat events before Muse acknowledged the turn")
            }
            for key in ["text", "display_text", "content", "transcript"] {
                if let text = payloadValue.string(key) {
                    pendingTextBytes += text.utf8.count
                }
            }
            guard pendingTextBytes <= MuseTurnConstants.maxTextBytes else {
                throw TransportError.invalidResponse(
                    "Muse returned more than 64 KiB of pending reply text")
            }
            pending.append(event)
            return []
        }
        let scoped = ownsChat && sessionID != nil && eventSession == sessionID
        guard let name = event.string("event") else { return [] }
        if MuseTurnConstants.statusEvents.contains(name) {
            return handleStatus(name: name, payload: payloadValue, scoped: scoped)
        }
        if MuseTurnConstants.messageEvents.contains(name) {
            return try handleMessage(name: name, event: event, payload: payloadValue, scoped: scoped)
        }
        return []
    }

    /// Stop waiting for one reply: it counts as done.
    func abandonReply(messageID: String) {
        lock.lock()
        defer { lock.unlock() }
        let key = replyKey(messageID) ?? messageID
        if var reply = repliesByKey[key] {
            reply.done = true
            repliesByKey[key] = reply
        }
    }

    /// Muse is done answering: every reply is done and Muse is idle,
    /// finished or quiet. Never true while an acknowledgement is
    /// outstanding.
    func complete(now: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return acknowledged && !busy
            && (unansweredFollowUpIDs.isEmpty
                || now - lastActivity >= MuseTurnConstants.detailReplyQuietSeconds)
            && repliesByKey.values.allSatisfy { $0.done }
            && (taskFinished || now - lastActivity >= MuseTurnConstants.replyQuietSeconds)
    }

    /// Muse finished the task, every reply is done, and no late text
    /// arrived within the grace period.
    func settled(now: TimeInterval) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return acknowledged && taskFinished && !busy && unansweredFollowUpIDs.isEmpty
            && repliesByKey.values.allSatisfy { $0.done }
            && now - lastActivity >= (repliesByKey.isEmpty
                ? MuseTurnConstants.replyQuietSeconds
                : MuseTurnConstants.emptyReplyGraceSeconds)
    }

    /// Retire every ID this turn saw into its replay scope.
    func retire() {
        lock.lock()
        defer { lock.unlock() }
        guard ownsChat, let replayScope else { return }
        replayScope.retire(observedIDs)
        replayScope.retire(userIDs.map { ReplayScope.Identifier(kind: "message", value: $0) })
        for event in pending {
            if let ids = try? ReplayScope.eventIDs(event) {
                replayScope.retire(ids)
            }
        }
    }

    // MARK: Internals (lock held)

    private func replyKey(_ messageID: String?) -> String? {
        guard let bare = bareMessageID(messageID) else { return nil }
        return replyKeys[bare]
    }

    private func handleStatus(name: String, payload: JSONValue, scoped: Bool) -> [TurnEvent] {
        let activity = payload.string("activity_code")
        let status = payload.string("status")
        let parent = payload.firstString(["reply_to_message_id", "parent_message_id"])
        let messageID = payload.string("message_id")
        let reply = replyKey(messageID).flatMap { repliesByKey[$0] }
        let parentReply = replyKey(parent).flatMap { repliesByKey[$0] }
        let parentLinked = (parent.map { userIDs.contains($0) } ?? false)
            || (parentReply?.bound ?? false)
        if !scoped, let parent, !parent.isEmpty, !parentLinked {
            return []
        }
        let explicitlyLinked = parentLinked || (reply?.bound ?? false)
        let terminal = status.map { MuseTurnConstants.terminalTaskStatuses.contains($0) } ?? false
        let wasFinished = taskFinished
        let taskID = payload.string("task_id")
        if ownsChat, name == "task.status" {
            if terminal, !(taskID.map { runningTaskIDs.contains($0) } ?? false),
               !explicitlyLinked {
                return []
            }
            if status == "running", let taskID {
                if !unansweredFollowUpIDs.isEmpty, !runningTaskIDs.contains(taskID) {
                    followUpTaskIDs.insert(taskID)
                }
                runningTaskIDs.insert(taskID)
            }
            if terminal, let taskID {
                runningTaskIDs.remove(taskID)
            }
        }
        if terminal {
            if let parent, unansweredFollowUpIDs.contains(parent) {
                unansweredFollowUpIDs.remove(parent)
            }
            if let taskID, followUpTaskIDs.contains(taskID) {
                unansweredFollowUpIDs.removeAll()
            }
        }
        if name == "task.status", status != nil {
            taskFinished = terminal && !(ownsChat && !runningTaskIDs.isEmpty)
        }
        if let activity {
            busy = !["", "online", "idle"].contains(activity)
                && !MuseTurnConstants.terminalTaskStatuses.contains(activity)
            if name == "agent.status" {
                activityCode = MuseTurnConstants.activityCodes.contains(activity)
                    ? activity : "other"
            }
        } else if let status {
            busy = !["", "idle"].contains(status) && !terminal
        }
        if ownsChat, !runningTaskIDs.isEmpty {
            taskFinished = false
            busy = true
        } else if name == "task.status", taskFinished {
            busy = false
        }
        lastActivity = clock()
        if name == "agent.status", scoped || explicitlyLinked, !taskFinished {
            return [.agentStatus(
                activityCode: activity,
                activityText: payload.string("activity_text").map(stripControlCharacters))]
        }
        return taskFinished && !wasFinished ? [.taskFinished] : []
    }

    private func handleMessage(
        name: String, event: JSONValue, payload: JSONValue, scoped: Bool
    ) throws -> [TurnEvent] {
        let messageID = payload.firstString(["message_id"])
            ?? event.string("message_id")
            ?? payload.string("id")
        guard let messageID, let identity = bareMessageID(messageID),
              payload.string("role") != "user"
        else { return [] }
        var parent = payload.firstString(["reply_to_message_id", "parent_message_id"])
        let key = replyKeys[identity] ?? messageID
        var reply = repliesByKey[key]
        if bareMessageID(parent) == identity {
            // A piece naming its own message as its parent continues a
            // reply already taken (or any on the gadget's own chat).
            if reply == nil, !scoped { return [] }
            parent = nil
        }
        let parentKey = replyKey(parent)
        if let parent, !userIDs.contains(parent), parentKey == nil {
            if reply == nil { ignore(identity) }
            return []
        }
        if reply == nil {
            if ignoredMessages.contains(identity)
                || (parent == nil && clock() < ignoreParentlessUntil) {
                ignore(identity)
                return []
            }
            guard repliesByKey.count < MuseTurnConstants.maxMessages else {
                throw TransportError.invalidResponse("Muse returned too many messages for one request")
            }
            reply = Reply(messageID: messageID)
            replyOrder.append(key)
        }
        guard var current = reply else { return [] }
        var bound = current.bound || scoped
        if let parent {
            let parentReply = parentKey.flatMap { repliesByKey[$0] }
            bound = scoped || userIDs.contains(parent) || (parentReply?.bound ?? false)
        }
        lastActivity = clock()
        current.bound = bound
        current = try updateReply(current, name: name, payload: payload)
        repliesByKey[key] = current
        replyKeys[identity] = key
        if name == "delta.message_done"
            || (name == "message.assistant" && payload.bool("display_text_ready") != false) {
            if let parent { unansweredFollowUpIDs.remove(parent) }
        }
        return [.reply(current)]
    }

    private func ignore(_ messageID: String) {
        ignoredMessages.removeAll { $0 == messageID }
        ignoredMessages.append(messageID)
        while ignoredMessages.count > MuseTurnConstants.maxIgnoredMessages {
            ignoredMessages.removeFirst()
        }
    }
}
