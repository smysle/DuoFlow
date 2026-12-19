import SwiftUI

struct LaunchChannelPicker: View {
    let client: any CoreClientProtocol
    let cache: FeedCacheStore
    let modes: [CoreMode]
    let currentMode: CoreMode
    let label: (CoreMode) -> String
    let accent: Color

    @State private var presented = false
    @State private var mode: CoreMode = .tvbox
    @State private var tabs: [ChannelTab] = []
    @State private var selectedID: String?
    @State private var errorMessage: String?
    @State private var loading = false

    var body: some View {
        Button {
            mode = modes.contains(currentMode) ? currentMode : modes.first ?? currentMode
            presented = true
        } label: {
            HStack {
                Text("各平台启动频道").foregroundStyle(DuoTheme.textPrimary)
                Spacer()
                Image(systemName: "chevron.right").font(.footnote).foregroundStyle(DuoTheme.textTertiary)
            }
        }
        .sheet(isPresented: $presented) {
            NavigationStack {
                Form {
                    Picker("平台", selection: $mode) {
                        ForEach(modes) { item in
                            Text(label(item)).tag(item)
                        }
                    }
                    Section {
                        if loading {
                            ProgressView()
                        } else if let errorMessage {
                            Text(errorMessage).foregroundStyle(DuoTheme.danger)
                            Button("重试") { Task { await loadChannels(for: mode) } }
                        } else if tabs.isEmpty {
                            Text("暂无可用频道").foregroundStyle(DuoTheme.textSecondary)
                        } else {
                            option("首个可用频道", id: nil)
                            ForEach(tabs) { tab in
                                option(tab.title, id: tab.id)
                            }
                        }
                    } footer: {
                        Text("下次启动后首次进入该平台时生效。")
                    }
                }
                .navigationTitle("启动频道")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { presented = false }
                    }
                }
                .task(id: mode) { await loadChannels(for: mode) }
            }
            .tint(accent)
        }
    }

    private func option(_ title: String, id: String?) -> some View {
        Button {
            cache.setLaunchChannel(id, for: mode)
            selectedID = id
        } label: {
            HStack {
                Text(title).foregroundStyle(DuoTheme.textPrimary)
                Spacer()
                if selectedID == id { Image(systemName: "checkmark") }
            }
        }
        .accessibilityAddTraits(selectedID == id ? .isSelected : [])
    }

    private func loadChannels(for target: CoreMode) async {
        loading = true
        errorMessage = nil
        defer { if target == mode && !Task.isCancelled { loading = false } }
        do {
            let cached = cache.channels(for: target)
            let loaded = cached.isEmpty ? try await client.channels(mode: target) : cached
            guard !Task.isCancelled, target == mode else { return }
            tabs = loaded
            let saved = cache.launchChannelID(for: target)
            selectedID = loaded.first { $0.id == saved }?.id
        } catch {
            guard !Task.isCancelled, target == mode else { return }
            errorMessage = browseErrorDetail(from: error).message
        }
    }
}
