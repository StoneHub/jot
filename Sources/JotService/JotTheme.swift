import SwiftUI
import AppKit

/// Jot's design tokens: the accent, corner radii, tint strengths, padding and display type its windows share.
/// Change a value here rather than at a call site, so one edit (or a theme) restyles every window.
public enum JotTheme {
    /// The Mac's accent color. Views read the accent from `\.jotAccent`, which defaults to this, so a theme can replace it.
    public static let systemAccent = Color(nsColor: .controlAccentColor)

    /// Corner radii, smallest first.
    public enum Radius {
        public static let badge: CGFloat = 5      // a small label such as Beta
        public static let control: CGFloat = 8    // a field or key cap
        public static let well: CGFloat = 10      // a result shown inside a card
        public static let icon: CGFloat = 11      // a symbol tile in a card header
        public static let group: CGFloat = 12     // a settings group, notice or list row
        public static let panel: CGFloat = 14     // a selected sidebar row, the brand mark, a large well
        public static let card: CGFloat = 16      // a content card
        public static let surface: CGFloat = 22   // a window-level glass surface
    }

    /// How strongly a surface is washed with the accent, faintest first.
    public enum Tint {
        public static let card = 0.03
        public static let panel = 0.04
        public static let chip = 0.08
        public static let wash = 0.10
        public static let selected = 0.14
        public static let stroke = 0.3
    }

    /// Insets for the containers that repeat across windows.
    public enum Padding {
        public static let row: CGFloat = 14
        public static let card: CGFloat = 18
    }

    /// Display type. Body text keeps the system text styles (.headline, .callout, .caption).
    public enum Display {
        public static let pageTitle = Font.system(size: 26, weight: .bold, design: .rounded)
        public static let brand = Font.system(size: 23, weight: .semibold, design: .rounded)
        public static let stat = Font.system(size: 42, weight: .semibold, design: .rounded)
        public static let identityIcon = Font.system(size: 34)
        /// Live's transcript text, in points: the line being added to, and the earlier ones.
        public static let liveNow: CGFloat = 24
        public static let liveEarlier: CGFloat = 13
    }

    /// One color per speaker in Live, by order of first appearance; a fifth speaker starts over.
    /// The system colors on a dark window; darkened on a light one, where orange and green are too pale for small text.
    public static let speakers: [Color] = [NSColor.systemOrange, .systemBlue, .systemGreen, .systemPurple].map { base in
        Color(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? base : base.blended(withFraction: 0.35, of: .black) ?? base
        })
    }
    public static func speaker(_ slot: Int) -> Color { speakers[slot % speakers.count] }
}

private struct JotAccentKey: EnvironmentKey {
    static let defaultValue = JotTheme.systemAccent
}

public extension EnvironmentValues {
    /// The color Jot tints with. Defaults to the Mac's accent color.
    var jotAccent: Color {
        get { self[JotAccentKey.self] }
        set { self[JotAccentKey.self] = newValue }
    }
}
