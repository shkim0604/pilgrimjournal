import Foundation
import JournalDomain

/// Resolves user-supplied kind tokens (built-in IDs, Korean names, or custom catalog names)
/// into canonical `JournalKind` values.
public struct KindResolver: Sendable {
    private let catalog: KindCatalog
    private let lookup: [String: JournalKind]

    public init(catalog: KindCatalog) {
        self.catalog = catalog
        var map: [String: JournalKind] = [:]

        for builtIn in BuiltInKind.allCases {
            let kind = JournalKind(id: builtIn.rawValue)
            map[Self.normalize(builtIn.rawValue)] = kind
            map[Self.normalize(builtIn.defaultName)] = kind
        }

        for def in catalog.allDefinitions {
            map[Self.normalize(def.kind.id)] = def.kind
            map[Self.normalize(def.name)] = def.kind
        }

        self.lookup = map
    }

    public func resolve(_ token: String) -> JournalKind? {
        let key = Self.normalize(token)
        guard !key.isEmpty else { return nil }
        return lookup[key]
    }

    public func displayName(for kind: JournalKind) -> String {
        catalog.definition(for: kind).name
    }

    public static func normalize(_ value: String) -> String {
        value.trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
}

/// Server-level allow/deny filter enforced before any MCP tool inspects entries.
public struct AccessPolicy: Equatable, Sendable {
    public static let noneNotebookSentinels: Set<String> = [
        "__none__",
        "(none)",
        "none",
        "노트북 없음",
        "(노트북 없음)",
    ]

    public var allowedKinds: [String]?
    public var deniedKinds: [String]
    public var allowedNotebooks: [String]?
    public var deniedNotebooks: [String]

    public init(
        allowedKinds: [String]? = nil,
        deniedKinds: [String] = [],
        allowedNotebooks: [String]? = nil,
        deniedNotebooks: [String] = []
    ) {
        self.allowedKinds = allowedKinds?.isEmpty == true ? nil : allowedKinds
        self.deniedKinds = deniedKinds
        self.allowedNotebooks = allowedNotebooks?.isEmpty == true ? nil : allowedNotebooks
        self.deniedNotebooks = deniedNotebooks
    }

    public static let unrestricted = AccessPolicy()

    public var isUnrestricted: Bool {
        allowedKinds == nil && deniedKinds.isEmpty && allowedNotebooks == nil
            && deniedNotebooks.isEmpty
    }

    public func filter(
        _ entries: [JournalEntryRecord],
        catalog: KindCatalog
    ) -> [JournalEntryRecord] {
        guard !isUnrestricted else { return entries }

        let resolver = KindResolver(catalog: catalog)
        let allowedKindSet: Set<JournalKind>? = allowedKinds.map { tokens in
            Set(
                tokens.map {
                    resolver.resolve($0)
                        ?? JournalKind(id: $0.trimmingCharacters(in: .whitespacesAndNewlines))
                })
        }
        let deniedKindSet: Set<JournalKind> = Set(
            deniedKinds.map {
                resolver.resolve($0)
                    ?? JournalKind(id: $0.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        )

        let allowedNotebookSet = allowedNotebooks.map { Set($0.map(Self.normalizeNotebookToken)) }
        let deniedNotebookSet = Set(deniedNotebooks.map(Self.normalizeNotebookToken))

        return entries.filter { entry in
            if let allowedKindSet, !allowedKindSet.contains(entry.kind) {
                return false
            }
            if deniedKindSet.contains(entry.kind) {
                return false
            }

            let notebookKey = Self.notebookKey(for: entry.notebookName)
            if let allowedNotebookSet, !allowedNotebookSet.contains(notebookKey) {
                return false
            }
            if deniedNotebookSet.contains(notebookKey) {
                return false
            }
            return true
        }
    }

    public static func notebookKey(for notebookName: String?) -> String {
        guard let name = notebookName.flatMap(NotebookTagCodec.normalizedName) else {
            return "__none__"
        }
        return KindResolver.normalize(name)
    }

    public static func normalizeNotebookToken(_ token: String) -> String {
        let normalized = KindResolver.normalize(token)
        if noneNotebookSentinels.contains(normalized) {
            return "__none__"
        }
        return normalized
    }
}
