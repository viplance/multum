import Foundation

public struct EmailThreadNode: Identifiable, Hashable, Sendable {
    public let id: UUID
    public let message: Message
    public let parentMessageID: UUID?
    public let replyDepth: Int

    public init(message: Message, parentMessageID: UUID?, replyDepth: Int) {
        self.id = message.id
        self.message = message
        self.parentMessageID = parentMessageID
        self.replyDepth = replyDepth
    }
}

public struct EmailThread: Identifiable, Hashable, Sendable {
    public let id: String
    public let subject: String
    public let latestMessageAt: Date
    public let nodes: [EmailThreadNode]

    public var latestMessage: Message? {
        nodes.max(by: { $0.message.timestamp < $1.message.timestamp })?.message
    }
}

/// Deterministic email sender grouping & RFC 5322 reply-chain linker.
public enum EmailThreadingEngine {

    /// Normalizes a sender header like `"Elena Vance <Elena@Acme.IO>"` into `"elena@acme.io"`.
    public static func canonicalSenderKey(from rawAddress: String?) -> String {
        guard let rawAddress else { return "unknown@local" }
        let trimmed = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if let open = trimmed.lastIndex(of: "<"),
           let close = trimmed.lastIndex(of: ">"),
           open < close {
            let inner = trimmed[trimmed.index(after: open)..<close]
            return inner.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        }
        return trimmed.lowercased()
    }

    /// Extracts display name from `"Elena Vance <elena@acme.io>"` if present.
    public static func displayName(from rawAddress: String?) -> String {
        guard let rawAddress else { return "Unknown Sender" }
        let trimmed = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        if let open = trimmed.firstIndex(of: "<") {
            let prefix = trimmed[..<open].trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
            if !prefix.isEmpty { return prefix }
        }
        return canonicalSenderKey(from: trimmed)
    }

    /// Strips `Re:`, `Fwd:`, `Fw:`, `Aw:` prefixes repeatedly to obtain a canonical subject.
    public static func normalizedSubject(_ rawSubject: String?) -> String {
        guard var current = rawSubject?.trimmingCharacters(in: .whitespacesAndNewlines), !current.isEmpty else {
            return "(no subject)"
        }
        let prefixes = ["re:", "fwd:", "fw:", "aw:", "sv:"]
        var changed = true
        while changed {
            changed = false
            let lower = current.lowercased()
            for prefix in prefixes where lower.hasPrefix(prefix) {
                current = String(current.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                changed = true
                break
            }
        }
        return current.isEmpty ? "(no subject)" : current
    }

    /// Groups email messages by canonical sender address for left-sidebar sender grouping.
    public static func groupMessagesBySender(_ messages: [Message]) -> [String: [Message]] {
        Dictionary(grouping: messages) { msg in
            canonicalSenderKey(from: msg.senderAddress ?? msg.senderID)
        }
    }

    /// Links messages belonging to a sender's conversation into reply-chain trees.
    public static func buildThreads(from messages: [Message]) -> [EmailThread] {
        guard !messages.isEmpty else { return [] }
        let sorted = messages.sorted { $0.timestamp < $1.timestamp }

        // Map RFC 5322 Message-ID (normalized) -> Message.id
        var byRFCMessageID: [String: UUID] = [:]
        for msg in sorted {
            if let mid = normalizeMessageID(msg.emailMessageID) {
                byRFCMessageID[mid] = msg.id
            }
            byRFCMessageID[msg.remoteID.lowercased()] = msg.id
        }

        // Union-Find to connect messages sharing reply headers or fallback threadID / subject
        var parentUF: [UUID: UUID] = Dictionary(uniqueKeysWithValues: sorted.map { ($0.id, $0.id) })
        func find(_ id: UUID) -> UUID {
            var cur = id
            while let p = parentUF[cur], p != cur {
                parentUF[cur] = parentUF[p]
                cur = p
            }
            return cur
        }
        func union(_ a: UUID, _ b: UUID) {
            let ra = find(a)
            let rb = find(b)
            if ra != rb { parentUF[rb] = ra }
        }

        // Direct parent edge for tree indentation inside each thread
        var directParent: [UUID: UUID] = [:]
        var subjectBucket: [String: UUID] = [:]
        var explicitThreadBucket: [String: UUID] = [:]

        for msg in sorted {
            // 1. Link via In-Reply-To
            if let inReply = normalizeMessageID(msg.inReplyToHeader),
               let parentID = byRFCMessageID[inReply],
               parentID != msg.id {
                directParent[msg.id] = parentID
                union(parentID, msg.id)
            } else if let replyRemote = msg.replyToMessageID?.lowercased(),
                      let parentID = byRFCMessageID[replyRemote],
                      parentID != msg.id {
                directParent[msg.id] = parentID
                union(parentID, msg.id)
            }

            // 2. Link via References header chain
            let refIDs = msg.referencesHeader.compactMap { normalizeMessageID($0) }
            if !refIDs.isEmpty {
                var previousFound: UUID?
                for ref in refIDs {
                    if let refMsgID = byRFCMessageID[ref] {
                        union(refMsgID, msg.id)
                        previousFound = refMsgID
                    }
                }
                if directParent[msg.id] == nil, let lastRef = previousFound, lastRef != msg.id {
                    directParent[msg.id] = lastRef
                }
            }

            // 3. Link via explicit threadID if present
            if let tid = msg.threadID?.trimmingCharacters(in: .whitespacesAndNewlines), !tid.isEmpty {
                if let first = explicitThreadBucket[tid] {
                    union(first, msg.id)
                } else {
                    explicitThreadBucket[tid] = msg.id
                }
            }

            // 4. Fallback subject grouping when no explicit reply header linked it yet
            let subj = normalizedSubject(msg.subject).lowercased()
            if subj != "(no subject)" {
                if let existing = subjectBucket[subj] {
                    union(existing, msg.id)
                    if directParent[msg.id] == nil && existing != msg.id {
                        directParent[msg.id] = existing
                    }
                } else {
                    subjectBucket[subj] = msg.id
                }
            }
        }

        let messageByID = Dictionary(uniqueKeysWithValues: sorted.map { ($0.id, $0) })
        let groups = Dictionary(grouping: sorted) { find($0.id) }

        var threads: [EmailThread] = []
        for (rootID, groupMessages) in groups {
            let groupSet = Set(groupMessages.map(\.id))
            var childrenMap: [UUID: [Message]] = [:]
            var roots: [Message] = []

            for msg in groupMessages.sorted(by: { $0.timestamp < $1.timestamp }) {
                if let pID = directParent[msg.id], groupSet.contains(pID), pID != msg.id {
                    childrenMap[pID, default: []].append(msg)
                } else {
                    roots.append(msg)
                }
            }

            var orderedNodes: [EmailThreadNode] = []
            var visited: Set<UUID> = []

            func dfs(_ msg: Message, parentID: UUID?, depth: Int) {
                guard !visited.contains(msg.id) else { return }
                visited.insert(msg.id)
                orderedNodes.append(EmailThreadNode(message: msg, parentMessageID: parentID, replyDepth: depth))
                let kids = (childrenMap[msg.id] ?? []).sorted { $0.timestamp < $1.timestamp }
                for kid in kids {
                    dfs(kid, parentID: msg.id, depth: depth + 1)
                }
            }

            for root in roots.sorted(by: { $0.timestamp < $1.timestamp }) {
                dfs(root, parentID: nil, depth: 0)
            }

            // Safety catch for any cycle
            for msg in groupMessages where !visited.contains(msg.id) {
                dfs(msg, parentID: nil, depth: 0)
            }

            let displaySubject = groupMessages
                .compactMap { $0.subject }
                .map { normalizedSubject($0) }
                .first { $0 != "(no subject)" } ?? "(no subject)"

            let latestDate = groupMessages.map(\.timestamp).max() ?? Date.distantPast
            let threadKey = messageByID[rootID]?.threadID ?? rootID.uuidString

            threads.append(
                EmailThread(
                    id: threadKey,
                    subject: displaySubject,
                    latestMessageAt: latestDate,
                    nodes: orderedNodes
                )
            )
        }

        return threads.sorted { $0.latestMessageAt > $1.latestMessageAt }
    }

    private static func normalizeMessageID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
            .lowercased()
        return trimmed.isEmpty ? nil : trimmed
    }
}
