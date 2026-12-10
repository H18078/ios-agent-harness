import SwiftUI

/// 视觉系统：Vercel design.md 的克制、中性、证据优先 + iOS 26 Liquid Glass。
/// 规则：无渐变、无彩色图标底、无表情符号；只用 SF 字体与 SF Symbols；
/// 颜色只表达状态（错误/链接），其余全部用中性层级。
enum Theme {
    // MARK: 中性色
    static let hairline = Color.primary.opacity(0.10)
    static let hairlineStrong = Color.primary.opacity(0.18)
    static let muted = Color.primary.opacity(0.52)
    static let faint = Color.primary.opacity(0.34)
    static let surface = Color(uiColor: .secondarySystemBackground)
    static let grouped = Color(uiColor: .systemGroupedBackground)

    /// 唯一强调色，仅用于链接、焦点与少量状态
    static let accent = Color(red: 0.0, green: 0.44, blue: 0.95)   // #0070F3
    static let danger = Color(red: 0.85, green: 0.15, blue: 0.15)
    static let warning = Color(red: 0.72, green: 0.45, blue: 0.0)

    // MARK: 间距刻度（4 的倍数，关系优先于数值）
    enum Space {
        static let xxs: CGFloat = 2
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 32
        static let section: CGFloat = 40
    }

    static let radius: CGFloat = 10
    static let cardRadius: CGFloat = 12
    static let contentMaxWidth: CGFloat = 680

    // MARK: 字体角色（SF Pro / SF Mono）
    static func label(_ size: CGFloat = 10) -> Font {
        .system(size: size, weight: .medium, design: .monospaced)
    }

    static func mono(_ style: Font.TextStyle = .footnote) -> Font {
        .system(style, design: .monospaced)
    }

    static func title(_ style: Font.TextStyle = .title3) -> Font {
        .system(style, weight: .semibold)
    }
}

// MARK: - 卡片

extension View {
    /// 平面卡片：1px hairline，无阴影，无渐变（Vercel 文档式表面）
    @ViewBuilder
    func agentCard(padding: CGFloat = Theme.Space.md) -> some View {
        self
            .padding(padding)
            .background(Theme.surface.opacity(0.55),
                        in: RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
            }
    }

    /// Liquid Glass：iOS 26 用真玻璃，低版本退回 ultraThinMaterial + hairline。
    @ViewBuilder
    func glassSurface(cornerRadius: CGFloat = 20,
                      tint: Color? = nil,
                      interactive: Bool = true) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            self.glassEffect(GlassFactory.make(tint: tint, interactive: interactive),
                             in: .rect(cornerRadius: cornerRadius))
        } else {
            self.glassFallback(cornerRadius: cornerRadius)
        }
        #else
        // Xcode 15/16 没有 Glass 类型：直接材质降级，保证工程可编译
        self.glassFallback(cornerRadius: cornerRadius)
        #endif
    }

    @ViewBuilder
    private func glassFallback(cornerRadius: CGFloat) -> some View {
        self
            .background(.ultraThinMaterial,
                        in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(Theme.hairline, lineWidth: 0.5)
            }
    }
}

#if compiler(>=6.2)
@available(iOS 26.0, *)
private enum GlassFactory {
    static func make(tint: Color?, interactive: Bool) -> Glass {
        var effect = Glass.regular
        if let tint { effect = effect.tint(tint) }
        if interactive { effect = effect.interactive() }
        return effect
    }
}
#endif

// MARK: - 小部件

/// 等宽小标签：Vercel 的 metadata / eyebrow
struct MonoLabel: View {
    let text: String
    var color: Color = Theme.muted

    var body: some View {
        Text(text.uppercased())
            .font(Theme.label(9.5))
            .tracking(0.7)
            .foregroundStyle(color)
    }
}

struct Hairline: View {
    var body: some View {
        Rectangle()
            .fill(Theme.hairline)
            .frame(height: 0.5)
    }
}
