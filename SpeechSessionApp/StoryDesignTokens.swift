import SwiftUI
#if !os(watchOS)
import UIKit
#endif

/// Theme values for the Collective Care interface. All dimensions are in points.
/// Font names are PostScript names. Both families are registered in the app bundle.
enum StoryDesignTokens {
    static let conditionSymbol = "cross.case"
    static let headingFamily = "EBGaramond-Regular"
    static let bodyFamily = "Inter-Regular"
    static let guideFont = Font.custom("Caveat-Regular", size: 25, relativeTo: .headline).weight(.semibold)

    // CollectiveCare Copper, Papaya and Mocha. Small text uses deeper copper in light mode.
    static let copper = adaptive(0xDB504A, 0xFF9F96)
    static let action = adaptive(0xA63330, 0xFFAFA5, highLight: 0x80221F, highDark: 0xFFD4CB)
    static let primaryButtonFill = adaptive(0xA63330, 0xA63330, highLight: 0x80221F, highDark: 0x80221F)
    static let onAction = Color.white
    static let ink = adaptive(0x483D3F, 0xFFF1DC, highLight: 0x211B1D, highDark: 0xFFFFFF)
    static let secondaryInk = adaptive(0x716468, 0xC8B9B8, highLight: 0x55474B, highDark: 0xEADBD6)
    static let canvas = adaptive(0xFFFCF7, 0x201C1D)
    static let surface = adaptive(0xFFFCF7, 0x302A2B)
    static let softSurface = adaptive(0xFFEECF, 0x413537)
    static let onSoftSurface = adaptive(0x483D3F, 0xFFEECF)

    static let bubbleFill = adaptive(0xEBEDE6, 0xEBEDE6)
    static let bubbleContent = adaptive(0x36423C, 0x36423C, highLight: 0x202922, highDark: 0x202922)
    static let bubbleQuote = Font.custom("EBGaramond-Italic", size: 20, relativeTo: .body)

    #if !os(watchOS)
    static let controlHeight: CGFloat = 48
    static let iconSize: CGFloat = 44
    static let tileRadius: CGFloat = 12
    static func readingLineSpacing(for fontSize: CGFloat) -> CGFloat { fontSize * 0.28 }
    static let bodyBaseSize = baseSize(.body)

    static func font(_ style: Font.TextStyle, weight: Font.Weight = .regular) -> Font {
        .custom(bodyFamily, size: baseSize(uiStyle(style)), relativeTo: style).weight(weight)
    }

    private static func uiStyle(_ style: Font.TextStyle) -> UIFont.TextStyle {
        switch style {
        case .largeTitle: return .largeTitle
        case .title: return .title1
        case .title2: return .title2
        case .title3: return .title3
        case .headline: return .headline
        case .subheadline: return .subheadline
        case .footnote: return .footnote
        case .caption: return .caption1
        case .caption2: return .caption2
        case .callout: return .callout
        default: return .body
        }
    }

    private static func baseSize(_ style: UIFont.TextStyle) -> CGFloat {
        UIFont.preferredFont(forTextStyle: style, compatibleWith: UITraitCollection(preferredContentSizeCategory: .large)).pointSize
    }

    // Both UI frameworks use the same face and variable-font weight (700 = bold).
    static func headingFace(size: CGFloat) -> UIFont {
        return boldFace(family: headingFamily, size: size)
    }

    static func boldFace(family: String, size: CGFloat) -> UIFont {
        guard let face = UIFont(name: family, size: size) else {
            return .boldSystemFont(ofSize: size)
        }
        let descriptor = face.fontDescriptor.addingAttributes([
            .init(rawValue: kCTFontVariationAttribute as String): [0x77676874: 700] // wght
        ])
        return UIFont(descriptor: descriptor, size: size)
    }

    static func heading(_ style: Font.TextStyle, weight: Font.Weight = .bold) -> Font {
        .custom(headingFamily, size: baseSize(uiStyle(style)), relativeTo: style).weight(weight)
    }

    static let pageTitle = heading(.largeTitle)
    static let sectionHeading = font(.title2, weight: .bold)
    static let section = font(.headline, weight: .bold)
    static let title = heading(.title2)
    static let body = font(.body)
    static let label = font(.headline, weight: .semibold)
    static let caption = font(.subheadline)

    // The attributed answer and its inline links receive an already Dynamic Type-scaled size.
    static func readingFont(size: CGFloat) -> UIFont {
        UIFont(name: bodyFamily, size: size) ?? .systemFont(ofSize: size)
    }

    @MainActor static func configureNavigationTypography() {
        let size = UIFont.preferredFont(forTextStyle: .largeTitle).pointSize
        UINavigationBar.appearance().titleTextAttributes = [.foregroundColor: UIColor(ink)]
        UINavigationBar.appearance().largeTitleTextAttributes = [.font: headingFace(size: size), .foregroundColor: UIColor(ink)]
    }

    #endif

    private static func adaptive(_ light: UInt32, _ dark: UInt32, highLight: UInt32? = nil, highDark: UInt32? = nil) -> Color {
        #if os(watchOS)
        Color(red: Double(dark >> 16) / 255, green: Double((dark >> 8) & 255) / 255,
              blue: Double(dark & 255) / 255)
        #else
        Color(uiColor: UIColor { traits in
            let high = traits.accessibilityContrast == .high
            let rgb = traits.userInterfaceStyle == .dark ? (high ? highDark ?? dark : dark) : (high ? highLight ?? light : light)
            return UIColor(red: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
        #endif
    }
}
