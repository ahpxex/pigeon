import SwiftUI

/// AI provider management for the built-in agent: built-in and custom
/// providers, per-provider API keys (~/.config/pigeon/credentials.json),
/// enumerated models.
struct AgentSettingsTab: View {
    @ObservedObject private var agent = AgentSettings.shared

    var body: some View {
        Form {
            Section {
                Picker("Provider", selection: $agent.defaultProviderID) {
                    ForEach(agent.providers) { provider in
                        Text(provider.name).tag(Optional(provider.id))
                    }
                }
                Button {
                    let provider = agent.addCustomProvider()
                    agent.defaultProviderID = provider.id
                } label: {
                    Label("Add Custom Provider", systemImage: "plus")
                }
            }

            // Only the selected provider's config is shown — it IS the one
            // the agent uses, so there is no wrong field to paste a key
            // into. .id() resets the section's @State on switch.
            if let provider = agent.providers.first(where: { $0.id == agent.defaultProviderID }) {
                ProviderSection(provider: provider)
                    .id(provider.id)
            }

            DecisionModelSection()

            ActivityHooksSection()

            RemoteControlSection()
        }
        .formStyle(.grouped)
    }
}

private struct ProviderSection: View {
    let provider: AgentProvider
    @ObservedObject private var agent = AgentSettings.shared

    @State private var apiKey: String = ""
    @State private var fetching = false
    @State private var fetchError: String? = nil
    @State private var autoFetchTask: Task<Void, Never>? = nil
    @State private var fetchTask: Task<Void, Never>? = nil

    var body: some View {
        Section(provider.isBuiltin ? provider.name : "Custom Provider") {
            if !provider.isBuiltin {
                TextField("Name", text: binding(\.name))
                TextField("Base URL", text: binding(\.baseURL), prompt: Text("https://api.example.com/v1"))
                    .autocorrectionDisabled()
                    .onChange(of: currentBaseURL) { _ in
                        if !apiKey.isEmpty { scheduleAutoFetch() }
                    }
            }

            APIKeyField(
                title: "API key",
                text: $apiKey,
                load: { agent.apiKey(for: provider) },
                save: { agent.setAPIKey($0, for: provider) },
                onKeyChanged: refreshModels)
            if let error = agent.credentialsError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                if provider.models.isEmpty {
                    Text(apiKey.isEmpty
                        ? "Models load from the provider once a key is set"
                        : "No models yet — check the key, or refresh")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Picker("Model", selection: binding(\.selectedModel)) {
                        ForEach(provider.models, id: \.self) { model in
                            Text(model).tag(model)
                        }
                    }
                }

                Spacer()

                Button {
                    refreshModels()
                } label: {
                    if fetching {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .help("Fetch model list from the provider")
                .disabled(fetching)

                if !provider.isBuiltin {
                    Button(role: .destructive) {
                        agent.remove(provider)
                    } label: {
                        Image(systemName: "trash")
                    }
                    .help("Remove provider")
                }
            }

            if !provider.models.isEmpty {
                Picker("Tab title model", selection: binding(\.titleModel)) {
                    Text("Same as agent").tag(String?.none)
                    ForEach(provider.models, id: \.self) { model in
                        Text(model).tag(String?.some(model))
                    }
                }
                Text("AI tab titles are short and frequent — a small, non-reasoning model is plenty.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let fetchError {
                Text(fetchError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .onAppear {
            apiKey = agent.apiKey(for: provider)
            // The enumeration lives remotely; if we have a key but no
            // cached list yet, fetch without waiting for a click.
            if !apiKey.isEmpty, provider.models.isEmpty {
                scheduleAutoFetch(after: 0.1)
            }
        }
        .onDisappear { autoFetchTask?.cancel() }
    }

    /// Debounced fetch: a pasted key lands as one change, but typing (or
    /// several quick edits) shouldn't fire a request per keystroke.
    private func scheduleAutoFetch(after delay: TimeInterval = 0.8) {
        autoFetchTask?.cancel()
        autoFetchTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            // A custom provider mid-setup has no URL yet; don't spam errors.
            guard !currentBaseURL.isEmpty else { return }
            refreshModels()
        }
    }

    private var currentBaseURL: String {
        agent.providers.first { $0.id == provider.id }?.baseURL ?? provider.baseURL
    }

    private func binding<T>(_ keyPath: WritableKeyPath<AgentProvider, T>) -> Binding<T> {
        Binding(
            get: {
                agent.providers.first { $0.id == provider.id }?[keyPath: keyPath]
                    ?? provider[keyPath: keyPath]
            },
            set: { newValue in
                guard var current = agent.providers.first(where: { $0.id == provider.id })
                else { return }
                current[keyPath: keyPath] = newValue
                agent.update(current)
            })
    }

    /// Fetch the model list. A newer fetch (key or URL changed again)
    /// supersedes an older one; the result is applied to the provider as
    /// it is when the response arrives, so edits made meanwhile (name,
    /// model choice) survive, and a list from a URL that has since
    /// changed is dropped.
    private func refreshModels() {
        guard let requested = agent.providers.first(where: { $0.id == provider.id })
        else { return }
        fetchTask?.cancel()
        fetching = true
        fetchError = nil
        fetchTask = Task { @MainActor in
            let result: Result<[String], Error>
            do {
                result = .success(try await agent.fetchModels(for: requested))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }  // the newer fetch owns the state
            fetching = false
            guard var current = agent.providers.first(where: { $0.id == provider.id }),
                  current.baseURL == requested.baseURL
            else { return }
            switch result {
            case .success(let models):
                current.models = models
                if !models.contains(current.selectedModel) {
                    current.selectedModel = models.first ?? ""
                }
                if let titleModel = current.titleModel, !models.contains(titleModel) {
                    current.titleModel = nil
                }
                agent.update(current)
            case .failure(let error):
                fetchError = error.localizedDescription
            }
        }
    }
}
