#if canImport(XCTest)
import Foundation
@testable import PilgrimJournal
import XCTest
import SwiftUI
#if os(macOS)
import AppKit
#endif

final class MarkdownSupportTests: XCTestCase {
    // Every pattern is a literal compiled once into a static; touching them all
    // here turns a typo into a test failure instead of a crash on first use.
    // Two spaces or one tab per nesting level; a stray odd space rounds down.
    func testIndentationLevelCountsTabsAsTwoSpaces() {
        XCTAssertEqual(MarkdownIndentation.level(of: ""), 0)
        XCTAssertEqual(MarkdownIndentation.level(of: " "), 0)
        XCTAssertEqual(MarkdownIndentation.level(of: "  "), 1)
        XCTAssertEqual(MarkdownIndentation.level(of: "\t"), 1)
        XCTAssertEqual(MarkdownIndentation.level(of: "   "), 1)
        XCTAssertEqual(MarkdownIndentation.level(of: "\t  "), 2)
    }

    func testEveryEditorPatternCompiles() {
        XCTAssertEqual(MarkdownPatterns.all.count, 24)
        XCTAssertEqual(EntrySummaryPatterns.replacements.count, 14)
    }

    #if os(macOS)
    @MainActor
    func testOpeningTextEchoAfterFirstEditStillAllowsALaterRevisionRestore() {
        let editor = LiveMarkdownTextEditor(
            text: .constant("원문"),
            selection: .constant(NSRange(location: 0, length: 0)),
            autoFocus: false,
            textScale: 1
        )
        let coordinator = editor.makeCoordinator()
        coordinator.publish("원문 수정")

        XCTAssertTrue(coordinator.isOpeningTextEcho("원문", current: "원문 수정"))
        XCTAssertFalse(coordinator.isOpeningTextEcho("원문 수정", current: "원문 수정"))
        XCTAssertFalse(coordinator.isOpeningTextEcho("원문", current: "원문 수정"))
    }

    @MainActor
    func testNativeDelegateStylesInlineMarkdownOnClosingDelimiter() throws {
        let view = NSTextView()
        view.string = "**굵게**"
        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        let editor = LiveMarkdownTextEditor(
            text: .constant(view.string),
            selection: .constant(view.selectedRange()),
            autoFocus: false,
            textScale: 1
        )
        let coordinator = editor.makeCoordinator()
        coordinator.textView = view
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: view))

        let font = try XCTUnwrap(
            view.textStorage?.attribute(.font, at: 2, effectiveRange: nil) as? NSFont)
        XCTAssertTrue(NSFontManager.shared.traits(of: font).contains(.boldFontMask))
        XCTAssertEqual(view.string, "**굵게**")
        XCTAssertEqual(view.selectedRange().location, view.string.utf16.count)
    }

    @MainActor
    func testNativeDelegateRestylesAfterDeletingClosingDelimiter() async throws {
        let view = NSTextView()
        view.string = "**bold**"
        LiveMarkdownStyler.apply(to: view.textStorage!)
        view.textStorage?.deleteCharacters(in: NSRange(location: 6, length: 2))
        view.setSelectedRange(NSRange(location: 6, length: 0))
        let editor = LiveMarkdownTextEditor(
            text: .constant(view.string),
            selection: .constant(view.selectedRange()),
            autoFocus: false,
            textScale: 1
        )
        let coordinator = editor.makeCoordinator()
        coordinator.textView = view
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: view))

        // Restyling is debounced. Wait for it by condition rather than a fixed
        // sleep, which failed under load, and keep the coordinator alive: the
        // scheduled task only holds it weakly.
        func isBold() -> Bool {
            guard
                let font = view.textStorage?.attribute(.font, at: 2, effectiveRange: nil)
                    as? NSFont
            else { return false }
            return NSFontManager.shared.traits(of: font).contains(.boldFontMask)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while isBold(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        withExtendedLifetime(coordinator) {}

        XCTAssertFalse(isBold())
        XCTAssertEqual(view.string, "**bold")
        XCTAssertEqual(view.selectedRange().location, 6)
    }

    // The editor is magnified (text size), so the visible width is the frame
    // width divided by the zoom. SwiftUI hosts it with Auto Layout, whose engine
    // sizes the text view to the clip view's frame, not its visible bounds.
    // Lines must still wrap at the visible edge: when the editor first appears,
    // when the window shrinks or grows, and when the text size changes.
    @MainActor
    func testEditorTextWrapsAtTheVisibleWidthThroughResizeAndZoom() {
        let (scrollView, textView) = LiveMarkdownTextEditor.makeEditorViews(textScale: 1.15)
        textView.string = String(repeating: "좋은 문장 mixes Korean and English. ", count: 30)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: host.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])

        func assertWrapsAtVisibleWidth(_ step: String, line: UInt = #line) {
            host.layoutSubtreeIfNeeded()
            XCTAssertEqual(
                textView.frame.width,
                scrollView.contentView.bounds.width,
                accuracy: 1,
                "text view wider or narrower than the visible area after \(step)",
                line: line
            )
            XCTAssertEqual(
                scrollView.contentView.bounds.origin.x, 0, accuracy: 0.5,
                "scrolled sideways after \(step)", line: line)
        }

        assertWrapsAtVisibleWidth("first layout")
        host.setFrameSize(NSSize(width: 420, height: 400))
        assertWrapsAtVisibleWidth("shrinking")
        host.setFrameSize(NSSize(width: 900, height: 400))
        assertWrapsAtVisibleWidth("growing")
        scrollView.magnification = 1.4
        assertWrapsAtVisibleWidth("zooming in")
        scrollView.magnification = 0.8
        assertWrapsAtVisibleWidth("zooming out")
        host.setFrameSize(NSSize(width: 500, height: 400))
        assertWrapsAtVisibleWidth("shrinking while zoomed out")
    }

    @MainActor
    func testSetFrameSizeGuardsReentrancyWithNonIntegralWidthAndTextContainerTracking() {
        let (scrollView, textView) = LiveMarkdownTextEditor.makeEditorViews(textScale: 1.15)
        textView.string = String(repeating: "로마서 8장 말씀 묵상과 긴 본문 줄바꿈 테스트. ", count: 60)
        let host = NSView(frame: NSRect(x: 0, y: 0, width: 557.3, height: 320))
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        host.addSubview(scrollView)
        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: host.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: host.trailingAnchor),
            scrollView.topAnchor.constraint(equalTo: host.topAnchor),
            scrollView.bottomAnchor.constraint(equalTo: host.bottomAnchor),
        ])
        host.layoutSubtreeIfNeeded()

        // Simulate AppKit's NSTextContainer -> NSTextView.setFrameSize re-entrancy
        // across fractional widths and scroller-boundary heights.
        textView.setFrameSize(NSSize(width: 800.7, height: 500.2))
        XCTAssertEqual(
            textView.frame.width,
            scrollView.contentView.bounds.width,
            accuracy: 1
        )
    }

    @MainActor
    func testBulletReturnContinuesAndKeepsBulletStylingAndTypingParagraphStyle() throws {
        let view = NSTextView()
        view.string = "- 안녕\n"
        view.setSelectedRange(NSRange(location: view.string.utf16.count, length: 0))
        let editor = LiveMarkdownTextEditor(
            text: .constant(view.string),
            selection: .constant(view.selectedRange()),
            autoFocus: false,
            textScale: 1
        )
        let coordinator = editor.makeCoordinator()
        coordinator.textView = view
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: view))

        XCTAssertEqual(view.string, "- 안녕\n- ")
        XCTAssertEqual(view.selectedRange().location, ("- 안녕\n- " as NSString).length)

        let firstMarkerColor =
            view.textStorage?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
        let secondMarkerLocation = ("- 안녕\n" as NSString).length
        let secondMarkerColor =
            view.textStorage?.attribute(
                .foregroundColor, at: secondMarkerLocation, effectiveRange: nil) as? NSColor
        XCTAssertEqual(firstMarkerColor, NSColor.clear)
        XCTAssertEqual(secondMarkerColor, NSColor.clear)

        let typingStyle = view.typingAttributes[.paragraphStyle] as? NSParagraphStyle
        XCTAssertGreaterThan(typingStyle?.headIndent ?? 0, 0)
    }

    @MainActor
    func testAsyncSelectionUpdateAfterNewlineDoesNotRewindCaretBeforeBullet() async {
        let view = NSTextView()
        var boundText = "* ㅇㄹㄴㅇ\n"
        var boundSelection = NSRange(location: ("* ㅇㄹㄴㅇ" as NSString).length, length: 0)
        view.string = boundText
        view.setSelectedRange(NSRange(location: (boundText as NSString).length, length: 0))

        let editor = LiveMarkdownTextEditor(
            text: Binding(get: { boundText }, set: { boundText = $0 }),
            selection: Binding(get: { boundSelection }, set: { boundSelection = $0 }),
            autoFocus: false,
            textScale: 1
        )
        let coordinator = editor.makeCoordinator()
        coordinator.textView = view

        // AppKit fires selection-change right after inserting "\n" (before textDidChange
        // expands the bullet), then textDidChange inserts "* " and moves the caret past it.
        coordinator.textViewDidChangeSelection(
            Notification(name: NSTextView.didChangeSelectionNotification, object: view)
        )
        coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: view))

        let expectedCaret = ("* ㅇㄹㄴㅇ\n* " as NSString).length
        XCTAssertEqual(view.selectedRange().location, expectedCaret)

        await Task.yield()
        try? await Task.sleep(for: .milliseconds(20))

        XCTAssertEqual(boundSelection.location, expectedCaret)
        XCTAssertEqual(view.selectedRange().location, expectedCaret)
    }

    @MainActor
    func testEmptyHeadingAfterSlashCommandKeepsHeadingLineHeight() throws {
        let storage = NSTextStorage(string: "# ")
        LiveMarkdownStyler.apply(to: storage)
        let trailingFont = try XCTUnwrap(
            storage.attribute(.font, at: 1, effectiveRange: nil) as? NSFont
        )
        let bodySize = try XCTUnwrap(
            (LiveMarkdownStyler.baseAttributes[.font] as? NSFont)?.pointSize
        )
        XCTAssertGreaterThan(trailingFont.pointSize, bodySize)
    }
    #endif

}

#endif
