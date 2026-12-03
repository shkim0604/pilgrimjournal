import Foundation
import JournalDomain

public enum StoreSource: Equatable, Sendable {
    case sqlite(storeURL: URL, kindCatalogPlistURL: URL?)
    case backup(URL)

    public var description: String {
        switch self {
        case let .sqlite(storeURL, _):
            storeURL.path
        case let .backup(url):
            "backup:\(url.path)"
        }
    }
}

public enum StoreLocatorError: LocalizedError, Equatable, Sendable {
    case storeNotFound(searchedPaths: [String])
    case fileNotFound(String)

    public var errorDescription: String? {
        switch self {
        case let .storeNotFound(paths):
            let list = paths.joined(separator: ", ")
            return
                "Pilgrim Journal 저장소(Canonical.store)를 찾을 수 없습니다. "
                + "--store 또는 --backup 옵션으로 경로를 지정해 주세요. (탐색 경로: \(list))"
        case let .fileNotFound(path):
            return "지정한 경로를 찾을 수 없습니다: \(path)"
        }
    }
}

public struct PilgrimStoreLocator: Sendable {
    public static let defaultContainerBundleIDs = [
        "com.dhouse.PilgrimJournal",
        "com.dhouse.PilgrimJournal.debug",
    ]

    private let homeDirectory: URL

    public static var defaultHomeDirectory: URL {
        #if os(macOS)
        FileManager.default.homeDirectoryForCurrentUser
        #else
        URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        #endif
    }

    public init(homeDirectory: URL = PilgrimStoreLocator.defaultHomeDirectory) {
        self.homeDirectory = homeDirectory
    }

    /// Resolves a store source from explicit CLI/env paths, or auto-discovers the most recent
    /// Pilgrim Journal store on this Mac.
    public func resolve(
        explicitStorePath: String? = nil,
        explicitBackupPath: String? = nil
    ) throws -> StoreSource {
        let fm = FileManager.default

        if let backupPath = normalizedPath(explicitBackupPath) {
            let url = URL(fileURLWithPath: backupPath)
            guard fm.fileExists(atPath: url.path) else {
                throw StoreLocatorError.fileNotFound(url.path)
            }
            return .backup(url)
        }

        if let storePath = normalizedPath(explicitStorePath) {
            let url = URL(fileURLWithPath: storePath)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
                throw StoreLocatorError.fileNotFound(url.path)
            }
            if !isDirectory.boolValue {
                return .sqlite(
                    storeURL: url,
                    kindCatalogPlistURL: inferKindCatalogPlist(forStoreURL: url)
                )
            }
            if let discovered = bestStore(underRoot: url) {
                return discovered
            }
            throw StoreLocatorError.storeNotFound(searchedPaths: [url.path])
        }

        let roots = defaultCandidateRoots()
        for root in roots {
            if let discovered = bestStore(underRoot: root) {
                return discovered
            }
        }
        throw StoreLocatorError.storeNotFound(searchedPaths: roots.map(\.path))
    }

    public func defaultCandidateRoots() -> [URL] {
        var roots: [URL] = Self.defaultContainerBundleIDs.map { bundleID in
            homeDirectory
                .appending(path: "Library/Containers/\(bundleID)/Data/Library/Application Support")
                .appending(path: "PilgrimJournal")
        }
        roots.append(
            homeDirectory
                .appending(path: "Library/Application Support/PilgrimJournal")
        )
        return roots
    }

    /// Finds the best `Canonical.store` under a root directory (direct file, `Accounts/...`, or
    /// legacy store), preferring `icloud-*` scopes and most recently modified store/WAL.
    public func bestStore(underRoot root: URL) -> StoreSource? {
        let fm = FileManager.default
        let directStore = root.appending(path: "Canonical.store")
        var candidates: [(url: URL, isICloud: Bool, mtime: Date)] = []

        let accountsDir = root.appending(path: "Accounts")
        if let userDirs = try? fm.contentsOfDirectory(
            at: accountsDir,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) {
            for userDir in userDirs {
                guard
                    let scopeDirs = try? fm.contentsOfDirectory(
                        at: userDir,
                        includingPropertiesForKeys: [.isDirectoryKey],
                        options: [.skipsHiddenFiles]
                    )
                else { continue }
                for scopeDir in scopeDirs {
                    let storeURL = scopeDir.appending(path: "Canonical.store")
                    if fm.fileExists(atPath: storeURL.path) {
                        let isICloud = scopeDir.lastPathComponent.hasPrefix("icloud-")
                        candidates.append(
                            (storeURL, isICloud, latestModificationDate(forStoreURL: storeURL))
                        )
                    }
                }
            }
        }

        if fm.fileExists(atPath: directStore.path) {
            candidates.append(
                (directStore, false, latestModificationDate(forStoreURL: directStore))
            )
        }

        guard
            let winner = candidates.sorted(by: { lhs, rhs in
                if lhs.isICloud != rhs.isICloud { return lhs.isICloud && !rhs.isICloud }
                if lhs.mtime != rhs.mtime { return lhs.mtime > rhs.mtime }
                return lhs.url.path < rhs.url.path
            }).first
        else {
            return nil
        }

        return .sqlite(
            storeURL: winner.url,
            kindCatalogPlistURL: inferKindCatalogPlist(forStoreURL: winner.url)
        )
    }

    /// Infers the UserDefaults plist that stores `KindCatalog` for an account-scoped store:
    /// `<dataRoot>/Library/Application Support/PilgrimJournal/Accounts/<userHash>/<dirName>/Canonical.store`
    /// → `<dataRoot>/Library/Preferences/PilgrimJournal.<userHash>.<dirName>.plist`.
    public func inferKindCatalogPlist(forStoreURL storeURL: URL) -> URL? {
        let standardized = storeURL.standardizedFileURL
        let scopeDir = standardized.deletingLastPathComponent()
        let userDir = scopeDir.deletingLastPathComponent()
        let accountsDir = userDir.deletingLastPathComponent()
        guard accountsDir.lastPathComponent == "Accounts" else { return nil }

        let dirName = scopeDir.lastPathComponent
        let userHash = userDir.lastPathComponent
        let suiteName = "PilgrimJournal.\(userHash).\(dirName)"

        // accountsDir -> PilgrimJournal -> Application Support -> Library
        let pilgrimDir = accountsDir.deletingLastPathComponent()
        let appSupportDir = pilgrimDir.deletingLastPathComponent()
        let libraryDir = appSupportDir.deletingLastPathComponent()

        let candidates = [
            libraryDir.appending(path: "Preferences/\(suiteName).plist"),
            homeDirectory.appending(path: "Library/Preferences/\(suiteName).plist"),
        ]
        let fm = FileManager.default
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    public static func loadKindCatalog(fromPlistURL plistURL: URL?) -> KindCatalog {
        guard let plistURL,
            let dict = NSDictionary(contentsOf: plistURL),
            let data = dict["journal-kind-catalog"] as? Data
        else {
            return KindCatalog()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(KindCatalog.self, from: data)) ?? KindCatalog()
    }

    private func latestModificationDate(forStoreURL storeURL: URL) -> Date {
        let fm = FileManager.default
        let walURL = URL(fileURLWithPath: storeURL.path + "-wal")
        let dates = [storeURL, walURL].compactMap { url -> Date? in
            let attrs = try? fm.attributesOfItem(atPath: url.path)
            return attrs?[.modificationDate] as? Date
        }
        return dates.max() ?? .distantPast
    }

    private func normalizedPath(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return (trimmed as NSString).expandingTildeInPath
    }
}
