import JournalDomain
import SwiftUI

#if os(macOS)
import AppKit
#endif

struct EntryRow: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    let entry: JournalEntryRecord

    /// 전체 기록, a notebook or a search mixes kinds; a kind's own list
    /// already names it in the title.
    private var showsKind: Bool { model.selectedKind == nil }

    var body: some View {
        let definition = model.kindDefinition(for: entry.kind)
        let isAccessibilitySize = dynamicTypeSize.isAccessibilitySize
        HStack(spacing: JournalTheme.Spacing.medium) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(JournalTheme.categoryColor(for: definition))
                .frame(width: 3)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(
                        EntryListSummaryFormatter.title(
                            explicitTitle: entry.title,
                            body: entry.body,
                            fallback: definition.displayName
                        )
                    )
                    .font(.headline)
                    .foregroundStyle(JournalTheme.ink)
                    .lineLimit(isAccessibilitySize ? 3 : 1)
                    // Without it a List row sizes the title to one line and truncates.
                    .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    if entry.isPinned {
                        Image(systemName: "pin.fill")
                            .foregroundStyle(JournalTheme.inkSecondary)
                            .accessibilityLabel("고정됨")
                    }
                    if entry.isStarred {
                        Image(systemName: "star.fill")
                            .foregroundStyle(JournalTheme.accentWarm)
                            .accessibilityLabel("즐겨찾기")
                    }
                }

                let summary = EntryListSummaryFormatter.summary(from: entry.body)
                if !summary.isEmpty {
                    Text(summary)
                        .font(.callout)
                        .lineLimit(2)
                        .foregroundStyle(JournalTheme.inkSecondary)
                }

                // Stacked at accessibility sizes, where one line truncates every part.
                let metaLayout =
                    isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
                    : AnyLayout(HStackLayout(spacing: JournalTheme.Spacing.small))
                metaLayout {
                    if showsKind {
                        Label {
                            Text(definition.displayName)
                        } icon: {
                            Image(
                                systemName: KindIconCatalog.displaySymbol(for: definition.iconToken)
                            )
                            .foregroundStyle(JournalTheme.categoryColor(for: definition))
                        }
                        metaSeparator(hidden: isAccessibilitySize)
                    }
                    Text(entry.occurredAt, style: .date)
                    if entry.kind.builtIn == .prayer,
                        let counts = entry.details.prayerTopicCounts
                    {
                        metaSeparator(hidden: isAccessibilitySize)
                        Text("응답 \(counts.answered) · 기도중 \(counts.ongoing)")
                    }
                    if let notebook = entry.notebookName {
                        metaSeparator(hidden: isAccessibilitySize)
                        Label(NotebookDisplayName.displayName(notebook), systemImage: "book.closed")
                    }
                    if let location = entry.details.locationName {
                        metaSeparator(hidden: isAccessibilitySize)
                        Label(location, systemImage: "mappin.and.ellipse")
                            .lineLimit(1)
                    }
                }
                .font(.caption)
                .foregroundStyle(JournalTheme.inkSecondary)
                .lineLimit(1)
            }
        }
        .padding(.vertical, JournalTheme.Spacing.small)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private func metaSeparator(hidden: Bool) -> some View {
        if !hidden {
            Text("•")
                .accessibilityHidden(true)
        }
    }
}

struct EntryRowWithActions: View {
    @EnvironmentObject private var model: AppModel
    @State private var prayerRequestShareEntry: JournalEntryRecord?
    @State private var groupPostRequest: GroupPostRequest?
    let entry: JournalEntryRecord

    var body: some View {
        EntryRow(entry: entry)
            .contextMenu {
                Button("편집") { edit() }
                if model.canShare, model.sharedSpaceID(for: entry.id) == nil {
                    Button {
                        Task { await model.shareEntry(entry) }
                    } label: {
                        Label("공유…", systemImage: "person.crop.circle.badge.plus")
                    }
                }
                if entry.offersPrayerRequestSharing {
                    Button {
                        sharePrayerRequests()
                    } label: {
                        Label("기도제목 나누기", systemImage: "hands.and.sparkles")
                    }
                }
                if model.groups != nil, entry.offersGroupPosting {
                    Button {
                        postToGroup()
                    } label: {
                        Label("그룹에 올리기", systemImage: "person.3")
                    }
                }
                Button("휴지통으로 이동", role: .destructive) {
                    model.moveToTrash(entry)
                }
            }
            .swipeActions(edge: .trailing) {
                Button(role: .destructive) {
                    model.moveToTrash(entry)
                } label: {
                    Label("삭제", systemImage: "trash")
                }
            }
            .sheet(item: $prayerRequestShareEntry) { entry in
                PrayerRequestShareSheet(entry: entry, groups: model.groups)
            }
            .groupPostComposer(
                $groupPostRequest, groups: model.groups, prayerNotes: model.groupPrayerNoteSource)
    }

    /// Opens the group composer filled from this entry (book report or testimony).
    private func postToGroup() {
        #if os(macOS)
        // The inline editor may hold unsaved text for this entry; the composer reads the saved one.
        model.flushOpenEditor()
        let saved = model.entryRecord(id: entry.id) ?? entry
        #else
        let saved = entry
        #endif
        guard saved.offersGroupPosting else { return }
        groupPostRequest = GroupPostRequest(draft: model.groupPostDraft(for: saved))
    }

    private func sharePrayerRequests() {
        #if os(macOS)
        // The inline editor may hold unsaved text for this entry; the sheet reads the saved one.
        model.flushOpenEditor()
        let saved = model.entryRecord(id: entry.id) ?? entry
        guard saved.offersPrayerRequestSharing else { return }
        prayerRequestShareEntry = saved
        #else
        prayerRequestShareEntry = entry
        #endif
    }

    private func edit() {
        #if os(macOS)
        model.selectEntry(entry.id)
        #else
        model.beginEditing(entry)
        #endif
    }
}
