import SwiftUI
import UIKit

/// Scoped 1:1 Web Today palette (Lody Light / Dark soft neutral canvas and restrained accent).
/// Applies strictly within Today pages and Today sub-components without altering global app colors.
enum TodayPalette {
  private static func srgb(_ hex: UInt32, alpha: CGFloat) -> UIColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return UIColor(red: r, green: g, blue: b, alpha: alpha)
  }

  private static func dynamic(light: UInt32, dark: UInt32, lightAlpha: CGFloat = 1, darkAlpha: CGFloat = 1) -> UIColor {
    UIColor { traits in
      let isDark = traits.userInterfaceStyle == .dark
      return srgb(isDark ? dark : light, alpha: isDark ? darkAlpha : lightAlpha)
    }
  }

  /// Page canvas background (`#F9F9F9` light / `#131416` dark).
  static let background = dynamic(light: 0xF9F9F9, dark: 0x131416)
  /// Keyboard bar, sheets, and floating surfaces (`#FFFFFF` light / `#1C1E22` dark).
  static let elevatedSurface = dynamic(light: 0xFFFFFF, dark: 0x1C1E22)
  /// Primary body text and headings (`#1C1C1C` light / `#F0F2F5` dark).
  static let label = dynamic(light: 0x1C1C1C, dark: 0xF0F2F5)
  /// Secondary metadata, bullets, linear chevrons, and completed checkmarks (`#767676` light / `#A0A6B0` dark).
  static let secondaryLabel = dynamic(light: 0x767676, dark: 0xA0A6B0)
  /// Muted text, unchecked checkbox borders, completed strikethrough, placeholders (`#9E9E9E` light / `#6E747E` dark).
  static let tertiaryLabel = dynamic(light: 0x9E9E9E, dark: 0x6E747E)
  /// 1px hierarchy guide lines and hairline borders (`#EAEAEA` light / `#272A30` dark).
  static let separator = dynamic(light: 0xEAEAEA, dark: 0x272A30)
  /// Today link and action accent blue (`#5B8DEF` light / `#7CC4E8` dark).
  static let accent = dynamic(light: 0x5B8DEF, dark: 0x7CC4E8)
  /// Foreground text/icons placed over solid `accent` fills (`#FFFFFF` light / `#131416` dark).
  static let onAccent = dynamic(light: 0xFFFFFF, dark: 0x131416)

  /// Default `@Session` / `@Member` highlight fill (`#5B8DEF` @ 10% light / `#7CC4E8` @ 12% dark).
  static let mentionFill = dynamic(light: 0x5B8DEF, dark: 0x7CC4E8, lightAlpha: 0.10, darkAlpha: 0.12)
  /// Edit-mode selected mention highlight fill (`#5B8DEF` @ 26% light / `#7CC4E8` @ 26% dark).
  static let mentionSelectedFill = dynamic(light: 0x5B8DEF, dark: 0x7CC4E8, lightAlpha: 0.26, darkAlpha: 0.26)
  /// Subtle 1pt edit-mode selected mention outline (`accent` @ 45%).
  static let mentionSelectedStroke = dynamic(light: 0x5B8DEF, dark: 0x7CC4E8, lightAlpha: 0.45, darkAlpha: 0.45)
  /// Settled / archived / missing mention highlight fill (`#1C1C1C` @ 6% light / `#FFFFFF` @ 6% dark).
  static let mentionDoneFill = dynamic(light: 0x1C1C1C, dark: 0xFFFFFF, lightAlpha: 0.06, darkAlpha: 0.06)

  /// Completed todo checkbox soft rounded fill (`#1C1C1C` @ 10% light / `#FFFFFF` @ 10% dark).
  static let checkboxDoneFill = dynamic(light: 0x1C1C1C, dark: 0xFFFFFF, lightAlpha: 0.10, darkAlpha: 0.10)
  /// Keyboard toolbar contextual `Open` / `Status` chip fill (`#5B8DEF` @ 14% light / `#7CC4E8` @ 16% dark).
  static let toolbarChipFill = dynamic(light: 0x5B8DEF, dark: 0x7CC4E8, lightAlpha: 0.14, darkAlpha: 0.16)
  /// Micro-sheet status cards and secondary button fill (`#1C1C1C` @ 5% light / `#FFFFFF` @ 7% dark).
  static let cardFill = dynamic(light: 0x1C1C1C, dark: 0xFFFFFF, lightAlpha: 0.05, darkAlpha: 0.07)

  /// Other-member viewing banner tint (`accent` @ 10%).
  static let memberBannerFill = dynamic(light: 0x5B8DEF, dark: 0x7CC4E8, lightAlpha: 0.10, darkAlpha: 0.10)
  /// Multi-block selection row backdrop (`accent` @ 14%).
  static let blockSelectionFill = dynamic(light: 0x5B8DEF, dark: 0x7CC4E8, lightAlpha: 0.14, darkAlpha: 0.14)
  /// Member mention inline avatar circle fill (`accent` @ 14%).
  static let memberAvatarFill = dynamic(light: 0x5B8DEF, dark: 0x7CC4E8, lightAlpha: 0.14, darkAlpha: 0.14)

  // MARK: - SwiftUI Colors

  static var backgroundColor: Color { Color(uiColor: background) }
  static var elevatedSurfaceColor: Color { Color(uiColor: elevatedSurface) }
  static var labelColor: Color { Color(uiColor: label) }
  static var secondaryLabelColor: Color { Color(uiColor: secondaryLabel) }
  static var tertiaryLabelColor: Color { Color(uiColor: tertiaryLabel) }
  static var accentColor: Color { Color(uiColor: accent) }
  static var onAccentColor: Color { Color(uiColor: onAccent) }
  static var cardFillColor: Color { Color(uiColor: cardFill) }
}
