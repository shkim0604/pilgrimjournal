#if canImport(XCTest)
import Foundation
import JournalData
import JournalDomain
@testable import PilgrimJournal
import XCTest

@MainActor
final class JournalSessionControllerTests: XCTestCase {
    func testUnresolvableRootIsReportedInsteadOfOpeningAStore() async {
        let controller = JournalSessionController(
            rootURLProvider: {
                throw NSError(
                    domain: "test",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Application Support 없음"]
                )
            },
            cloudKitContainerIdentifier: nil
        )

        await controller.activate(appleUserIdentifier: "apple-user")

        XCTAssertNil(controller.appModel)
        XCTAssertNil(controller.activeScope)
        XCTAssertTrue(controller.errorMessage?.contains("Application Support 없음") == true)
    }

    // The error screen's retry calls activate again; a root that resolves on
    // the second try must open the journal.
    func testRetryResolvesTheRootAgainAfterAFailure() async throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "journal-retry-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        var attempts = 0
        let controller = JournalSessionController(
            rootURLProvider: {
                attempts += 1
                // Fails at launch (init) and on the first activate, then recovers.
                if attempts <= 2 { throw CocoaError(.fileNoSuchFile) }
                return root
            },
            cloudKitContainerIdentifier: nil
        )

        await controller.activate(appleUserIdentifier: "apple-user")
        XCTAssertNil(controller.appModel)
        XCTAssertNotNil(controller.errorMessage)

        await controller.activate(appleUserIdentifier: "apple-user")
        XCTAssertNotNil(controller.appModel)
        XCTAssertNil(controller.errorMessage)
        XCTAssertEqual(attempts, 3)
    }

    func testLocalRecordsRequireConfirmationBeforeMovingToICloud() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(
            path: "journal-session-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let root = parent.appending(path: "PilgrimJournal", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: parent) }
        var location = JournalStorageLocation.localOnly
        let controller = JournalSessionController(
            rootURL: root,
            cloudKitContainerIdentifier: nil,
            storageLocationProvider: { location },
            requiresVerifiedCloudIdentity: false
        )

        await controller.activate(appleUserIdentifier: "apple-user")
        let localModel = try XCTUnwrap(controller.appModel)
        let original = try localModel.repository.save(
            JournalEntryDraft(kind: .memo, title: "로컬 기록"),
            deviceID: "iPhone",
            at: Date(timeIntervalSince1970: 10)
        )
        let localRoot = localModel.paths.root

        location = .iCloud(accountHash: "icloud-account-a")
        await controller.activate(
            appleUserIdentifier: "apple-user",
            forceRefresh: true
        )

        let pending = try XCTUnwrap(controller.pendingMigration)
        XCTAssertEqual(pending.entryCount, 1)
        XCTAssertEqual(controller.activeScope?.storageLocation, .localOnly)
        XCTAssertEqual(controller.appModel?.paths.root, localRoot)
        XCTAssertEqual(controller.appModel?.entries.first?.id, original.id)

        let result = try XCTUnwrap(controller.confirmPendingMigration())
        XCTAssertEqual(result.migratedEntries, 1)
        XCTAssertEqual(
            controller.activeScope?.storageLocation,
            .iCloud(accountHash: "icloud-account-a")
        )
        XCTAssertNotEqual(controller.appModel?.paths.root, localRoot)
        XCTAssertEqual(controller.appModel?.entries.first?.id, original.id)
        XCTAssertNil(controller.pendingMigration)
    }

    func testMigrationToICloudCarriesTheKindCatalog() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(
            path: "journal-kind-migration-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let root = parent.appending(path: "PilgrimJournal", directoryHint: .isDirectory)
        // Each scope keeps its kind catalog in a named defaults suite; a
        // unique user keeps this test's suites from leaking into other runs.
        let appleUser = "kind-migration-\(UUID().uuidString)"
        var suites: [String] = []
        defer {
            try? FileManager.default.removeItem(at: parent)
            for suite in suites {
                UserDefaults().removePersistentDomain(forName: suite)
            }
        }
        func suiteName(_ scope: JournalAccountScope?) throws -> String {
            let scope = try XCTUnwrap(scope)
            return "PilgrimJournal.\(scope.appleUserHash).\(scope.storageLocation.directoryName)"
        }
        var location = JournalStorageLocation.localOnly
        let controller = JournalSessionController(
            rootURL: root,
            cloudKitContainerIdentifier: nil,
            storageLocationProvider: { location },
            requiresVerifiedCloudIdentity: false
        )

        await controller.activate(appleUserIdentifier: appleUser)
        suites.append(try suiteName(controller.activeScope))
        let localModel = try XCTUnwrap(controller.appModel)
        let custom = try localModel.createKind(
            name: "설교노트", colorToken: .teal, iconToken: "star")
        try localModel.deleteKind(.prayer, moveTo: .memo)
        let entry = try localModel.repository.save(
            JournalEntryDraft(kind: custom, title: "주일 설교"),
            deviceID: "iPhone",
            at: Date(timeIntervalSince1970: 10)
        )

        location = .iCloud(accountHash: "icloud-account-a")
        await controller.activate(appleUserIdentifier: appleUser, forceRefresh: true)
        suites.append(try suiteName(controller.pendingMigration?.destination))
        XCTAssertNotNil(controller.confirmPendingMigration())

        let cloudModel = try XCTUnwrap(controller.appModel)
        XCTAssertEqual(
            cloudModel.kindCatalog.creatableKinds.first { $0.kind == custom }?.name, "설교노트")
        XCTAssertFalse(cloudModel.kindCatalog.activeKinds.contains { $0.kind == .prayer })
        XCTAssertEqual(try cloudModel.repository.entry(id: entry.id)?.kind, custom)
        XCTAssertEqual(cloudModel.unknownKinds, [])
    }

    /// Deleting a kind with the default target leaves hand-written entries in
    /// 미분류; moving the local scope to iCloud must still carry them.
    func testMigrationCarriesManualEntriesMovedToUnclassified() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(
            path: "journal-unclassified-migration-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let root = parent.appending(path: "PilgrimJournal", directoryHint: .isDirectory)
        let appleUser = "unclassified-migration-\(UUID().uuidString)"
        var suites: [String] = []
        defer {
            try? FileManager.default.removeItem(at: parent)
            for suite in suites {
                UserDefaults().removePersistentDomain(forName: suite)
            }
        }
        func suiteName(_ scope: JournalAccountScope?) throws -> String {
            let scope = try XCTUnwrap(scope)
            return "PilgrimJournal.\(scope.appleUserHash).\(scope.storageLocation.directoryName)"
        }
        var location = JournalStorageLocation.localOnly
        let controller = JournalSessionController(
            rootURL: root,
            cloudKitContainerIdentifier: nil,
            storageLocationProvider: { location },
            requiresVerifiedCloudIdentity: false
        )

        await controller.activate(appleUserIdentifier: appleUser)
        suites.append(try suiteName(controller.activeScope))
        let localModel = try XCTUnwrap(controller.appModel)
        let entry = try localModel.repository.save(
            JournalEntryDraft(kind: .prayer, title: "손으로 쓴 기도"),
            deviceID: "iPhone",
            at: Date(timeIntervalSince1970: 10)
        )
        try localModel.deleteKind(.prayer, moveTo: .unclassified)
        XCTAssertEqual(try localModel.repository.entry(id: entry.id)?.kind, .unclassified)

        location = .iCloud(accountHash: "icloud-account-a")
        await controller.activate(appleUserIdentifier: appleUser, forceRefresh: true)
        suites.append(try suiteName(controller.pendingMigration?.destination))
        let result = try XCTUnwrap(controller.confirmPendingMigration())

        XCTAssertEqual(result.migratedEntries, 1)
        XCTAssertNil(controller.errorMessage)
        let cloudModel = try XCTUnwrap(controller.appModel)
        XCTAssertEqual(try cloudModel.repository.entry(id: entry.id)?.kind, .unclassified)
        XCTAssertEqual(try cloudModel.repository.entry(id: entry.id)?.title, "손으로 쓴 기도")
    }

    func testICloudAccountChangeNeverOpensPreviousCloudStore() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(
            path: "journal-account-change-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let root = parent.appending(path: "PilgrimJournal", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: parent) }
        var location = JournalStorageLocation.localOnly
        let controller = JournalSessionController(
            rootURL: root,
            cloudKitContainerIdentifier: nil,
            storageLocationProvider: { location },
            requiresVerifiedCloudIdentity: false
        )

        await controller.activate(appleUserIdentifier: "apple-user")
        let original = try XCTUnwrap(controller.appModel).repository
        let record = try original.save(
            JournalEntryDraft(kind: .diary, title: "계정 A 기록"),
            deviceID: "Mac",
            at: Date(timeIntervalSince1970: 10)
        )
        location = .iCloud(accountHash: "icloud-account-a")
        await controller.activate(
            appleUserIdentifier: "apple-user",
            forceRefresh: true
        )
        XCTAssertNotNil(controller.confirmPendingMigration())
        let firstCloudRoot = try XCTUnwrap(controller.appModel).paths.root
        XCTAssertEqual(controller.appModel?.entries.first?.id, record.id)

        location = .iCloud(accountHash: "icloud-account-b")
        await controller.activate(
            appleUserIdentifier: "apple-user",
            forceRefresh: true
        )

        let pending = try XCTUnwrap(controller.pendingMigration)
        XCTAssertEqual(
            pending.destination.storageLocation,
            .iCloud(accountHash: "icloud-account-b")
        )
        XCTAssertEqual(controller.activeScope?.storageLocation, .localOnly)
        XCTAssertNotEqual(controller.appModel?.paths.root, firstCloudRoot)

        location = .iCloud(accountHash: "icloud-account-a")
        await controller.activate(
            appleUserIdentifier: "apple-user",
            forceRefresh: true
        )
        XCTAssertNil(controller.pendingMigration)
        XCTAssertEqual(controller.appModel?.paths.root, firstCloudRoot)
        XCTAssertEqual(controller.appModel?.entries.first?.id, record.id)
    }

    func testDeactivationDropsTheOpenAccountModel() async {
        let parent = FileManager.default.temporaryDirectory.appending(
            path: "journal-deactivate-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let root = parent.appending(path: "PilgrimJournal", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: parent) }
        let controller = JournalSessionController(
            rootURL: root,
            cloudKitContainerIdentifier: nil
        )

        await controller.activate(appleUserIdentifier: "apple-user")
        XCTAssertNotNil(controller.appModel)

        controller.deactivate()

        XCTAssertNil(controller.appModel)
        XCTAssertNil(controller.activeScope)
        XCTAssertNil(controller.pendingMigration)
    }

    // A pending migration keeps the local scope open while iCloud is
    // reachable; deletion must still erase iCloud, then every scope.
    func testAccountDeletionErasesICloudEvenWhileLocalScopeIsPending() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(
            path: "journal-account-deletion-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let root = parent.appending(path: "PilgrimJournal", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: parent) }
        var location = JournalStorageLocation.localOnly
        let controller = JournalSessionController(
            rootURL: root,
            cloudKitContainerIdentifier: nil,
            storageLocationProvider: { location },
            requiresVerifiedCloudIdentity: false
        )
        await controller.activate(appleUserIdentifier: "apple-user")
        let localModel = try XCTUnwrap(controller.appModel)
        _ = try localModel.repository.save(
            JournalEntryDraft(kind: .memo, title: "로컬 기록"),
            deviceID: "iPhone",
            at: Date(timeIntervalSince1970: 10)
        )
        location = .iCloud(accountHash: "icloud-account-a")
        await controller.activate(appleUserIdentifier: "apple-user", forceRefresh: true)
        XCTAssertNotNil(controller.pendingMigration)

        let sessionService = AppleAuthenticationSessionService(store: InMemorySecureValueStore())
        let eraser = RecordingCloudEraser()
        let coordinator = AppleAuthenticationCoordinator(
            service: sessionService,
            credentialChecker: AuthorizedCredentialChecker(),
            accountDeleter: AccountDeletionService(
                rootURLProvider: { root },
                cloudEraser: eraser,
                sessionService: sessionService,
                appLockStore: InMemorySecureValueStore(),
                preferences: IgnoredPreferences()
            )
        )
        await coordinator.acceptAuthorizedUser(identifier: "apple-user")

        let deleted = await coordinator.deleteAccount(using: controller)

        XCTAssertTrue(deleted)
        XCTAssertNil(controller.appModel)
        XCTAssertEqual(eraser.identifiers, ["apple-user"])
        let appleUserHash = JournalAccountScope(
            appleUserIdentifier: "apple-user",
            storageLocation: .localOnly
        ).appleUserHash
        let accountDirectory = JournalAccountScopeRegistry(root: root).accountDirectory(
            appleUserHash: appleUserHash
        )
        XCTAssertFalse(FileManager.default.fileExists(atPath: accountDirectory.path))
    }

    func testManualSyncReopensTheICloudStoreAndKeepsSettingsOpen() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(
            path: "journal-manual-sync-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let root = parent.appending(path: "PilgrimJournal", directoryHint: .isDirectory)
        let appleUser = "manual-sync-\(UUID().uuidString)"
        let scope = JournalAccountScope(
            appleUserIdentifier: appleUser,
            storageLocation: .iCloud(accountHash: "icloud-account-a")
        )
        defer {
            try? FileManager.default.removeItem(at: parent)
            UserDefaults().removePersistentDomain(forName: scope.userDefaultsSuiteName)
        }
        let controller = JournalSessionController(
            rootURL: root,
            cloudKitContainerIdentifier: nil,
            storageLocationProvider: { .iCloud(accountHash: "icloud-account-a") },
            requiresVerifiedCloudIdentity: false
        )
        await controller.activate(appleUserIdentifier: appleUser)
        XCTAssertTrue(controller.canReopenForSync)

        weak var previousModel = controller.appModel
        let entryID = try seedEntryAndShowSettings(in: controller)

        let reopened = await controller.reopenForManualSync()

        XCTAssertTrue(reopened)
        XCTAssertFalse(controller.isReopeningForSync)
        XCTAssertNil(previousModel)
        let model = try XCTUnwrap(controller.appModel)
        XCTAssertEqual(controller.activeScope, scope)
        XCTAssertTrue(model.isPresentingSettings)
        XCTAssertNotNil(try model.repository.entry(id: entryID))
    }

    /// A separate function so the test does not keep the old model alive
    /// across the reopen; a local in the async test body would.
    private func seedEntryAndShowSettings(
        in controller: JournalSessionController
    ) throws -> UUID {
        let model = try XCTUnwrap(controller.appModel)
        let entry = try model.repository.save(
            JournalEntryDraft(kind: .memo, title: "동기화 전 기록"),
            deviceID: "iPhone",
            at: Date(timeIntervalSince1970: 10)
        )
        model.showSettings()
        return entry.id
    }

    func testManualSyncPutsTheModelBackWhileSomethingStillHoldsIt() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(
            path: "journal-manual-sync-held-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let root = parent.appending(path: "PilgrimJournal", directoryHint: .isDirectory)
        let appleUser = "manual-sync-held-\(UUID().uuidString)"
        let scope = JournalAccountScope(
            appleUserIdentifier: appleUser,
            storageLocation: .iCloud(accountHash: "icloud-account-a")
        )
        defer {
            try? FileManager.default.removeItem(at: parent)
            UserDefaults().removePersistentDomain(forName: scope.userDefaultsSuiteName)
        }
        let controller = JournalSessionController(
            rootURL: root,
            cloudKitContainerIdentifier: nil,
            storageLocationProvider: { .iCloud(accountHash: "icloud-account-a") },
            requiresVerifiedCloudIdentity: false
        )
        await controller.activate(appleUserIdentifier: appleUser)
        let held = try XCTUnwrap(controller.appModel)

        let reopened = await controller.reopenForManualSync(
            releaseTimeout: .milliseconds(200)
        )

        XCTAssertFalse(reopened)
        XCTAssertTrue(controller.appModel === held)
        XCTAssertEqual(controller.activeScope, scope)
        XCTAssertNotNil(held.errorMessage)
    }

    // MARK: Cloud identity verification

    private func makeCloudRoot(_ name: String) -> (parent: URL, root: URL, user: String) {
        let parent = FileManager.default.temporaryDirectory.appending(
            path: "journal-\(name)-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        return (
            parent, parent.appending(path: "PilgrimJournal", directoryHint: .isDirectory),
            "\(name)-\(UUID().uuidString)"
        )
    }

    private func removeSuites(of user: String) {
        for location in [
            JournalStorageLocation.localOnly, .iCloud(accountHash: "icloud-account-a"),
        ] {
            UserDefaults().removePersistentDomain(
                forName: JournalAccountScope(
                    appleUserIdentifier: user, storageLocation: location
                ).userDefaultsSuiteName)
        }
    }

    private func makeCloudController(root: URL) -> JournalSessionController {
        JournalSessionController(
            rootURL: root,
            cloudKitContainerIdentifier: nil,
            storageLocationProvider: { .iCloud(accountHash: "icloud-account-a") }
        )
    }

    func testUnverifiedICloudPairStaysLocalOnlyUntilTheCheckPasses() async throws {
        let (parent, root, user) = makeCloudRoot("cloud-unverified")
        defer {
            try? FileManager.default.removeItem(at: parent)
            removeSuites(of: user)
        }
        let controller = makeCloudController(root: root)
        let canOpenFirst = await controller.canOpenBeforeVerification(appleUserIdentifier: user)
        XCTAssertFalse(canOpenFirst)

        await controller.activate(appleUserIdentifier: user)
        XCTAssertEqual(controller.activeScope?.storageLocation, .localOnly)

        await controller.markCloudIdentityVerified(appleUserIdentifier: user)
        XCTAssertEqual(
            controller.activeScope?.storageLocation, .iCloud(accountHash: "icloud-account-a"))

        let relaunched = makeCloudController(root: root)
        let canOpenAfter = await relaunched.canOpenBeforeVerification(appleUserIdentifier: user)
        XCTAssertTrue(canOpenAfter)
        relaunched.forgetCloudIdentity(appleUserIdentifier: user)
        await relaunched.activate(appleUserIdentifier: user)
        XCTAssertEqual(relaunched.activeScope?.storageLocation, .localOnly)
    }

    /// The user blocked by a mismatch gets no saved session; and even one left
    /// behind (the app killed before the check) opens only local-only offline.
    func testMismatchedUserNeverOpensTheICloudScopeOnRelaunch() async throws {
        let (parent, root, user) = makeCloudRoot("cloud-mismatch")
        defer {
            try? FileManager.default.removeItem(at: parent)
            removeSuites(of: user)
        }
        let service = AppleAuthenticationSessionService(store: InMemorySecureValueStore())
        let controller = makeCloudController(root: root)
        let coordinator = AppleAuthenticationCoordinator(
            service: service,
            credentialChecker: AuthorizedCredentialChecker(),
            cloudIdentityChecker: FixedCloudIdentityChecker(result: .mismatch),
            cloudIdentityVerification: controller
        )
        await coordinator.acceptAuthorizedUser(identifier: user)
        XCTAssertEqual(coordinator.state, .blockedCloudAccountMismatch)

        let relaunchedSession = makeCloudController(root: root)
        let relaunched = AppleAuthenticationCoordinator(
            service: service,
            credentialChecker: OfflineCredentialChecker(),
            cloudIdentityChecker: FixedCloudIdentityChecker(result: .mismatch),
            cloudIdentityVerification: relaunchedSession
        )
        await relaunched.bootstrap()
        XCTAssertEqual(relaunched.state, .signedOut)

        try await service.acceptAuthorizedUser(identifier: user)
        let leftBehind = AppleAuthenticationCoordinator(
            service: service,
            credentialChecker: OfflineCredentialChecker(),
            cloudIdentityChecker: FixedCloudIdentityChecker(result: .mismatch),
            cloudIdentityVerification: relaunchedSession
        )
        await leftBehind.bootstrap()
        XCTAssertEqual(leftBehind.state, .authenticated(offline: true))
        await relaunchedSession.activate(appleUserIdentifier: user)
        XCTAssertEqual(relaunchedSession.activeScope?.storageLocation, .localOnly)
    }

    func testVerifiedUserRelaunchingOfflineOpensTheICloudJournal() async throws {
        let (parent, root, user) = makeCloudRoot("cloud-offline")
        defer {
            try? FileManager.default.removeItem(at: parent)
            removeSuites(of: user)
        }
        let service = AppleAuthenticationSessionService(store: InMemorySecureValueStore())
        let controller = makeCloudController(root: root)
        let coordinator = AppleAuthenticationCoordinator(
            service: service,
            credentialChecker: AuthorizedCredentialChecker(),
            cloudIdentityChecker: FixedCloudIdentityChecker(result: .bound),
            cloudIdentityVerification: controller
        )
        await coordinator.acceptAuthorizedUser(identifier: user)
        XCTAssertEqual(coordinator.state, .authenticated(offline: false))

        let relaunchedSession = makeCloudController(root: root)
        let relaunched = AppleAuthenticationCoordinator(
            service: service,
            credentialChecker: OfflineCredentialChecker(),
            cloudIdentityChecker: FixedCloudIdentityChecker(result: .mismatch),
            cloudIdentityVerification: relaunchedSession
        )
        await relaunched.bootstrap()
        XCTAssertEqual(relaunched.state, .authenticated(offline: true))
        await relaunchedSession.activate(appleUserIdentifier: user)
        XCTAssertEqual(
            relaunchedSession.activeScope?.storageLocation,
            .iCloud(accountHash: "icloud-account-a"))
    }

    /// An install updated from a build without verification marks: its iCloud
    /// scope is carried over, so the journal still opens offline, but online it
    /// waits for the check rather than opening at once.
    func testICloudScopeFromBeforeTheUpdateStillOpensOffline() async throws {
        let (parent, root, user) = makeCloudRoot("cloud-carried-over")
        defer {
            try? FileManager.default.removeItem(at: parent)
            removeSuites(of: user)
        }
        let scope = JournalAccountScope(
            appleUserIdentifier: user, storageLocation: .iCloud(accountHash: "icloud-account-a"))
        _ = try JournalAccountScopeRegistry(root: root).prepareScope(scope)
        let service = AppleAuthenticationSessionService(store: InMemorySecureValueStore())
        try await service.acceptAuthorizedUser(identifier: user)
        let controller = makeCloudController(root: root)
        let canOpenAtOnce = await controller.canOpenBeforeVerification(appleUserIdentifier: user)
        XCTAssertFalse(canOpenAtOnce)

        let coordinator = AppleAuthenticationCoordinator(
            service: service,
            credentialChecker: OfflineCredentialChecker(),
            cloudIdentityChecker: FixedCloudIdentityChecker(result: .mismatch),
            cloudIdentityVerification: controller
        )
        await coordinator.bootstrap()
        XCTAssertEqual(coordinator.state, .authenticated(offline: true))
        await controller.activate(appleUserIdentifier: user)
        XCTAssertEqual(controller.activeScope, scope)

        // A mismatch drops the carried-over trust for good.
        controller.forgetCloudIdentity(appleUserIdentifier: user)
        let afterMismatch = makeCloudController(root: root)
        await afterMismatch.activate(appleUserIdentifier: user)
        XCTAssertEqual(afterMismatch.activeScope?.storageLocation, .localOnly)
    }

    func testManualSyncIsUnavailableForALocalOnlyScope() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(
            path: "journal-manual-sync-local-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let root = parent.appending(path: "PilgrimJournal", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: parent) }
        let controller = JournalSessionController(
            rootURL: root,
            cloudKitContainerIdentifier: nil,
            storageLocationProvider: { .localOnly }
        )
        await controller.activate(appleUserIdentifier: "apple-user")
        let model = controller.appModel

        XCTAssertFalse(controller.canReopenForSync)
        let reopened = await controller.reopenForManualSync()
        XCTAssertFalse(reopened)
        XCTAssertTrue(controller.appModel === model)
    }

    // Spurious `.CKAccountChanged` notifications arrive while typing without
    // changing the iCloud account; reactivating with the default
    // `forceRefresh: false` must keep the live AppModel (and its open editor)
    // intact, while still switching when the account actually changes.
    func testReactivatingSameICloudScopePreservesOpenEditorAndSelection() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(
            path: "journal-same-scope-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let root = parent.appending(path: "PilgrimJournal", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: parent) }
        var location = JournalStorageLocation.iCloud(accountHash: "icloud-account-a")
        let controller = JournalSessionController(
            rootURL: root,
            cloudKitContainerIdentifier: nil,
            storageLocationProvider: { location },
            requiresVerifiedCloudIdentity: false
        )

        await controller.activate(appleUserIdentifier: "apple-user")
        let model = try XCTUnwrap(controller.appModel)
        model.beginNewEntry()
        let sessionID = model.editorSessionID

        await controller.activate(appleUserIdentifier: "apple-user")

        XCTAssertTrue(controller.appModel === model)
        XCTAssertTrue(model.isPresentingEditor)
        XCTAssertEqual(model.editorSessionID, sessionID)

        location = .iCloud(accountHash: "icloud-account-b")
        await controller.activate(appleUserIdentifier: "apple-user")

        XCTAssertFalse(controller.appModel === model)
        XCTAssertEqual(
            controller.activeScope?.storageLocation,
            .iCloud(accountHash: "icloud-account-b")
        )
    }

    func testReactivatingWhileLocalMigrationIsPendingPreservesOpenLocalModel() async throws {
        let parent = FileManager.default.temporaryDirectory.appending(
            path: "journal-pending-local-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        let root = parent.appending(path: "PilgrimJournal", directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: parent) }
        var location = JournalStorageLocation.localOnly
        let controller = JournalSessionController(
            rootURL: root,
            cloudKitContainerIdentifier: nil,
            storageLocationProvider: { location },
            requiresVerifiedCloudIdentity: false
        )

        await controller.activate(appleUserIdentifier: "apple-user")
        let localModel = try XCTUnwrap(controller.appModel)
        let saved = try localModel.repository.save(
            JournalEntryDraft(kind: .diary, title: "작성 중"),
            deviceID: "Mac",
            at: Date(timeIntervalSince1970: 10)
        )
        localModel.refresh()
        localModel.selectEntry(saved.id)

        location = .iCloud(accountHash: "icloud-account-a")
        await controller.activate(appleUserIdentifier: "apple-user")

        XCTAssertTrue(controller.appModel === localModel)
        XCTAssertEqual(localModel.selectedEntryID, saved.id)
        XCTAssertEqual(controller.pendingMigration?.entryCount, 1)
    }
}

@MainActor
private struct AuthorizedCredentialChecker: AppleCredentialStateChecking {
    func credentialState(for userIdentifier: String) async throws -> AppleCredentialState {
        .authorized
    }
}

@MainActor
private struct OfflineCredentialChecker: AppleCredentialStateChecking {
    func credentialState(for userIdentifier: String) async throws -> AppleCredentialState {
        throw URLError(.notConnectedToInternet)
    }
}

private struct FixedCloudIdentityChecker: CloudIdentityBindingChecking {
    let result: CloudIdentityBindingResult

    func verifyOrBind(userIdentifier: String) async -> CloudIdentityBindingResult {
        result
    }
}

private final class RecordingCloudEraser: CloudAccountDataErasing, @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [String] = []

    var identifiers: [String] { lock.withLock { recorded } }

    func eraseCloudData(appleUserIdentifier: String) async throws {
        lock.withLock { recorded.append(appleUserIdentifier) }
    }
}

private struct IgnoredPreferences: AccountPreferencesClearing {
    func removeSuite(named suiteName: String) {}
    func removeStandardValues(forKeys keys: [String]) {}
    func removeCloudValues(forKeys keys: [String]) {}
}
#endif
