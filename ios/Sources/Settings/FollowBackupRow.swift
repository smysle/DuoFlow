import SwiftUI
import UniformTypeIdentifiers

struct FollowBackupRow: View {
    let backup: FollowBackup
    let client: any CoreClientProtocol
    let accent: Color
    let onImported: (CoreMode) -> Void
    let onToast: ((String) -> Void)?

    @State private var importing = false
    @State private var exporting = false
    @State private var document: BackupDocument?
    @State private var busy = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(backup.title)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button("导入") { importing = true }
                    .buttonStyle(DuoPillButtonStyle(active: false, accent: accent, compact: true))
                    .accessibilityLabel("导入\(backup.title)")
                Button("导出") { exportFile() }
                    .buttonStyle(DuoPillButtonStyle(active: false, accent: accent, compact: true))
                    .accessibilityLabel("导出\(backup.title)")
            }
            .disabled(busy)
            if let errorMessage {
                Text(errorMessage).font(.footnote).foregroundStyle(DuoTheme.danger)
            }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json]) { result in
            transfer {
                let url = try result.get()
                let data = try await BackupDocument.read(url)
                let counts = try await client.importBackup(backup, data: data)
                onImported(backup.mode)
                onToast?("\(backup.title)已导入，新增 \(counts.added)，更新 \(counts.updated)，跳过 \(counts.skipped)")
            }
        }
        .fileExporter(
            isPresented: $exporting,
            document: document,
            contentType: .json,
            defaultFilename: document?.filename
        ) { result in
            document = nil
            switch result {
            case .success: onToast?("已导出\(backup.title)备份")
            case .failure(let error): errorMessage = error.localizedDescription
            }
        }
    }

    private func exportFile() {
        transfer {
            let data = try await client.exportBackup(backup)
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmm"
            document = BackupDocument(data: data, filename: "\(backup.fileStem)-\(formatter.string(from: Date()))")
            exporting = true
        }
    }

    private func transfer(_ action: @escaping @MainActor () async throws -> Void) {
        guard !busy else { return }
        busy = true
        errorMessage = nil
        Task { @MainActor in
            defer { busy = false }
            do {
                try await action()
            } catch {
                if !Task.isCancelled { errorMessage = browseErrorDetail(from: error).message }
            }
        }
    }
}

private struct BackupDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json] }
    let data: Data
    let filename: String

    init(data: Data, filename: String) {
        self.data = data
        self.filename = filename
    }

    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.init(data: data, filename: configuration.file.preferredFilename ?? "")
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }

    nonisolated static func read(_ url: URL) async throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let limit = 4 * 1024 * 1024
        var data = Data()
        while let chunk = try handle.read(upToCount: min(64 * 1024, limit - data.count + 1)), !chunk.isEmpty {
            try Task.checkCancellation()
            data.append(chunk)
            if data.count > limit { throw BackupReadError.tooLarge }
        }
        guard !data.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    private enum BackupReadError: LocalizedError {
        case tooLarge
        var errorDescription: String? { "备份文件超过 4 MiB" }
    }
}
