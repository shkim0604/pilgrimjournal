import Foundation
import JournalDomain

public enum QueryServiceError: LocalizedError, Equatable, Sendable {
    case invalidDate(field: String, value: String)
    case missingParameter(String)
    case invalidParameter(String)

    public var errorDescription: String? {
        switch self {
        case let .invalidDate(field, value):
            "날짜 형식이 올바르지 않습니다 (\(field): \(value)). YYYY-MM-DD 또는 ISO-8601 형식을 사용해 주세요."
        case let .missingParameter(name):
            "필수 파라미터가 누락되었습니다: \(name)"
        case let .invalidParameter(message):
            "잘못된 파라미터입니다: \(message)"
        }
    }
}

public struct EntryFilter: Equatable, Sendable {
    public var kinds: [String]
    public var notebooks: [String]
    public var tags: [String]
    public var fromDate: Date?
    public var toDate: Date?
    public var starredOnly: Bool
    public var pinnedOnly: Bool

    public init(
        kinds: [String] = [],
        notebooks: [String] = [],
        tags: [String] = [],
        fromDate: Date? = nil,
        toDate: Date? = nil,
        starredOnly: Bool = false,
        pinnedOnly: Bool = false
    ) {
        self.kinds = kinds
        self.notebooks = notebooks
        self.tags = tags
        self.fromDate = fromDate
        self.toDate = toDate
        self.starredOnly = starredOnly
        self.pinnedOnly = pinnedOnly
    }
}

public struct JournalQueryService: Sendable {
    private let snapshot: JournalSnapshot
    private let policy: AccessPolicy
    private let entries: [JournalEntryRecord]
    private let resolver: KindResolver
    private let timeZone: TimeZone

    public init(
        snapshot: JournalSnapshot,
        policy: AccessPolicy = .unrestricted,
        timeZone: TimeZone = .current
    ) {
        self.snapshot = snapshot
        self.policy = policy
        self.entries = policy.filter(snapshot.entries, catalog: snapshot.kindCatalog)
        self.resolver = KindResolver(catalog: snapshot.kindCatalog)
        self.timeZone = timeZone
    }

    // MARK: - 1. list_catalog

    public func listCatalog(includeEmptyKinds: Bool = false) -> JSONValue {
        let dates = entries.map(\.occurredAt)
        let dateRange: JSONValue =
            if let earliest = dates.min(), let latest = dates.max() {
                .object([
                    "earliest": .string(formatISO8601(earliest)),
                    "latest": .string(formatISO8601(latest)),
                ])
            } else {
                .null
            }

        var kindBuckets: [JournalKind: [JournalEntryRecord]] = [:]
        for entry in entries {
            kindBuckets[entry.kind, default: []].append(entry)
        }

        var orderedKinds: [JournalKind] = snapshot.kindCatalog.activeKinds.map(\.kind)
        for kind in kindBuckets.keys where !orderedKinds.contains(kind) {
            orderedKinds.append(kind)
        }

        let kindsJSON: [JSONValue] = orderedKinds.compactMap { kind in
            let bucket = kindBuckets[kind] ?? []
            if !includeEmptyKinds && bucket.isEmpty { return nil }
            let bucketDates = bucket.map(\.occurredAt)
            var item: [String: JSONValue] = [
                "id": .string(kind.id),
                "name": .string(resolver.displayName(for: kind)),
                "entry_count": .int(bucket.count),
            ]
            if let earliest = bucketDates.min(), let latest = bucketDates.max() {
                item["earliest"] = .string(formatISO8601(earliest))
                item["latest"] = .string(formatISO8601(latest))
            }
            return .object(item)
        }

        var notebookBuckets: [String: (displayName: String?, entries: [JournalEntryRecord])] = [:]
        for entry in entries {
            let key = AccessPolicy.notebookKey(for: entry.notebookName)
            var existing = notebookBuckets[key] ?? (entry.notebookName, [])
            if existing.displayName == nil { existing.displayName = entry.notebookName }
            existing.entries.append(entry)
            notebookBuckets[key] = existing
        }

        let notebooksJSON: [JSONValue] = notebookBuckets.values
            .sorted { lhs, rhs in
                if lhs.entries.count != rhs.entries.count {
                    return lhs.entries.count > rhs.entries.count
                }
                return (lhs.displayName ?? "") < (rhs.displayName ?? "")
            }
            .map { bucket in
                let kindNames = Array(
                    Set(bucket.entries.map { resolver.displayName(for: $0.kind) })
                ).sorted()
                let bucketDates = bucket.entries.map(\.occurredAt)
                var item: [String: JSONValue] = [
                    "name": bucket.displayName.map(JSONValue.string) ?? .null,
                    "entry_count": .int(bucket.entries.count),
                    "kinds": .array(kindNames.map(JSONValue.string)),
                ]
                if let earliest = bucketDates.min(), let latest = bucketDates.max() {
                    item["earliest"] = .string(formatISO8601(earliest))
                    item["latest"] = .string(formatISO8601(latest))
                }
                return .object(item)
            }

        let topTags = computeTopTags(in: entries, limit: 50)

        var scopeDict: [String: JSONValue] = [
            "unrestricted": .bool(policy.isUnrestricted)
        ]
        if let allowedKinds = policy.allowedKinds {
            scopeDict["allowed_kinds"] = .array(allowedKinds.map(JSONValue.string))
        }
        if !policy.deniedKinds.isEmpty {
            scopeDict["denied_kinds"] = .array(policy.deniedKinds.map(JSONValue.string))
        }
        if let allowedNotebooks = policy.allowedNotebooks {
            scopeDict["allowed_notebooks"] = .array(allowedNotebooks.map(JSONValue.string))
        }
        if !policy.deniedNotebooks.isEmpty {
            scopeDict["denied_notebooks"] = .array(policy.deniedNotebooks.map(JSONValue.string))
        }

        return .object([
            "scope": .object(scopeDict),
            "total_entries": .int(entries.count),
            "date_range": dateRange,
            "kinds": .array(kindsJSON),
            "notebooks": .array(notebooksJSON),
            "top_tags": .array(topTags),
        ])
    }

    // MARK: - 2. list_entries

    public func listEntries(
        filter: EntryFilter = EntryFilter(),
        sortAscending: Bool = false,
        includeBody: Bool = false,
        limit: Int = 30,
        offset: Int = 0
    ) -> JSONValue {
        let clampedLimit = max(1, min(limit, 200))
        let clampedOffset = max(0, offset)

        var matched = apply(filter: filter, to: entries)
        if sortAscending {
            matched.reverse()
        }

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

    public func searchEntries(
        query: String,
        filter: EntryFilter = EntryFilter(),
        includeBody: Bool = false,
        limit: Int = 20,
        offset: Int = 0
    ) throws -> JSONValue {
        let terms =
            query
            .split(whereSeparator: \.isWhitespace)
            .map { KindResolver.normalize(String($0)) }
            .filter { !$0.isEmpty }
        guard !terms.isEmpty else {
            throw QueryServiceError.missingParameter("query")
        }

        let clampedLimit = max(1, min(limit, 100))
        let clampedOffset = max(0, offset)
        let candidates = apply(filter: filter, to: entries)

        var scored: [(entry: JournalEntryRecord, score: Int, snippet: String)] = []
        for entry in candidates {
            let titleNorm = KindResolver.normalize(entry.title)
            let metaParts = metadataStrings(for: entry)
            let metaJoined = KindResolver.normalize(metaParts.joined(separator: " "))
            let bodyNorm = KindResolver.normalize(entry.body)
            let combined = "\(titleNorm) \(metaJoined) \(bodyNorm)"

            guard terms.allSatisfy({ combined.contains($0) }) else { continue }

            var score = 0
            for term in terms {
                if titleNorm.contains(term) { score += 10 }
                if metaJoined.contains(term) { score += 5 }
                if bodyNorm.contains(term) { score += 1 }
            }

            let snippet = buildSnippet(for: entry, terms: terms)
            scored.append((entry, score, snippet))
        }

        scored.sort { lhs, rhs in
            if lhs.score != rhs.score { return lhs.score > rhs.score }
            if lhs.entry.occurredAt != rhs.entry.occurredAt {
                return lhs.entry.occurredAt > rhs.entry.occurredAt
            }
            return lhs.entry.id.uuidString < rhs.entry.id.uuidString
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

    public func getEntries(ids: [String]) throws -> JSONValue {
        guard !ids.isEmpty else {
            throw QueryServiceError.missingParameter("ids")
        }
        guard ids.count <= 50 else {
            throw QueryServiceError.invalidParameter("ids는 최대 50개까지 지정할 수 있습니다.")
        }

        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        var found: [JSONValue] = []
        var missing: [JSONValue] = []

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

    public func listPrayerTopics(
        status: String = "all",
        category: String? = nil,
        notebooks: [String] = [],
        fromDate: Date? = nil,
        toDate: Date? = nil,
        query: String? = nil,
        limit: Int = 100
    ) throws -> JSONValue {
        let normalizedStatus = status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["all", "ongoing", "answered"].contains(normalizedStatus) else {
            throw QueryServiceError.invalidParameter(
                "status는 all, ongoing, answered 중 하나여야 합니다."
            )
        }

        let clampedLimit = max(1, min(limit, 500))
        let filter = EntryFilter(
            notebooks: notebooks,
            fromDate: fromDate,
            toDate: toDate
        )
        let filteredEntries = apply(filter: filter, to: entries)

        let categoryNorm = category.map(KindResolver.normalize).flatMap { $0.isEmpty ? nil : $0 }
        let queryTerms =
            query?
            .split(whereSeparator: \.isWhitespace)
            .map { KindResolver.normalize(String($0)) }
            .filter { !$0.isEmpty } ?? []

        var matched: [(topic: PrayerTopic, entry: JournalEntryRecord)] = []
        for entry in filteredEntries {
            guard let topics = entry.details.prayerTopics, !topics.isEmpty else { continue }
            for topic in topics {
                if normalizedStatus == "ongoing" && topic.status != .ongoing { continue }
                if normalizedStatus == "answered" && topic.status != .answered { continue }
                if let categoryNorm {
                    let topicCat = KindResolver.normalize(topic.category ?? "")
                    if topicCat != categoryNorm { continue }
                }
                if !queryTerms.isEmpty {
                    let haystack = KindResolver.normalize(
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

        let ongoingCount = matched.filter { $0.topic.status == .ongoing }.count
        let answeredCount = matched.filter { $0.topic.status == .answered }.count
        let page = Array(matched.prefix(clampedLimit))

        let topicsJSON: [JSONValue] = page.map { item in
            var obj = formatPrayerTopic(item.topic)
            obj["entry_id"] = .string(item.entry.id.uuidString)
            obj["entry_title"] = .string(item.entry.title)
            obj["entry_occurred_at"] = .string(formatISO8601(item.entry.occurredAt))
            obj["notebook"] = item.entry.notebookName.map(JSONValue.string) ?? .null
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

    public func getJournalStats(
        filter: EntryFilter = EntryFilter(),
        groupBy: String = "month"
    ) throws -> JSONValue {
        let normalizedGroup = groupBy.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard ["month", "year"].contains(normalizedGroup) else {
            throw QueryServiceError.invalidParameter("group_by는 month 또는 year여야 합니다.")
        }

        let matched = apply(filter: filter, to: entries)
        let totalChars = matched.reduce(0) { $0 + $1.title.count + $1.body.count }
        let dates = matched.map(\.occurredAt)
        let dateRange: JSONValue =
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
        var kindCounts: [JournalKind: Int] = [:]
        var notebookCounts: [String: (displayName: String?, count: Int)] = [:]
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
            kindCounts[entry.kind, default: 0] += 1

            let nbKey = AccessPolicy.notebookKey(for: entry.notebookName)
            var nb = notebookCounts[nbKey] ?? (entry.notebookName, 0)
            if nb.displayName == nil { nb.displayName = entry.notebookName }
            nb.count += 1
            notebookCounts[nbKey] = nb

            if let topics = entry.details.prayerTopics {
                totalTopics += topics.count
                for topic in topics {
                    if topic.status == .answered {
                        answeredTopics += 1
                    } else {
                        ongoingTopics += 1
                    }
                }
            }
        }

        let byPeriod = periodCounts.keys.sorted(by: >).map { key in
            JSONValue.object([
                "period": .string(key),
                "count": .int(periodCounts[key] ?? 0),
            ])
        }

        let byKind = kindCounts.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key.id < rhs.key.id
        }.map { kind, count in
            JSONValue.object([
                "kind_id": .string(kind.id),
                "kind_name": .string(resolver.displayName(for: kind)),
                "count": .int(count),
            ])
        }

        let byNotebook = notebookCounts.values.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return (lhs.displayName ?? "") < (rhs.displayName ?? "")
        }.map { item in
            JSONValue.object([
                "notebook": item.displayName.map(JSONValue.string) ?? .null,
                "count": .int(item.count),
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

    // MARK: - Date Parsing

    public static func parseDate(
        _ raw: String,
        field: String,
        isEndOfDay: Bool,
        timeZone: TimeZone = .current
    ) throws -> Date {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw QueryServiceError.invalidDate(field: field, value: raw)
        }

        // Date-only YYYY-MM-DD
        if trimmed.count == 10, trimmed[trimmed.index(trimmed.startIndex, offsetBy: 4)] == "-",
            trimmed[trimmed.index(trimmed.startIndex, offsetBy: 7)] == "-"
        {
            let parts = trimmed.split(separator: "-")
            if parts.count == 3,
                let year = Int(parts[0]),
                let month = Int(parts[1]),
                let day = Int(parts[2])
            {
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = timeZone
                var comps = DateComponents(year: year, month: month, day: day)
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

        throw QueryServiceError.invalidDate(field: field, value: raw)
    }

    // MARK: - Helpers

    private func apply(filter: EntryFilter, to source: [JournalEntryRecord]) -> [JournalEntryRecord]
    {
        let kindSet: Set<JournalKind>? =
            filter.kinds.isEmpty
            ? nil
            : Set(
                filter.kinds.map {
                    resolver.resolve($0)
                        ?? JournalKind(id: $0.trimmingCharacters(in: .whitespacesAndNewlines))
                }
            )
        let notebookSet: Set<String>? =
            filter.notebooks.isEmpty
            ? nil
            : Set(filter.notebooks.map(AccessPolicy.normalizeNotebookToken))
        let requiredTags = filter.tags.map(KindResolver.normalize).filter { !$0.isEmpty }

        return source.filter { entry in
            if let kindSet, !kindSet.contains(entry.kind) { return false }
            if let notebookSet,
                !notebookSet.contains(AccessPolicy.notebookKey(for: entry.notebookName))
            {
                return false
            }
            if !requiredTags.isEmpty {
                let entryTags = Set(entry.visibleTags.map(KindResolver.normalize))
                if !requiredTags.allSatisfy({ entryTags.contains($0) }) { return false }
            }
            if let from = filter.fromDate, entry.occurredAt < from { return false }
            if let to = filter.toDate, entry.occurredAt > to { return false }
            if filter.starredOnly && !entry.isStarred { return false }
            if filter.pinnedOnly && !entry.isPinned { return false }
            return true
        }
    }

    private func formatEntrySummary(
        _ entry: JournalEntryRecord,
        includeBody: Bool,
        snippet: String?
    ) -> JSONValue {
        var obj: [String: JSONValue] = [
            "id": .string(entry.id.uuidString),
            "kind_id": .string(entry.kind.id),
            "kind_name": .string(resolver.displayName(for: entry.kind)),
            "notebook": entry.notebookName.map(JSONValue.string) ?? .null,
            "title": .string(entry.title),
            "occurred_at": .string(formatISO8601(entry.occurredAt)),
            "tags": .array(entry.visibleTags.map(JSONValue.string)),
            "is_starred": .bool(entry.isStarred),
            "is_pinned": .bool(entry.isPinned),
            "details": formatDetailsSummary(entry.details),
        ]

        if includeBody {
            obj["body"] = .string(entry.body)
        } else {
            obj["excerpt"] = .string(makeExcerpt(entry.body, maxLength: 240))
        }
        if let snippet {
            obj["match_snippet"] = .string(snippet)
        }
        return .object(obj)
    }

    private func formatEntryFull(_ entry: JournalEntryRecord) -> JSONValue {
        var detailsObj = detailsSummaryDictionary(entry.details)
        if let categories = entry.details.prayerCategories, !categories.isEmpty {
            detailsObj["prayer_categories"] = .array(categories.map(JSONValue.string))
        }
        if let topics = entry.details.prayerTopics, !topics.isEmpty {
            detailsObj["prayer_topics"] = .array(topics.map { .object(formatPrayerTopic($0)) })
        }

        return .object([
            "id": .string(entry.id.uuidString),
            "kind_id": .string(entry.kind.id),
            "kind_name": .string(resolver.displayName(for: entry.kind)),
            "notebook": entry.notebookName.map(JSONValue.string) ?? .null,
            "title": .string(entry.title),
            "body": .string(entry.body),
            "occurred_at": .string(formatISO8601(entry.occurredAt)),
            "updated_at": .string(formatISO8601(entry.updatedAt)),
            "original_time_zone": entry.originalTimeZone.map(JSONValue.string) ?? .null,
            "tags": .array(entry.visibleTags.map(JSONValue.string)),
            "is_starred": .bool(entry.isStarred),
            "is_pinned": .bool(entry.isPinned),
            "details": .object(detailsObj),
        ])
    }

    private func formatDetailsSummary(_ details: EntryDetails) -> JSONValue {
        .object(detailsSummaryDictionary(details))
    }

    private func detailsSummaryDictionary(_ details: EntryDetails) -> [String: JSONValue] {
        var obj: [String: JSONValue] = [:]
        if let ref = details.scriptureReference, !ref.isEmpty {
            obj["scripture_reference"] = .string(ref)
        }
        if let title = details.bookTitle, !title.isEmpty {
            obj["book_title"] = .string(title)
        }
        if let author = details.bookAuthor, !author.isEmpty {
            obj["book_author"] = .string(author)
        }
        if let mood = details.mood, !mood.isEmpty {
            obj["mood"] = .string(mood)
        }
        if let status = details.prayerStatus {
            obj["prayer_status"] = .string(status.rawValue)
        }
        if let answeredAt = details.answeredAt {
            obj["answered_at"] = .string(formatISO8601(answeredAt))
        }
        if let counts = details.prayerTopicCounts {
            obj["prayer_topic_counts"] = .object([
                "ongoing": .int(counts.ongoing),
                "answered": .int(counts.answered),
            ])
        }
        return obj
    }

    private func formatPrayerTopic(_ topic: PrayerTopic) -> [String: JSONValue] {
        var obj: [String: JSONValue] = [
            "id": .string(topic.id.uuidString),
            "text": .string(topic.text),
            "status": .string(topic.status.rawValue),
        ]
        if let category = topic.category, !category.isEmpty {
            obj["category"] = .string(category)
        }
        if let memo = topic.memo, !memo.isEmpty {
            obj["memo"] = .string(memo)
        }
        if let createdAt = topic.createdAt {
            obj["created_at"] = .string(formatISO8601(createdAt))
        }
        if let answeredAt = topic.answeredAt {
            obj["answered_at"] = .string(formatISO8601(answeredAt))
        }
        if let outcome = topic.answerOutcome {
            obj["answer_outcome"] = .string(outcome.rawValue)
        }
        if let answerNote = topic.answerNote, !answerNote.isEmpty {
            obj["answer_note"] = .string(answerNote)
        }
        return obj
    }

    private func metadataStrings(for entry: JournalEntryRecord) -> [String] {
        var parts = entry.visibleTags
        if let notebook = entry.notebookName { parts.append(notebook) }
        if let ref = entry.details.scriptureReference { parts.append(ref) }
        if let title = entry.details.bookTitle { parts.append(title) }
        if let author = entry.details.bookAuthor { parts.append(author) }
        if let mood = entry.details.mood { parts.append(mood) }
        for topic in entry.details.prayerTopics ?? [] {
            parts.append(topic.text)
            if let memo = topic.memo { parts.append(memo) }
            if let category = topic.category { parts.append(category) }
            if let answerNote = topic.answerNote { parts.append(answerNote) }
        }
        return parts
    }

    private func buildSnippet(for entry: JournalEntryRecord, terms: [String]) -> String {
        let sources = [entry.body] + metadataStrings(for: entry)
        for text in sources where !text.isEmpty {
            let lowered = text.folding(
                options: [.caseInsensitive, .diacriticInsensitive],
                locale: .current
            )
            for term in terms {
                if let range = lowered.range(of: term) {
                    let matchOffset = lowered.distance(
                        from: lowered.startIndex, to: range.lowerBound)
                    let startOffset = max(0, matchOffset - 60)
                    let endOffset = min(text.count, matchOffset + term.count + 140)
                    let startIdx = text.index(
                        text.startIndex,
                        offsetBy: min(startOffset, text.count)
                    )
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
        let collapsed =
            body
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard collapsed.count > maxLength else { return collapsed }
        let idx = collapsed.index(collapsed.startIndex, offsetBy: maxLength)
        return String(collapsed[..<idx]).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
    }

    private func computeTopTags(in source: [JournalEntryRecord], limit: Int) -> [JSONValue] {
        var counts: [String: Int] = [:]
        for entry in source {
            for tag in entry.visibleTags {
                counts[tag, default: 0] += 1
            }
        }
        return counts.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            return lhs.key < rhs.key
        }.prefix(limit).map { tag, count in
            .object([
                "tag": .string(tag),
                "count": .int(count),
            ])
        }
    }

    private func formatISO8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = timeZone
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
