import SwiftUI

/// 主题外观模式：默认主打 02 号亚麻白浅色，同时支持焦炭褐反转深色与跟随系统
public enum ThemeAppearanceMode: String, CaseIterable, Identifiable, Sendable {
    case light
    case dark
    case system

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .light: return "亚麻浅色"
        case .dark: return "焦炭深色"
        case .system: return "跟随系统"
        }
    }

    public var iconName: String {
        switch self {
        case .light: return "sun.max"
        case .dark: return "moon"
        case .system: return "circle.lefthalf.filled"
        }
    }

    public var preferredColorScheme: ColorScheme? {
        switch self {
        case .light: return .light
        case .dark: return .dark
        case .system: return nil
        }
    }
}

/// 严格遵循 02 号配色（70% 亚麻白 #F3EFE6 / 22% 焦炭褐 #2E231D / 8% 红枫橘 #D9541E）
/// 纯色扁平、零油画肌理、零蓝紫渐变、出版物级留白与 1px 极细分割线
public struct PaperCutPalette: Sendable, Equatable {
    public let isDark: Bool

    /// 70% 主工作区纸面底色
    public let canvasBg: Color
    /// 悬浮工具栏 / 次级区域底色
    public let surfaceElevated: Color
    /// 卡片面板底色
    public let surfaceCard: Color

    /// 22% 核心结构与文字色
    public let inkPrimary: Color
    public let inkSecondary: Color
    public let inkMuted: Color

    /// 右侧独立视频监视器深色模块（无论深浅主题始终保持深褐托底以保护视频观感）
    public let monitorBg: Color
    public let monitorCard: Color
    public let monitorText: Color
    public let monitorMuted: Color

    /// 8% 点睛红枫橘（仅用于主导出按钮、删除线、静音块、播放头、当前词强调）
    public let accent: Color
    public let accentSoft: Color
    public let accentBorder: Color

    /// 1px 极细分割线
    public let hairline: Color

    public static let linenLight = PaperCutPalette(
        isDark: false,
        canvasBg: Color(hex: 0xF3EFE6),
        surfaceElevated: Color(hex: 0xEAE4D7),
        surfaceCard: Color(hex: 0xF9F6EF),
        inkPrimary: Color(hex: 0x2E231D),
        inkSecondary: Color(hex: 0x2E231D, opacity: 0.64),
        inkMuted: Color(hex: 0x2E231D, opacity: 0.38),
        monitorBg: Color(hex: 0x2E231D),
        monitorCard: Color(hex: 0x3A2D26),
        monitorText: Color(hex: 0xF3EFE6),
        monitorMuted: Color(hex: 0xF3EFE6, opacity: 0.58),
        accent: Color(hex: 0xD9541E),
        accentSoft: Color(hex: 0xD9541E, opacity: 0.13),
        accentBorder: Color(hex: 0xD9541E, opacity: 0.38),
        hairline: Color(hex: 0x2E231D, opacity: 0.12)
    )

    public static let espressoDark = PaperCutPalette(
        isDark: true,
        canvasBg: Color(hex: 0x2E231D),
        surfaceElevated: Color(hex: 0x392C25),
        surfaceCard: Color(hex: 0x241B16),
        inkPrimary: Color(hex: 0xF3EFE6),
        inkSecondary: Color(hex: 0xF3EFE6, opacity: 0.68),
        inkMuted: Color(hex: 0xF3EFE6, opacity: 0.40),
        monitorBg: Color(hex: 0x1E1612),
        monitorCard: Color(hex: 0x2A201B),
        monitorText: Color(hex: 0xF3EFE6),
        monitorMuted: Color(hex: 0xF3EFE6, opacity: 0.56),
        accent: Color(hex: 0xE3622E),
        accentSoft: Color(hex: 0xE3622E, opacity: 0.20),
        accentBorder: Color(hex: 0xE3622E, opacity: 0.48),
        hairline: Color(hex: 0xF3EFE6, opacity: 0.14)
    )

    public static func resolve(mode: ThemeAppearanceMode, systemScheme: ColorScheme) -> PaperCutPalette {
        switch mode {
        case .light:
            return .linenLight
        case .dark:
            return .espressoDark
        case .system:
            return systemScheme == .dark ? .espressoDark : .linenLight
        }
    }
}

extension Color {
    public init(hex: UInt32, opacity: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: opacity)
    }
}
