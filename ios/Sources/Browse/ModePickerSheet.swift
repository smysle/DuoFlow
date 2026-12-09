import SwiftUI

public struct ModePickerSheet: View {
    public let modeInfos: [ModeInfo]
    public let hiddenModes: Set<CoreMode>
    public let currentMode: CoreMode
    public let metrics: DuoLayoutMetrics
    public let oledBlack: Bool
    public let imageLoader: (any CoverImageLoaderProtocol)?
    public let onSelect: (CoreMode) -> Void
    public let onOpenLogin: ((CoreMode) -> Void)?
    public let onDismiss: (() -> Void)?

    @Environment(\.dismiss) private var dismiss

    public init(
        modeInfos: [ModeInfo],
        hiddenModes: Set<CoreMode> = [],
        currentMode: CoreMode,
        metrics: DuoLayoutMetrics,
        oledBlack: Bool = false,
        imageLoader: (any CoverImageLoaderProtocol)? = nil,
        onSelect: @escaping (CoreMode) -> Void,
        onOpenLogin: ((CoreMode) -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) {
        self.modeInfos = modeInfos
        self.hiddenModes = hiddenModes
        self.currentMode = currentMode
        self.metrics = metrics
        self.oledBlack = oledBlack
        self.imageLoader = imageLoader
        self.onSelect = onSelect
        self.onOpenLogin = onOpenLogin
        self.onDismiss = onDismiss
    }

    private var groups: [ModeGroup] {
        let visible = ModeGroup.visibleGroups(hidden: hiddenModes, modeInfos: modeInfos)
        return visible.isEmpty ? ModeGroup.allCases : visible
    }

    private var columnCount: Int {
        if metrics.supportsSideBySide || metrics.containerSize.width >= 620 {
            return 3
        }
        return metrics.containerSize.width < 320 ? 1 : 2
    }

    private func info(for mode: CoreMode) -> ModeInfo {
        modeInfos.first(where: { $0.id == mode }) ?? ModeInfo(id: mode)
    }

    private func closeSheet() {
        if let onDismiss {
            onDismiss()
        } else {
            dismiss()
        }
    }

    public var body: some View {
        NavigationStack {
            ScrollView(.vertical, showsIndicators: true) {
                VStack(alignment: .leading, spacing: 22) {
                    ForEach(groups) { group in
                        let modes = group.visibleModes(hidden: hiddenModes, modeInfos: modeInfos)
                        let displayModes = modes.isEmpty ? group.modes(modeInfos: modeInfos) : modes
                        if !displayModes.isEmpty {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(spacing: 8) {
                                    Image(systemName: group.symbolName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(DuoTheme.textSecondary)
                                    Text(group.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(DuoTheme.textSecondary)
                                    Spacer()
                                    Text("\(displayModes.count) 个平台")
                                        .font(.caption2)
                                        .foregroundStyle(DuoTheme.textTertiary)
                                }

                                let columns = Array(
                                    repeating: GridItem(.flexible(), spacing: 10, alignment: .top),
                                    count: columnCount
                                )
                                LazyVGrid(columns: columns, spacing: 10) {
                                    ForEach(displayModes) { mode in
                                        let modeInfo = info(for: mode)
                                        modeTile(mode: mode, info: modeInfo)
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(16)
            }
            .background(DuoTheme.canvasBackground(oledBlack: oledBlack).ignoresSafeArea())
            .navigationTitle("切换平台")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        closeSheet()
                    }
                    .foregroundStyle(DuoTheme.textPrimary)
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func modeTile(mode: CoreMode, info: ModeInfo) -> some View {
        let isActive = mode == currentMode
        let accent = DuoTheme.accentColor(for: mode, modeInfos: modeInfos)

        return Button {
            onSelect(mode)
            closeSheet()
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .top, spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(accent.opacity(isActive ? 0.28 : 0.16))
                            .frame(width: 38, height: 38)
                        if !info.iconUrl.isEmpty, let imageLoader {
                            CoverAsyncImage(
                                urlString: info.iconUrl,
                                source: mode,
                                loader: imageLoader,
                                contentMode: .fill
                            )
                            .frame(width: 24, height: 24)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        } else {
                            Image(systemName: ModeGroup.symbolName(for: mode))
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(accent)
                        }
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(accent)
                                .frame(width: 7, height: 7)
                            Text(info.label)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(DuoTheme.textPrimary)
                                .lineLimit(1)
                        }

                        if !info.name.isEmpty && info.name != info.label {
                            Text(info.name)
                                .font(.caption2)
                                .foregroundStyle(DuoTheme.textTertiary)
                                .lineLimit(1)
                        } else if info.isPlugin {
                            Text("扩展插件")
                                .font(.caption2)
                                .foregroundStyle(DuoTheme.textTertiary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 4)

                    if isActive {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.subheadline)
                            .foregroundStyle(accent)
                    }
                }

                HStack(spacing: 6) {
                    if info.signedIn {
                        statusChip(title: "已登录", symbol: "checkmark.shield.fill", color: .green)
                    } else if info.needsLogin {
                        statusChip(title: "需登录", symbol: "person.crop.circle.badge.exclamationmark", color: .orange)
                    }

                    if info.needsProxy {
                        statusChip(title: "代理", symbol: "network", color: .cyan)
                    }

                    if info.isPlugin {
                        statusChip(title: "插件", symbol: "puzzlepiece.extension.fill", color: .purple)
                    }

                    Spacer(minLength: 0)
                }
                .frame(minHeight: 18)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(isActive ? accent.opacity(0.24) : DuoTheme.surface)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .stroke(isActive ? accent.opacity(0.65) : DuoTheme.stroke, lineWidth: isActive ? 1.5 : 1)
                    )
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let onOpenLogin, mode != .tvbox {
                Button {
                    closeSheet()
                    onOpenLogin(mode)
                } label: {
                    Label(info.signedIn ? "管理 \(info.label) 账号" : "登录 \(info.label)", systemImage: "person.crop.circle")
                }
            }
        }
    }

    private func statusChip(title: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
            Text(title)
                .font(.caption2.weight(.medium))
        }
        .foregroundStyle(color)
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .background(Capsule().fill(color.opacity(0.16)))
    }
}
