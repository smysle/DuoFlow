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

    @Environment(\.dismiss) private var dismiss
    @State private var sheetWidth: CGFloat = 0

    public init(
        modeInfos: [ModeInfo],
        hiddenModes: Set<CoreMode> = [],
        currentMode: CoreMode,
        metrics: DuoLayoutMetrics,
        oledBlack: Bool = false,
        imageLoader: (any CoverImageLoaderProtocol)? = nil,
        onSelect: @escaping (CoreMode) -> Void,
        onOpenLogin: ((CoreMode) -> Void)? = nil
    ) {
        self.modeInfos = modeInfos
        self.hiddenModes = hiddenModes
        self.currentMode = currentMode
        self.metrics = metrics
        self.oledBlack = oledBlack
        self.imageLoader = imageLoader
        self.onSelect = onSelect
        self.onOpenLogin = onOpenLogin
    }

    private var groups: [ModeGroup] {
        let visible = ModeGroup.visibleGroups(hidden: hiddenModes, modeInfos: modeInfos)
        return visible.isEmpty ? ModeGroup.allCases : visible
    }

    private var fallbackWidth: CGFloat {
        metrics.contentSize.width > 0 ? metrics.contentSize.width : metrics.containerSize.width
    }

    private var effectiveWidth: CGFloat {
        sheetWidth > 0 ? sheetWidth : fallbackWidth
    }

    private var isCompactWidth: Bool {
        effectiveWidth < 410
    }

    private var columnCount: Int {
        if effectiveWidth >= 620 {
            return 3
        }
        return effectiveWidth < 320 ? 1 : 2
    }

    private func updateSheetWidth(_ width: CGFloat) {
        guard width > 0, abs(sheetWidth - width) > 0.5 else { return }
        sheetWidth = width
    }

    private func info(for mode: CoreMode) -> ModeInfo {
        modeInfos.first(where: { $0.id == mode }) ?? ModeInfo(id: mode)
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
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear {
                            updateSheetWidth(proxy.size.width)
                        }
                        .onChange(of: proxy.size.width) { _, newWidth in
                            updateSheetWidth(newWidth)
                        }
                }
            }
            .navigationTitle("切换平台")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") {
                        dismiss()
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
        let compact = isCompactWidth
        let iconBoxSize: CGFloat = compact ? 32 : 38
        let iconImageSize: CGFloat = compact ? 20 : 24

        return Button {
            onSelect(mode)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: compact ? 8 : 10) {
                HStack(alignment: .top, spacing: compact ? 8 : 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: compact ? 8 : 10, style: .continuous)
                            .fill(accent.opacity(isActive ? 0.28 : 0.16))
                            .frame(width: iconBoxSize, height: iconBoxSize)
                        if !info.iconUrl.isEmpty, let imageLoader {
                            CoverAsyncImage(
                                urlString: info.iconUrl,
                                source: mode,
                                loader: imageLoader,
                                contentMode: .fit
                            )
                            .frame(width: iconImageSize, height: iconImageSize)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        } else {
                            Image(systemName: ModeGroup.symbolName(for: mode))
                                .font(.system(size: compact ? 15 : 17, weight: .semibold))
                                .foregroundStyle(accent)
                        }
                    }

                    VStack(alignment: .leading, spacing: 3) {
                        Text(info.label)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DuoTheme.textPrimary)
                            .lineLimit(1)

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

                    Spacer(minLength: 2)

                    if isActive {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(accent)
                            .fixedSize()
                    }
                }

                ViewThatFits(in: .horizontal) {
                    statusChipRow(info: info, tight: false)
                    statusChipRow(info: info, tight: true)
                    ScrollView(.horizontal, showsIndicators: false) {
                        statusChipRow(info: info, tight: true)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 18, alignment: .leading)
            }
            .padding(compact ? 10 : 12)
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
                    onOpenLogin(mode)
                    dismiss()
                } label: {
                    Label(info.signedIn ? "管理 \(info.label) 账号" : "登录 \(info.label)", systemImage: "person.crop.circle")
                }
            }
        }
    }

    private func statusChipRow(info: ModeInfo, tight: Bool) -> some View {
        HStack(spacing: tight ? 4 : 6) {
            if info.signedIn {
                statusChip(title: "已登录", symbol: "checkmark.shield.fill", color: DuoTheme.ok, tight: tight)
            } else if info.needsLogin {
                statusChip(title: "需登录", symbol: "person.crop.circle.badge.exclamationmark", color: DuoTheme.warning, tight: tight)
            }

            if info.needsProxy {
                statusChip(title: "代理", symbol: "network", color: DuoTheme.infoCyan, tight: tight)
            }

            if info.isPlugin {
                statusChip(title: "插件", symbol: "puzzlepiece.extension.fill", color: DuoTheme.accentPurple, tight: tight)
            }
        }
    }

    private func statusChip(title: String, symbol: String, color: Color, tight: Bool = false) -> some View {
        HStack(spacing: tight ? 2 : 3) {
            Image(systemName: symbol)
                .font(.system(size: 9, weight: .semibold))
            Text(title)
                .font(.caption2.weight(.medium))
                .lineLimit(1)
        }
        .foregroundStyle(color)
        .padding(.horizontal, tight ? 5 : 6)
        .padding(.vertical, 2.5)
        .background(Capsule().fill(color.opacity(0.16)))
        .fixedSize(horizontal: true, vertical: false)
    }
}
