import AuthenticationServices
import JournalDomain
import JournalGroups
import PilgrimAPI
import SwiftUI

#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Settings → AI 연동 (Gemini MCP): opt-in one-way mirror controls by kind and notebook,
/// endpoint URL copy for Gemini web/mobile, connected OAuth clients, and server-mirror purge.
struct MCPSettingsView: View {
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var appModel: AppModel
    @ObservedObject var groups: GroupsController
    @ObservedObject var coordinator: MCPSyncCoordinator

    @State private var copiedEndpoint = false
    @State private var isConfirmingDelete = false
    @State private var alsoRevokeTokensOnDelete = true

    var body: some View {
        Form {
            overviewSection

            if groups.accountState.hasServerSession {
                syncToggleSection
                if coordinator.scope.enabled {
                    kindSelectionSection
                    notebookSelectionSection
                    syncStatusSection
                    endpointSection
                }
                connectionsSection
                dangerSection
            } else {
                signInPromptSection
            }

            if let error = coordinator.errorMessage {
                Section {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.red)
                        .textSelection(.enabled)
                }
            }
        }
        .navigationTitle("AI 연동 (Gemini)")
        #if os(macOS)
        .formStyle(.grouped)
        #endif
        .task {
            if groups.accountState == .unknown {
                await groups.loadAccount()
            }
            if groups.accountState.hasServerSession {
                await coordinator.loadStatus()
                await appModel.pullMCPInboxIfNeeded()
            }
        }
        .onChange(of: groups.accountState) { _, state in
            if state.hasServerSession {
                Task { await coordinator.loadStatus() }
            }
        }
        .confirmationDialog(
            "서버에 동기화된 AI 미러 데이터를 모두 삭제할까요?",
            isPresented: $isConfirmingDelete,
            titleVisibility: .visible
        ) {
            Button("미러 데이터 삭제 및 연결 해제", role: .destructive) {
                Task { await coordinator.deleteServerMirror(revokeTokens: true) }
            }
            Button("미러 데이터만 삭제", role: .destructive) {
                Task { await coordinator.deleteServerMirror(revokeTokens: false) }
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("서버의 읽기 전용 사본만 삭제되며, 기기와 iCloud의 원본 기록은 그대로 유지됩니다.")
        }
    }

    private var overviewSection: some View {
        Section {
            Text(
                "Gemini 웹·모바일 앱에서 필그림 기록을 불러와 정리하고 요약할 수 있습니다. 원본 기록은 기기와 iCloud에만 유지되며, 아래에서 선택한 유형과 노트북의 텍스트만 읽기 전용으로 단방향 동기화됩니다(사진·첨부 제외)."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
        }
    }

    private var signInPromptSection: some View {
        Section("서버 로그인 필요") {
            Text("AI 연동을 사용하려면 먼저 Apple 계정으로 Pilgrim 서버에 로그인해 주세요. 무료 사용자도 모두 이용할 수 있습니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if groups.usesDevelopmentSignIn {
                Button("개발용 계정으로 로그인") {
                    Task { await groups.signInWithApple() }
                }
                .disabled(groups.isSigningIn)
            } else {
                SignInWithAppleButton(.continue) { request in
                    groups.prepareAppleButtonRequest(request)
                } onCompletion: { result in
                    Task { await groups.finishAppleButtonSignIn(result) }
                }
                .signInWithAppleButtonStyle(colorScheme == .dark ? .white : .black)
                .frame(height: 44)
                .disabled(groups.isSigningIn)
            }
            if groups.isSigningIn {
                ProgressView()
            }
            if let message = groups.signInMessage {
                Label(message, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }

    private var syncToggleSection: some View {
        Section {
            Toggle(
                "AI(Gemini) 연동 사용",
                isOn: Binding(
                    get: { coordinator.scope.enabled },
                    set: { newValue in
                        coordinator.scope.enabled = newValue
                        Task { await pushFullSync() }
                    }
                )
            )
            .disabled(coordinator.isSyncing)
            if coordinator.scope.enabled {
                Toggle(
                    "AI 글 작성 허용",
                    isOn: Binding(
                        get: { coordinator.scope.allowWrite },
                        set: { newValue in
                            coordinator.scope.allowWrite = newValue
                            Task { await pushFullSync() }
                        }
                    )
                )
                .disabled(coordinator.isSyncing)
            }
        } footer: {
            Text(
                "연동을 끄면 서버의 미러 데이터가 즉시 삭제됩니다. ‘AI 글 작성 허용’을 켜면 Gemini가 새 글을 만들거나 기존 글 끝에 내용을 덧붙일 수 있으며, 앱을 열 때 기기와 iCloud에 자동 반영됩니다."
            )
        }
    }

    private var kindSelectionSection: some View {
        let activeKinds = appModel.kindCatalog.activeKinds
        let allSelected = coordinator.scope.allowedKindIDs.isEmpty
        return Section {
            Toggle(
                "모든 유형 포함",
                isOn: Binding(
                    get: { allSelected },
                    set: { includeAll in
                        if includeAll {
                            coordinator.scope.allowedKindIDs = []
                        } else {
                            coordinator.scope.allowedKindIDs =
                                activeKinds
                                .filter { $0.kind != .diary && $0.kind != .unclassified }
                                .map(\.kind.id)
                        }
                        Task { await pushFullSync() }
                    }
                )
            )
            if !allSelected {
                ForEach(activeKinds) { definition in
                    let isIncluded = coordinator.scope.allowedKindIDs.contains(definition.kind.id)
                    Button {
                        toggleKind(definition.kind.id)
                    } label: {
                        HStack {
                            Label(definition.displayName, systemImage: definition.iconToken)
                                .foregroundStyle(.primary)
                            Spacer()
                            if isIncluded {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(JournalTheme.brandPrimary)
                            }
                        }
                    }
                }
            }
        } header: {
            Text("연동할 유형")
        } footer: {
            Text("일기 등 민감한 기록을 제외하고 독서노트·성경공부·기도노트만 선택해 연동할 수 있습니다.")
        }
    }

    private var notebookSelectionSection: some View {
        let allNotebooks = appModel.notebooks
        let allSelected =
            coordinator.scope.allowedNotebooks.isEmpty
            && coordinator.scope.includeUnassignedNotebook
        return Section {
            Toggle(
                "모든 노트북 포함",
                isOn: Binding(
                    get: { allSelected },
                    set: { includeAll in
                        if includeAll {
                            coordinator.scope.allowedNotebooks = []
                            coordinator.scope.includeUnassignedNotebook = true
                        } else {
                            coordinator.scope.allowedNotebooks = allNotebooks
                            coordinator.scope.includeUnassignedNotebook = false
                        }
                        Task { await pushFullSync() }
                    }
                )
            )
            if !allSelected {
                Toggle(
                    "노트북 없는 글 포함",
                    isOn: Binding(
                        get: { coordinator.scope.includeUnassignedNotebook },
                        set: { value in
                            coordinator.scope.includeUnassignedNotebook = value
                            Task { await pushFullSync() }
                        }
                    )
                )
                ForEach(allNotebooks, id: \.self) { name in
                    let isIncluded = coordinator.scope.allowedNotebooks.contains(name)
                    Button {
                        toggleNotebook(name)
                    } label: {
                        HStack {
                            Label(name, systemImage: "book.closed")
                                .foregroundStyle(.primary)
                            Spacer()
                            if isIncluded {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(JournalTheme.brandPrimary)
                            }
                        }
                    }
                }
            }
        } header: {
            Text("연동할 노트북")
        }
    }

    private var syncStatusSection: some View {
        Section("동기화 상태") {
            LabeledContent("동기화된 기록", value: "\(coordinator.syncedEntryCount)개")
            if let lastSynced = coordinator.lastSyncedAt {
                LabeledContent(
                    "마지막 동기화",
                    value: lastSynced.formatted(date: .abbreviated, time: .shortened)
                )
            }
            Button {
                Task { await pushFullSync() }
            } label: {
                if coordinator.isSyncing {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("동기화 중…")
                    }
                } else {
                    Label("지금 동기화", systemImage: "arrow.triangle.2.circlepath")
                }
            }
            .disabled(coordinator.isSyncing)
        }
    }

    private var endpointSection: some View {
        Section {
            HStack {
                Text(coordinator.endpointURL)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
                Spacer()
                Button(copiedEndpoint ? "복사됨" : "복사") {
                    copyToPasteboard(coordinator.endpointURL)
                    copiedEndpoint = true
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        } header: {
            Text("Gemini 연결 주소 (MCP)")
        } footer: {
            Text(
                "gemini.google.com → 설정 → 연결된 앱(Custom apps)에 위 주소를 등록하고 Apple 계정으로 로그인하면 웹과 모바일 Gemini 앱에서 바로 사용할 수 있습니다."
            )
        }
    }

    private var connectionsSection: some View {
        Section("연결된 AI 클라이언트") {
            if coordinator.connections.isEmpty {
                Text("연결된 AI 클라이언트가 없습니다.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(coordinator.connections) { connection in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(connection.clientName ?? connection.clientId)
                            Text(
                                "연결일: \(connection.createdAt.formatted(date: .abbreviated, time: .shortened))"
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("연결 해제", role: .destructive) {
                            Task { await coordinator.revokeConnection(id: connection.id) }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private var dangerSection: some View {
        Section {
            Button("서버 미러 데이터 모두 삭제…", role: .destructive) {
                isConfirmingDelete = true
            }
            .disabled(coordinator.isSyncing)
        }
    }

    private func toggleKind(_ kindID: String) {
        if let idx = coordinator.scope.allowedKindIDs.firstIndex(of: kindID) {
            coordinator.scope.allowedKindIDs.remove(at: idx)
        } else {
            coordinator.scope.allowedKindIDs.append(kindID)
        }
        Task { await pushFullSync() }
    }

    private func toggleNotebook(_ name: String) {
        if let idx = coordinator.scope.allowedNotebooks.firstIndex(of: name) {
            coordinator.scope.allowedNotebooks.remove(at: idx)
        } else {
            coordinator.scope.allowedNotebooks.append(name)
        }
        Task { await pushFullSync() }
    }

    private func pushFullSync() async {
        await appModel.pullMCPInboxIfNeeded()
        let allEntries =
            (try? appModel.repository.list(kind: nil, includeDeleted: false, limit: 100_000)) ?? []
        await coordinator.syncFull(entries: allEntries, catalog: appModel.kindCatalog)
    }

    private func copyToPasteboard(_ text: String) {
        #if os(iOS)
        UIPasteboard.general.string = text
        #elseif os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }
}
