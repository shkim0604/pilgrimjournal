import SwiftUI

#if canImport(UIKit)
import UIKit
#endif

/// Insertion math shared by the Reminders-style long-press reorder gestures
/// (prayer sections, sidebar rows).
enum ReorderSlots {
    struct Slot<ID: Equatable>: Equatable {
        let id: ID
        let midY: CGFloat
    }

    /// The `toOffset` for `move(fromOffsets: [index], toOffset:)` that puts
    /// the dragged item where the pointer is, or nil when it stays put.
    /// `slots` are the items' midlines frozen when the drag began: the target
    /// is how many of the *other* midlines lie above the pointer, so frames
    /// that move mid-animation cannot make the item jump two places.
    static func moveOffset<ID: Equatable>(
        dragging id: ID,
        from index: Int,
        slots: [Slot<ID>],
        pointerY: CGFloat
    ) -> Int? {
        guard !slots.isEmpty else { return nil }
        let othersAbove = slots.filter { $0.id != id && $0.midY < pointerY }.count
        guard othersAbove != index else { return nil }
        return othersAbove > index ? othersAbove + 1 : othersAbove
    }
}

enum ReorderHaptics {
    static func lift() {
        #if canImport(UIKit)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        #endif
    }

    static func step() {
        #if canImport(UIKit)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        #endif
    }
}

/// A sidebar section's rows, kept to a bounded height that scrolls once the
/// rows outgrow it, so a long list never pushes the rest of the sidebar away.
///
/// `items` rearrange Reminders-style: hold a row until it lifts, then slide
/// it; holding it near the top or bottom edge scrolls the area along. The new
/// order is reported once, when the finger lifts. `trailingItems` follow the
/// movable rows and never move.
struct SidebarReorderableRows<Item, ID: Hashable, Row: View>: View {
    let items: [Item]
    var trailingItems: [Item] = []
    let id: KeyPath<Item, ID>
    var selectedID: ID?
    let onSelect: (Item) -> Void
    let onReorder: ([Item]) -> Void
    /// A hold released without moving, iOS only: there the long press that
    /// would open a context menu starts the reorder instead, so the row's
    /// actions are offered here. macOS keeps its right-click menu.
    var onHold: ((Item) -> Void)?
    @ViewBuilder let row: (Item) -> Row

    @ScaledMetric(relativeTo: .body) private var rowHeight: CGFloat = 44
    @State private var contentHeight: CGFloat?
    @State private var rowFrames: [ID: CGRect] = [:]
    @State private var arrangedIDs: [ID]?
    @State private var draggingID: ID?
    @State private var dragSlots: [ReorderSlots.Slot<ID>] = []
    @State private var dragStartY: CGFloat?
    @State private var dragDistance: CGFloat = 0
    @State private var edgeDirection = 0
    @State private var autoScrollTask: Task<Void, Never>?
    @GestureState private var isHolding = false

    /// A cut-off seventh row hints that the area scrolls. At exactly half,
    /// the row's top padding hid most of its text, so show a bit more.
    private static var visibleRows: CGFloat { 12 }
    private static var coordinateSpaceName: String { "sidebar-reorder-rows" }
    private static var edgeZone: CGFloat { 28 }

    /// Rows measure taller than the 44pt estimate (padding, Dynamic Type), so
    /// a bound from the estimate landed on a row edge and hid the cut-off.
    private var measuredRowHeight: CGFloat {
        let count = items.count + trailingItems.count
        guard let contentHeight, count > 0 else { return rowHeight }
        return contentHeight / CGFloat(count)
    }

    var body: some View {
        let maxHeight = measuredRowHeight * Self.visibleRows
        let estimated = rowHeight * CGFloat(items.count + trailingItems.count)
        let fullHeight = contentHeight ?? estimated
        let isScrollable = fullHeight > maxHeight + 0.5
        ScrollViewReader { proxy in
            Group {
                if isScrollable {
                    ScrollView(.vertical) {
                        rowsStack(proxy: proxy)
                    }
                    .frame(height: min(fullHeight, maxHeight))
                    .scrollDisabled(draggingID != nil)
                    .scrollIndicators(.visible)
                } else {
                    rowsStack(proxy: proxy)
                }
            }
            .coordinateSpace(name: Self.coordinateSpaceName)
            .onPreferenceChange(SidebarRowsHeightKey.self) { contentHeight = $0 }
            .onPreferenceChange(SidebarRowFramesKey<ID>.self) { rowFrames = $0 }
            .onAppear { scrollToSelection(proxy) }
            .onChange(of: selectedID) { scrollToSelection(proxy) }
            .onChange(of: isHolding) { _, holding in
                // Fires on both a normal end and a cancelled gesture, so a
                // lifted row is never left floating.
                if !holding { finishDrag() }
            }
        }
        .listRowInsets(EdgeInsets())
        .listRowBackground(Color.clear)
        .listRowSeparator(.hidden)
    }

    private func rowsStack(proxy: ScrollViewProxy) -> some View {
        VStack(spacing: 0) {
            ForEach(displayedItems, id: id) { item in
                movableRow(item, proxy: proxy)
            }
            ForEach(trailingItems, id: id) { item in
                rowChrome(item)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background(
            GeometryReader { geometry in
                Color.clear.preference(
                    key: SidebarRowsHeightKey.self,
                    value: geometry.size.height
                )
            }
        )
    }

    private var displayedItems: [Item] {
        guard let arrangedIDs else { return items }
        var byID: [ID: Item] = [:]
        for item in items { byID[item[keyPath: id]] = byID[item[keyPath: id]] ?? item }
        // Anything that arrived mid-drag (sync) stays visible at the end.
        let extras = items.filter { !arrangedIDs.contains($0[keyPath: id]) }
        return arrangedIDs.compactMap { byID[$0] } + extras
    }

    private func rowChrome(_ item: Item) -> some View {
        row(item)
            // The insets `JournalSidebarItem` gets as a List row of its own.
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .contentShape(Rectangle())
            .onTapGesture { onSelect(item) }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { onSelect(item) }
            .id(item[keyPath: id])
    }

    private func movableRow(_ item: Item, proxy: ScrollViewProxy) -> some View {
        let itemID = item[keyPath: id]
        let isDragging = draggingID == itemID
        return rowChrome(item)
            .background(
                GeometryReader { geometry in
                    Color.clear.preference(
                        key: SidebarRowFramesKey<ID>.self,
                        value: [itemID: geometry.frame(in: .named(Self.coordinateSpaceName))]
                    )
                }
            )
            .background {
                if isDragging {
                    RoundedRectangle(cornerRadius: JournalTheme.Radius.medium, style: .continuous)
                        .fill(JournalTheme.paper)
                        .padding(.horizontal, 6)
                }
            }
            .scaleEffect(isDragging ? 1.03 : 1)
            .shadow(
                color: isDragging ? Color.black.opacity(0.15) : .clear,
                radius: 8, y: 3
            )
            .zIndex(isDragging ? 1 : 0)
            .animation(.easeInOut(duration: 0.15), value: isDragging)
            .modifier(reorderGesture(for: itemID, proxy: proxy))
            .accessibilityAction(named: Text("위로 이동")) { moveByOne(itemID, by: -1) }
            .accessibilityAction(named: Text("아래로 이동")) { moveByOne(itemID, by: 1) }
    }

    private func reorderGesture(for itemID: ID, proxy: ScrollViewProxy) -> ReorderGestureModifier {
        ReorderGestureModifier(
            coordinateSpaceName: Self.coordinateSpaceName,
            isHolding: $isHolding,
            onBegan: { beginDrag(itemID, at: $0) },
            onChanged: { continueDrag(to: $0, proxy: proxy) },
            onEnded: { finishDrag() },
            onHoldOnly: { holdWithoutDrag(itemID) }
        )
    }

    private func beginDrag(_ itemID: ID, at location: CGPoint?) {
        guard draggingID != itemID else { return }
        draggingID = itemID
        arrangedIDs = items.map { $0[keyPath: id] }
        dragStartY = location?.y
        dragDistance = 0
        snapshotSlots()
        ReorderHaptics.lift()
    }

    private func continueDrag(to location: CGPoint, proxy: ScrollViewProxy) {
        guard draggingID != nil else { return }
        let startY = dragStartY ?? location.y
        dragStartY = startY
        dragDistance = max(dragDistance, abs(location.y - startY))
        updateEdgeScrolling(pointerY: location.y, proxy: proxy)
        if edgeDirection == 0 { moveDragged(toPointerY: location.y) }
    }

    /// iOS 17, where the drag recognizer is unavailable: a long press only
    /// offers the row's actions.
    private func holdWithoutDrag(_ itemID: ID) {
        guard let item = items.first(where: { $0[keyPath: id] == itemID }) else { return }
        onHold?(item)
    }

    private func snapshotSlots() {
        dragSlots = (arrangedIDs ?? []).compactMap { itemID in
            rowFrames[itemID].map { ReorderSlots.Slot(id: itemID, midY: $0.midY) }
        }
    }

    private func moveDragged(toPointerY pointerY: CGFloat) {
        guard let dragging = draggingID, var arranged = arrangedIDs,
            let from = arranged.firstIndex(of: dragging),
            let offset = ReorderSlots.moveOffset(
                dragging: dragging, from: from, slots: dragSlots, pointerY: pointerY
            )
        else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            arranged.move(fromOffsets: IndexSet(integer: from), toOffset: offset)
            arrangedIDs = arranged
        }
        ReorderHaptics.step()
    }

    /// Holding the row in the top or bottom strip of a scrolling area moves it
    /// one place at a time and scrolls along, until the finger leaves the strip.
    private func updateEdgeScrolling(pointerY: CGFloat, proxy: ScrollViewProxy) {
        let maxHeight = measuredRowHeight * Self.visibleRows
        let viewport = min(contentHeight ?? 0, maxHeight)
        let direction: Int
        if (contentHeight ?? 0) <= maxHeight + 0.5 {
            direction = 0
        } else if pointerY < Self.edgeZone {
            direction = -1
        } else if pointerY > viewport - Self.edgeZone {
            direction = 1
        } else {
            direction = 0
        }
        guard direction != edgeDirection else { return }
        edgeDirection = direction
        autoScrollTask?.cancel()
        autoScrollTask = nil
        guard direction != 0 else {
            // Rows have scrolled under the finger: measure them again.
            snapshotSlots()
            return
        }
        autoScrollTask = Task { @MainActor in
            while !Task.isCancelled {
                stepDragged(by: direction)
                // Scroll once the move is laid out, or the area lands one row
                // short and the lifted row ends up just out of view.
                await Task.yield()
                if let dragging = draggingID {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        proxy.scrollTo(dragging, anchor: direction > 0 ? .bottom : .top)
                    }
                }
                try? await Task.sleep(for: .milliseconds(220))
            }
        }
    }

    private func stepDragged(by direction: Int) {
        guard let dragging = draggingID, var arranged = arrangedIDs,
            let from = arranged.firstIndex(of: dragging)
        else { return }
        let target = from + direction
        guard arranged.indices.contains(target) else { return }
        withAnimation(.easeInOut(duration: 0.15)) {
            arranged.move(
                fromOffsets: IndexSet(integer: from),
                toOffset: direction > 0 ? target + 1 : target
            )
            arrangedIDs = arranged
        }
        ReorderHaptics.step()
    }

    private func finishDrag() {
        guard let dragging = draggingID else { return }
        autoScrollTask?.cancel()
        autoScrollTask = nil
        edgeDirection = 0
        let original = items.map { $0[keyPath: id] }
        let arranged = displayedItems
        if arranged.map({ $0[keyPath: id] }) != original {
            onReorder(arranged)
        } else {
            #if os(iOS)
            if dragDistance < 6, let item = items.first(where: { $0[keyPath: id] == dragging }) {
                onHold?(item)
            }
            #endif
        }
        arrangedIDs = nil
        dragSlots = []
        dragStartY = nil
        withAnimation(.easeInOut(duration: 0.15)) { draggingID = nil }
    }

    private func moveByOne(_ itemID: ID, by delta: Int) {
        var reordered = items
        guard let index = reordered.firstIndex(where: { $0[keyPath: id] == itemID }),
            reordered.indices.contains(index + delta)
        else { return }
        reordered.swapAt(index, index + delta)
        onReorder(reordered)
    }

    private func scrollToSelection(_ proxy: ScrollViewProxy) {
        guard let selectedID, draggingID == nil else { return }
        proxy.scrollTo(selectedID)
    }
}

/// Hold-then-drag on a reorderable row.
///
/// On iOS 18+ this is UIKit's long-press recognizer, which hands the touch to
/// the scroll view's pan when the finger moves before the hold completes, and
/// keeps tracking it after the row lifts. SwiftUI's own long-press-then-drag
/// gesture swallows the pan on scroll view content, so the area could not be
/// scrolled at all. iOS 17 lacks `UIGestureRecognizerRepresentable`, so a long
/// press there only offers the row's actions. macOS scrolls with the wheel or
/// trackpad, not by dragging, so the SwiftUI gesture is fine there.
private struct ReorderGestureModifier: ViewModifier {
    let coordinateSpaceName: String
    let isHolding: GestureState<Bool>
    let onBegan: (CGPoint?) -> Void
    let onChanged: (CGPoint) -> Void
    let onEnded: () -> Void
    let onHoldOnly: () -> Void

    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 18.0, *) {
            content.gesture(
                LongPressDragRecognizer(
                    coordinateSpaceName: coordinateSpaceName,
                    onBegan: onBegan,
                    onChanged: onChanged,
                    onEnded: onEnded
                )
            )
        } else {
            content.onLongPressGesture(minimumDuration: 0.4, perform: onHoldOnly)
        }
        #else
        content.gesture(swiftUIGesture)
        #endif
    }

    private var swiftUIGesture: some Gesture {
        LongPressGesture(minimumDuration: 0.3)
            .sequenced(
                before: DragGesture(
                    minimumDistance: 0,
                    coordinateSpace: .named(coordinateSpaceName)
                )
            )
            .updating(isHolding) { value, state, _ in
                if case .second(true, _) = value { state = true }
            }
            .onChanged { value in
                guard case .second(true, let drag) = value else { return }
                onBegan(drag?.startLocation)
                if let drag { onChanged(drag.location) }
            }
    }
}

#if os(iOS)
@available(iOS 18.0, *)
private struct LongPressDragRecognizer: UIGestureRecognizerRepresentable {
    let coordinateSpaceName: String
    let onBegan: (CGPoint?) -> Void
    let onChanged: (CGPoint) -> Void
    let onEnded: () -> Void

    func makeUIGestureRecognizer(context: Context) -> UILongPressGestureRecognizer {
        let recognizer = UILongPressGestureRecognizer()
        recognizer.minimumPressDuration = 0.3
        return recognizer
    }

    func handleUIGestureRecognizerAction(
        _ recognizer: UILongPressGestureRecognizer,
        context: Context
    ) {
        let location = context.converter.location(in: .named(coordinateSpaceName))
        switch recognizer.state {
        case .began:
            onBegan(location)
        case .changed:
            onChanged(location)
        case .ended, .cancelled, .failed:
            onEnded()
        default:
            break
        }
    }
}
#endif

private struct SidebarRowsHeightKey: PreferenceKey {
    static var defaultValue: CGFloat { 0 }

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct SidebarRowFramesKey<ID: Hashable>: PreferenceKey {
    static var defaultValue: [ID: CGRect] { [:] }

    static func reduce(value: inout [ID: CGRect], nextValue: () -> [ID: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}
