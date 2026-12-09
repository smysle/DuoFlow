import SwiftUI

public struct ReaderPreferences: Equatable, Codable, Sendable {
    public var fontSize: CGFloat
    public var lineSpacing: CGFloat
    public var marginPreset: Int // 0 narrow, 1 medium, 2 wide
    public var darkPaper: Bool

    public init(fontSize: CGFloat = 18, lineSpacing: CGFloat = 8, marginPreset: Int = 1, darkPaper: Bool = true) {
        self.fontSize = fontSize
        self.lineSpacing = lineSpacing
        self.marginPreset = marginPreset
        self.darkPaper = darkPaper
    }

    public var horizontalPadding: CGFloat {
        switch marginPreset {
        case 0: return 14
        case 2: return 36
        default: return 22
        }
    }
}

/// Capsule pill button matching MyDouyin's translucent accent active tint (`Components.kt` / `Rail.kt`).
/// Implemented as `PrimitiveButtonStyle` wrapping `.plain` so multiple pills inside a `Form`/`List` row
/// stay independently clickable without SwiftUI's row-wide tap hijack.
public struct DuoPillButtonStyle: PrimitiveButtonStyle {
    public var active: Bool
    public var accent: Color

    public init(active: Bool = false, accent: Color = DuoTheme.accent) {
        self.active = active
        self.accent = accent
    }

    public func makeBody(configuration: Configuration) -> some View {
        Button(action: configuration.trigger) {
            configuration.label
                .font(.subheadline.weight(.medium))
                .foregroundStyle(DuoTheme.textPrimary)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(
                    Capsule()
                        .fill(active ? accent.opacity(0.24) : DuoTheme.surfaceElevated)
                        .overlay(
                            Capsule().stroke(
                                active ? accent.opacity(0.65) : DuoTheme.stroke,
                                lineWidth: 1
                            )
                        )
                )
        }
        .buttonStyle(.plain)
    }
}

/// Solid accent CTA button for primary playback/login actions.
public struct DuoSolidButtonStyle: PrimitiveButtonStyle {
    public var accent: Color
    public var onAccent: Color

    public init(accent: Color = DuoTheme.accent, onAccent: Color = .white) {
        self.accent = accent
        self.onAccent = onAccent
    }

    public func makeBody(configuration: Configuration) -> some View {
        Button(action: configuration.trigger) {
            configuration.label
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(onAccent)
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(Capsule().fill(accent))
        }
        .buttonStyle(.plain)
    }
}

public struct DuoErrorBanner: View {
    public let message: String
    public let action: ErrorAction
    public let accent: Color
    public let onRetry: (() -> Void)?
    public let onOpenLogin: (() -> Void)?
    public let onOpenSettings: (() -> Void)?

    public init(
        message: String,
        action: ErrorAction = .none,
        accent: Color = DuoTheme.accent,
        onRetry: (() -> Void)? = nil,
        onOpenLogin: (() -> Void)? = nil,
        onOpenSettings: (() -> Void)? = nil
    ) {
        self.message = message
        self.action = action
        self.accent = accent
        self.onRetry = onRetry
        self.onOpenLogin = onOpenLogin
        self.onOpenSettings = onOpenSettings
    }

    public var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title2)
                .foregroundStyle(.orange)
            Text(message)
                .font(.subheadline)
                .foregroundStyle(DuoTheme.textPrimary)
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                if action == .login, let onOpenLogin {
                    Button("前往登录", action: onOpenLogin)
                        .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                }
                if (action == .proxy || action == .companion), let onOpenSettings {
                    Button(action == .proxy ? "配置代理" : "配对伴侣", action: onOpenSettings)
                        .buttonStyle(DuoPillButtonStyle(active: true, accent: accent))
                }
                if let onRetry {
                    Button("重试", action: onRetry)
                        .buttonStyle(DuoPillButtonStyle(active: action == .none || action == .retry, accent: accent))
                }
            }
        }
        .padding(20)
        .frame(maxWidth: 380)
        .background(RoundedRectangle(cornerRadius: 16).fill(DuoTheme.surface))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(DuoTheme.stroke, lineWidth: 1))
    }
}

public struct DuoToastBanner: View {
    public let text: String
    public init(text: String) { self.text = text }

    public var body: some View {
        Text(text)
            .font(.footnote.weight(.medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(Capsule().fill(.ultraThinMaterial).overlay(Capsule().stroke(Color.white.opacity(0.18), lineWidth: 1)))
            .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
    }
}
