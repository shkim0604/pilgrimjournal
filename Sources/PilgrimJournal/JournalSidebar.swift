import JournalDomain
import SwiftUI

#if os(macOS)
import AppKit
#endif

struct JournalSidebar: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var preferredCompactColumn: NavigationSplitViewColumn
    @State private var isCreatingNotebook = false
    @State private var newNotebookName = ""
    @State private var notebookPendingDeletion: String?
    @State private var notebookPendingShare: String?
    @State private var notebookPendingRename: String?
    @State private var renamedNotebookName = ""
    /// Rows held without moving on iOS, whose actions are shown in a dialog
    /// (the long press that would open a context menu reorders instead).
    @State private var notebookPendingActions: String?
    @State private var kindPendingActions: KindDefinition?

    /// Active kinds in the user's order; unknown kinds and 미분류 stay pinned
    /// after them.
    private var kindRows: some View {
        let movable = model.kindCatalog.creatableKinds
        let pinned = model.sidebarKinds.filter { definition in
            !movable.contains { $0.kind == definition.kind }
        }
        let selectedKind: JournalKind? =
            model.selectedNotebookName == nil
                && model.selectedSharedSpaceID == nil
                && model.selectedGroupID == nil
            ? model.selectedKind
            : nil
        return SidebarReorderableRows(
            items: movable,
            trailingItems: pinned,
            id: \.kind,
            selectedID: selectedKind,
            onSelect: { selectKind($0.kind) },
            onReorder: reorderKinds,
            onHold: { kindPendingActions = $0 }
        ) { definition in
            let isSelected = selectedKind == definition.kind
            JournalSidebarItemLabel(
                title: definition.displayName,
                systemImage: KindIconCatalog.displaySymbol(for: definition.iconToken),
                accent: JournalTheme.categoryColor(for: definition),
                isSelected: isSelected
            )
            .accessibilityLabel(definition.displayName)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            #if os(macOS)
            .contextMenu { kindActions(for: definition) }
            #endif
        }
    }

    @ViewBuilder
    private func kindActions(for definition: KindDefinition) -> some View {
        if !definition.kind.isUnclassified {
            Button("유형 수정…") { model.openKindManagement(editing: definition.kind) }
        }
        Button("유형 관리…") { model.openKindManagement() }
    }

    private var notebookRows: some View {
        SidebarReorderableRows(
            items: model.notebooks,
            id: \.self,
            selectedID: model.selectedNotebookName,
            onSelect: { selectNotebook($0) },
            onReorder: { model.reorderNotebooks($0) },
            onHold: { notebookPendingActions = $0 }
        ) { notebook in
            let displayName = NotebookDisplayName.displayName(notebook)
            JournalSidebarItemLabel(
                title: displayName,
                systemImage: "book.closed",
                accent: JournalTheme.brandPrimary,
                isSelected: model.selectedNotebookName == notebook
            )
            .accessibilityLabel(displayName)
            .accessibilityAddTraits(model.selectedNotebookName == notebook ? .isSelected : [])
            #if os(macOS)
            .contextMenu { notebookActions(for: notebook) }
            #endif
        }
    }

    @ViewBuilder
    private func notebookActions(for notebook: String) -> some View {
        Button("이름 변경") {
            renamedNotebookName = NotebookDisplayName.displayName(notebook)
            notebookPendingRename = notebook
        }
        if model.canShare {
            Button {
                notebookPendingShare = notebook
            } label: {
                Label("공유…", systemImage: "person.crop.circle.badge.plus")
            }
        }
        Button("노트북 삭제", role: .destructive) {
            notebookPendingDeletion = notebook
        }
    }

    var body: some View {
        sidebarList
            .scrollContentBackground(.hidden)
            .background(JournalTheme.surfaceMuted)
            .modifier(
                notebookDialogs
            )
            .confirmationDialog(
                kindPendingActions?.displayName ?? "",
                isPresented: Binding(
                    get: { kindPendingActions != nil },
                    set: { if !$0 { kindPendingActions = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let definition = kindPendingActions {
                    kindActions(for: definition)
                }
            }
            .navigationTitle("Pilgrim Journal")
            #if os(iOS)
        // 접근성 글자 크기에서 large title은 줄바꿈 없이 잘리므로 inline으로 낮춘다.
        .navigationBarTitleDisplayMode(
            dynamicTypeSize.isAccessibilitySize ? .inline : .large
        )
            #endif
            .navigationSplitViewColumnWidth(
                min: JournalTheme.sidebarWidth.lowerBound,
                ideal: 270,
                max: JournalTheme.sidebarWidth.upperBound
            )
    }

    private var sidebarList: some View {
        List {
            Section {
                JournalSidebarItem(
                    title: String(localized: "전체 기록"),
                    systemImage: "books.vertical",
                    accent: JournalTheme.brandPrimary,
                    isSelected: model.selectedKind == nil
                        && model.selectedNotebookName == nil
                        && model.selectedSharedSpaceID == nil
                        && model.selectedGroupID == nil
                ) {
                    selectKind(nil)
                }

            }

            Section("유형") {
                kindRows
            }

            Section(
                String(
                    localized: "sidebar.notebooks", defaultValue: "노트북",
                    comment: "Sidebar section header listing notebooks")
            ) {
                if !model.notebooks.isEmpty {
                    notebookRows
                }
                Button {
                    newNotebookName = ""
                    isCreatingNotebook = true
                } label: {
                    Label("노트북 추가", systemImage: "plus.circle")
                        .foregroundStyle(JournalTheme.brandPrimary)
                }
                .buttonStyle(.plain)
            }

            #if PILGRIM_SWIFTDATA
            if let sharing = model.familySharing {
                SharedSpacesSidebarSection(
                    sharing: sharing,
                    preferredCompactColumn: $preferredCompactColumn
                )
            }
            #endif

            if let groups = model.groups {
                GroupsSidebarSection(
                    groups: groups,
                    preferredCompactColumn: $preferredCompactColumn
                )
            }

            Section {
                JournalSidebarItem(
                    title: String(localized: "설정"),
                    systemImage: "gearshape",
                    accent: JournalTheme.inkSecondary,
                    isSelected: false
                ) {
                    openSettings()
                }
            }
        }
    }

    private var notebookDialogs: NotebookSidebarDialogs {
        NotebookSidebarDialogs(
            isCreatingNotebook: $isCreatingNotebook,
            newNotebookName: $newNotebookName,
            notebookPendingDeletion: $notebookPendingDeletion,
            notebookPendingShare: $notebookPendingShare,
            notebookPendingRename: $notebookPendingRename,
            renamedNotebookName: $renamedNotebookName,
            notebookPendingActions: $notebookPendingActions,
            canShare: model.canShare,
            onCreate: addNotebook,
            onDelete: { _ = model.deleteNotebook(named: $0) },
            onShare: { notebook in Task { await model.shareNotebook(named: notebook) } },
            onRename: renameNotebook
        )
    }

    private func selectKind(_ kind: JournalKind?) {
        model.selectKind(kind)
        #if os(iOS)
        model.selectEntry(nil)
        #endif
        preferredCompactColumn = .content
    }

    private func selectNotebook(_ notebook: String) {
        model.selectNotebook(notebook)
        #if os(iOS)
        model.selectEntry(nil)
        #endif
        preferredCompactColumn = .content
    }

    private func addNotebook() {
        guard let created = model.createNotebook(named: newNotebookName) else {
            return
        }
        selectNotebook(created)
    }

    private func renameNotebook() {
        guard let notebook = notebookPendingRename else { return }
        notebookPendingRename = nil
        let trimmed = renamedNotebookName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != NotebookDisplayName.displayName(notebook) else { return }
        model.renameNotebook(notebook, to: renamedNotebookName)
    }

    private func reorderKinds(_ ordered: [KindDefinition]) {
        do {
            try model.reorderKinds(ordered.map(\.kind))
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }

    private func openSettings() {
        model.showSettings()
        preferredCompactColumn = .detail
    }
}

/// Extracted from `JournalSidebar.body` so Swift's type checker does not time
/// out on a single view with six chained alert/dialog modifiers.
private struct NotebookSidebarDialogs: ViewModifier {
    @Binding var isCreatingNotebook: Bool
    @Binding var newNotebookName: String
    @Binding var notebookPendingDeletion: String?
    @Binding var notebookPendingShare: String?
    @Binding var notebookPendingRename: String?
    @Binding var renamedNotebookName: String
    @Binding var notebookPendingActions: String?
    let canShare: Bool
    let onCreate: () -> Void
    let onDelete: (String) -> Void
    let onShare: (String) -> Void
    let onRename: () -> Void

    func body(content: Content) -> some View {
        content
            .alert("새 노트북", isPresented: $isCreatingNotebook) {
                TextField("노트북 이름", text: $newNotebookName)
                Button("취소", role: .cancel) {}
                Button("추가", action: onCreate)
            } message: {
                Text("기록을 모아 볼 노트북 이름을 입력하세요.")
            }
            .confirmationDialog(
                "노트북을 삭제할까요?",
                isPresented: Binding(
                    get: { notebookPendingDeletion != nil },
                    set: { if !$0 { notebookPendingDeletion = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("노트북 삭제", role: .destructive) {
                    if let notebook = notebookPendingDeletion { onDelete(notebook) }
                    notebookPendingDeletion = nil
                }
                Button("취소", role: .cancel) { notebookPendingDeletion = nil }
            } message: {
                Text("문서는 삭제하지 않고 ‘노트북 없음’으로 이동합니다.")
            }
            .confirmationDialog(
                "노트북을 공유할까요?",
                isPresented: Binding(
                    get: { notebookPendingShare != nil },
                    set: { if !$0 { notebookPendingShare = nil } }
                ),
                titleVisibility: .visible
            ) {
                Button("공유하고 초대하기") {
                    if let notebook = notebookPendingShare { onShare(notebook) }
                    notebookPendingShare = nil
                }
                Button("취소", role: .cancel) { notebookPendingShare = nil }
            } message: {
                Text(
                    "노트북의 기록이 ‘공유됨’으로 옮겨집니다. 초대한 사람은 함께 보고 고칠 수 있고, 공유를 끝내면 다시 내 노트북으로 돌아옵니다."
                )
            }
            .alert(
                "노트북 이름 바꾸기",
                isPresented: Binding(
                    get: { notebookPendingRename != nil },
                    set: { if !$0 { notebookPendingRename = nil } }
                )
            ) {
                TextField("노트북 이름", text: $renamedNotebookName)
                Button("취소", role: .cancel) { notebookPendingRename = nil }
                Button("이름 변경", action: onRename)
            }
            .confirmationDialog(
                notebookPendingActions.map(NotebookDisplayName.displayName) ?? "",
                isPresented: Binding(
                    get: { notebookPendingActions != nil },
                    set: { if !$0 { notebookPendingActions = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let notebook = notebookPendingActions {
                    Button("이름 변경") {
                        renamedNotebookName = NotebookDisplayName.displayName(notebook)
                        notebookPendingRename = notebook
                    }
                    if canShare {
                        Button {
                            notebookPendingShare = notebook
                        } label: {
                            Label("공유…", systemImage: "person.crop.circle.badge.plus")
                        }
                    }
                    Button("노트북 삭제", role: .destructive) {
                        notebookPendingDeletion = notebook
                    }
                }
            }
    }
}
