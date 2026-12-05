import Foundation
import Vapor

actor MessagesStore {
    private struct Pending {
        let clientId: String
        let text: String?
        let message: Message
        let createdAt: Date
    }

    struct SendTarget: Sendable {
        let conversationId: String
        let guid: String
        let handle: String?
    }

    struct AttachmentFile: Sendable {
        let url: URL
        let fileName: String
        let declaredMimeType: String?
    }

    private static let messageColumns = """
        m.ROWID AS rowid, m.guid AS guid, m.text AS text, m.attributedBody AS body, m.handle_id AS handle_id, \
        m.service AS service, m.date AS date, m.date_delivered AS date_delivered, m.date_read AS date_read, \
        m.is_from_me AS is_from_me, m.is_delivered AS is_delivered, m.is_sent AS is_sent, m.error AS error, \
        m.cache_has_attachments AS has_attachments, m.thread_originator_guid AS thread_originator_guid, \
        m.associated_message_guid AS associated_guid, m.associated_message_type AS associated_type, \
        m.item_type AS item_type, m.date_edited AS date_edited, m.message_summary_info AS summary_info, \
        cmj.chat_id AS chat_id
        """
    private static let pendingTimeout: TimeInterval = 60
    private static let deferredTimeout: TimeInterval = 15
    private static let statusWindow: Int64 = 400
    private static let editWindow: Int64 = 2000

    static var databasePath: String {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Messages/chat.db").path
    }

    static func canOpenDatabase() -> Bool {
        FileHandle(forReadingAtPath: databasePath) != nil
    }

    private let contacts: ContactsBook
    private var database: SQLiteConnection?
    private var participants: [Int64: Participant] = [:]
    private var chatGroups: [Int64: [Int64]] = [:]
    private var lastRowID: Int64?
    private var deferredRows: [Int64: Date] = [:]
    private var outgoingSignatures: [String: String] = [:]
    private var editMarks: [String: String] = [:]
    private var pending: [String: [Pending]] = [:]
    private var pollCount = 0

    init(contacts: ContactsBook) {
        self.contacts = contacts
    }

    private func connection() throws -> SQLiteConnection {
        if let database { return database }
        do {
            let opened = try SQLiteConnection(path: Self.databasePath)
            _ = try opened.query("SELECT ROWID FROM message LIMIT 1")
            database = opened
            return opened
        } catch {
            throw ApiError.permissionRequired(
                "RyMessage can't read your messages yet. On the Mac, turn on Full Disk Access for rymessage-server in System Settings > Privacy & Security, then run ./install.sh again."
            )
        }
    }

    // Messages keeps separate iMessage and SMS chats per contact; they're shown as one conversation
    private func group(for chatId: Int64) throws -> [Int64] {
        if let known = chatGroups[chatId] { return known }
        let rows = try connection().query("SELECT ROWID AS rowid, chat_identifier AS identifier, style AS style FROM chat")
        var byHandle: [String: [Int64]] = [:]
        var groups: [Int64: [Int64]] = [:]
        for row in rows {
            guard let rowid = row.int("rowid") else { continue }
            if row.int("style") == 45, let identifier = row.string("identifier") {
                byHandle[normalizeHandle(identifier), default: []].append(rowid)
            } else {
                groups[rowid] = [rowid]
            }
        }
        for ids in byHandle.values {
            let sorted = ids.sorted()
            for id in sorted { groups[id] = sorted }
        }
        chatGroups = groups
        return groups[chatId] ?? [chatId]
    }

    private static func conversationId(_ chatIds: [Int64]) -> String {
        chatIds.sorted().map(String.init).joined(separator: "-")
    }

    private static func chatIds(_ conversationId: String) throws -> [Int64] {
        let ids = conversationId.split(separator: "-").compactMap { Int64($0) }
        guard !ids.isEmpty else { throw ApiError.notFound("Conversation not found.") }
        return ids
    }

    private static func placeholders(_ count: Int) -> String {
        Array(repeating: "?", count: count).joined(separator: ",")
    }

    func conversations() throws -> [Conversation] {
        let rows = try connection().query("""
            SELECT chat_rowid, last_date FROM (
                SELECT c.ROWID AS chat_rowid, (SELECT MAX(message_date) FROM chat_message_join WHERE chat_id = c.ROWID) AS last_date
                FROM chat c
            ) WHERE last_date IS NOT NULL ORDER BY last_date DESC LIMIT 200
            """)
        var seen = Set<String>()
        var result: [Conversation] = []
        for chatId in rows.compactMap({ $0.int("chat_rowid") }) {
            let ids = try group(for: chatId)
            guard seen.insert(Self.conversationId(ids)).inserted else { continue }
            let merged = try conversation(chatIds: ids)
            result.append(merged)
            if result.count == 150 { break }
        }
        return result
    }

    func conversation(id: String) throws -> Conversation {
        try conversation(chatIds: Self.chatIds(id))
    }

    private func conversation(chatIds: [Int64]) throws -> Conversation {
        let primary = try primaryChat(chatIds)
        let list = Self.placeholders(chatIds.count)
        let bound = chatIds.map { SQLiteValue.int($0) }
        let memberIds = try connection().query(
            "SELECT DISTINCT handle_id AS handle_id FROM chat_handle_join WHERE chat_id IN (\(list))", bound
        ).compactMap { $0.int("handle_id") }
        var members: [Participant] = []
        for handleId in memberIds {
            if let member = try participant(handleId), !members.contains(where: { $0.id == member.id }) {
                members.append(member)
            }
        }
        if members.isEmpty, let identifier = primary.string("identifier") {
            members = [directParticipant(identifier)]
        }
        let unreadGuids = try connection().query("""
            SELECT m.guid AS guid FROM chat_message_join cmj JOIN message m ON m.ROWID = cmj.message_id
            WHERE cmj.chat_id IN (\(list)) AND m.is_from_me = 0 AND m.is_read = 0 AND m.item_type = 0 \
            AND m.associated_message_type = 0
            """, bound).compactMap { $0.string("guid") }
        let scannedUnread = try fallbackScan(chatIds: chatIds)
        let unread = unreadGuids.filter { scannedUnread.targetByFallback[$0] == nil }.count
        let last = try messages(chatIds: chatIds, before: nil, limit: 10).first
        let name = primary.string("display_name").flatMap { $0.isEmpty ? nil : $0 }
        return Conversation(
            id: Self.conversationId(chatIds),
            displayName: name,
            participants: members,
            isGroup: primary.int("style") == 43,
            lastMessage: last,
            unreadCount: Int(unread),
            service: Self.service(primary.string("service")) ?? .iMessage,
            pinned: false
        )
    }

    func messages(conversationId: String, before: String?, limit: Int) throws -> [Message] {
        try messages(chatIds: Self.chatIds(conversationId), before: before, limit: limit)
    }

    private func messages(chatIds: [Int64], before: String?, limit: Int) throws -> [Message] {
        let primary = try primaryChat(chatIds)
        var sql = """
            SELECT \(Self.messageColumns) FROM chat_message_join cmj JOIN message m ON m.ROWID = cmj.message_id
            WHERE cmj.chat_id IN (\(Self.placeholders(chatIds.count))) AND m.associated_message_type = 0 AND m.item_type = 0
            """
        var parameters = chatIds.map { SQLiteValue.int($0) }
        if let before {
            sql += " AND m.date < (SELECT date FROM message WHERE guid = ?)"
            parameters.append(.text(before))
        }
        sql += " ORDER BY m.date DESC LIMIT ?"
        parameters.append(.int(Int64(max(1, min(limit, 200)))))
        let rows = try connection().query(sql, parameters)
        let fallback = primary.int("style") == 45 ? primary.string("identifier") : nil
        return try build(
            rows,
            chatIds: chatIds,
            chatService: Self.service(primary.string("service")),
            fallbackHandle: fallback
        )
    }

    func attachmentFile(id: String) throws -> AttachmentFile {
        guard let rowid = Int64(id),
              let row = try connection().query(
                  "SELECT filename AS filename, mime_type AS mime_type, transfer_name AS transfer_name FROM attachment WHERE ROWID = ?",
                  [.int(rowid)]
              ).first,
              let path = row.string("filename")
        else { throw ApiError.notFound("Attachment not found.") }
        let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
        return AttachmentFile(
            url: url,
            fileName: row.string("transfer_name") ?? url.lastPathComponent,
            declaredMimeType: row.string("mime_type")
        )
    }

    func sendTarget(_ conversationId: String) throws -> SendTarget {
        let chat = try primaryChat(Self.chatIds(conversationId))
        guard let guid = chat.string("guid") else { throw ApiError.notFound("Conversation not found.") }
        return SendTarget(
            conversationId: conversationId,
            guid: guid,
            handle: chat.int("style") == 45 ? chat.string("identifier") : nil
        )
    }

    func directConversation(with handle: String) throws -> String? {
        let key = normalizeHandle(handle)
        let rows = try connection().query(
            "SELECT ROWID AS rowid, chat_identifier AS identifier FROM chat WHERE style = 45"
        )
        guard let match = rows.first(where: { $0.string("identifier").map(normalizeHandle) == key }),
              let chatId = match.int("rowid")
        else { return nil }
        chatGroups.removeAll()
        return Self.conversationId(try group(for: chatId))
    }

    func placeholder(conversationId: String, clientId: String, text: String?) throws -> Message {
        let chat = try primaryChat(Self.chatIds(conversationId))
        return Message(
            id: "pending-\(clientId)",
            conversationId: conversationId,
            sender: nil,
            isFromMe: true,
            text: text,
            attachments: [],
            sentAt: Date(),
            deliveredAt: nil,
            readAt: nil,
            service: Self.service(chat.string("service")) ?? .iMessage,
            status: .sending,
            clientId: clientId,
            reactions: [],
            replyTo: nil,
            editedAt: nil,
            unsent: nil
        )
    }

    // registered before handing off to Messages so the watcher can't see the row first
    func expectSend(conversationId: String, clientId: String, text: String?) throws -> Message {
        let message = try placeholder(conversationId: conversationId, clientId: clientId, text: text)
        pending[conversationId, default: []].append(Pending(clientId: clientId, text: text, message: message, createdAt: Date()))
        return message
    }

    func cancelSend(conversationId: String, clientId: String) {
        pending[conversationId]?.removeAll { $0.clientId == clientId }
    }

    func poll() throws -> [BridgeEvent] {
        let db = try connection()
        pollCount += 1
        var events: [BridgeEvent] = []
        if pollCount % 30 == 0, contacts.refreshIfChanged() {
            participants.removeAll()
            events.append(.contactsChanged(version: contacts.currentVersion))
        }
        guard let last = lastRowID else {
            let newest = try db.query("SELECT MAX(ROWID) AS newest FROM message").first?.int("newest") ?? 0
            lastRowID = newest
            outgoingSignatures = try outgoingStatus(since: newest - Self.statusWindow)
            editMarks = try recentEdits(since: newest - Self.editWindow)
            return events
        }

        let now = Date()
        deferredRows = deferredRows.filter { now.timeIntervalSince($0.value) < Self.deferredTimeout }
        let unseen = try db.query(
            "SELECT ROWID AS rowid FROM message WHERE ROWID > ? ORDER BY ROWID ASC LIMIT 500",
            [.int(last)]
        ).compactMap { $0.int("rowid") }
        let newest = unseen.last.map { max(last, $0) } ?? last
        for rowid in unseen where deferredRows[rowid] == nil {
            deferredRows[rowid] = now
        }
        let candidates = Array(deferredRows.keys.sorted().suffix(500))
        let rows: [SQLiteRow]
        if candidates.isEmpty {
            rows = []
        } else {
            rows = try db.query(
                "SELECT \(Self.messageColumns) FROM message m JOIN chat_message_join cmj ON cmj.message_id = m.ROWID WHERE m.ROWID IN (\(Self.placeholders(candidates.count))) ORDER BY m.ROWID ASC",
                candidates.map { .int($0) }
            )
        }
        var touched: [[Int64]] = []
        var reactionTargets: [String] = []
        var created = Set<String>()
        for row in rows {
            guard let rowid = row.int("rowid"),
                  deferredRows[rowid] != nil,
                  let chatId = row.int("chat_id")
            else { continue }
            let ids = try group(for: chatId)
            let type = row.int("associated_type") ?? 0
            if (2000...3999).contains(type), let target = row.string("associated_guid") {
                deferredRows.removeValue(forKey: rowid)
                let guid = Self.targetGuid(target)
                if !reactionTargets.contains(guid) { reactionTargets.append(guid) }
            } else if type == 0, row.int("item_type") == 0 {
                let primary = try primaryChat(ids)
                let fallback = primary.int("style") == 45 ? primary.string("identifier") : nil
                guard var message = try build(
                    [row],
                    chatIds: ids,
                    chatService: Self.service(primary.string("service")),
                    fallbackHandle: fallback
                ).first else {
                    if let guid = row.string("guid"), let target = try fallbackScan(chatIds: ids).targetByFallback[guid] {
                        deferredRows.removeValue(forKey: rowid)
                        if !reactionTargets.contains(target) { reactionTargets.append(target) }
                        if !touched.contains(ids) { touched.append(ids) }
                    }
                    continue
                }
                deferredRows.removeValue(forKey: rowid)
                if message.isFromMe {
                    message.clientId = claimPending(conversationId: message.conversationId, text: message.text)
                }
                created.insert(message.id)
                events.append(.messageCreated(message))
            } else {
                deferredRows.removeValue(forKey: rowid)
                continue
            }
            if !touched.contains(ids) { touched.append(ids) }
        }
        lastRowID = newest

        for guid in reactionTargets {
            if let updated = try fetchMessage(guid: guid) { events.append(.messageUpdated(updated)) }
        }

        let signatures = try outgoingStatus(since: newest - Self.statusWindow)
        for (guid, signature) in signatures {
            guard let previous = outgoingSignatures[guid], previous != signature else { continue }
            if let updated = try fetchMessage(guid: guid) { events.append(.messageUpdated(updated)) }
        }
        outgoingSignatures = signatures

        // edits and unsends rewrite the row in place, so only these columns reveal them
        let edits = try recentEdits(since: newest - Self.editWindow)
        for (guid, mark) in edits where !created.contains(guid) {
            guard let previous = editMarks[guid], previous != mark else { continue }
            if let updated = try fetchMessage(guid: guid) { events.append(.messageUpdated(updated)) }
        }
        editMarks = edits

        events += expirePending()
        for ids in touched {
            let updated = try conversation(chatIds: ids)
            events.append(.conversationUpdated(updated))
        }
        return events
    }

    private func claimPending(conversationId: String, text: String?) -> String? {
        guard var list = pending[conversationId], !list.isEmpty else { return nil }
        let exact = list.firstIndex(where: { $0.text == text })
        guard let index = exact ?? list.firstIndex(where: { ($0.text == nil) == (text == nil) }) else { return nil }
        let claimed = list.remove(at: index)
        pending[conversationId] = list.isEmpty ? nil : list
        return claimed.clientId
    }

    private func expirePending() -> [BridgeEvent] {
        let cutoff = Date().addingTimeInterval(-Self.pendingTimeout)
        var events: [BridgeEvent] = []
        for (conversationId, list) in pending {
            for item in list where item.createdAt < cutoff {
                var failed = item.message
                failed.status = .failed
                events.append(.messageUpdated(failed))
            }
            let fresh = list.filter { $0.createdAt >= cutoff }
            pending[conversationId] = fresh.isEmpty ? nil : fresh
        }
        return events
    }

    private func outgoingStatus(since rowid: Int64) throws -> [String: String] {
        let rows = try connection().query("""
            SELECT guid AS guid, date_delivered AS delivered_at, date_read AS read_at, is_delivered AS is_delivered, \
            is_sent AS is_sent, error AS error
            FROM message WHERE is_from_me = 1 AND associated_message_type = 0 AND ROWID > ?
            """, [.int(rowid)])
        var result: [String: String] = [:]
        for row in rows {
            guard let guid = row.string("guid") else { continue }
            let parts = ["delivered_at", "read_at", "is_delivered", "is_sent", "error"].map { String(row.int($0) ?? 0) }
            result[guid] = parts.joined(separator: "|")
        }
        return result
    }

    private func recentEdits(since rowid: Int64) throws -> [String: String] {
        let rows = try connection().query("""
            SELECT guid AS guid, date_edited AS date_edited, length(message_summary_info) AS summary_size FROM message
            WHERE ROWID > ? AND associated_message_type = 0 AND item_type = 0
            """, [.int(rowid)])
        var result: [String: String] = [:]
        for row in rows {
            guard let guid = row.string("guid") else { continue }
            result[guid] = "\(row.int("date_edited") ?? 0)|\(row.int("summary_size") ?? 0)"
        }
        return result
    }

    private func fetchMessage(guid: String) throws -> Message? {
        guard let row = try connection().query(
            "SELECT \(Self.messageColumns) FROM message m JOIN chat_message_join cmj ON cmj.message_id = m.ROWID WHERE m.guid = ?",
            [.text(guid)]
        ).first, let chatId = row.int("chat_id") else { return nil }
        let ids = try group(for: chatId)
        let primary = try primaryChat(ids)
        let fallback = primary.int("style") == 45 ? primary.string("identifier") : nil
        return try build(
            [row],
            chatIds: ids,
            chatService: Self.service(primary.string("service")),
            fallbackHandle: fallback
        ).first
    }

    // the chat with the newest message decides the service and where sends go
    private func primaryChat(_ chatIds: [Int64]) throws -> SQLiteRow {
        let newest = try connection().query(
            "SELECT chat_id AS chat_id FROM chat_message_join WHERE chat_id IN (\(Self.placeholders(chatIds.count))) ORDER BY message_date DESC LIMIT 1",
            chatIds.map { SQLiteValue.int($0) }
        ).first?.int("chat_id") ?? chatIds[0]
        guard let row = try connection().query("""
            SELECT ROWID AS rowid, guid AS guid, chat_identifier AS identifier, service_name AS service, \
            display_name AS display_name, style AS style FROM chat WHERE ROWID = ?
            """, [.int(newest)]).first
        else { throw ApiError.notFound("Conversation not found.") }
        return row
    }

    private func build(
        _ rows: [SQLiteRow],
        chatIds: [Int64],
        chatService: Service?,
        fallbackHandle: String? = nil
    ) throws -> [Message] {
        let conversationId = Self.conversationId(chatIds)
        let withFiles = rows
            .filter { $0.int("has_attachments") == 1 || Self.messageText($0) == nil }
            .compactMap { $0.int("rowid") }
        let files = try attachments(for: withFiles)
        let oldest = rows.compactMap { $0.int("date") }.min() ?? 0
        let tapbacks = try reactions(chatIds: chatIds, since: oldest, targets: Set(rows.compactMap { $0.string("guid") }))
        let scanned = try fallbackScan(chatIds: chatIds)
        return try rows.compactMap { row -> Message? in
            guard let rowid = row.int("rowid"), let guid = row.string("guid") else { return nil }
            if scanned.targetByFallback[guid] != nil { return nil }
            let fromMe = row.int("is_from_me") == 1
            let text = Self.messageText(row)
            let unsent = text == nil && Self.isRetracted(row)
            let attached = unsent ? [] : files[rowid] ?? []
            if !unsent && text == nil && attached.isEmpty { return nil }
            let sender = try fromMe ? nil : (participant(row.int("handle_id") ?? 0) ?? fallbackHandle.map(directParticipant))
            return Message(
                id: guid,
                conversationId: conversationId,
                sender: sender,
                isFromMe: fromMe,
                text: text,
                attachments: attached,
                sentAt: Self.appleDate(row.int("date")) ?? Date(),
                deliveredAt: Self.appleDate(row.int("date_delivered")),
                readAt: Self.appleDate(row.int("date_read")),
                service: Self.service(row.string("service")) ?? chatService ?? .iMessage,
                status: fromMe ? Self.outgoingState(row) : .sent,
                clientId: nil,
                reactions: unsent ? [] : Self.mergeReactions(tapbacks[guid] ?? [], scanned.byTarget[guid] ?? []),
                replyTo: row.string("thread_originator_guid").flatMap { $0.isEmpty ? nil : $0 },
                editedAt: unsent ? nil : Self.appleDate(row.int("date_edited")),
                unsent: unsent ? true : nil
            )
        }
    }

    private func participant(_ handleId: Int64) throws -> Participant? {
        guard handleId != 0 else { return nil }
        if let known = participants[handleId] { return known }
        for row in try connection().query("SELECT ROWID AS rowid, id AS id FROM handle") {
            guard let rowid = row.int("rowid"), let raw = row.string("id") else { continue }
            participants[rowid] = directParticipant(raw)
        }
        return participants[handleId]
    }

    private func directParticipant(_ raw: String) -> Participant {
        let contact = contacts.contact(forHandle: raw)
        return Participant(id: normalizeHandle(raw), displayName: contact?.displayName, handle: raw, avatarUrl: contact?.avatarUrl)
    }

    private func attachments(for rowids: [Int64]) throws -> [Int64: [Attachment]] {
        guard !rowids.isEmpty else { return [:] }
        let rows = try connection().query("""
            SELECT maj.message_id AS message_id, a.ROWID AS rowid, a.filename AS filename, a.mime_type AS mime_type, \
            a.transfer_name AS transfer_name, a.total_bytes AS total_bytes
            FROM message_attachment_join maj JOIN attachment a ON a.ROWID = maj.attachment_id
            WHERE maj.message_id IN (\(Self.placeholders(rowids.count)))
            """, rowids.map { SQLiteValue.int($0) })
        var result: [Int64: [Attachment]] = [:]
        for row in rows {
            guard let messageId = row.int("message_id"), let rowid = row.int("rowid") else { continue }
            let fileName = row.string("filename").map { URL(fileURLWithPath: $0).lastPathComponent }
            let name = row.string("transfer_name") ?? fileName ?? "Attachment"
            if name.hasSuffix(".pluginPayloadAttachment") { continue }
            result[messageId, default: []].append(Attachment(
                id: String(rowid),
                mimeType: MediaConversion.servedMimeType(declared: row.string("mime_type"), fileName: fileName ?? name),
                fileName: name,
                byteSize: Int(row.int("total_bytes") ?? 0),
                width: nil,
                height: nil,
                url: "/v1/attachments/\(rowid)"
            ))
        }
        return result
    }

    // tapbacks are their own rows pointing at a target; replaying them in order leaves each person's current one
    private func reactions(chatIds: [Int64], since date: Int64, targets: Set<String>) throws -> [String: [Reaction]] {
        guard !targets.isEmpty else { return [:] }
        let emojiSelect = try hasEmojiColumn() ? ", m.associated_message_emoji AS emoji" : ""
        let rows = try connection().query("""
            SELECT m.associated_message_guid AS target, m.associated_message_type AS type, m.is_from_me AS is_from_me, \
            m.handle_id AS handle_id, m.date AS date\(emojiSelect)
            FROM chat_message_join cmj JOIN message m ON m.ROWID = cmj.message_id
            WHERE cmj.chat_id IN (\(Self.placeholders(chatIds.count))) AND m.associated_message_type BETWEEN 2000 AND 3999 \
            AND m.date >= ?
            ORDER BY m.date ASC
            """, chatIds.map { SQLiteValue.int($0) } + [.int(date)])
        var state: [String: [String: Reaction]] = [:]
        for row in rows {
            guard let raw = row.string("target"), let type = row.int("type") else { continue }
            let target = Self.targetGuid(raw)
            guard targets.contains(target), let kind = Self.tapback(Int(type % 1000)) else { continue }
            let emoji = row.string("emoji")
            if kind == .emoji, (emoji ?? "").isEmpty { continue }
            let fromMe = row.int("is_from_me") == 1
            let reactor = fromMe ? "me" : String(row.int("handle_id") ?? 0)
            if type < 3000 {
                let sender = try fromMe ? nil : participant(row.int("handle_id") ?? 0)
                state[target, default: [:]][reactor] = Reaction(
                    kind: kind,
                    emoji: kind == .emoji ? emoji : nil,
                    sender: sender,
                    isFromMe: fromMe,
                    sentAt: Self.appleDate(row.int("date")) ?? Date()
                )
            } else if let current = state[target]?[reactor], current.kind == kind, kind != .emoji || current.emoji == emoji {
                state[target]?[reactor] = nil
            }
        }
        return state.mapValues { byReactor in byReactor.values.sorted { $0.sentAt < $1.sentAt } }
    }

    private var emojiColumnKnown: Bool?

    private func hasEmojiColumn() throws -> Bool {
        if let known = emojiColumnKnown { return known }
        let found = try connection().query("PRAGMA table_info(message)").contains { $0.string("name") == "associated_message_emoji" }
        emojiColumnKnown = found
        return found
    }

    // green-bubble reactions arrive as plain text like 'Reacted 🔥 to “…”'; the quote is matched back to its target
    private struct FallbackScan {
        var byTarget: [String: [Reaction]] = [:]
        var targetByFallback: [String: String] = [:]
    }

    private struct ScanCandidate {
        let guid: String
        let text: String?
        let media: Bool
        let date: Int64
    }

    private struct PendingFallback {
        let guid: String
        let kind: TapbackKind
        let emoji: String?
        let quote: String?
        let media: Bool
        let date: Int64
        let fromMe: Bool
        let handleId: Int64
    }

    private static let fallbackMediaPhrases: Set<String> = [
        "a photo", "an image", "a video", "a gif", "a sticker", "an attachment", "a voice memo", "an audio message"
    ]
    private static let fallbackScanLimit: Int64 = 500
    private var fallbackScans: [String: (newest: Int64, scan: FallbackScan)] = [:]

    private static func unquote(_ text: String) -> String? {
        if text.count > 1, text.hasPrefix("\u{201C}"), text.hasSuffix("\u{201D}") {
            return String(text.dropFirst().dropLast())
        }
        if text.count > 1, text.hasPrefix("\""), text.hasSuffix("\"") {
            return String(text.dropFirst().dropLast())
        }
        return nil
    }

    private static func finishFallback(_ object: String, kind: TapbackKind, emoji: String?) -> (kind: TapbackKind, emoji: String?, quote: String?, media: Bool)? {
        let trimmed = object.trimmingCharacters(in: .whitespacesAndNewlines)
        if let quote = unquote(trimmed) { return (kind: kind, emoji: emoji, quote: quote, media: false) }
        if fallbackMediaPhrases.contains(trimmed.lowercased()) { return (kind: kind, emoji: emoji, quote: nil, media: true) }
        return nil
    }

    private static func parseFallbackReaction(_ raw: String) -> (kind: TapbackKind, emoji: String?, quote: String?, media: Bool)? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.hasPrefix("Reacted "), let split = text.range(of: " to ") {
            let emoji = String(text[text.index(text.startIndex, offsetBy: "Reacted ".count)..<split.lowerBound])
            if !emoji.isEmpty, let parsed = finishFallback(String(text[split.upperBound...]), kind: .emoji, emoji: emoji) {
                return parsed
            }
        }
        for (verb, kind) in [("Loved", TapbackKind.love), ("Liked", .like), ("Disliked", .dislike), ("Laughed at", .laugh), ("Emphasized", .emphasize), ("Questioned", .question)] {
            if text.hasPrefix(verb + " "), let parsed = finishFallback(String(text.dropFirst(verb.count + 1)), kind: kind, emoji: nil) {
                return parsed
            }
        }
        // google wraps the emoji in zero-width spaces, which no human types, so it's a reliable tell
        if text.hasPrefix("\u{200B}") {
            let rest = text.dropFirst()
            if let close = rest.firstIndex(of: "\u{200B}") {
                let emoji = String(rest[rest.startIndex..<close])
                let object = String(rest[rest.index(after: close)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !emoji.isEmpty {
                    if let parsed = finishFallback(object, kind: .emoji, emoji: emoji) { return parsed }
                    if !object.isEmpty { return (kind: .emoji, emoji: emoji, quote: object, media: false) }
                }
            }
        }
        return nil
    }

    private static func normalizeQuote(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }.joined(separator: " ")
    }

    private static func matchQuote(_ needle: String, in candidates: [ScanCandidate]) -> String? {
        guard !needle.isEmpty else { return nil }
        if let exact = candidates.first(where: { $0.text == needle }) { return exact.guid }
        var core = needle
        if core.hasSuffix("...") { core = String(core.dropLast(3)) }
        if core.hasSuffix("…") { core = String(core.dropLast()) }
        guard core.count >= 12 else { return nil }
        for candidate in candidates {
            guard let text = candidate.text, text.count >= 12 else { continue }
            if text.hasPrefix(core) || core.hasPrefix(text) { return candidate.guid }
        }
        return nil
    }

    private func computeFallbackScan(chatIds: [Int64]) throws -> FallbackScan {
        let rows = try connection().query("""
            SELECT m.guid AS guid, m.text AS text, m.attributedBody AS body, m.handle_id AS handle_id, \
            m.is_from_me AS is_from_me, m.date AS date, m.cache_has_attachments AS has_attachments
            FROM chat_message_join cmj JOIN message m ON m.ROWID = cmj.message_id
            WHERE cmj.chat_id IN (\(Self.placeholders(chatIds.count))) AND m.associated_message_type = 0 AND m.item_type = 0
            ORDER BY m.date DESC LIMIT ?
            """, chatIds.map { SQLiteValue.int($0) } + [.int(Self.fallbackScanLimit)])
        var candidates: [ScanCandidate] = []
        var fallbacks: [PendingFallback] = []
        for row in rows {
            guard let guid = row.string("guid"), let date = row.int("date") else { continue }
            let text = Self.messageText(row)
            if let text, let parsed = Self.parseFallbackReaction(text) {
                fallbacks.append(PendingFallback(
                    guid: guid, kind: parsed.kind, emoji: parsed.emoji, quote: parsed.quote,
                    media: parsed.media, date: date, fromMe: row.int("is_from_me") == 1, handleId: row.int("handle_id") ?? 0
                ))
            } else {
                candidates.append(ScanCandidate(
                    guid: guid, text: text.map(Self.normalizeQuote), media: (row.int("has_attachments") ?? 0) == 1, date: date
                ))
            }
        }
        candidates.sort { $0.date > $1.date }
        fallbacks.sort { $0.date < $1.date }
        var scan = FallbackScan()
        var byReactor: [String: [String: Reaction]] = [:]
        for fallback in fallbacks {
            let earlier = candidates.filter { $0.date < fallback.date }
            let target: String?
            if fallback.media {
                target = earlier.first(where: { $0.media })?.guid
            } else if let quote = fallback.quote {
                target = Self.matchQuote(Self.normalizeQuote(quote), in: earlier)
            } else {
                target = nil
            }
            guard let targetGuid = target else { continue }
            scan.targetByFallback[fallback.guid] = targetGuid
            let reactor = fallback.fromMe ? "me" : String(fallback.handleId)
            let sender = try fallback.fromMe ? nil : participant(fallback.handleId)
            byReactor[targetGuid, default: [:]][reactor] = Reaction(
                kind: fallback.kind,
                emoji: fallback.emoji,
                sender: sender,
                isFromMe: fallback.fromMe,
                sentAt: Self.appleDate(fallback.date) ?? Date()
            )
        }
        scan.byTarget = byReactor.mapValues { $0.values.sorted { $0.sentAt < $1.sentAt } }
        return scan
    }

    private func fallbackScan(chatIds: [Int64]) throws -> FallbackScan {
        let key = Self.conversationId(chatIds)
        let bound = chatIds.map { SQLiteValue.int($0) }
        let newest = try connection().query(
            "SELECT MAX(m.ROWID) AS newest FROM chat_message_join cmj JOIN message m ON m.ROWID = cmj.message_id WHERE cmj.chat_id IN (\(Self.placeholders(chatIds.count)))",
            bound
        ).first?.int("newest") ?? 0
        if let cached = fallbackScans[key], cached.newest == newest { return cached.scan }
        let scan = try computeFallbackScan(chatIds: chatIds)
        fallbackScans[key] = (newest: newest, scan: scan)
        return scan
    }

    private static func mergeReactions(_ base: [Reaction], _ extra: [Reaction]) -> [Reaction] {
        if base.isEmpty { return extra }
        if extra.isEmpty { return base }
        var byReactor: [String: Reaction] = [:]
        for reaction in (base + extra).sorted(by: { $0.sentAt < $1.sentAt }) {
            byReactor[reaction.isFromMe ? "me" : (reaction.sender?.id ?? "unknown")] = reaction
        }
        return byReactor.values.sorted { $0.sentAt < $1.sentAt }
    }

    private static func appleDate(_ raw: Int64?) -> Date? {
        guard let raw, raw != 0 else { return nil }
        let seconds = raw > 1_000_000_000_000 ? Double(raw) / 1_000_000_000 : Double(raw)
        return Date(timeIntervalSinceReferenceDate: seconds)
    }

    private static func service(_ raw: String?) -> Service? {
        guard let raw else { return nil }
        return raw == "iMessage" ? .iMessage : .sms
    }

    private static func outgoingState(_ row: SQLiteRow) -> MessageStatus {
        if (row.int("error") ?? 0) != 0 { return .failed }
        if (row.int("date_read") ?? 0) != 0 { return .read }
        if row.int("is_delivered") == 1 || (row.int("date_delivered") ?? 0) != 0 { return .delivered }
        if row.int("is_sent") == 1 { return .sent }
        return .sending
    }

    private static func tapback(_ code: Int) -> TapbackKind? {
        switch code {
        case 0: return .love
        case 1: return .like
        case 2: return .dislike
        case 3: return .laugh
        case 4: return .emphasize
        case 5: return .question
        case 6: return .emoji
        default: return nil
        }
    }

    private static func targetGuid(_ raw: String) -> String {
        if let slash = raw.lastIndex(of: "/") { return String(raw[raw.index(after: slash)...]) }
        if raw.hasPrefix("bp:") { return String(raw.dropFirst(3)) }
        return raw
    }

    // "rp" lists the message parts that were unsent
    private static func isRetracted(_ row: SQLiteRow) -> Bool {
        guard let data = row.data("summary_info"),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let parts = info["rp"] as? [Any]
        else { return false }
        return !parts.isEmpty
    }

    private static func messageText(_ row: SQLiteRow) -> String? {
        var text = row.string("text")
        if text?.isEmpty ?? true, let body = row.data("body") {
            text = decodeAttributedBody(body)
        }
        let cleaned = text?
            .replacingOccurrences(of: "\u{FFFC}", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned?.isEmpty == false ? cleaned : nil
    }

    // newer macOS leaves `text` empty and keeps the string inside an archived NSAttributedString
    private static func decodeAttributedBody(_ data: Data) -> String? {
        let bytes = [UInt8](data)
        let marker = Array("NSString".utf8)
        guard bytes.count > marker.count,
              let found = (0...(bytes.count - marker.count)).first(where: { Array(bytes[$0..<$0 + marker.count]) == marker })
        else { return nil }
        var index = found + marker.count + 5
        guard index < bytes.count else { return nil }
        let length: Int
        switch bytes[index] {
        case 0x81:
            guard index + 2 < bytes.count else { return nil }
            length = Int(bytes[index + 1]) | Int(bytes[index + 2]) << 8
            index += 3
        case 0x82:
            guard index + 4 < bytes.count else { return nil }
            length = Int(bytes[index + 1]) | Int(bytes[index + 2]) << 8 | Int(bytes[index + 3]) << 16 | Int(bytes[index + 4]) << 24
            index += 5
        default:
            length = Int(bytes[index])
            index += 1
        }
        guard length > 0, index + length <= bytes.count else { return nil }
        return String(decoding: bytes[index..<index + length], as: UTF8.self)
    }
}
