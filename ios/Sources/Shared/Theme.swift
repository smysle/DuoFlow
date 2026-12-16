import SwiftUI

public enum DuoTheme {
    // Neutral dark obsidian & charcoal surfaces matching DuoFlow's unified theme (TvTheme.kt).
    public static let background = Color(hex: "#0A0A0C")
    public static let oledBackground = Color.black
    public static let surface = Color(hex: "#111114")
    public static let surfaceElevated = Color(hex: "#1C1C21")
    public static let stroke = Color.white.opacity(0.08)
    public static let creaseHandle = Color.white.opacity(0.24)
    public static let textPrimary = Color(hex: "#F5F5F7")
    public static let textSecondary = Color(hex: "#A1A1AA")
    public static let textTertiary = Color(hex: "#71717A")
    public static let danger = Color(hex: "#FF453A")
    public static let warning = Color(hex: "#FFB020")
    public static let ratingGold = Color(hex: "#FFC53D")
    public static let ok = Color(hex: "#30D158")
    public static let infoCyan = Color(hex: "#25F4EE")
    public static let accentPurple = Color(hex: "#A855F7")
    public static let accent = Color(hex: "#FE2C55")
    public static let qrPlaceholderInk = Color(hex: "#52525B")
    public static let audioStageBackdrop = Color(hex: "#0A0706")

    // Fanqie warm dark paper & daylight sepia palette
    public static let readerDarkPaper = Color(hex: "#15140F")
    public static let readerDarkInk = Color(hex: "#E4E4E8")
    public static let readerDarkMuted = Color(hex: "#8E887A")
    public static let readerLightPaper = Color(hex: "#F5EFE0")
    public static let readerLightInk = Color(hex: "#24221F")
    public static let readerLightMuted = Color(hex: "#5F594F")
    public static let readerNotice = Color(hex: "#D99A44")
    public static let readerNoticeLight = Color(hex: "#9A5B13")

    public static func readerNotice(darkPaper: Bool) -> Color {
        darkPaper ? readerNotice : readerNoticeLight
    }

    public static func canvasBackground(oledBlack: Bool) -> Color {
        oledBlack ? oledBackground : background
    }

    public static func accentHex(for mode: CoreMode, modeInfos: [ModeInfo] = []) -> String {
        if let hex = modeInfos.first(where: { $0.id == mode })?.accentColor, !hex.isEmpty {
            return hex
        }
        switch mode.id {
        case "douyin": return "#FE2C55"
        case "tiktok": return "#25F4EE"
        case "hongguo": return "#FF4D4F"
        case "bili": return "#FB7299"
        case "youtube": return "#FF0033"
        case "renren": return "#00B2FF"
        case "tvbox": return "#0EA5E9"
        case "dongpian": return "#6366F1"
        case "live": return "#10B981"
        case "fanqie": return "#FA541C"
        case "weread": return "#38BDF8"
        case "ximalaya": return "#F86442"
        case "radio": return "#0EA5E9"
        default: return "#FE2C55"
        }
    }

    public static func accentColor(for mode: CoreMode, modeInfos: [ModeInfo] = []) -> Color {
        Color(hex: accentHex(for: mode, modeInfos: modeInfos))
    }

    /// High-contrast foreground text color on a solid mode-accent fill.
    /// Computes WCAG 2.1 relative luminance from the resolved accent hex so TikTok and light plugin
    /// accents automatically receive dark `DuoTheme.background` text.
    public static func onAccentColor(for mode: CoreMode, modeInfos: [ModeInfo] = []) -> Color {
        let hex = accentHex(for: mode, modeInfos: modeInfos)
        return relativeLuminance(hex: hex) > 0.52 ? background : textPrimary
    }

    private static func linearize(_ channel: Double) -> Double {
        channel <= 0.04045 ? (channel / 12.92) : pow((channel + 0.055) / 1.055, 2.4)
    }

    private static func relativeLuminance(hex: String) -> Double {
        let (r, g, b, _) = Color.sRGBComponents(hex: hex)
        return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
    }
}

public extension Color {
    static func sRGBComponents(hex: String) -> (red: Double, green: Double, blue: Double, opacity: Double) {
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
        return (
            red: Double(r) / 255.0,
            green: Double(g) / 255.0,
            blue: Double(b) / 255.0,
            opacity: Double(a) / 255.0
        )
    }

    init(hex: String) {
        let c = Self.sRGBComponents(hex: hex)
        self.init(.sRGB, red: c.red, green: c.green, blue: c.blue, opacity: c.opacity)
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
    public var stretchToFill: Bool = false

    @State private var image: UIImage?
    @State private var loadedKey: String = ""

    public init(
        urlString: String,
        source: CoreMode,
        loader: any CoverImageLoaderProtocol,
        contentMode: ContentMode = .fill,
        stretchToFill: Bool = false
    ) {
        self.urlString = urlString
        self.source = source
        self.loader = loader
        self.contentMode = contentMode
        self.stretchToFill = stretchToFill
    }

    public var body: some View {
        DuoTheme.surfaceElevated
            .overlay {
                if let image {
                    if stretchToFill {
                        Image(uiImage: image)
                            .resizable()
                    } else {
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: contentMode)
                    }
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
