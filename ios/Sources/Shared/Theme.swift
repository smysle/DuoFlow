import SwiftUI

public enum DuoTheme {
    // Neutral dark obsidian & charcoal surfaces matching MyDouyin's unified theme (TvTheme.kt).
    public static let background = Color(hex: "#0A0A0C")
    public static let oledBackground = Color.black
    public static let surface = Color(hex: "#111114")
    public static let surfaceElevated = Color(hex: "#1C1C21")
    public static let stroke = Color.white.opacity(0.08)
    public static let textPrimary = Color(hex: "#F5F5F7")
    public static let textSecondary = Color(hex: "#A1A1AA")
    public static let textTertiary = Color(hex: "#71717A")
    public static let danger = Color(hex: "#FF453A")
    public static let ok = Color(hex: "#30D158")
    public static let accent = Color(hex: "#FE2C55")

    // Fanqie warm dark paper & daylight sepia palette
    public static let readerDarkPaper = Color(hex: "#15140F")
    public static let readerDarkInk = Color(hex: "#D9D3C3")
    public static let readerLightPaper = Color(hex: "#F5EFE0")
    public static let readerLightInk = Color(hex: "#2B2620")

    public static func canvasBackground(oledBlack: Bool) -> Color {
        oledBlack ? oledBackground : background
    }

    public static func accentColor(for mode: CoreMode, modeInfos: [ModeInfo] = []) -> Color {
        if let hex = modeInfos.first(where: { $0.id == mode })?.accentColor, !hex.isEmpty {
            return Color(hex: hex)
        }
        switch mode.id {
        case "douyin": return Color(hex: "#FE2C55")
        case "tiktok": return Color(hex: "#25F4EE")
        case "hongguo": return Color(hex: "#FF4D4F")
        case "bili": return Color(hex: "#FB7299")
        case "youtube": return Color(hex: "#FF0033")
        case "renren": return Color(hex: "#00B2FF")
        case "tvbox": return Color(hex: "#0EA5E9")
        case "dongpian": return Color(hex: "#6366F1")
        case "live": return Color(hex: "#10B981")
        case "fanqie": return Color(hex: "#FA541C")
        case "ximalaya": return Color(hex: "#F86442")
        default: return accent
        }
    }

    /// High-contrast foreground text color on a solid mode-accent fill.
    public static func onAccentColor(for mode: CoreMode) -> Color {
        mode == .tiktok ? Color(hex: "#0A0A0C") : .white
    }
}

public extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        let scanner = Scanner(string: cleaned)
        let valid = scanner.scanHexInt64(&int) && scanner.isAtEnd
        let r, g, b, a: UInt64
        if valid {
            switch cleaned.count {
            case 3:
                let r4 = (int >> 8) & 0xF
                let g4 = (int >> 4) & 0xF
                let b4 = int & 0xF
                (r, g, b, a) = (r4 * 17, g4 * 17, b4 * 17, 255)
            case 6:
                (r, g, b, a) = ((int >> 16) & 0xFF, (int >> 8) & 0xFF, int & 0xFF, 255)
            case 8:
                (a, r, g, b) = ((int >> 24) & 0xFF, (int >> 16) & 0xFF, (int >> 8) & 0xFF, int & 0xFF)
            default:
                (r, g, b, a) = (254, 44, 85, 255)
            }
        } else {
            (r, g, b, a) = (254, 44, 85, 255)
        }
        self.init(
            .sRGB,
            red: Double(r) / 255.0,
            green: Double(g) / 255.0,
            blue: Double(b) / 255.0,
            opacity: Double(a) / 255.0
        )
    }
}

public enum DuoFormatters {
    public static func duration(_ seconds: Int) -> String {
        let clamped = max(0, seconds)
        let h = clamped / 3600
        let m = (clamped % 3600) / 60
        let s = clamped % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%02d:%02d", m, s)
    }

    public static func count(_ value: Int64) -> String {
        if value >= 100_000_000 {
            return String(format: "%.1f亿", Double(value) / 100_000_000.0)
        }
        if value >= 10_000 {
            return String(format: "%.1f万", Double(value) / 10_000.0)
        }
        return "\(max(0, value))"
    }

    public static func bytes(_ value: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: max(0, value), countStyle: .file)
    }
}

/// Shared SwiftUI cover image view backed by `CoverImageLoaderProtocol`.
public struct CoverAsyncImage: View {
    let urlString: String
    let source: CoreMode
    let loader: any CoverImageLoaderProtocol
    var contentMode: ContentMode = .fill

    @State private var image: UIImage?
    @State private var loadedKey: String = ""

    public init(urlString: String, source: CoreMode, loader: any CoverImageLoaderProtocol, contentMode: ContentMode = .fill) {
        self.urlString = urlString
        self.source = source
        self.loader = loader
        self.contentMode = contentMode
    }

    public var body: some View {
        ZStack {
            DuoTheme.surfaceElevated
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                Image(systemName: ModeGroup.symbolName(for: source))
                    .font(.title3)
                    .foregroundStyle(DuoTheme.textTertiary)
            }
        }
        .clipped()
        .task(id: "\(source.id)|\(urlString)") {
            let key = "\(source.id)|\(urlString)"
            if urlString.isEmpty {
                image = nil
                loadedKey = ""
                return
            }
            if loadedKey == key, image != nil { return }
            if loadedKey != key {
                image = nil
            }
            let fetched = await loader.loadImage(rawURL: urlString, source: source)
            if !Task.isCancelled {
                image = fetched
                loadedKey = fetched != nil ? key : ""
            }
        }
    }
}
