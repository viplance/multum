import Foundation
import Testing
@testable import MultumCore
@testable import MultumProviders

private final class GoogleAPIMock: URLProtocol, @unchecked Sendable {
    final class State: @unchecked Sendable {
        let lock = NSLock()
        var bootstrapCount = 0, historyCount = 0, writeCount = 0, rosterCount = 0
        var rejectHistoryOnce = false, historyEmpty = false, successfulSend = false
        var uploadStartCount = 0, uploadFinishCount = 0
        var failUpload = false, externalUploadURL = false, sawUploadAnnotation = false
        var threadCount = 0
        var replyHistory = false
        var requestedReadReplies = false
        var directChatCount = 0
        static func bodyData(_ request: URLRequest) -> Data {
            if let body = request.httpBody { return body }
            guard let stream = request.httpBodyStream else { return Data() }
            stream.open()
            defer { stream.close() }
            var data = Data(), bytes = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let count = stream.read(&bytes, maxLength: bytes.count)
                if count <= 0 { break }
                data.append(contentsOf: bytes.prefix(count))
            }
            return data
        }
        func respond(_ request: URLRequest) -> (Int,Data) {
            lock.lock(); defer { lock.unlock() }
            let path = request.url!.path
            if path.contains("mole/world") {
                bootstrapCount += 1
                return (200,Data("<script>window.WIZ_global_data={\"SMqcke\":\"token-\(bootstrapCount)\",\"api\":\"AIza\(String(repeating:"A",count:35))\"};</script>".utf8))
            }
            if path == "/uploads" {
                uploadStartCount += 1
                #expect(request.httpMethod == "POST")
                #expect(request.value(forHTTPHeaderField: "x-goog-upload-command") == "start")
                let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.queryItems!
                #expect(query.first(where: { $0.name == "group_id" })?.value == "test-group")
                #expect(query.first(where: { $0.name == "topic_id" })?.value?.isEmpty == false)
                return (failUpload ? 500 : 200, Data())
            }
            if path == "/uploads/file" {
                uploadFinishCount += 1
                #expect(request.httpMethod == "PUT")
                #expect(request.value(forHTTPHeaderField: "x-goog-upload-command") == "upload, finalize")
                let metadata = GoogleChatWire.string(1, "attachment-token") + GoogleChatWire.string(3, "image.png") + GoogleChatWire.string(4, "image/png")
                return (200, Data(metadata.base64EncodedString().utf8))
            }
            #expect(request.httpMethod == "POST")
            #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/x-protobuf")
            #expect(request.value(forHTTPHeaderField: "x-framework-xsrf-token") != nil)
            var data = Data()
            if path.hasSuffix("create_dm") {
                directChatCount += 1
                let body = Self.bodyData(request)
                #expect(body.range(of: GoogleChatWire.bytes(1, GoogleChatWire.string(1, "123456"))) != nil)
                data = GoogleChatWire.bytes(1, GoogleChatWire.bytes(1, try! GoogleChatWire.group("gchat:dm/confirmed-dm")))
            } else if path.hasSuffix("get_self_user_status") {
                data = GoogleChatWire.bytes(1,GoogleChatWire.bytes(1,GoogleChatWire.string(1,"self")))
            } else if path.hasSuffix("paginated_world") {
                let message = Self.message()
                let item = GoogleChatWire.bytes(1,try! GoogleChatWire.group("gchat:dm/test-group")) + GoogleChatWire.number(3,2_000_000_000_000_000) + GoogleChatWire.string(5,"Contact") + GoogleChatWire.bytes(13,message)
                data = GoogleChatWire.bytes(4,item)
            } else if path.hasSuffix("list_members") {
                rosterCount += 1
                func membership(_ id: String, state: UInt64) -> Data {
                    GoogleChatWire.bytes(1, GoogleChatWire.bytes(1, GoogleChatWire.bytes(1, GoogleChatWire.string(1, id))))
                        + GoogleChatWire.number(3, state)
                }
                if rosterCount == 1 {
                    data = GoogleChatWire.bytes(1, membership("self", state: 2))
                        + GoogleChatWire.bytes(1, membership("peer1", state: 2)) + GoogleChatWire.string(3, "page2")
                } else {
                    data = GoogleChatWire.bytes(1, membership("peer1", state: 2))
                        + GoogleChatWire.bytes(1, membership("peer2", state: 2))
                        + GoogleChatWire.bytes(1, membership("invite", state: 1))
                }
            } else if path.hasSuffix("list_topics") {
                historyCount += 1
                if rejectHistoryOnce && historyCount == 1 { return (401,Data()) }
                if !historyEmpty {
                    var topic = GoogleChatWire.bytes(1, GoogleChatWire.string(2, "original-topic"))
                        + GoogleChatWire.bytes(7, Self.message())
                    if replyHistory {
                        let body = Self.bodyData(request)
                        requestedReadReplies = body.range(of: GoogleChatWire.number(7, 30)) != nil
                            && body.range(of: GoogleChatWire.number(6, 30)) != nil
                        if requestedReadReplies {
                            let reply = GoogleChatWire.bytes(1, GoogleChatWire.string(2, "reply-id"))
                                + GoogleChatWire.bytes(2, GoogleChatWire.bytes(1, GoogleChatWire.string(1, "self")))
                                + GoogleChatWire.number(3, 2_000_000_000_000_001)
                                + GoogleChatWire.string(10, "A full outgoing reply that must survive subsequent history pages.")
                            topic += GoogleChatWire.bytes(7, reply)
                        }
                    }
                    data = GoogleChatWire.bytes(1, topic)
                }
            } else if path.hasSuffix("list_messages") {
                threadCount += 1
                let middle = GoogleChatWire.bytes(1, GoogleChatWire.string(2, "middle-id"))
                    + GoogleChatWire.bytes(2, GoogleChatWire.bytes(1, GoogleChatWire.string(1, "self")))
                    + GoogleChatWire.number(3, 2_000_000_000_000_000)
                    + GoogleChatWire.string(10, "Intermediate reply omitted from the topic preview")
                data = GoogleChatWire.bytes(1, Self.message()) + GoogleChatWire.bytes(1, middle)
            } else if path.hasSuffix("create_topic") || path.hasSuffix("create_message") {
                writeCount += 1
                sawUploadAnnotation = Self.bodyData(request).range(of: GoogleChatWire.number(1, 13) + GoogleChatWire.number(20, 1)) != nil
                if successfulSend {
                    if path.hasSuffix("create_message") {
                        return (200, Data(GoogleChatWire.bytes(1, Self.message()).base64EncodedString().utf8))
                    }
                    let topic = GoogleChatWire.bytes(1,GoogleChatWire.string(2,"confirmed-topic")) + GoogleChatWire.number(15,2_000_000_000_000_000)
                    return (200,Data(GoogleChatWire.bytes(1,topic).base64EncodedString().utf8))
                }
                return (401,Data())
            }
            return (200,Data(data.base64EncodedString().utf8))
        }
        static func message() -> Data {
            GoogleChatWire.bytes(1,GoogleChatWire.string(2,"message-id")) + GoogleChatWire.bytes(2,GoogleChatWire.bytes(1,GoogleChatWire.string(1,"peer")) + GoogleChatWire.string(2,"Contact")) + GoogleChatWire.number(3,2_000_000_000_000_000) + GoogleChatWire.string(10,"Actual last message")
        }
    }
    nonisolated(unsafe) static var state = State()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let (status,data) = Self.state.respond(request)
        let headers: [String: String]? = request.url?.path == "/uploads" ? ["x-goog-upload-url": Self.state.externalUploadURL ? "https://example.com/steal" : "https://chat.google.com/uploads/file"] : nil
        client?.urlProtocol(self,didReceive:HTTPURLResponse(url:request.url!,statusCode:status,httpVersion:nil,headerFields:headers)!,cacheStoragePolicy:.notAllowed)
        client?.urlProtocol(self,didLoad:data)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@Suite("Google Chat Direct API", .serialized)
struct GoogleChatNativeAPITests {
    let account = Account(providerID:.googleChat,displayName:"Test",accountIdentifier:"")
    let cookies = ["SID":"session"]
    private func client() -> (GoogleChatNativeAPI,URLSession) {
        GoogleAPIMock.state = GoogleAPIMock.State()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GoogleAPIMock.self]
        let session = URLSession(configuration:configuration)
        return (GoogleChatNativeAPI(transport:session),session)
    }

    @Test("A group participant opens a real DM without sending a placeholder message")
    func opensDirectChat() async throws {
        let (api, transport) = client(); defer { transport.invalidateAndCancel() }
        let participant = Message(conversationID: UUID(), accountID: account.id, providerID: .googleChat,
            remoteID: "m", senderID: "123456", senderName: "Peer", body: "Group message")
        let conversation = try await api.openDirectConversation(account: account, participant: participant, cookies: cookies)
        #expect(conversation.remoteID == "gchat:dm/confirmed-dm")
        #expect(conversation.title == "Peer")
        #expect(!conversation.isGroup)
        #expect(GoogleAPIMock.state.directChatCount == 1)
        #expect(GoogleAPIMock.state.writeCount == 0)
    }

    @Test("Group roster counts span all pages, exclude invites, and are cached")
    func paginatedGroupRosterCount() async {
        let (api, transport) = client(); defer { transport.invalidateAndCancel() }
        let count = await api.groupParticipantCount(remoteID: "gchat:space/team", account: account, cookies: cookies)
        #expect(count == 3)
        #expect(GoogleAPIMock.state.rosterCount == 2)
        #expect(await api.groupParticipantCount(remoteID: "gchat:space/team", account: account, cookies: cookies) == 3)
        #expect(GoogleAPIMock.state.rosterCount == 2)
    }

    @Test("Connection is validated using identity, conversation list and actual history")
    func validatesHistory() async throws {
        let (api,transport) = client(); defer { transport.invalidateAndCancel() }
        let validated = try await api.validateSignIn(account:account,cookies:cookies)
        #expect(validated["_google_api_verified"] == "1")
        #expect(validated["_google_api_self_id"] == "self")
        let conversations = try await api.conversations(account:account,cookies:cookies)
        #expect(conversations.first?.lastMessagePreview == "Actual last message")
        let messages = try await api.messages(account:account,conversation:conversations[0],cookies:cookies)
        #expect(messages.first?.body == "Actual last message")
        #expect(messages.first?.remoteID == "gchat-message-id")
        #expect(messages.first?.isOutgoing == false)
    }

    @Test("401 refreshes the XSRF/bootstrap session once and retries history")
    func renewsTokens() async throws {
        let (api,transport) = client(); defer { transport.invalidateAndCancel() }
        GoogleAPIMock.state.rejectHistoryOnce = true
        let verified = try await api.validateSignIn(account:account,cookies:cookies)
        #expect(verified["_google_api_verified"] == "1")
        #expect(GoogleAPIMock.state.bootstrapCount == 2)
        #expect(GoogleAPIMock.state.historyCount == 2)
    }

    @Test("A cookie and a successful HTTP response cannot validate empty history")
    func rejectsUnverifiedHistory() async {
        let (api,transport) = client(); defer { transport.invalidateAndCancel() }
        GoogleAPIMock.state.historyEmpty = true
        do { _ = try await api.validateSignIn(account:account,cookies:cookies); Issue.record("History was not proven readable") } catch {}
    }

    @Test("Sending is never replayed after an authentication failure")
    func noDuplicateSends() async throws {
        let (api,transport) = client(); defer { transport.invalidateAndCancel() }
        let conversation = Conversation(accountID:account.id,providerID:.googleChat,remoteID:"gchat:dm/test-group",title:"Contact")
        do { _ = try await api.send(account:account,conversation:conversation,text:"text",replyTo:nil,cookies:cookies); Issue.record("Expected authentication failure") } catch {}
        #expect(GoogleAPIMock.state.writeCount == 1)
    }

    @Test("A send uses the server-confirmed topic ID and timestamp, without a fake local message")
    func confirmedSend() async throws {
        let (api,transport) = client(); defer { transport.invalidateAndCancel() }
        GoogleAPIMock.state.successfulSend = true
        let conversation = Conversation(accountID:account.id,providerID:.googleChat,remoteID:"gchat:dm/test-group",title:"Contact")
        let sent = try await api.send(account:account,conversation:conversation,text:"Sent text",replyTo:nil,cookies:cookies)
        #expect(sent.remoteID == "gchat-confirmed-topic")
        #expect(sent.threadID == "confirmed-topic")
        #expect(sent.isOutgoing)
        #expect(sent.deliveryStatus == .sent)
        #expect(GoogleAPIMock.state.writeCount == 1)
    }

    @Test("Image uploads complete before creating an annotated message with or without a caption", arguments: ["", "A screenshot"])
    func imageUpload(caption: String) async throws {
        let (api, transport) = client(); defer { transport.invalidateAndCancel() }
        GoogleAPIMock.state.successfulSend = true
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
        try Data([137, 80, 78, 71]).write(to: file); defer { try? FileManager.default.removeItem(at: file) }
        let conversation = Conversation(accountID: account.id, providerID: .googleChat, remoteID: "gchat:dm/test-group", title: "Contact")
        let sent = try await api.sendAttachment(account: account, conversation: conversation, fileURL: file, caption: caption, replyTo: nil, cookies: cookies)
        #expect(sent.remoteID == "gchat-confirmed-topic")
        #expect(GoogleAPIMock.state.uploadStartCount == 1)
        #expect(GoogleAPIMock.state.uploadFinishCount == 1)
        #expect(GoogleAPIMock.state.writeCount == 1)
        #expect(GoogleAPIMock.state.sawUploadAnnotation)
    }

    @Test("Failed uploads and off-domain upload URLs never create a message or send file data")
    func uploadFailure() async throws {
        for external in [false, true] {
            let (api, transport) = client(); defer { transport.invalidateAndCancel() }
            GoogleAPIMock.state.failUpload = !external
            GoogleAPIMock.state.externalUploadURL = external
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".png")
            try Data([137, 80, 78, 71]).write(to: file); defer { try? FileManager.default.removeItem(at: file) }
            let conversation = Conversation(accountID: account.id, providerID: .googleChat, remoteID: "gchat:dm/test-group", title: "Contact")
            do {
                _ = try await api.sendAttachment(account: account, conversation: conversation, fileURL: file, caption: "", replyTo: nil, cookies: cookies)
                Issue.record("Expected upload rejection")
            } catch {}
            #expect(GoogleAPIMock.state.writeCount == 0)
            #expect(GoogleAPIMock.state.uploadFinishCount == 0)
        }
    }

    @Test("Read replies are explicitly requested and partial later pages preserve saved replies")
    func readReplyHistory() async throws {
        let (api, session) = client(); defer { session.invalidateAndCancel() }
        GoogleAPIMock.state.replyHistory = true
        let conversation = Conversation(accountID: account.id, providerID: .googleChat, remoteID: "gchat:dm/test-group", title: "Contact")
        let messages = try await api.messages(account: account, conversation: conversation, cookies: cookies)
        #expect(GoogleAPIMock.state.requestedReadReplies)
        #expect(GoogleAPIMock.state.threadCount == 1)
        let middle = try #require(messages.first { $0.remoteID == "gchat-middle-id" })
        #expect(middle.body == "Intermediate reply omitted from the topic preview")
        #expect(middle.threadID == "original-topic")
        #expect(messages.count == 3)
        #expect(Set(messages.map(\.remoteID)).count == messages.count)
        let reply = try #require(messages.first(where: { $0.remoteID == "gchat-reply-id" }))
        #expect(reply.isOutgoing)
        #expect(reply.threadID == "original-topic")
        let store = try SQLiteStore()
        try await store.upsertAccount(account)
        try await store.upsertConversation(conversation)
        try await store.upsertMessages(messages)
        GoogleAPIMock.state.replyHistory = false
        let partial = try await api.messages(account: account, conversation: conversation, cookies: cookies)
        #expect(GoogleAPIMock.state.threadCount == 1)
        try await store.upsertMessages(partial)
        let removed = try await store.reconcileMessagesInRange(conversationID: conversation.id,
            keepingRemoteIDs: Set(partial.map(\.remoteID)), minTimestamp: .distantPast, maxTimestamp: .distantFuture)
        #expect(removed == 0)
        #expect(try await store.fetchMessages(conversationID: conversation.id).contains(where: { $0.remoteID == reply.remoteID }))
    }

    @Test("A confirmed sent reply keeps its parent topic for subsequent synchronization")
    func sentReplyTopic() async throws {
        let (api, session) = client(); defer { session.invalidateAndCancel() }
        GoogleAPIMock.state.successfulSend = true
        let conversation = Conversation(accountID: account.id, providerID: .googleChat, remoteID: "gchat:dm/test-group", title: "Contact")
        let quoted = Message(conversationID: conversation.id, accountID: account.id, providerID: .googleChat,
                             remoteID: "gchat-root", senderID: "peer", senderName: "Contact", body: "Question", threadID: "original-topic")
        let reply = try await api.send(account: account, conversation: conversation, text: "Reply", replyTo: quoted, cookies: cookies)
        #expect(reply.threadID == "original-topic")
        #expect(GoogleAPIMock.state.writeCount == 1)
    }

    @Test("Authoritative API previews repair future-dated web estimates")
    func repairsPreview() async throws {
        let store = try SQLiteStore(path:":memory:")
        try await store.upsertAccount(account)
        let old = Conversation(accountID:account.id,providerID:.googleChat,remoteID:"gchat:dm/test-group",title:"Contact",lastMessageAt:Date(timeIntervalSince1970:3000),lastMessagePreview:"1")
        try await store.upsertConversation(old)
        let corrected = Conversation(accountID:account.id,providerID:.googleChat,remoteID:old.remoteID,title:old.title,lastMessageAt:Date(timeIntervalSince1970:2000),lastMessagePreview:"Actual message")
        try await store.upsertConversation(corrected,authoritativePreview:true)
        let saved = try await store.fetchConversations(accountID:account.id)
        #expect(saved.first?.lastMessagePreview == "Actual message")
        #expect(saved.first?.lastMessageAt == corrected.lastMessageAt)
    }

    @Test("Marks outgoing messages read from peer receipt even when enabled flag is omitted or uses direct userID")
    func decodesReadReceipts() throws {
        let conversation = Conversation(accountID: account.id, providerID: .googleChat, remoteID: "gchat:dm/test-group", title: "Contact")
        let msg = GoogleChatWire.bytes(1, GoogleChatWire.string(2, "out-1"))
            + GoogleChatWire.bytes(2, GoogleChatWire.bytes(1, GoogleChatWire.string(1, "self-id")) + GoogleChatWire.string(2, "Me"))
            + GoogleChatWire.number(3, 2_000_000_000_000_000)
            + GoogleChatWire.string(10, "Hello")
        let topic = GoogleChatWire.bytes(1, GoogleChatWire.string(2, "topic-1")) + GoogleChatWire.bytes(7, msg)

        let peerReceiptDirect = GoogleChatWire.bytes(1, GoogleChatWire.string(1, "peer-id"))
            + GoogleChatWire.number(2, 2_000_000_000_000_500)
        let omittedEnabledSet = GoogleChatWire.bytes(2, peerReceiptDirect)
        let payloadOmitted = GoogleChatWire.bytes(1, topic) + GoogleChatWire.bytes(6, omittedEnabledSet)
        let decodedOmitted = try GoogleChatProtoResponse.decode(payloadOmitted, endpoint: "list_topics")
        let parsedOmitted = GoogleChatNativeAPI.parseMessages(decodedOmitted, account: account, conversation: conversation, selfID: "self-id")
        #expect(parsedOmitted.first?.deliveryStatus == .read)

        let disabledSet = GoogleChatWire.number(1, 0) + GoogleChatWire.bytes(2, peerReceiptDirect)
        let payloadDisabled = GoogleChatWire.bytes(1, topic) + GoogleChatWire.bytes(6, disabledSet)
        let decodedDisabled = try GoogleChatProtoResponse.decode(payloadDisabled, endpoint: "list_topics")
        let parsedDisabled = GoogleChatNativeAPI.parseMessages(decodedDisabled, account: account, conversation: conversation, selfID: "self-id")
        #expect(parsedDisabled.first?.deliveryStatus == .sent)
    }

    @Test("Decodes user presence states from get_user_presence")
    func decodesUserPresence() throws {
        let active = GoogleChatWire.bytes(1, GoogleChatWire.string(1, "u1")) + GoogleChatWire.number(2, 1) + GoogleChatWire.number(3, 1)
        let away = GoogleChatWire.bytes(1, GoogleChatWire.string(1, "u2")) + GoogleChatWire.number(2, 2) + GoogleChatWire.number(3, 1)
        let busy = GoogleChatWire.bytes(1, GoogleChatWire.string(1, "u3")) + GoogleChatWire.number(2, 1) + GoogleChatWire.number(3, 2)
        let offline = GoogleChatWire.bytes(1, GoogleChatWire.string(1, "u4")) + GoogleChatWire.number(2, 3) + GoogleChatWire.number(3, 1)
        let payload = GoogleChatWire.bytes(1, active)
            + GoogleChatWire.bytes(1, away)
            + GoogleChatWire.bytes(1, busy)
            + GoogleChatWire.bytes(1, offline)
        let decoded = try GoogleChatProtoResponse.decode(payload, endpoint: "get_user_presence")
        let presences = GoogleChatNativeAPI.parseUserPresences(decoded)
        #expect(presences["u1"] == .online)
        #expect(presences["u2"] == .away)
        #expect(presences["u3"] == .busy)
        #expect(presences["u4"] == .offline)
    }

    @Test("Decodes Google Chat url_metadata and drive_metadata annotations into clickable links")
    func decodesDocumentAndUrlAnnotationsInMessages() throws {
        let account = Account(providerID: .googleChat, displayName: "GC", accountIdentifier: "me@example.com")
        let conversation = Conversation(accountID: account.id, providerID: .googleChat, remoteID: "gchat:space/AAAA", title: "Team")

        let text = "CV_Itexus_Dmitry_K.docx На позицию БЭКА\nCV_Itexus_Uladzislau_K.docx На позицию ФУЛЛСТЕКА"
        let ann1 = GoogleChatWire.number(2, 0)
            + GoogleChatWire.number(3, 23)
            + GoogleChatWire.bytes(7, GoogleChatWire.string(1, "CV_Itexus_Dmitry_K.docx") + GoogleChatWire.bytes(7, GoogleChatWire.string(1, "https://docs.google.com/document/d/doc-1")))
        let ann2Start = UInt64(("CV_Itexus_Dmitry_K.docx На позицию БЭКА\n" as NSString).length)
        let ann2 = GoogleChatWire.number(2, ann2Start)
            + GoogleChatWire.number(3, 27)
            + GoogleChatWire.bytes(4, GoogleChatWire.string(1, "drive-file-2") + GoogleChatWire.string(2, "CV_Itexus_Uladzislau_K.docx"))

        let msgID = GoogleChatWire.bytes(1, GoogleChatWire.bytes(4, GoogleChatWire.string(2, "t1")))
            + GoogleChatWire.string(2, "m-links")
        let sender = GoogleChatWire.bytes(1, GoogleChatWire.string(1, "peer-1")) + GoogleChatWire.string(2, "Daniil")
        let msg = GoogleChatWire.bytes(1, msgID)
            + GoogleChatWire.bytes(2, sender)
            + GoogleChatWire.number(3, 1_700_000_000_000_000)
            + GoogleChatWire.string(10, text)
            + GoogleChatWire.bytes(11, ann1)
            + GoogleChatWire.bytes(11, ann2)
        let topic = GoogleChatWire.bytes(1, GoogleChatWire.string(2, "t1")) + GoogleChatWire.bytes(7, msg)
        let payload = GoogleChatWire.bytes(1, topic)

        let decoded = try GoogleChatProtoResponse.decode(payload, endpoint: "list_topics")
        let parsed = GoogleChatNativeAPI.parseMessages(decoded, account: account, conversation: conversation, selfID: "self-id")
        let parsedMsg = try #require(parsed.first)
        #expect(parsedMsg.body.contains("[CV_Itexus_Dmitry_K.docx](https://docs.google.com/document/d/doc-1)"))
        #expect(parsedMsg.body.contains("[CV_Itexus_Uladzislau_K.docx](https://drive.google.com/open?id=drive-file-2)"))
    }

    @Test("Marks conversation unread when latest message from another user is newer than lastReadTime")
    func unreadCountFallbackFromLastReadTime() throws {
        func makeItem(lastReadTime: UInt64, reportedUnread: UInt64, latestTime: UInt64, senderID: String) throws -> [Any] {
            var readState = GoogleChatWire.number(2, lastReadTime)
            if reportedUnread > 0 { readState += GoogleChatWire.number(4, reportedUnread) }
            let sender = GoogleChatWire.bytes(1, GoogleChatWire.string(1, senderID))
            let latest = GoogleChatWire.bytes(2, sender) + GoogleChatWire.number(3, latestTime) + GoogleChatWire.string(10, "Hello")
            let item = GoogleChatWire.bytes(4, readState) + GoogleChatWire.bytes(13, latest)
            let decoded = try GoogleChatProtoResponse.decode(GoogleChatWire.bytes(4, item), endpoint: "paginated_world")
            return GoogleChatWire.array(GoogleChatWire.array(decoded, 4), 1)
        }

        // Reported unread count takes precedence.
        let withReported = try makeItem(lastReadTime: 100, reportedUnread: 3, latestTime: 200, senderID: "nikita")
        #expect(GoogleChatNativeAPI.unreadCount(readState: GoogleChatWire.array(withReported, 4), latest: GoogleChatWire.array(withReported, 13), ownID: "self") == 3)

        // Newer message from another participant with missing/zero field 4 counts as unread.
        let newerFromOther = try makeItem(lastReadTime: 100, reportedUnread: 0, latestTime: 200, senderID: "nikita")
        #expect(GoogleChatNativeAPI.unreadCount(readState: GoogleChatWire.array(newerFromOther, 4), latest: GoogleChatWire.array(newerFromOther, 13), ownID: "self") == 1)

        // Newer message from self does not mark unread.
        let newerFromSelf = try makeItem(lastReadTime: 100, reportedUnread: 0, latestTime: 200, senderID: "self")
        #expect(GoogleChatNativeAPI.unreadCount(readState: GoogleChatWire.array(newerFromSelf, 4), latest: GoogleChatWire.array(newerFromSelf, 13), ownID: "self") == 0)

        // Already-read message from another participant stays read.
        let alreadyRead = try makeItem(lastReadTime: 200, reportedUnread: 0, latestTime: 200, senderID: "nikita")
        #expect(GoogleChatNativeAPI.unreadCount(readState: GoogleChatWire.array(alreadyRead, 4), latest: GoogleChatWire.array(alreadyRead, 13), ownID: "self") == 0)
    }
}
