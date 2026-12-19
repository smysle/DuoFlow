import SwiftUI

struct LiveFollowSheet: View {
    let client: any CoreClientProtocol
    let accent: Color
    let onAdded: (LiveFollowResult, Bool) -> Void
    let onImported: (CoreMode) -> Void
    let onToast: ((String) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var input = ""
    @State private var errorMessage: String?
    @State private var request: Task<Void, Never>?

    private var trimmedInput: String {
        input.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("直播间链接、分享口令或房间号", text: $input, axis: .vertical)
                        .lineLimit(1...4)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(request != nil)
                    if let errorMessage {
                        Text(errorMessage).font(.footnote).foregroundStyle(DuoTheme.danger)
                    }
                    HStack {
                        if request != nil { ProgressView() }
                        Spacer()
                        Button("添加") { submit(watch: false) }
                            .buttonStyle(DuoPillButtonStyle(active: false, accent: accent))
                        Button("添加并观看") { submit(watch: true) }
                            .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                    }
                    .disabled(trimmedInput.isEmpty || request != nil)
                } footer: {
                    Text("支持虎牙、斗鱼、B 站、抖音和 Twitch。房间号可带平台前缀，例如 hy:660000。")
                }
                Section {
                    FollowBackupRow(backup: .live, client: client, accent: accent, onImported: onImported, onToast: onToast)
                        .disabled(request != nil)
                }
            }
            .navigationTitle("添加主播")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") {
                        request?.cancel()
                        dismiss()
                    }
                }
            }
        }
        .tint(accent)
        .onDisappear { request?.cancel() }
    }

    private func submit(watch: Bool) {
        let value = trimmedInput
        guard request == nil, !value.isEmpty else { return }
        errorMessage = nil
        request = Task { @MainActor in
            defer { request = nil }
            do {
                let result = try await client.followLive(input: value)
                guard !Task.isCancelled else { return }
                onAdded(result, watch)
            } catch {
                if !Task.isCancelled { errorMessage = browseErrorDetail(from: error).message }
            }
        }
    }
}
