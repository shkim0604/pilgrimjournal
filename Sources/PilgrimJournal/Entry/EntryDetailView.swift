import JournalDomain
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

#if os(macOS)
import AppKit
#endif
#if os(iOS)
import QuickLook
import UIKit
#endif

struct EntryDetailView: View {
    @EnvironmentObject private var model: AppModel
    @State private var isPresentingHistory = false
    @State private var isPresentingPrayerRequestShare = false
    @State private var groupPostRequest: GroupPostRequest?
    let entry: JournalEntryRecord

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                kindBadge
                if let notebook = entry.notebookName {
                    Label(NotebookDisplayName.displayName(notebook), systemImage: "book.closed")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Text(
                    entry.title.isEmpty
                        ? model.kindDefinition(for: entry.kind).displayName : entry.title
                )
                .font(.largeTitle.bold())
                .foregroundStyle(JournalTheme.ink)
                Text(entry.occurredAt.formatted(date: .long, time: .shortened))
                    .foregroundStyle(JournalTheme.inkSecondary)
                if let location = entry.details.locationName {
                    Label(location, systemImage: "mappin.and.ellipse")
                        .font(.callout)
                        .foregroundStyle(JournalTheme.inkSecondary)
                }
                typeDetails
                MarkdownPreviewView(markdown: ScrapMarker.removingMarkerLines(from: entry.body))
                AttachmentEditorSection(
                    entryID: entry.id,
                    ensureEntryID: { entry.id },
                    allowsImport: false
                )
                if !entry.visibleTags.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            ForEach(entry.visibleTags, id: \.self) { tag in
                                TagChip(tag: tag)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: 720, alignment: .leading)
            .padding(24)
            .frame(maxWidth: .infinity)
        }
        // The page is paper to the screen edge, not a sheet that stops mid-screen.
        .background(JournalTheme.paper)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button("편집") {
                    model.beginEditing(entry)
                }
            }
            ToolbarItem(placement: .secondaryAction) {
                Button {
                    isPresentingHistory = true
                } label: {
                    Label("수정 이력", systemImage: "clock.arrow.circlepath")
                }
            }
            if entry.offersPrayerRequestSharing {
                ToolbarItem(placement: .secondaryAction) {
                    Button {
                        isPresentingPrayerRequestShare = true
                    } label: {
                        Label("기도제목 나누기", systemImage: "hands.and.sparkles")
                    }
                }
            }
            // Book report (reading note) or testimony, filled from this entry.
            if model.groups != nil, entry.offersGroupPosting {
                ToolbarItem(placement: .secondaryAction) {
                    Button {
                        groupPostRequest = GroupPostRequest(draft: model.groupPostDraft(for: entry))
                    } label: {
                        Label("그룹에 올리기", systemImage: "person.3")
                    }
                }
            }
        }
        .sheet(isPresented: $isPresentingHistory) {
            RevisionHistoryView(entry: entry)
        }
        .sheet(isPresented: $isPresentingPrayerRequestShare) {
            PrayerRequestShareSheet(entry: entry, groups: model.groups)
        }
        .groupPostComposer(
            $groupPostRequest, groups: model.groups, prayerNotes: model.groupPrayerNoteSource)
    }

    private var kindBadge: some View {
        let definition = model.kindDefinition(for: entry.kind)
        return Text(definition.displayName)
            .font(.caption.weight(.semibold))
            .foregroundStyle(JournalTheme.categoryColor(for: definition))
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                JournalTheme.categoryColor(for: definition).opacity(0.12),
                in: Capsule()
            )
            .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private var typeDetails: some View {
        switch entry.kind.builtIn {
        case .prayer?:
            if let topics = entry.details.prayerTopics, !topics.isEmpty {
                PrayerTopicReadOnlyList(
                    topics: topics,
                    categories: entry.details.prayerCategories ?? [])
            }
        case .bibleStudy?:
            if let reference = entry.details.scriptureReference, !reference.isEmpty {
                Label(reference, systemImage: "book.closed")
            }
        case .reading?:
            if let title = entry.details.bookTitle, !title.isEmpty {
                Label(
                    [title, entry.details.bookAuthor].compactMap { $0 }.joined(separator: " · "),
                    systemImage: "books.vertical"
                )
            }
        case .diary?:
            if let mood = entry.details.mood, !mood.isEmpty {
                Label(mood, systemImage: "face.smiling")
            }
        case .memo?:
            EmptyView()
        default:
            EmptyView()
        }
    }
}

struct RevisionHistoryView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var model: AppModel
    let entry: JournalEntryRecord
    var onRestore: (() -> Void)?

    var body: some View {
        NavigationStack {
            List(model.revisions(for: entry.id)) { revision in
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(
                            revision.snapshot.title.isEmpty
                                ? String(localized: "제목 없음") : revision.snapshot.title
                        )
                        .font(.headline)
                        if revision.id == entry.currentRevisionID {
                            Text("현재")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Text(revision.snapshot.body)
                        .lineLimit(3)
                        .foregroundStyle(.secondary)
                    Text("\(revision.createdAt.formatted()) · \(revision.deviceID)")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                    if revision.id != entry.currentRevisionID {
                        Button("이 버전으로 복원") {
                            model.restoreRevision(entryID: entry.id, revisionID: revision.id)
                            onRestore?()
                            dismiss()
                        }
                    }
                }
                .padding(.vertical, 4)
            }
            .navigationTitle("수정 이력")
            .toolbar {
                Button("닫기") { dismiss() }
            }
        }
        .frame(minWidth: 460, minHeight: 420)
    }
}
