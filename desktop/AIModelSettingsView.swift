import SwiftUI

private enum ModelService: String, CaseIterable {
    case openAI = "OpenAI"
    case compatible = "兼容服务"
    case local = "本机服务"

    static let defaultOpenAIModel = "gpt-6-luna"
    static let openAIURL = "https://api.openai.com/v1"
    static let localURL = "http://127.0.0.1:11434/v1"
}

struct AIModelSettingsView: View {
    @EnvironmentObject private var settings: AIModelSettings
    @Environment(\.dismiss) private var dismiss
    @State private var service = ModelService.openAI
    @State private var address = ModelService.openAIURL
    @State private var model = ModelService.defaultOpenAIModel
    @State private var newKey = ""
    @State private var hasSavedKey = false
    @State private var message: String?
    @State private var retryMigration = false
    @State private var showModels = false
    @State private var confirmRemoval = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DeskSectionHeader(title: "AI 模型设置", subtitle: "选择负责生成终端命令的模型服务")
                .padding(24)
            VStack(alignment: .leading, spacing: 16) {
                Picker("模型服务", selection: Binding(get: { service }, set: selectService)) {
                    ForEach(ModelService.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented).labelsHidden().accessibilityLabel("模型服务")

                VStack(alignment: .leading, spacing: 6) {
                    Text("API 基础地址").font(.headline)
                    if service == .openAI {
                        Text(address).font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    } else {
                        TextField("API 基础地址", text: $address, prompt: Text("输入服务商提供的基础地址"))
                        Text("使用兼容 Chat Completions 的接口，例如以 /v1 结尾的地址。")
                            .font(.caption).foregroundStyle(DeskPalette.muted)
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("模型 ID").font(.headline)
                    HStack {
                        TextField("模型 ID", text: $model, prompt: Text(service == .local ? "输入已下载的模型名称" : "输入服务商提供的模型名称"))
                        Button("选择模型…") { showModels.toggle() }
                            .fixedSize()
                            .popover(isPresented: $showModels) {
                                ModelChooser(service: service, canFetch: canFetchModels, selected: model,
                                            fetch: fetchModels) { name in
                                    model = name
                                    showModels = false
                                }
                            }
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    Text("API 密钥").font(.headline)
                    SecureField("API 密钥", text: $newKey, prompt: Text(hasSavedKey ? "已在 RySSH 加密保存，留空可沿用" : "输入此地址使用的密钥"))
                    if (!hasSavedKey || retryMigration) && settings.configuration != nil && (try? checkedEndpoint()) != nil && newKey.isEmpty {
                        Button("迁移旧钥匙串密钥…") {
                            do {
                                try settings.migrateLegacyKey(for: address)
                                hasSavedKey = true
                                retryMigration = false
                                message = nil
                            } catch {
                                hasSavedKey = settings.hasSavedKey(for: address)
                                retryMigration = true
                                message = error.localizedDescription
                            }
                        }.buttonStyle(.link)
                    }
                    Text(service == .local ? "本机模型服务可以留空。请先启动本机模型服务。" : "RySSH 在这台 Mac 上加密保存密钥，每个接口单独保存。")
                        .font(.caption).foregroundStyle(DeskPalette.muted)
                }
            }
            .textFieldStyle(.roundedBorder)
            .padding(18).deskCard().padding(.horizontal, 24)
            if let message {
                Label(message, systemImage: "exclamationmark.circle")
                    .font(.callout).foregroundStyle(.red)
                    .padding(.horizontal, 24).padding(.top, 10)
            }
            Spacer(minLength: 20)
            Divider()
            HStack {
                if settings.configuration != nil {
                    Button("移除配置…", role: .destructive) { confirmRemoval = true }
                        .buttonStyle(.link)
                }
                Spacer()
                Button("取消") { dismiss() }.buttonStyle(DeskButtonStyle()).keyboardShortcut(.cancelAction)
                Button("保存设置") { save() }.buttonStyle(DeskButtonStyle(primary: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                              model.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 24).padding(.vertical, 14).background(DeskPalette.panel)
        }
        .frame(width: 480).fixedSize(horizontal: false, vertical: true)
        .background(DeskPalette.canvas).tint(DeskPalette.accent)
        .onAppear(perform: load)
        .onDisappear { newKey = "" }
        .onChange(of: address) { _, _ in
            retryMigration = false
            newKey = ""
            hasSavedKey = false
            message = nil
        }
        .task(id: address) {
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
            hasSavedKey = settings.hasSavedKey(for: address)
        }
        .alert("移除 AI 模型配置？", isPresented: $confirmRemoval) {
            Button("取消", role: .cancel) {}
            Button("移除", role: .destructive) {
                do { try settings.clear(); dismiss() }
                catch { message = error.localizedDescription }
            }
        } message: {
            Text("将移除所选模型和 RySSH 本地加密保存的所有 AI 密钥。")
        }
    }

    private func selectService(_ next: ModelService) {
        guard next != service else { return }
        service = next
        newKey = ""
        hasSavedKey = false
        message = nil
        switch next {
        case .openAI:
            address = ModelService.openAIURL
            model = ModelService.defaultOpenAIModel
        case .compatible:
            address = ""
            model = ""
        case .local:
            address = ModelService.localURL
            model = ""
        }
    }

    private func load() {
        guard let saved = settings.configuration else { return }
        address = saved.baseURL.absoluteString
        model = saved.model
        if address == ModelService.openAIURL {
            service = .openAI
        } else if AIModelConfiguration.isLoopback(saved.baseURL) {
            service = .local
        } else {
            service = .compatible
        }
    }

    private var canFetchModels: Bool {
        guard let endpoint = try? checkedEndpoint() else { return false }
        return AIModelConfiguration.isLoopback(endpoint) || hasSavedKey || !newKey.isEmpty
    }

    private func checkedEndpoint() throws -> URL {
        let endpoint = try AIModelConfiguration.endpoint(address)
        if service == .local && !AIModelConfiguration.isLoopback(endpoint) {
            throw NSError(domain: "RySSH", code: 1, userInfo: [NSLocalizedDescriptionKey:
                "本机服务请填写 localhost 或回环 IP。使用远程地址时请选择「兼容服务」。"])
        }
        return endpoint
    }

    private func fetchModels() async throws -> [String] {
        let endpoint = try checkedEndpoint()
        let draft = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = try draft.isEmpty ? settings.apiKey(for: endpoint) : draft
        return try await AICommandClient.listModels(base: endpoint, apiKey: key)
    }

    private func save() {
        do {
            _ = try checkedEndpoint()
            try settings.save(baseURL: address, model: model, newKey: newKey)
            newKey = ""
            dismiss()
        } catch { message = error.localizedDescription }
    }
}

private struct ModelChooser: View {
    let service: ModelService
    let canFetch: Bool
    let selected: String
    let fetch: () async throws -> [String]
    let select: (String) -> Void

    @State private var search = ""
    @State private var models: [String]?
    @State private var error: String?
    @State private var request = 0
    @State private var loading = false

    private var choices: [String] {
        let presets = [ModelService.defaultOpenAIModel, "gpt-6.2-astra", "gpt-6.2-sol", "gpt-5.5", "gpt-5.4", "gpt-5.4-mini", "gpt-4.1", "gpt-4.1-mini"]
        let names = models ?? (service == .openAI ? presets : [])
        return search.isEmpty ? names : names.filter { $0.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(models.map { "服务返回的模型（\($0.count)）" } ?? (service == .openAI ? "常用模型" : "服务模型")).font(.headline)
                Spacer()
                if loading { ProgressView().controlSize(.small) }
                Button(models == nil ? "从服务获取" : "刷新列表") {
                    loading = true
                    error = nil
                    request += 1
                }
                .disabled(!canFetch || loading)
            }
            if !canFetch {
                Text("先填写接口地址和密钥，即可读取该服务的模型列表。").font(.caption)
            } else if models != nil {
                Text("请选择支持 Chat Completions 的文本模型。").font(.caption)
            }
            if let error { Text(error).font(.caption).foregroundStyle(.red) }
            TextField("搜索模型 ID", text: $search).textFieldStyle(.roundedBorder)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(choices, id: \.self) { name in
                        Button { select(name) } label: {
                            HStack {
                                Text(verbatim: name).font(.system(.callout, design: .monospaced))
                                Spacer()
                                if name == selected { Image(systemName: "checkmark") }
                            }
                            .padding(.vertical, 5).padding(.horizontal, 4)
                            .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                    if choices.isEmpty {
                        Text(models == nil && search.isEmpty ? "可从服务获取，也可直接填写模型 ID。" : "没有匹配的模型。")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
            }.frame(height: 180)
        }
        .padding(14).frame(width: 360)
        .task(id: request) {
            guard request > 0 else { return }
            do {
                let names = try await fetch()
                try Task.checkCancellation()
                models = names
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
            loading = false
        }
    }
}
