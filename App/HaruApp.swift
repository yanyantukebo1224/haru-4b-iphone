import AVFoundation
import HaruKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct HaruApp: App {
    var body: some Scene {
        WindowGroup { ConversationView() }
    }
}

private enum HaruVoice: String, CaseIterable {
    case male, female

    var label: String { self == .male ? "男性" : "女性" }
    var reference: URL? { self == .male ? HaruReferenceVoice.male.url : HaruReferenceVoice.female.url }
}

private struct HaruSavedVoice: Identifiable, Codable {
    let id: String
    var name: String
    var filename: String
    var createdAt: Date

    var url: URL {
        URL.applicationSupportDirectory.appending(path: "HaruVoices").appending(path: filename)
    }
}

private struct ConversationView: View {
    private enum ImportKind { case model, reference }

    private struct StoredModel: Identifiable {
        let engine: HaruEngine
        let url: URL
        let location: String
        let bytes: Int?

        var id: URL { url }
    }

    private static let accent = Color(red: 0.55, green: 0.90, blue: 1)
    private static let liveAccent = Color(red: 1, green: 0.57, blue: 0.55)
    private static let actionText = Color(red: 0.05, green: 0.10, blue: 0.17)

    @StateObject private var audio = HaruConversation()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openURL) private var openURL
    @ScaledMetric(relativeTo: .title2) private var actionIconSize = 28.0
    @AppStorage("haru.modelBookmark") private var bookmark = Data()
    @AppStorage("haru.ggufBookmark") private var ggufBookmark = Data()
    @AppStorage("haru.engine") private var engine: HaruEngine = .mlx
    @AppStorage("haru.voiceID") private var voiceID = "male"
    @AppStorage("haru.voiceLibrary") private var voiceLibraryData = Data()
    @AppStorage("haru.conversationInstructions") private var instructions: String?
    @State private var model: URL?
    @State private var storedModels: [StoredModel] = []
    @State private var modelToDelete: StoredModel?
    @State private var confirmModelDeletion = false
    @State private var savedVoices: [HaruSavedVoice] = []
    @State private var pendingVoiceURL: URL?
    @State private var voiceNameDraft = ""
    @State private var showVoiceNamePrompt = false
    @State private var voiceToDelete: HaruSavedVoice?
    @State private var confirmVoiceDeletion = false
    @State private var checkingFiles = true
    @State private var showSettings = false
    @State private var showTiming = false
    @State private var importKind: ImportKind = .model
    @State private var showImporter = false
    @State private var showVoiceRecorder = false
    @State private var importing = false
    @State private var error: String?
    @State private var downloadTask: Task<Void, Never>?
    @State private var downloadProgress: HaruModelDownloadProgress?
    @State private var downloadMessage: String?

    private var canConfigure: Bool { audio.status == .idle && !checkingFiles && !importing && downloadTask == nil }
    private var installed: URL { engine.downloadedModelURL }
    private var isLive: Bool { audio.status == .running }
    private var showEnd: Bool { isLive || audio.status == .paused }
    private var actionAccent: Color { isLive ? Self.liveAccent : Self.accent }
    private var actionEnabled: Bool { !checkingFiles && !importing && audio.status != .closing }

    var body: some View {
        NavigationStack {
            GeometryReader { viewport in
                ScrollView {
                    VStack(spacing: 12) {
                        VStack(spacing: 28) {
                            VStack(spacing: 10) {
                                Text(statusLabel)
                                    .font(.largeTitle.bold())
                                    .accessibilityAddTraits(.isHeader)
                                if let statusHint {
                                    Text(statusHint)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .multilineTextAlignment(.center)
                            primaryAction
                        }
                        configurationSummary
                        conversationControls
                    }
                    .frame(maxWidth: 420)
                    .frame(maxWidth: .infinity, minHeight: max(0, viewport.size.height - 56))
                    .padding(.horizontal, 24)
                    .padding(.vertical, 28)
                }
            }
            .background {
                LinearGradient(colors: [
                    Color(red: 17 / 255, green: 28 / 255, blue: 53 / 255),
                    Color(red: 9 / 255, green: 14 / 255, blue: 29 / 255),
                    Color(red: 17 / 255, green: 22 / 255, blue: 38 / 255),
                ], startPoint: .topLeading, endPoint: .bottomTrailing)
                .ignoresSafeArea()
            }
            .navigationTitle("Haru-4B")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("設定", systemImage: "slider.horizontal.3") { showSettings = true }
                        .labelStyle(.iconOnly)
                        .disabled(audio.status != .idle)
                }
            }
            .sheet(isPresented: $showSettings) { settings }
            .task {
                restoreFiles()
                checkingFiles = false
            }
            .onChange(of: engine) { _, _ in
                error = nil
                downloadMessage = nil
                restoreFiles()
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { downloadTask?.cancel() }
                if phase == .active, canConfigure { restoreFiles() }
            }
            .onChange(of: audio.status) { _, status in
                if status == .idle { showTiming = false }
            }
        }
        .tint(Self.accent)
        .preferredColorScheme(.dark)
    }

    private var statusLabel: String {
        if checkingFiles { return "準備を確認中" }
        if importing { return "ファイルを確認中" }
        if downloadTask != nil { return "モデルを準備中" }
        return switch audio.status {
        case .loading: "会話を準備中"
        case .connecting: "マイクに接続中"
        case .running: "マイクはオン"
        case .idle: model == nil ? "モデルの準備" : "マイクはオフ"
        case .paused: "マイクはオフ"
        case .closing: "会話を終了中"
        }
    }

    private var statusHint: String? {
        if checkingFiles || importing { return nil }
        if downloadTask != nil { return downloadStatus }
        return switch audio.status {
        case .idle: model == nil ? "会話するにはモデルが必要です。" : "マイクをオンにすると会話が始まります。"
        case .loading: "モデルを読み込んでいます。"
        case .running: "そのまま日本語で話してください。"
        case .paused: "マイクをオンにすると会話を再開します。"
        case .connecting, .closing: nil
        }
    }

    private var actionLabel: (title: String, icon: String) {
        if downloadTask != nil { return ("ダウンロード状況", "arrow.down.circle") }
        if audio.status == .idle && model == nil { return ("モデルを追加", "plus.circle") }
        return switch audio.status {
        case .loading: ("準備をキャンセル", "xmark")
        case .running, .connecting: ("マイクをオフ", "mic.slash.fill")
        case .idle, .paused, .closing: ("マイクをオン", "mic.fill")
        }
    }

    private var primaryAction: some View {
        let label = actionLabel
        return Button {
            if downloadTask != nil || (audio.status == .idle && model == nil) {
                showSettings = true
            } else {
                toggleMicrophone()
            }
        } label: {
            VStack(spacing: 10) {
                if audio.status == .loading || audio.status == .closing || checkingFiles || importing {
                    ProgressView().tint(Self.actionText).accessibilityHidden(true)
                } else {
                    Image(systemName: label.icon)
                        .font(.system(size: actionIconSize, weight: .semibold))
                        .accessibilityHidden(true)
                }
                Text(label.title)
                    .font(.headline)
                    .multilineTextAlignment(.center)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity, minHeight: 108)
            .foregroundStyle(Self.actionText)
            .background(actionAccent, in: RoundedRectangle(cornerRadius: 28))
            .contentShape(.interaction, RoundedRectangle(cornerRadius: 28))
        }
        .buttonStyle(.plain)
        .frame(maxWidth: 246)
        .opacity(actionEnabled ? 1 : 0.52)
        .disabled(!actionEnabled)
    }

    private var configurationSummary: some View {
        VStack(spacing: 12) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 5) {
                    Label("推論エンジン", systemImage: "cpu")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(engine.label)
                        .font(.headline)
                }
                Spacer(minLength: 12)
                VStack(alignment: .trailing, spacing: 5) {
                    Label("返答の声", systemImage: "waveform")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(selectedVoiceLabel)
                        .font(.headline)
                }
            }

            Divider().overlay(.white.opacity(0.12))

            HStack(alignment: .center, spacing: 10) {
                Label("モデル", systemImage: "shippingbox")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                VStack(alignment: .trailing, spacing: 3) {
                    Text(model == nil ? "未準備" : "準備済み")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(model == nil ? Self.liveAccent : Self.accent)
                    if let model {
                        Text(model.lastPathComponent)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if let bytes = storedModels.first(where: { $0.url.standardizedFileURL == model.standardizedFileURL })?.bytes {
                            Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            Button {
                showSettings = true
            } label: {
                Label("モデル・音声の設定", systemImage: "slider.horizontal.3")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .tint(.white.opacity(0.9))
            .disabled(audio.status != .idle || checkingFiles || importing || downloadTask != nil)
        }
        .padding(16)
        .frame(maxWidth: 420)
        .background(.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22)
                .stroke(.white.opacity(0.10), lineWidth: 1)
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var conversationControls: some View {
        VStack(spacing: 4) {
            ProgressView(value: audio.inputLevel)
                .tint(actionAccent)
                .frame(width: 80, height: 14)
                .opacity(isLive ? 1 : 0)
                .accessibilityLabel("マイク入力レベル")
                .accessibilityHidden(!isLive)
            Button("会話を終了", systemImage: "phone.down", action: audio.stop)
                .buttonStyle(.bordered)
                .controlSize(.large)
                .tint(.white)
                .opacity(showEnd ? 1 : 0)
                .disabled(!showEnd)
                .accessibilityHidden(!showEnd)
        }
        if let message = error ?? audio.failure?.localizedDescription {
            Text(message)
                .foregroundStyle(Self.liveAccent)
                .font(.subheadline)
                .multilineTextAlignment(.center)
            if error == nil, let failure = audio.failure, case HaruError.microphone = failure,
               let url = URL(string: UIApplication.openSettingsURLString) {
                Button("設定でマイクを許可") { openURL(url) }
            }
        }
        if let inferenceMs = audio.inferenceMs {
            DisclosureGroup(isExpanded: $showTiming) {
                VStack(spacing: 5) {
                    LabeledContent("推論の中央値", value: "\(Int(inferenceMs.rounded())) ms")
                    if audio.playbackMs != nil {
                        Text("往復は入力フレームの末尾から対応する出力の再生までの推定です。")
                    }
                }
                .padding(.top, 5)
            } label: {
                if let playbackMs = audio.playbackMs {
                    Label("音声の往復 約 \(playbackMs) ms", systemImage: "clock")
                } else {
                    Label("応答時間", systemImage: "clock")
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .tint(.secondary)
            .frame(maxWidth: 246)
        }
    }

    private var settings: some View {
        NavigationStack {
            Form {
                Section {
                    NavigationLink("会話の指示") {
                        HaruInstructionsEditor(instructions: $instructions)
                    }
                }
                Section("返答の声") {
                    Picker("使用する声", selection: $voiceID) {
                        ForEach(HaruVoice.allCases, id: \.rawValue) { item in
                            Text(item.label).tag(item.rawValue)
                        }
                        ForEach(savedVoices) { item in
                            Text(item.name).tag(item.id)
                        }
                    }
                    .disabled(!canConfigure)
                    Button {
                        showVoiceRecorder = true
                    } label: {
                        Label("新しい声を録音", systemImage: "mic.badge.plus")
                    }
                    .disabled(!canConfigure)
                    Button("音声ファイルをライブラリに追加") { choose(.reference) }
                        .disabled(!canConfigure)
                    if !savedVoices.isEmpty {
                        DisclosureGroup("登録した音声を管理") {
                            ForEach(savedVoices) { item in
                                HStack {
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.name)
                                        Text(item.createdAt, style: .date)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if voiceID == item.id {
                                        Image(systemName: "checkmark.circle.fill").foregroundStyle(.cyan)
                                    }
                                    Button(role: .destructive) {
                                        voiceToDelete = item
                                        confirmVoiceDeletion = true
                                    } label: {
                                        Image(systemName: "trash")
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(!canConfigure)
                                }
                            }
                        }
                    }
                }
                Section("モデル") {
                    Picker("推論エンジン", selection: $engine) {
                        ForEach(HaruEngine.allCases, id: \.self) { choice in
                            Text(choice.label).tag(choice)
                        }
                    }
                    .disabled(!canConfigure)
                    if downloadTask != nil {
                        ProgressView(value: Double(downloadProgress?.sourceBytesRead ?? 0),
                                     total: Double(engine.downloadBytes)) { Text(downloadStatus) }
                        Button("一時停止") { downloadTask?.cancel() }
                    } else if model == nil {
                        downloadActions
                    } else {
                        Label("モデル準備済み", systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                        if model != installed {
                            DisclosureGroup("モデルを取得") { downloadActions }
                        }
                    }
                    Button(engine == .mlx ? "Haru-JAフォルダーを選ぶ" : "GGUFファイルを選ぶ") { choose(.model) }
                        .disabled(!canConfigure)
                    if !storedModels.isEmpty {
                        DisclosureGroup("保存したモデルを管理") {
                            ForEach(storedModels) { stored in
                                Button(role: .destructive) {
                                    modelToDelete = stored
                                    confirmModelDeletion = true
                                } label: {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Label("\(stored.engine.label)のモデルを削除", systemImage: "trash")
                                        Text(storageDescription(for: stored))
                                            .font(.footnote)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .disabled(!canConfigure)
                    }
                    if let downloadMessage {
                        Text(downloadMessage).font(.footnote)
                    }
                }
                if importing || error != nil {
                    Section {
                        if importing { ProgressView("ファイルを確認中") }
                        if let error { Text(error).foregroundStyle(Self.liveAccent) }
                    }
                }
            }
            .navigationTitle("設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完了") { showSettings = false }
                }
            }
            .sheet(isPresented: $showVoiceRecorder) {
                HaruVoiceRecorder { url in
                    pendingVoiceURL = url
                    voiceNameDraft = "登録した声"
                    showVoiceNamePrompt = true
                }
            }
            .fileImporter(isPresented: $showImporter,
                          allowedContentTypes: importKind == .reference ? [.audio]
                            : engine == .mlx ? [.folder] : [UTType(filenameExtension: "gguf") ?? .data],
                          onCompletion: importFile)
            .alert("モデルを削除しますか？", isPresented: $confirmModelDeletion, presenting: modelToDelete) { stored in
                Button("削除", role: .destructive) { deleteModel(stored) }
                Button("キャンセル", role: .cancel) {}
            } message: { stored in
                Text("\(stored.engine.label)のモデル（\(storageDescription(for: stored))）をこのアプリから削除します。再び使うには、ダウンロードするかファイルを用意してください。")
            }
            .alert("音声に名前を付ける", isPresented: $showVoiceNamePrompt) {
                TextField("例：落ち着いた声", text: $voiceNameDraft)
                Button("保存") { savePendingVoice() }
                    .disabled(voiceNameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                Button("キャンセル", role: .cancel) {
                    if let pendingVoiceURL { try? FileManager.default.removeItem(at: pendingVoiceURL) }
                    pendingVoiceURL = nil
                }
            } message: {
                Text("ライブラリで見分けられる名前を付けてください。")
            }
            .confirmationDialog("この音声を削除しますか？", isPresented: $confirmVoiceDeletion, presenting: voiceToDelete) { item in
                Button("削除", role: .destructive) { deleteVoice(item) }
                Button("キャンセル", role: .cancel) {}
            } message: { item in
                Text("「\\(item.name)」をライブラリから削除します。")
            }
            .task {
                if canConfigure { restoreFiles() }
            }
        }
    }

    private func storageDescription(for stored: StoredModel) -> String {
        guard let bytes = stored.bytes else { return stored.location }
        let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
        return "\(stored.location) · \(size)"
    }

    private func refreshStoredModels() {
        let locations = HaruEngine.allCases.flatMap { engine in
            [(engine, engine.downloadedModelURL, "ダウンロード済み"),
             (engine, engine.sharedModelURL, "ファイル共有で追加")]
        }
        storedModels = locations.compactMap { engine, url, location in
            guard FileManager.default.fileExists(atPath: url.path) else { return nil }
            return StoredModel(engine: engine, url: url, location: location, bytes: try? engine.modelBytes(at: url))
        }
    }

    private func deleteModel(_ stored: StoredModel) {
        guard canConfigure else { return }
        let saved = stored.engine == .mlx ? bookmark : ggufBookmark
        var stale = false
        let selected = try? URL(resolvingBookmarkData: saved, options: [.withoutUI], relativeTo: nil,
                                bookmarkDataIsStale: &stale)
        let wasBookmarked = selected?.resolvingSymlinksInPath().path == stored.url.resolvingSymlinksInPath().path
        do {
            try FileManager.default.removeItem(at: stored.url)
            if wasBookmarked {
                if stored.engine == .mlx { bookmark = Data() } else { ggufBookmark = Data() }
            }
            error = nil
            downloadMessage = "\(stored.engine.label)のモデルを削除しました。"
        } catch {
            downloadMessage = error.localizedDescription
        }
        restoreFiles()
    }

    @ViewBuilder private var downloadActions: some View {
        Button(engine.canResumeDownload ? "ダウンロードを再開" : "モデルをダウンロード", action: downloadModel)
            .disabled(!canConfigure)
        Text(engine == .mlx ? "通信量は約10.5 GB。日本語用モデルとして約5.5 GBを保存します。"
             : "Q5_Kを約5.05 GB取得します。Q4_K（約4.52 GB）もGGUFファイルから読み込めます。")
            .font(.footnote)
            .foregroundStyle(.secondary)
        if engine.hasPartialDownload {
            Button("途中のデータを削除", role: .destructive, action: deletePartialDownload)
                .disabled(!canConfigure)
        }
    }

    private func restoreFiles() {
        refreshStoredModels()
        let saved = engine == .mlx ? bookmark : ggufBookmark
        model = storedModels.first { $0.engine == engine && $0.bytes != nil }?.url
        if !saved.isEmpty {
            do {
                var stale = false
                let selected = try URL(resolvingBookmarkData: saved, options: [.withoutUI], relativeTo: nil,
                                       bookmarkDataIsStale: &stale)
                if stale {
                    error = "モデルの場所を選び直してください。"
                } else {
                    model = selected
                }
            } catch {
                self.error = "モデルの場所を選び直してください。"
            }
        }
        savedVoices = (try? JSONDecoder().decode([HaruSavedVoice].self, from: voiceLibraryData)) ?? []
        if !savedVoices.contains(where: { $0.id == voiceID }) &&
            !HaruVoice.allCases.contains(where: { $0.rawValue == voiceID }) {
            voiceID = "male"
        }
    }

    private var downloadStatus: String {
        switch downloadProgress?.phase {
        case .downloading, nil: engine == .mlx ? "公式モデルをダウンロード中" : "GGUFをダウンロード中"
        case .converting: "日本語用モデルに変換中"
        case .checking: "モデルを検証中"
        }
    }

    private func downloadModel() {
        #if targetEnvironment(simulator)
        downloadMessage = "モデルの準備はiPhone実機で試してください。"
        #else
        guard canConfigure else { return }
        downloadMessage = nil
        downloadProgress = nil
        let idleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        let selected = engine
        downloadTask = Task.detached(priority: .userInitiated) {
            let result: Result<URL, Error>
            do {
                let installed = try await selected.prepareModel { progress in
                    await MainActor.run { downloadProgress = progress }
                }
                result = .success(installed)
            } catch {
                result = .failure(error)
            }
            let cancelled = Task.isCancelled
            await MainActor.run {
                UIApplication.shared.isIdleTimerDisabled = idleTimerWasDisabled
                downloadTask = nil
                switch result {
                case .success(let installed):
                    if selected == .mlx { bookmark = Data() } else { ggufBookmark = Data() }
                    model = installed
                    refreshStoredModels()
                    error = nil
                    downloadMessage = "モデルを保存しました。"
                case .failure(let failure):
                    downloadMessage = cancelled ? "ダウンロードを一時停止しました。" : failure.localizedDescription
                }
            }
        }
        #endif
    }

    private func deletePartialDownload() {
        guard canConfigure else { return }
        do {
            try engine.discardPartialDownload()
            downloadProgress = nil
            downloadMessage = "途中のデータを削除しました。"
        } catch {
            downloadMessage = error.localizedDescription
        }
    }

    private func choose(_ kind: ImportKind) {
        error = nil
        importKind = kind
        showImporter = true
    }

    private func importFile(_ result: Result<URL, Error>) {
        let kind = importKind
        let selectedEngine = engine
        importing = true
        Task {
            defer { importing = false }
            do {
                let url = try result.get()
                let newBookmark = try await Task.detached(priority: .userInitiated) { () -> Data? in
                    if kind == .model {
                        _ = try selectedEngine.modelBytes(at: url)
                        let accessing = url.startAccessingSecurityScopedResource()
                        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                        return try url.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil,
                                                    relativeTo: nil)
                    }
                    let accessing = url.startAccessingSecurityScopedResource()
                    defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                    let temporary = FileManager.default.temporaryDirectory
                        .appending(path: "haru-import-\\(UUID().uuidString).wav")
                    try HaruReferenceVoice.importFile(from: url, to: temporary)
                    return temporary
                }.value
                if let newBookmark {
                    if selectedEngine == .mlx { bookmark = newBookmark } else { ggufBookmark = newBookmark }
                    model = url
                } else if let newVoice = newBookmark {
                    pendingVoiceURL = URL(fileURLWithPath: String(decoding: newVoice, as: UTF8.self))
                    voiceNameDraft = url.deletingPathExtension().lastPathComponent
                    showVoiceNamePrompt = true
                } else {
                    pendingVoiceURL = url
                    voiceNameDraft = url.deletingPathExtension().lastPathComponent
                    showVoiceNamePrompt = true
                }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private var selectedVoiceLabel: String {
        HaruVoice(rawValue: voiceID)?.label ?? savedVoices.first(where: { $0.id == voiceID })?.name ?? "男性"
    }

    private var selectedVoiceReference: URL? {
        if let builtIn = HaruVoice(rawValue: voiceID) { return builtIn.reference }
        return savedVoices.first(where: { $0.id == voiceID })?.url
    }

    private func savePendingVoice() {
        guard let source = pendingVoiceURL else { return }
        let name = voiceNameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            let directory = URL.applicationSupportDirectory.appending(path: "HaruVoices")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let id = UUID().uuidString
            let destination = directory.appending(path: "\\(id).wav")
            if source.pathExtension.lowercased() == "wav" {
                try FileManager.default.copyItem(at: source, to: destination)
            } else {
                try HaruReferenceVoice.importFile(from: source, to: destination)
            }
            let item = HaruSavedVoice(id: id, name: name, filename: "\\(id).wav", createdAt: Date())
            savedVoices.append(item)
            voiceLibraryData = (try? JSONEncoder().encode(savedVoices)) ?? Data()
            voiceID = item.id
            try? FileManager.default.removeItem(at: source)
            pendingVoiceURL = nil
            error = nil
        } catch {
            self.error = "音声を保存できませんでした: \\(error.localizedDescription)"
        }
    }

    private func deleteVoice(_ item: HaruSavedVoice) {
        guard canConfigure else { return }
        do {
            try FileManager.default.removeItem(at: item.url)
            savedVoices.removeAll { $0.id == item.id }
            voiceLibraryData = (try? JSONEncoder().encode(savedVoices)) ?? Data()
            if voiceID == item.id { voiceID = "male" }
        } catch {
            error = error.localizedDescription
        }
    }

    private func toggleMicrophone() {
        error = nil
        switch audio.status {
        case .idle:
            guard let model, let reference = selectedVoiceReference else { return }
            do { try audio.start(engine: engine, model: model, reference: reference, instructions: instructions) }
            catch { self.error = error.localizedDescription }
        case .running, .connecting:
            audio.mute()
        case .paused:
            audio.resume()
        case .loading:
            audio.stop()
        case .closing:
            break
        }
    }
}

private struct HaruInstructionsEditor: View {
    @Environment(\.dismiss) private var dismiss
    @Binding private var instructions: String?
    @State private var draft: String

    init(instructions: Binding<String?>) {
        _instructions = instructions
        _draft = State(initialValue: instructions.wrappedValue ?? HaruConversationInstructions.defaultText)
    }

    private var normalized: String { HaruConversationInstructions.normalize(draft) }
    private var isValid: Bool { HaruConversationInstructions.isValid(normalized) }

    var body: some View {
        Form {
            Section {
                TextEditor(text: $draft)
                    .frame(minHeight: 190)
                    .accessibilityLabel("会話の指示")
            } footer: {
                if isValid {
                    Text("保存すると次に始める会話から反映されます。空欄で保存すると、この指示を省きます。")
                } else if normalized.unicodeScalars.count > HaruConversationInstructions.characterLimit {
                    Text("\(HaruConversationInstructions.characterLimit)文字以内にしてください。")
                } else {
                    Text("使えない文字が含まれています。")
                }
            }
            Section {
                Button("デフォルトに戻す") {
                    instructions = nil
                    draft = HaruConversationInstructions.defaultText
                }
                .disabled(instructions == nil && draft == HaruConversationInstructions.defaultText)
            }
        }
        .navigationTitle("会話の指示")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") {
                    instructions = normalized == HaruConversationInstructions.defaultText ? nil : normalized
                    dismiss()
                }
                .disabled(!isValid)
            }
        }
    }
}

private struct HaruVoiceRecorder: View {
    @Environment(\\.dismiss) private var dismiss
    let onSave: (URL) -> Void

    @State private var recorder: AVAudioRecorder?
    @State private var player: AVAudioPlayer?
    @State private var recordingURL: URL?
    @State private var isRecording = false
    @State private var isPlaying = false
    @State private var permissionDenied = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 22) {
                Image(systemName: isRecording ? "waveform.circle.fill" : "waveform.circle")
                    .font(.system(size: 64))
                    .foregroundStyle(isRecording ? .red : .cyan)
                Text(isRecording ? "録音中…" : recordingURL == nil ? "登録する声を録音" : "録音できました")
                    .font(.title2.bold())
                Text("静かな場所で、普段の声で10〜20秒ほど話してください。録音はこの端末内で処理されます。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                if isRecording {
                    Button(role: .destructive, action: stopRecording) {
                        Label("録音を終了", systemImage: "stop.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                } else if let recordingURL {
                    Button {
                        playRecording(recordingURL)
                    } label: {
                        Label(isPlaying ? "再生中" : "録音を再生", systemImage: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    Button {
                        startRecording()
                    } label: {
                        Label("録り直す", systemImage: "arrow.counterclockwise")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    Button {
                        stopPlayback()
                        onSave(recordingURL)
                        dismiss()
                    } label: {
                        Label("この音声を登録", systemImage: "checkmark.circle.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                } else {
                    Button(action: startRecording) {
                        Label("録音を開始", systemImage: "mic.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                }
                if permissionDenied {
                    Text("マイクが許可されていません。iPhoneの「設定」からHaru 4B AIのマイクを許可してください。")
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                if let error {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                Spacer(minLength: 0)
            }
            .padding(24)
            .navigationTitle("声の登録")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("キャンセル") {
                        stopPlayback()
                        if isRecording { stopRecording() }
                        if let recordingURL { try? FileManager.default.removeItem(at: recordingURL) }
                        dismiss()
                    }
                }
            }
        }
        .onDisappear {
            if isRecording { stopRecording() }
            stopPlayback()
        }
    }

    private func startRecording() {
        stopPlayback()
        permissionDenied = false
        error = nil
        AVAudioApplication.requestRecordPermission { granted in
            DispatchQueue.main.async {
                guard granted else {
                    permissionDenied = true
                    return
                }
                do {
                    let session = AVAudioSession.sharedInstance()
                    try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
                    try session.setActive(true)
                    let url = FileManager.default.temporaryDirectory
                        .appendingPathComponent("haru-voice-\\(UUID().uuidString).m4a")
                    let settings: [String: Any] = [
                        AVFormatIDKey: kAudioFormatMPEG4AAC,
                        AVSampleRateKey: 24_000,
                        AVNumberOfChannelsKey: 1,
                        AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
                    ]
                    let nextRecorder = try AVAudioRecorder(url: url, settings: settings)
                    guard nextRecorder.record() else {
                        throw NSError(domain: "HaruVoiceRecorder", code: 1,
                                      userInfo: [NSLocalizedDescriptionKey: "録音を開始できませんでした。"])
                    }
                    if let previousURL = recordingURL { try? FileManager.default.removeItem(at: previousURL) }
                    recordingURL = url
                    recorder = nextRecorder
                    isRecording = true
                } catch {
                    self.error = error.localizedDescription
                    try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
                }
            }
        }
    }

    private func stopRecording() {
        recorder?.stop()
        recorder = nil
        isRecording = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func playRecording(_ url: URL) {
        stopPlayback()
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default)
            try session.setActive(true)
            let nextPlayer = try AVAudioPlayer(contentsOf: url)
            nextPlayer.play()
            player = nextPlayer
            isPlaying = true
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func stopPlayback() {
        player?.stop()
        player = nil
        isPlaying = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}
