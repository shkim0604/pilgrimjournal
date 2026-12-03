import Foundation
import PilgrimAPI

/// Read-only MCP query engine operating on a single user's mirrored entries from `mcp_entries`.
/// Provides the exact same 6 tools as the local `PilgrimMCP` STDIO server.
struct RemoteMCPQueryEngine: Sendable {
    private let entries: [MirroredMCPEntry]
    private let timeZone: TimeZone

    init(
        entries: [MirroredMCPEntry],
        timeZone: TimeZone = TimeZone(identifier: "Asia/Seoul") ?? .current
    ) {
        self.entries = entries
        self.timeZone = timeZone
    }

    // MARK: - Tool Dispatch

    func callTool(name: String, arguments args: MCPJSONValue) throws -> MCPJSONValue {
        switch name {
        case "list_catalog":
            return listCatalog()
        case "list_entries":
            let filter = try parseFilter(from: args)
            let sort = args["sort"]?.stringValue?.lowercased() ?? "newest"
            let includeBody = args["include_body"]?.boolValue ?? false
            let limit = args["limit"]?.intValue ?? 30
            let offset = args["offset"]?.intValue ?? 0
            return listEntries(
                filter: filter,
                sortAscending: sort == "oldest",
                includeBody: includeBody,
                limit: limit,
                offset: offset
            )
        case "search_entries":
            guard let query = args["query"]?.stringValue else {
                throw MCPQueryError.missingParameter("query")
            }
            let filter = try parseFilter(from: args)
            let includeBody = args["include_body"]?.boolValue ?? false
            let limit = args["limit"]?.intValue ?? 20
            let offset = args["offset"]?.intValue ?? 0
            return try searchEntries(
                query: query,
                filter: filter,
                includeBody: includeBody,
                limit: limit,
                offset: offset
            )
        case "get_entries":
            let ids: [String]
            if let list = args["ids"]?.stringArrayValue {
                ids = list
            } else if let single = args["id"]?.stringValue {
                ids = [single]
            } else {
                throw MCPQueryError.missingParameter("ids")
            }
            return try getEntries(ids: ids)
        case "list_prayer_topics":
            let status = args["status"]?.stringValue ?? "all"
            let category = args["category"]?.stringValue
            let notebooks = parseStringList(args, pluralKey: "notebooks", singularKey: "notebook")
            let fromDate = try args["from_date"]?.stringValue.map {
                try Self.parseDate($0, field: "from_date", isEndOfDay: false, timeZone: timeZone)
            }
            let toDate = try args["to_date"]?.stringValue.map {
                try Self.parseDate($0, field: "to_date", isEndOfDay: true, timeZone: timeZone)
            }
            let query = args["query"]?.stringValue
            let limit = args["limit"]?.intValue ?? 100
            return try listPrayerTopics(
                status: status,
                category: category,
                notebooks: notebooks,
                fromDate: fromDate,
                toDate: toDate,
                query: query,
                limit: limit
            )
        case "get_journal_stats":
            let filter = try parseFilter(from: args)
            let groupBy = args["group_by"]?.stringValue ?? "month"
            return try getJournalStats(filter: filter, groupBy: groupBy)
        default:
            throw MCPQueryError.unknownTool(name)
        }
    }

    // MARK: - 1. list_catalog

    func listCatalog() -> MCPJSONValue {
        let dates = entries.map(\.occurredAt)
        let dateRange: MCPJSONValue =
            if let earliest = dates.min(), let latest = dates.max() {
                .object([
                    "earliest": .string(formatISO8601(earliest)),
                    "latest": .string(formatISO8601(latest)),
                ])
            } else {
                .null
            }

        var kindBuckets: [String: (name: String, items: [MirroredMCPEntry])] = [:]
        for entry in entries {
            var bucket = kindBuckets[entry.kindID] ?? (entry.kindName, [])
            bucket.items.append(entry)
            kindBuckets[entry.kindID] = bucket
        }

        let kindsJSON: [MCPJSONValue] =
            kindBuckets
            .sorted { lhs, rhs in
                if lhs.value.items.count != rhs.value.items.count {
                    return lhs.value.items.count > rhs.value.items.count
                }
                return lhs.key < rhs.key
            }
            .map { kindID, bucket in
                let bucketDates = bucket.items.map(\.occurredAt)
                var obj: [String: MCPJSONValue] = [
                    "id": .string(kindID),
                    "name": .string(bucket.name),
                    "entry_count": .int(bucket.items.count),
                ]
                if let earliest = bucketDates.min(), let latest = bucketDates.max() {
                    obj["earliest"] = .string(formatISO8601(earliest))
                    obj["latest"] = .string(formatISO8601(latest))
                }
                return .object(obj)
            }

        var nbBuckets: [String: (displayName: String?, items: [MirroredMCPEntry])] = [:]
        for entry in entries {
            let key = Self.notebookKey(for: entry.notebookName)
            var bucket = nbBuckets[key] ?? (entry.notebookName, [])
            if bucket.displayName == nil { bucket.displayName = entry.notebookName }
            bucket.items.append(entry)
            nbBuckets[key] = bucket
        }

        let notebooksJSON: [MCPJSONValue] = nbBuckets.values
            .sorted { lhs, rhs in
                if lhs.items.count != rhs.items.count { return lhs.items.count > rhs.items.count }
                return (lhs.displayName ?? "") < (rhs.displayName ?? "")
            }
            .map { bucket in
                let kindNames = Array(Set(bucket.items.map(\.kindName))).sorted()
                let bucketDates = bucket.items.map(\.occurredAt)
                var obj: [String: MCPJSONValue] = [
                    "name": bucket.displayName.map(MCPJSONValue.string) ?? .null,
                    "entry_count": .int(bucket.items.count),
                    "kinds": .array(kindNames.map(MCPJSONValue.string)),
                ]
                if let earliest = bucketDates.min(), let latest = bucketDates.max() {
                    obj["earliest"] = .string(formatISO8601(earliest))
                    obj["latest"] = .string(formatISO8601(latest))
                }
                return .object(obj)
            }

        return .object([
            "total_entries": .int(entries.count),
            "date_range": dateRange,
            "kinds": .array(kindsJSON),
            "notebooks": .array(notebooksJSON),
            "top_tags": .array(computeTopTags(in: entries, limit: 50)),
        ])
    }

    // MARK: - 2. list_entries

    func listEntries(
        filter: Filter,
        sortAscending: Bool,
        includeBody: Bool,
        limit: Int,
        offset: Int
    ) -> MCPJSONValue {
        let clampedLimit = max(1, min(limit, 200))
        let clampedOffset = max(0, offset)

        var matched = apply(filter: filter, to: entries)
        if sortAscending { matched.reverse() }

        let page = Array(matched.dropFirst(clampedOffset).prefix(clampedLimit))
        let hasMore = clampedOffset + page.count < matched.count

        return .object([
            "total_matched": .int(matched.count),
            "returned": .int(page.count),
            "offset": .int(clampedOffset),
            "has_more": .bool(hasMore),
            "entries": .array(
                page.map { formatEntrySummary($0, includeBody: includeBody, snippet: nil) }
            ),
        ])
    }

    // MARK: - 3. search_entries

    func searchEntries(
        query: String,
        filter: Filter,
        includeBody: Bool,
        limit: Int,
        offset: Int
    ) throws -> MCPJSONValue {
        let terms =
            query
            .split(whereSeparator: \.isWhitespace)
            .map { Self.normalize(String($0)) }
            .filter { !$0.isEmpty }
        guard !terms.isEmpty else {
            throw MCPQueryError.missingParameter("query")
        }

        let clampedLimit = max(1, min(limit, 100))
        let clampedOffset = max(0, offset)
        let candidates = apply(filter: filter, to: entries)

        var scored: [(entry: MirroredMCPEntry, score: Int, snippet: String)] = []
        for entry in candidates {
            let titleNorm = Self.normalize(entry.title)
            let metaJoined = Self.normalize(metadataStrings(for: entry).joined(separator: " "))
            let bodyNorm = Self.normalize(entry.body)
            let combined = "\(titleNorm) \(metaJoined) \(bodyNorm)"
            guard terms.allSatisfy({ combined.contains($0) }) else { continue }

            var score = 0
            for term in terms {
                if titleNorm.contains(term) { score += 10 }
                if metaJoined.contains(term) { score += 5 }
                if bodyNorm.contains(term) { score += 1 }
            }
            scored.append((entry, score, buildSnippet(for: entry, terms: terms)))
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.entry.occurredAt != rhs.entry.occurredAt {
                return lhs.entry.occurredAt > rhs.entry.occurredAt
            }
            return lhs.entry.entryID.uuidString < rhs.entry.entryID.uuidString
        }

        let page = Array(scored.dropFirst(clampedOffset).prefix(clampedLimit))
        let hasMore = clampedOffset + page.count < scored.count

        return .object([
            "query": .string(query),
            "total_matched": .int(scored.count),
            "returned": .int(page.count),
            "offset": .int(clampedOffset),
            "has_more": .bool(hasMore),
            "entries": .array(
                page.map {
                    formatEntrySummary($0.entry, includeBody: includeBody, snippet: $0.snippet)
                }
            ),
        ])
    }

    // MARK: - 4. get_entries

    func getEntries(ids: [String]) throws -> MCPJSONValue {
        guard !ids.isEmpty else { throw MCPQueryError.missingParameter("ids") }
        guard ids.count <= 50 else {
            throw MCPQueryError.invalidParameter("ids는 최대 50개까지 지정할 수 있습니다.")
        }

        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.entryID, $0) })
        var found: [MCPJSONValue] = []
        var missing: [MCPJSONValue] = []

        for rawID in ids {
            let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
            if let uuid = UUID(uuidString: trimmed), let entry = byID[uuid] {
                found.append(formatEntryFull(entry))
            } else {
                missing.append(.string(trimmed))
            }
        }

        return .object([
            "entries": .array(found),
            "missing_ids": .array(missing),
        ])
    }

    // MARK: - 5. list_prayer_topics

    func listPrayerTopics(
        status: String,
        category: String?,
        notebooks: [String],
        fromDate: Date?,
        toDate: Date?,
        query: String?,
        limit: Int
    ) throws -> MCPJSONValue {
        let normalizedStatus = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["all", "ongoing", "answered"].contains(normalizedStatus) else {
            throw MCPQueryError.invalidParameter(
                "status는 all, ongoing, answered 중 하나여야 합니다.")
        }

        let clampedLimit = max(1, min(limit, 500))
        let filteredEntries = apply(
            filter: Filter(notebooks: notebooks, fromDate: fromDate, toDate: toDate),
            to: entries
        )
        let categoryNorm = category.map(Self.normalize).flatMap { $0.isEmpty ? nil : $0 }
        let queryTerms =
            query?
            .split(whereSeparator: \.isWhitespace)
            .map { Self.normalize(String($0)) }
            .filter { !$0.isEmpty } ?? []

        var matched: [(topic: MCPPrayerTopicPayload, entry: MirroredMCPEntry)] = []
        for entry in filteredEntries {
            guard let topics = entry.details.prayerTopics, !topics.isEmpty else { continue }
            for topic in topics {
                if normalizedStatus != "all" && topic.status.lowercased() != normalizedStatus {
                    continue
                }
                if let categoryNorm, Self.normalize(topic.category ?? "") != categoryNorm {
                    continue
                }
                if !queryTerms.isEmpty {
                    let haystack = Self.normalize(
                        [
                            topic.text,
                            topic.memo ?? "",
                            topic.category ?? "",
                            topic.answerNote ?? "",
                            entry.title,
                        ].joined(separator: " ")
                    )
                    if !queryTerms.allSatisfy({ haystack.contains($0) }) { continue }
                }
                matched.append((topic, entry))
            }
        }

        let ongoingCount = matched.filter { $0.topic.status.lowercased() == "ongoing" }.count
        let answeredCount = matched.filter { $0.topic.status.lowercased() == "answered" }.count
        let page = Array(matched.prefix(clampedLimit))

        let topicsJSON: [MCPJSONValue] = page.map { item in
            var obj = formatPrayerTopic(item.topic)
            obj["entry_id"] = .string(item.entry.entryID.uuidString)
            obj["entry_title"] = .string(item.entry.title)
            obj["entry_occurred_at"] = .string(formatISO8601(item.entry.occurredAt))
            obj["notebook"] = item.entry.notebookName.map(MCPJSONValue.string) ?? .null
            return .object(obj)
        }

        return .object([
            "total_matched": .int(matched.count),
            "returned": .int(page.count),
            "ongoing_count": .int(ongoingCount),
            "answered_count": .int(answeredCount),
            "topics": .array(topicsJSON),
        ])
    }

    // MARK: - 6. get_journal_stats

    func getJournalStats(filter: Filter, groupBy: String) throws -> MCPJSONValue {
        let normalizedGroup = groupBy.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["month", "year"].contains(normalizedGroup) else {
            throw MCPQueryError.invalidParameter("group_by는 month 또는 year여야 합니다.")
        }

        let matched = apply(filter: filter, to: entries)
        let totalChars = matched.reduce(0) { $0 + $1.title.count + $1.body.count }
        let dates = matched.map(\.occurredAt)
        let dateRange: MCPJSONValue =
            if let earliest = dates.min(), let latest = dates.max() {
                .object([
                    "earliest": .string(formatISO8601(earliest)),
                    "latest": .string(formatISO8601(latest)),
                ])
            } else {
                .null
            }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone

        var periodCounts: [String: Int] = [:]
        var kindCounts: [String: (name: String, count: Int)] = [:]
        var nbCounts: [String: (name: String?, count: Int)] = [:]
        var totalTopics = 0
        var ongoingTopics = 0
        var answeredTopics = 0

        for entry in matched {
            let comps = calendar.dateComponents([.year, .month], from: entry.occurredAt)
            let year = comps.year ?? 0
            let month = comps.month ?? 0
            let periodKey =
                normalizedGroup == "year"
                ? String(format: "%04d", year)
                : String(format: "%04d-%02d", year, month)
            periodCounts[periodKey, default: 0] += 1

            var k = kindCounts[entry.kindID] ?? (entry.kindName, 0)
            k.count += 1
            kindCounts[entry.kindID] = k

            let nbKey = Self.notebookKey(for: entry.notebookName)
            var nb = nbCounts[nbKey] ?? (entry.notebookName, 0)
            if nb.name == nil { nb.name = entry.notebookName }
            nb.count += 1
            nbCounts[nbKey] = nb

            if let topics = entry.details.prayerTopics {
                totalTopics += topics.count
                for topic in topics {
                    if topic.status.lowercased() == "answered" {
                        answeredTopics += 1
                    } else {
                        ongoingTopics += 1
                    }
                }
            }
        }

        let byPeriod = periodCounts.keys.sorted(by: >).map { key in
            MCPJSONValue.object([
                "period": .string(key),
                "count": .int(periodCounts[key] ?? 0),
            ])
        }
        let byKind = kindCounts.sorted { lhs, rhs in
            if lhs.value.count != rhs.value.count { return lhs.value.count > rhs.value.count }
            return lhs.key < rhs.key
        }.map { kindID, info in
            MCPJSONValue.object([
                "kind_id": .string(kindID),
                "kind_name": .string(info.name),
                "count": .int(info.count),
            ])
        }
        let byNotebook = nbCounts.values.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return (lhs.name ?? "") < (rhs.name ?? "")
        }.map { info in
            MCPJSONValue.object([
                "notebook": info.name.map(MCPJSONValue.string) ?? .null,
                "count": .int(info.count),
            ])
        }

        return .object([
            "total_entries": .int(matched.count),
            "total_characters": .int(totalChars),
            "date_range": dateRange,
            "by_period": .array(byPeriod),
            "by_kind": .array(byKind),
            "by_notebook": .array(byNotebook),
            "top_tags": .array(computeTopTags(in: matched, limit: 30)),
            "prayer_summary": .object([
                "total_topics": .int(totalTopics),
                "ongoing": .int(ongoingTopics),
                "answered": .int(answeredTopics),
            ]),
        ])
    }

    // MARK: - Filter & Parsing

    struct Filter: Sendable {
        var kinds: [String] = []
        var notebooks: [String] = []
        var tags: [String] = []
        var fromDate: Date?
        var toDate: Date?
        var starredOnly: Bool = false
        var pinnedOnly: Bool = false
    }

    private func parseFilter(from args: MCPJSONValue) throws -> Filter {
        Filter(
            kinds: parseStringList(args, pluralKey: "kinds", singularKey: "kind"),
            notebooks: parseStringList(args, pluralKey: "notebooks", singularKey: "notebook"),
            tags: parseStringList(args, pluralKey: "tags", singularKey: "tag"),
            fromDate: try args["from_date"]?.stringValue.map {
                try Self.parseDate($0, field: "from_date", isEndOfDay: false, timeZone: timeZone)
            },
            toDate: try args["to_date"]?.stringValue.map {
                try Self.parseDate($0, field: "to_date", isEndOfDay: true, timeZone: timeZone)
            },
            starredOnly: args["starred_only"]?.boolValue ?? false,
            pinnedOnly: args["pinned_only"]?.boolValue ?? false
        )
    }

    private func parseStringList(
        _ args: MCPJSONValue,
        pluralKey: String,
        singularKey: String
    ) -> [String] {
        var values: [String] = []
        if let list = args[pluralKey]?.stringArrayValue { values.append(contentsOf: list) }
        if let single = args[singularKey]?.stringValue { values.append(single) }
        return values.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    private func apply(filter: Filter, to source: [MirroredMCPEntry]) -> [MirroredMCPEntry] {
        let kindTokens = Set(filter.kinds.map(Self.normalize))
        let nbTokens = Set(filter.notebooks.map(Self.normalizeNotebookToken))
        let requiredTags = filter.tags.map(Self.normalize).filter { !$0.isEmpty }

        return source.filter { entry in
            if !kindTokens.isEmpty {
                let matchesID = kindTokens.contains(Self.normalize(entry.kindID))
                let matchesName = kindTokens.contains(Self.normalize(entry.kindName))
                if !matchesID && !matchesName { return false }
            }
            if !nbTokens.isEmpty, !nbTokens.contains(Self.notebookKey(for: entry.notebookName)) {
                return false
            }
            if !requiredTags.isEmpty {
                let entryTags = Set(entry.tags.map(Self.normalize))
                if !requiredTags.allSatisfy({ entryTags.contains($0) }) { return false }
            }
            if let from = filter.fromDate, entry.occurredAt < from { return false }
            if let to = filter.toDate, entry.occurredAt > to { return false }
            if filter.starredOnly && !entry.isStarred { return false }
            if filter.pinnedOnly && !entry.isPinned { return false }
            return true
        }
    }

    // MARK: - Formatting Helpers

    private func formatEntrySummary(
        _ entry: MirroredMCPEntry,
        includeBody: Bool,
        snippet: String?
    ) -> MCPJSONValue {
        var obj: [String: MCPJSONValue] = [
            "id": .string(entry.entryID.uuidString),
            "kind_id": .string(entry.kindID),
            "kind_name": .string(entry.kindName),
            "notebook": entry.notebookName.map(MCPJSONValue.string) ?? .null,
            "title": .string(entry.title),
            "occurred_at": .string(formatISO8601(entry.occurredAt)),
            "tags": .array(entry.tags.map(MCPJSONValue.string)),
            "is_starred": .bool(entry.isStarred),
            "is_pinned": .bool(entry.isPinned),
            "details": .object(detailsSummary(entry.details)),
        ]
        if includeBody {
            obj["body"] = .string(entry.body)
        } else {
            obj["excerpt"] = .string(makeExcerpt(entry.body, maxLength: 240))
        }
        if let snippet { obj["match_snippet"] = .string(snippet) }
        return .object(obj)
    }

    private func formatEntryFull(_ entry: MirroredMCPEntry) -> MCPJSONValue {
        var detailsObj = detailsSummary(entry.details)
        if let categories = entry.details.prayerCategories, !categories.isEmpty {
            detailsObj["prayer_categories"] = .array(categories.map(MCPJSONValue.string))
        }
        if let topics = entry.details.prayerTopics, !topics.isEmpty {
            detailsObj["prayer_topics"] = .array(topics.map { .object(formatPrayerTopic($0)) })
        }

        return .object([
            "id": .string(entry.entryID.uuidString),
            "kind_id": .string(entry.kindID),
            "kind_name": .string(entry.kindName),
            "notebook": entry.notebookName.map(MCPJSONValue.string) ?? .null,
            "title": .string(entry.title),
            "body": .string(entry.body),
            "occurred_at": .string(formatISO8601(entry.occurredAt)),
            "updated_at": .string(formatISO8601(entry.entryUpdatedAt)),
            "original_time_zone": entry.originalTimeZone.map(MCPJSONValue.string) ?? .null,
            "tags": .array(entry.tags.map(MCPJSONValue.string)),
            "is_starred": .bool(entry.isStarred),
            "is_pinned": .bool(entry.isPinned),
            "details": .object(detailsObj),
        ])
    }

    private func detailsSummary(_ details: MCPEntryDetailsPayload) -> [String: MCPJSONValue] {
        var obj: [String: MCPJSONValue] = [:]
        if let ref = details.scriptureReference, !ref.isEmpty {
            obj["scripture_reference"] = .string(ref)
        }
        if let title = details.bookTitle, !title.isEmpty { obj["book_title"] = .string(title) }
        if let author = details.bookAuthor, !author.isEmpty { obj["book_author"] = .string(author) }
        if let mood = details.mood, !mood.isEmpty { obj["mood"] = .string(mood) }
        if let status = details.prayerStatus, !status.isEmpty {
            obj["prayer_status"] = .string(status)
        }
        if let answeredAt = details.answeredAt {
            obj["answered_at"] = .string(formatISO8601(answeredAt))
        }
        if let topics = details.prayerTopics, !topics.isEmpty {
            let answered = topics.filter { $0.status.lowercased() == "answered" }.count
            obj["prayer_topic_counts"] = .object([
                "ongoing": .int(topics.count - answered),
                "answered": .int(answered),
            ])
        }
        return obj
    }

    private func formatPrayerTopic(_ topic: MCPPrayerTopicPayload) -> [String: MCPJSONValue] {
        var obj: [String: MCPJSONValue] = [
            "id": .string(topic.id.uuidString),
            "text": .string(topic.text),
            "status": .string(topic.status),
        ]
        if let category = topic.category, !category.isEmpty { obj["category"] = .string(category) }
        if let memo = topic.memo, !memo.isEmpty { obj["memo"] = .string(memo) }
        if let createdAt = topic.createdAt { obj["created_at"] = .string(formatISO8601(createdAt)) }
        if let answeredAt = topic.answeredAt {
            obj["answered_at"] = .string(formatISO8601(answeredAt))
        }
        if let outcome = topic.answerOutcome, !outcome.isEmpty {
            obj["answer_outcome"] = .string(outcome)
        }
        if let note = topic.answerNote, !note.isEmpty { obj["answer_note"] = .string(note) }
        return obj
    }

    private func metadataStrings(for entry: MirroredMCPEntry) -> [String] {
        var parts = entry.tags
        if let nb = entry.notebookName { parts.append(nb) }
        if let ref = entry.details.scriptureReference { parts.append(ref) }
        if let title = entry.details.bookTitle { parts.append(title) }
        if let author = entry.details.bookAuthor { parts.append(author) }
        if let mood = entry.details.mood { parts.append(mood) }
        for topic in entry.details.prayerTopics ?? [] {
            parts.append(topic.text)
            if let memo = topic.memo { parts.append(memo) }
            if let cat = topic.category { parts.append(cat) }
            if let note = topic.answerNote { parts.append(note) }
        }
        return parts
    }

    private func buildSnippet(for entry: MirroredMCPEntry, terms: [String]) -> String {
        let sources = [entry.body] + metadataStrings(for: entry)
        for text in sources where !text.isEmpty {
            let lowered = Self.normalize(text)
            for term in terms {
                if let range = lowered.range(of: term) {
                    let matchOffset = lowered.distance(
                        from: lowered.startIndex, to: range.lowerBound)
                    let startOffset = max(0, matchOffset - 60)
                    let endOffset = min(text.count, matchOffset + term.count + 140)
                    let startIdx = text.index(
                        text.startIndex, offsetBy: min(startOffset, text.count))
                    let endIdx = text.index(text.startIndex, offsetBy: min(endOffset, text.count))
                    var slice = String(text[startIdx..<endIdx])
                        .replacingOccurrences(of: "\n", with: " ")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if startOffset > 0 { slice = "…" + slice }
                    if endOffset < text.count { slice += "…" }
                    return slice
                }
            }
        }
        return makeExcerpt(entry.body, maxLength: 200)
    }

    private func makeExcerpt(_ body: String, maxLength: Int) -> String {
        let collapsed = body.replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > maxLength else { return collapsed }
        let idx = collapsed.index(collapsed.startIndex, offsetBy: maxLength)
        return String(collapsed[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private func computeTopTags(in source: [MirroredMCPEntry], limit: Int) -> [MCPJSONValue] {
        var counts: [String: Int] = [:]
        for entry in source {
            for tag in entry.tags { counts[tag, default: 0] += 1 }
        }
        return counts.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }.prefix(limit).map { .object(["tag": .string($0.key), "count": .int($0.value)]) }
    }

    private func formatISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    static func parseDate(
        _ raw: String,
        field: String,
        isEndOfDay: Bool,
        timeZone: TimeZone
    ) throws -> Date {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw MCPQueryError.invalidParameter("\(field) 날짜가 비어 있습니다.")
        }
        if trimmed.count == 10,
            trimmed[trimmed.index(trimmed.startIndex, offsetBy: 4)] == "-",
            trimmed[trimmed.index(trimmed.startIndex, offsetBy: 7)] == "-"
        {
            let parts = trimmed.split(separator: "-")
            if parts.count == 3, let y = Int(parts[0]), let m = Int(parts[1]), let d = Int(parts[2])
            {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = timeZone
                var comps = DateComponents(year: y, month: m, day: d)
                if isEndOfDay {
                    comps.hour = 23
                    comps.minute = 59
                    comps.second = 59
                } else {
                    comps.hour = 0
                    comps.minute = 0
                    comps.second = 0
                }
                if let date = calendar.date(from: comps) {
                    return isEndOfDay ? date.addingTimeInterval(0.999) : date
                }
            }
        }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: trimmed) { return date }

        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        if let date = standard.date(from: trimmed) { return date }

        throw MCPQueryError.invalidParameter(
            "날짜 형식이 올바르지 않습니다 (\(field): \(raw)). YYYY-MM-DD 또는 ISO-8601을 사용해 주세요.")
    }

    static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }

    static func notebookKey(for name: String?) -> String {
        guard let name else { return "__none__" }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "__none__" : normalize(trimmed)
    }

    static func normalizeNotebookToken(_ token: String) -> String {
        let norm = normalize(token)
        if ["__none__", "(none)", "none", "노트북 없음", "(노트북 없음)"].contains(norm) {
            return "__none__"
        }
        return norm
    }
}

enum MCPQueryError: LocalizedError {
    case missingParameter(String)
    case invalidParameter(String)
    case unknownTool(String)

    var errorDescription: String? {
        switch self {
        case let .missingParameter(name): "필수 파라미터가 누락되었습니다: \(name)"
        case let .invalidParameter(message): message
        case let .unknownTool(name): "알 수 없는 도구입니다: \(name)"
        }
    }
}
