import SwiftUI

struct DiscoveredModel: Identifiable, Hashable {
    let id: String
    let ownedBy: String?
    let note: String?
}

struct SettingsView: View {
    @EnvironmentObject var coordinator: AppCoordinator
    @State private var hasAPIKey: Bool = !KeychainHelper.loadAPIKey().isEmpty

    private var lyricsCoveredCount: Int {
        coordinator.tracks.filter { $0.lyricsRelativePath != nil }.count
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("AI 音乐助手") {
                    NavigationLink {
                        DeepSeekSettingsView(onKeyChanged: {
                            hasAPIKey = !KeychainHelper.loadAPIKey().isEmpty
                        })
                        .environmentObject(coordinator)
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(
                                        LinearGradient(
                                            colors: [Color(red: 1.0, green: 0.24, blue: 0.55), Color.purple],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        )
                                    )
                                    .frame(width: 30, height: 30)
                                Image(systemName: "sparkles")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                            }
                            Text("DeepSeek 模型配置")
                            Spacer()
                            Text(hasAPIKey ? coordinator.apiModel : "未配置 Key")
                                .font(.subheadline)
                                .foregroundStyle(hasAPIKey ? Color.secondary : Color.orange)
                                .lineLimit(1)
                        }
                    }

                    NavigationLink {
                        MemorySettingsView()
                            .environmentObject(coordinator)
                    } label: {
                        HStack(spacing: 12) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(
                                        LinearGradient(
                                            colors: [Color.orange, Color(red: 1.0, green: 0.24, blue: 0.55)],
                                            startPoint: .topLeading,
                                            endPoint: .bottomTrailing
                                        )
                                    )
                                    .frame(width: 30, height: 30)
                                Image(systemName: "brain.head.profile")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.white)
                            }
                            Text("DSH 听歌记忆")
                            Spacer()
                            Text("\(coordinator.memories.count) 条")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    }

                    LabeledContent {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(coordinator.isDSHReady ? Color.green : Color.orange)
                                .frame(width: 8, height: 8)
                            Text(coordinator.isDSHReady ? "运行中" : "启动中")
                        }
                    } label: {
                        Text("本机 DSH 内核")
                    }
                }

                Section("离线曲库与歌词") {
                    LabeledContent("离线歌曲", value: "\(coordinator.tracks.count) 首")
                    LabeledContent("已匹配歌词", value: "\(lyricsCoveredCount) / \(coordinator.tracks.count) 首")
                    LabeledContent("本地歌单", value: "\(coordinator.playlists.count) 个")
                    LabeledContent("已占用存储", value: TimeFormatter.megabytes(coordinator.repository.totalStorageBytes()))
                }

                Section("关于妞妞音乐") {
                    LabeledContent("已接入音源", value: "B站 · YouTube · SoundCloud · Audius")
                    LabeledContent("版本", value: "0.3.0")
                }
            }
            .contentMargins(.bottom, 130, for: .scrollContent)
            .navigationTitle("设置")
            .onAppear {
                hasAPIKey = !KeychainHelper.loadAPIKey().isEmpty
            }
        }
    }
}

private struct DeepSeekSettingsView: View {
    @EnvironmentObject var coordinator: AppCoordinator
    var onKeyChanged: () -> Void

    @State private var apiKeyInput: String = KeychainHelper.loadAPIKey()
    @State private var savedBanner = false
    @State private var isLoadingModels = false
    @State private var modelsFetchMessage: String?
    @State private var remoteModels: [DiscoveredModel] = []
    @State private var customModelInput = ""

    private let knownDeepSeekModels: [DiscoveredModel] = [
        DiscoveredModel(id: "deepseek-chat", ownedBy: "deepseek", note: "DeepSeek 官方对话主力模型（支持工具调用）"),
        DiscoveredModel(id: "deepseek-reasoner", ownedBy: "deepseek", note: "DeepSeek 官方深度推理模型"),
        DiscoveredModel(id: "deepseek-flash", ownedBy: "deepseek", note: "DeepSeek Flash 高速模型"),
        DiscoveredModel(id: "deepseek-v4-pro", ownedBy: "deepseek", note: "DeepSeek V4 Pro 旗舰模型")
    ]

    private var displayedModels: [DiscoveredModel] {
        remoteModels.isEmpty ? knownDeepSeekModels : remoteModels
    }

    var body: some View {
        Form {
            Section {
                SecureField("填入 DeepSeek API Key (sk-...)", text: $apiKeyInput)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                TextField("API Base URL", text: $coordinator.apiBaseURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)

                Button {
                    KeychainHelper.saveAPIKey(apiKeyInput)
                    onKeyChanged()
                    coordinator.syncSettingsToDSH()
                    savedBanner = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        savedBanner = false
                    }
                    Task {
                        await fetchModelsFromAPI()
                    }
                } label: {
                    HStack {
                        Text("保存配置并拉取最新模型列表")
                            .fontWeight(.medium)
                        Spacer()
                        if savedBanner {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        }
                    }
                }
            } header: {
                Text("接口与凭据")
            } footer: {
                Text("API Key 仅保存在当前 iPhone 的系统 Keychain 中，由「妞妞音乐」原生网络层直连 DeepSeek API。")
            }

            Section {
                HStack {
                    Text("当前选中模型")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(coordinator.apiModel.isEmpty ? "未选择" : coordinator.apiModel)
                        .fontWeight(.semibold)
                        .foregroundStyle(.pink)
                }

                Button {
                    KeychainHelper.saveAPIKey(apiKeyInput)
                    onKeyChanged()
                    Task {
                        await fetchModelsFromAPI()
                    }
                } label: {
                    HStack {
                        Label("从接口刷新最新可用模型", systemImage: "arrow.clockwise")
                        Spacer()
                        if isLoadingModels {
                            ProgressView()
                        }
                    }
                }
                .disabled(isLoadingModels)

                if let msg = modelsFetchMessage {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                ForEach(displayedModels) { model in
                    Button {
                        selectModel(model.id)
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(model.id)
                                    .font(.body.weight(coordinator.apiModel == model.id ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                                if let note = model.note {
                                    Text(note)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                } else if let owner = model.ownedBy, !owner.isEmpty {
                                    Text(owner)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if coordinator.apiModel == model.id {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.pink)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }

                HStack(spacing: 8) {
                    TextField("或手动输入任意模型 ID", text: $customModelInput)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("选用") {
                        let trimmed = customModelInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !trimmed.isEmpty else { return }
                        selectModel(trimmed)
                        customModelInput = ""
                    }
                    .disabled(customModelInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } header: {
                Text(remoteModels.isEmpty ? "选择模型（参考列表，填入 Key 后自动拉取最新）" : "选择模型（实时拉取自接口，共 \(remoteModels.count) 个）")
            }
        }
        .contentMargins(.bottom, 130, for: .scrollContent)
        .navigationTitle("DeepSeek 配置")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if !KeychainHelper.loadAPIKey().isEmpty && remoteModels.isEmpty {
                await fetchModelsFromAPI()
            }
        }
    }

    private func selectModel(_ modelId: String) {
        coordinator.apiModel = modelId
        coordinator.syncSettingsToDSH()
    }

    private func fetchModelsFromAPI() async {
        let key = KeychainHelper.loadAPIKey()
        guard !key.isEmpty else {
            modelsFetchMessage = "先填入 API Key 即可实时拉取 DeepSeek 最新支持的模型列表"
            return
        }

        let cleanBase = coordinator.apiBaseURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let endpointStr = cleanBase.hasSuffix("/models") ? cleanBase : "\(cleanBase)/models"
        guard let url = URL(string: endpointStr) else {
            modelsFetchMessage = "无效的 API Base URL"
            return
        }

        isLoadingModels = true
        modelsFetchMessage = "正在从 \(url.host ?? "接口") 拉取最新模型列表..."
        defer { isLoadingModels = false }

        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 15
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                modelsFetchMessage = "拉取失败 (HTTP \(http.statusCode))，已保留下方参考列表与手动输入"
                return
            }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let arr = json["data"] as? [[String: Any]] else {
                modelsFetchMessage = "接口未返回标准模型列表，可直接手动输入模型 ID"
                return
            }
            let parsed: [DiscoveredModel] = arr.compactMap { item in
                guard let id = item["id"] as? String, !id.isEmpty else { return nil }
                return DiscoveredModel(id: id, ownedBy: item["owned_by"] as? String, note: nil)
            }.sorted { $0.id < $1.id }

            if parsed.isEmpty {
                modelsFetchMessage = "接口返回模型列表为空"
            } else {
                remoteModels = parsed
                modelsFetchMessage = "已实时拉取到 \(parsed.count) 个可用模型，点选任意一项即可切换"
            }
        } catch {
            modelsFetchMessage = "拉取模型失败：\(error.localizedDescription)"
        }
    }
}

private struct MemorySettingsView: View {
    @EnvironmentObject var coordinator: AppCoordinator
    @State private var newFact = ""

    var body: some View {
        Form {
            Section {
                HStack(spacing: 8) {
                    TextField("添加偏好（如：喜欢周杰伦原版）", text: $newFact)
                    Button("添加") {
                        coordinator.addMemory(newFact)
                        newFact = ""
                    }
                    .disabled(newFact.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            } header: {
                Text("手动添加听歌偏好")
            } footer: {
                Text("平时直接对 DSH 说「记住我喜欢…」，它也会自动帮你存到这里，杀后台或开新对话都不会丢失。")
            }

            Section("已保存的记忆 (\(coordinator.memories.count))") {
                if coordinator.memories.isEmpty {
                    Text("还没有保存听歌记忆，试着跟 DSH 说一句「记住我跑步喜欢听节奏快的粤语歌」吧！")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(coordinator.memories) { item in
                        Text(item.fact)
                            .swipeActions(edge: .trailing) {
                                Button(role: .destructive) {
                                    coordinator.deleteMemory(id: item.id)
                                } label: {
                                    Label("删除", systemImage: "trash")
                                }
                            }
                    }
                }
            }

            Section("对话记录") {
                LabeledContent("当前保存消息数", value: "\(coordinator.messages.count) 条")
                Button("清空历史对话记录", role: .destructive) {
                    coordinator.resetChat()
                }
            }
        }
        .contentMargins(.bottom, 130, for: .scrollContent)
        .navigationTitle("DSH 听歌记忆")
        .navigationBarTitleDisplayMode(.inline)
    }
}
