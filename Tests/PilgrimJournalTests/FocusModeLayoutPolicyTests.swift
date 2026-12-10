#if canImport(XCTest)
import DayOneImport
import JournalData
import JournalDomain
import JournalSearch
@testable import PilgrimJournal
import SwiftUI
import XCTest

#if os(macOS)
import AppKit
#endif

final class FocusModeLayoutPolicyTests: XCTestCase {
    #if os(macOS)
    @MainActor
    func testMacFocusModeToggleOnBibleStudyEntryDoesNotCrash() throws {
        let root = FileManager.default.temporaryDirectory.appending(
            path: "pilgrim-focus-\(UUID().uuidString)",
            directoryHint: .isDirectory
        )
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = JournalPaths(root: root)
        try paths.prepare()
        let model = try AppModel(
            repository: InMemoryJournalRepository(),
            importStore: InMemoryImportStore(),
            searchIndex: JournalSearchIndex(
                url: paths.search.appending(path: "focus.sqlite")
            ),
            paths: paths,
            cloudAccountMonitor: nil
        )
        let draft = JournalEntryDraft(
            kind: .bibleStudy,
            title: "로마서 8장",
            body: "## 관찰\n\n테스트 본문입니다.",
            details: EntryDetails(scriptureReference: "로마서 8:1-11")
        )
        _ = model.saveAndReturnRecord(draft, closeEditor: false, selectSavedEntry: false)
        model.selectKind(.bibleStudy)

        let controller = NSHostingController(rootView: ContentView().environmentObject(model))
        let window = NSWindow(contentViewController: controller)
        window.setContentSize(NSSize(width: 1200, height: 800))
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)

        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        NotificationCenter.default.post(name: .toggleJournalFocusMode, object: nil)
        MacNavigationSplitFocus.setTimelineHidden(true, in: window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        NotificationCenter.default.post(name: .toggleJournalFocusMode, object: nil)
        MacNavigationSplitFocus.setTimelineHidden(false, in: window)
        RunLoop.main.run(until: Date().addingTimeInterval(0.3))
        window.close()
    }
    #endif

    func testFocusModeUsesDoubleColumnBecauseMacIgnoresDetailOnly() {
        XCTAssertEqual(FocusModeLayoutPolicy.visibility(isFocusMode: true), .doubleColumn)
        XCTAssertEqual(FocusModeLayoutPolicy.visibility(isFocusMode: false), .all)
    }

    func testWriteBacksWhileFocusedAreUndoneNotTreatedAsExit() {
        // SwiftUI can consider `.automatic` equal to `.doubleColumn` on macOS.
        // Only explicit layouts different from the focused layout must be reset.
        for visibility in [NavigationSplitViewVisibility.all, .detailOnly] {
            XCTAssertTrue(
                FocusModeLayoutPolicy.shouldReassert(isFocusMode: true, visibility: visibility)
            )
        }
        XCTAssertFalse(
            FocusModeLayoutPolicy.shouldReassert(isFocusMode: true, visibility: .doubleColumn)
        )
    }

    func testNothingIsReassertedOutsideFocusMode() {
        for visibility in [NavigationSplitViewVisibility.all, .doubleColumn, .detailOnly] {
            XCTAssertFalse(
                FocusModeLayoutPolicy.shouldReassert(isFocusMode: false, visibility: visibility)
            )
        }
    }
}
#endif
