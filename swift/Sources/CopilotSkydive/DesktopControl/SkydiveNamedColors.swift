import Foundation

/// Single source of truth for named colors shared by the DSL parser and overlay renderer.
///
/// The table is the W3C CSS named-color set (148 keywords, including `rebeccapurple`).
/// Skydive's existing high-contrast theme colors, their historical English synonyms, and
/// Chinese names keep their current RGB so live drawings and tests do not shift.
/// Every other CSS name renders the exact W3C sRGB triple. Lookup is case-insensitive
/// and treats `-` / `_` as insignificant (`light-blue` / `light_blue` -> `lightblue`).
public enum SkydiveNamedColors {
    public struct Components: Equatable, Sendable {
        public let canonical: String
        public let red: Double
        public let green: Double
        public let blue: Double
        public let alpha: Double

        public init(canonical: String, red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
            self.canonical = canonical
            self.red = red
            self.green = green
            self.blue = blue
            self.alpha = alpha
        }
    }

    public static let cssNamedColorCount = 148

    /// CSS keywords whose product RGB is the existing theme color, not the W3C hex.
    public static let themePreservedCSSNames: Set<String> = [
        "aqua", "black", "blue", "crimson", "cyan", "fuchsia", "gold", "gray", "green",
        "grey", "indigo", "lime", "magenta", "orange", "pink", "purple", "red", "teal",
        "violet", "white", "yellow"
    ]

    public static let cssNamedColorNames: [String] = [
        "aliceblue", "antiquewhite", "aqua", "aquamarine", "azure", "beige",
        "bisque", "black", "blanchedalmond", "blue", "blueviolet", "brown",
        "burlywood", "cadetblue", "chartreuse", "chocolate", "coral", "cornflowerblue",
        "cornsilk", "crimson", "cyan", "darkblue", "darkcyan", "darkgoldenrod",
        "darkgray", "darkgreen", "darkgrey", "darkkhaki", "darkmagenta", "darkolivegreen",
        "darkorange", "darkorchid", "darkred", "darksalmon", "darkseagreen", "darkslateblue",
        "darkslategray", "darkslategrey", "darkturquoise", "darkviolet", "deeppink", "deepskyblue",
        "dimgray", "dimgrey", "dodgerblue", "firebrick", "floralwhite", "forestgreen",
        "fuchsia", "gainsboro", "ghostwhite", "gold", "goldenrod", "gray",
        "green", "greenyellow", "grey", "honeydew", "hotpink", "indianred",
        "indigo", "ivory", "khaki", "lavender", "lavenderblush", "lawngreen",
        "lemonchiffon", "lightblue", "lightcoral", "lightcyan", "lightgoldenrodyellow", "lightgray",
        "lightgreen", "lightgrey", "lightpink", "lightsalmon", "lightseagreen", "lightskyblue",
        "lightslategray", "lightslategrey", "lightsteelblue", "lightyellow", "lime", "limegreen",
        "linen", "magenta", "maroon", "mediumaquamarine", "mediumblue", "mediumorchid",
        "mediumpurple", "mediumseagreen", "mediumslateblue", "mediumspringgreen", "mediumturquoise", "mediumvioletred",
        "midnightblue", "mintcream", "mistyrose", "moccasin", "navajowhite", "navy",
        "oldlace", "olive", "olivedrab", "orange", "orangered", "orchid",
        "palegoldenrod", "palegreen", "paleturquoise", "palevioletred", "papayawhip", "peachpuff",
        "peru", "pink", "plum", "powderblue", "purple", "rebeccapurple",
        "red", "rosybrown", "royalblue", "saddlebrown", "salmon", "sandybrown",
        "seagreen", "seashell", "sienna", "silver", "skyblue", "slateblue",
        "slategray", "slategrey", "snow", "springgreen", "steelblue", "tan",
        "teal", "thistle", "tomato", "turquoise", "violet", "wheat",
        "white", "whitesmoke", "yellow", "yellowgreen"
    ]

    public static func normalize(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "-", with: "")
            .replacingOccurrences(of: "_", with: "")
    }

    /// Parses `#RGB`, `#RRGGBB`, or `#RRGGBBAA` hex color tokens (ASCII hex digits only).
    public static func parseHex(_ raw: String) -> Components? {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lower.hasPrefix("#") else { return nil }
        let digits = String(lower.dropFirst())
        guard digits.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
        switch digits.count {
        case 3:
            guard let v = UInt32(digits, radix: 16) else { return nil }
            let r = Double((v >> 8) & 0xF) / 15.0
            let g = Double((v >> 4) & 0xF) / 15.0
            let b = Double(v & 0xF) / 15.0
            return Components(canonical: lower, red: r, green: g, blue: b, alpha: 1.0)
        case 6:
            guard let v = UInt32(digits, radix: 16) else { return nil }
            let r = Double((v >> 16) & 0xFF) / 255.0
            let g = Double((v >> 8) & 0xFF) / 255.0
            let b = Double(v & 0xFF) / 255.0
            return Components(canonical: lower, red: r, green: g, blue: b, alpha: 1.0)
        case 8:
            guard let v = UInt32(digits, radix: 16) else { return nil }
            let r = Double((v >> 24) & 0xFF) / 255.0
            let g = Double((v >> 16) & 0xFF) / 255.0
            let b = Double((v >> 8) & 0xFF) / 255.0
            let a = Double(v & 0xFF) / 255.0
            return Components(canonical: lower, red: r, green: g, blue: b, alpha: a)
        default:
            return nil
        }
    }

    /// Product color for a parser token (`#RGB`/`#RRGGBB`/`#RRGGBBAA`, 148 CSS3 names, theme aliases,
    /// high-frequency natural aliases such as `peach`, Chinese names, and `clear`/`transparent`).
    /// Theme aliases win over the W3C hex. `grey` spellings share the `gray` canonical name
    /// (`dark_grey` == `darkgray`).
    public static func resolve(_ raw: String) -> Components? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if trimmed.hasPrefix("#") {
            return parseHex(trimmed)
        }
        let key = normalize(trimmed)
        guard !key.isEmpty else { return nil }
        if let theme = themeAliases[key] { return theme }
        if let natural = naturalAliases[key] { return natural }
        guard let css = cssByName[key] else { return nil }
        let grayKey = key.replacingOccurrences(of: "grey", with: "gray")
        if grayKey != key, let gray = cssByName[grayKey] {
            return Components(
                canonical: gray.canonical,
                red: css.red,
                green: css.green,
                blue: css.blue,
                alpha: css.alpha
            )
        }
        return css
    }

    /// Exact W3C sRGB components, ignoring Skydive theme overrides.
    public static func w3cComponents(_ raw: String) -> Components? {
        cssByName[normalize(raw)]
    }

    public static let acceptedNames: Set<String> = Set(themeAliases.keys)
        .union(naturalAliases.keys)
        .union(cssByName.keys)

    /// High-frequency natural color aliases omitted by W3C CSS3 (kept outside `cssNamedColorNames`
    /// so the 148-keyword CSS table contract remains exact).
    private static let naturalAliases: [String: Components] = {
        func rgb(_ canonical: String, _ r: Double, _ g: Double, _ b: Double) -> Components {
            Components(canonical: canonical, red: r / 255.0, green: g / 255.0, blue: b / 255.0)
        }
        return [
            "peach": rgb("peachpuff", 255.0, 218.0, 185.0),
            "apricot": rgb("apricot", 251.0, 206.0, 177.0),
            "cream": rgb("cream", 255.0, 253.0, 208.0),
            "mint": rgb("mint", 152.0, 255.0, 152.0),
            "lilac": rgb("lilac", 200.0, 162.0, 200.0),
            "charcoal": rgb("charcoal", 54.0, 69.0, 79.0),
            "burgundy": rgb("burgundy", 128.0, 0.0, 32.0),
            "mustard": rgb("mustard", 255.0, 219.0, 88.0),
            "ochre": rgb("ochre", 204.0, 119.0, 34.0),
            "sage": rgb("sage", 188.0, 184.0, 138.0),
            "rust": rgb("rust", 183.0, 65.0, 14.0),
            "terracotta": rgb("terracotta", 226.0, 114.0, 91.0),
            "blush": rgb("blush", 222.0, 93.0, 131.0),
            "sky": rgb("skyblue", 135.0, 206.0, 235.0),
            "slate": rgb("slategray", 112.0, 128.0, 144.0),
            "sand": rgb("sand", 194.0, 178.0, 128.0)
        ]
    }()

    private static let themeAliases: [String: Components] = {
        func paint(_ canonical: String, _ red: Double, _ green: Double, _ blue: Double, _ alpha: Double = 1.0) -> Components {
            Components(canonical: canonical, red: red, green: green, blue: blue, alpha: alpha)
        }
        let red = paint("red", 1.0, 0.23, 0.19)
        let blue = paint("blue", 0.18, 0.56, 1.0)
        let cyan = paint("cyan", 0.22, 0.88, 1.0)
        let green = paint("green", 0.20, 0.86, 0.45)
        let yellow = paint("yellow", 1.0, 0.84, 0.08)
        let orange = paint("orange", 1.0, 0.58, 0.08)
        let purple = paint("purple", 0.69, 0.38, 1.0)
        let pink = paint("pink", 1.0, 0.52, 0.72)
        let magenta = paint("magenta", 0.90, 0.14, 0.56)
        let white = paint("white", 1.0, 1.0, 1.0)
        let black = paint("black", 0.08, 0.08, 0.10)
        let gray = paint("gray", 0.45, 0.47, 0.52)
        let clear = paint("clear", 0.0, 0.0, 0.0, 0.0)
        var map: [String: Components] = [:]
        func bind(_ keys: [String], _ color: Components) {
            for key in keys { map[key] = color }
        }
        bind(["red", "crimson", "scarlet", "红", "红色"], red)
        bind(["blue", "cobalt", "蓝", "蓝色"], blue)
        bind(["cyan", "aqua", "teal", "青", "青色", "天蓝"], cyan)
        bind(["green", "emerald", "lime", "绿", "绿色"], green)
        bind(["yellow", "gold", "amber", "黄", "黄色"], yellow)
        bind(["orange", "橙", "橙色", "橘", "橘色"], orange)
        bind(["purple", "violet", "indigo", "紫", "紫色"], purple)
        bind(["pink", "rose", "粉", "粉色", "粉红"], pink)
        bind(["magenta", "fuchsia", "洋红", "品红"], magenta)
        bind(["white", "白", "白色"], white)
        bind(["black", "黑", "黑色"], black)
        bind(["gray", "grey", "灰", "灰色"], gray)
        bind(["clear", "transparent"], clear)
        return map
    }()

    private static let cssByName: [String: Components] = [
        "aliceblue": Components(canonical: "aliceblue", red: 240.0 / 255.0, green: 248.0 / 255.0, blue: 255.0 / 255.0),
        "antiquewhite": Components(canonical: "antiquewhite", red: 250.0 / 255.0, green: 235.0 / 255.0, blue: 215.0 / 255.0),
        "aqua": Components(canonical: "aqua", red: 0.0 / 255.0, green: 255.0 / 255.0, blue: 255.0 / 255.0),
        "aquamarine": Components(canonical: "aquamarine", red: 127.0 / 255.0, green: 255.0 / 255.0, blue: 212.0 / 255.0),
        "azure": Components(canonical: "azure", red: 240.0 / 255.0, green: 255.0 / 255.0, blue: 255.0 / 255.0),
        "beige": Components(canonical: "beige", red: 245.0 / 255.0, green: 245.0 / 255.0, blue: 220.0 / 255.0),
        "bisque": Components(canonical: "bisque", red: 255.0 / 255.0, green: 228.0 / 255.0, blue: 196.0 / 255.0),
        "black": Components(canonical: "black", red: 0.0 / 255.0, green: 0.0 / 255.0, blue: 0.0 / 255.0),
        "blanchedalmond": Components(canonical: "blanchedalmond", red: 255.0 / 255.0, green: 235.0 / 255.0, blue: 205.0 / 255.0),
        "blue": Components(canonical: "blue", red: 0.0 / 255.0, green: 0.0 / 255.0, blue: 255.0 / 255.0),
        "blueviolet": Components(canonical: "blueviolet", red: 138.0 / 255.0, green: 43.0 / 255.0, blue: 226.0 / 255.0),
        "brown": Components(canonical: "brown", red: 165.0 / 255.0, green: 42.0 / 255.0, blue: 42.0 / 255.0),
        "burlywood": Components(canonical: "burlywood", red: 222.0 / 255.0, green: 184.0 / 255.0, blue: 135.0 / 255.0),
        "cadetblue": Components(canonical: "cadetblue", red: 95.0 / 255.0, green: 158.0 / 255.0, blue: 160.0 / 255.0),
        "chartreuse": Components(canonical: "chartreuse", red: 127.0 / 255.0, green: 255.0 / 255.0, blue: 0.0 / 255.0),
        "chocolate": Components(canonical: "chocolate", red: 210.0 / 255.0, green: 105.0 / 255.0, blue: 30.0 / 255.0),
        "coral": Components(canonical: "coral", red: 255.0 / 255.0, green: 127.0 / 255.0, blue: 80.0 / 255.0),
        "cornflowerblue": Components(canonical: "cornflowerblue", red: 100.0 / 255.0, green: 149.0 / 255.0, blue: 237.0 / 255.0),
        "cornsilk": Components(canonical: "cornsilk", red: 255.0 / 255.0, green: 248.0 / 255.0, blue: 220.0 / 255.0),
        "crimson": Components(canonical: "crimson", red: 220.0 / 255.0, green: 20.0 / 255.0, blue: 60.0 / 255.0),
        "cyan": Components(canonical: "cyan", red: 0.0 / 255.0, green: 255.0 / 255.0, blue: 255.0 / 255.0),
        "darkblue": Components(canonical: "darkblue", red: 0.0 / 255.0, green: 0.0 / 255.0, blue: 139.0 / 255.0),
        "darkcyan": Components(canonical: "darkcyan", red: 0.0 / 255.0, green: 139.0 / 255.0, blue: 139.0 / 255.0),
        "darkgoldenrod": Components(canonical: "darkgoldenrod", red: 184.0 / 255.0, green: 134.0 / 255.0, blue: 11.0 / 255.0),
        "darkgray": Components(canonical: "darkgray", red: 169.0 / 255.0, green: 169.0 / 255.0, blue: 169.0 / 255.0),
        "darkgreen": Components(canonical: "darkgreen", red: 0.0 / 255.0, green: 100.0 / 255.0, blue: 0.0 / 255.0),
        "darkgrey": Components(canonical: "darkgrey", red: 169.0 / 255.0, green: 169.0 / 255.0, blue: 169.0 / 255.0),
        "darkkhaki": Components(canonical: "darkkhaki", red: 189.0 / 255.0, green: 183.0 / 255.0, blue: 107.0 / 255.0),
        "darkmagenta": Components(canonical: "darkmagenta", red: 139.0 / 255.0, green: 0.0 / 255.0, blue: 139.0 / 255.0),
        "darkolivegreen": Components(canonical: "darkolivegreen", red: 85.0 / 255.0, green: 107.0 / 255.0, blue: 47.0 / 255.0),
        "darkorange": Components(canonical: "darkorange", red: 255.0 / 255.0, green: 140.0 / 255.0, blue: 0.0 / 255.0),
        "darkorchid": Components(canonical: "darkorchid", red: 153.0 / 255.0, green: 50.0 / 255.0, blue: 204.0 / 255.0),
        "darkred": Components(canonical: "darkred", red: 139.0 / 255.0, green: 0.0 / 255.0, blue: 0.0 / 255.0),
        "darksalmon": Components(canonical: "darksalmon", red: 233.0 / 255.0, green: 150.0 / 255.0, blue: 122.0 / 255.0),
        "darkseagreen": Components(canonical: "darkseagreen", red: 143.0 / 255.0, green: 188.0 / 255.0, blue: 143.0 / 255.0),
        "darkslateblue": Components(canonical: "darkslateblue", red: 72.0 / 255.0, green: 61.0 / 255.0, blue: 139.0 / 255.0),
        "darkslategray": Components(canonical: "darkslategray", red: 47.0 / 255.0, green: 79.0 / 255.0, blue: 79.0 / 255.0),
        "darkslategrey": Components(canonical: "darkslategrey", red: 47.0 / 255.0, green: 79.0 / 255.0, blue: 79.0 / 255.0),
        "darkturquoise": Components(canonical: "darkturquoise", red: 0.0 / 255.0, green: 206.0 / 255.0, blue: 209.0 / 255.0),
        "darkviolet": Components(canonical: "darkviolet", red: 148.0 / 255.0, green: 0.0 / 255.0, blue: 211.0 / 255.0),
        "deeppink": Components(canonical: "deeppink", red: 255.0 / 255.0, green: 20.0 / 255.0, blue: 147.0 / 255.0),
        "deepskyblue": Components(canonical: "deepskyblue", red: 0.0 / 255.0, green: 191.0 / 255.0, blue: 255.0 / 255.0),
        "dimgray": Components(canonical: "dimgray", red: 105.0 / 255.0, green: 105.0 / 255.0, blue: 105.0 / 255.0),
        "dimgrey": Components(canonical: "dimgrey", red: 105.0 / 255.0, green: 105.0 / 255.0, blue: 105.0 / 255.0),
        "dodgerblue": Components(canonical: "dodgerblue", red: 30.0 / 255.0, green: 144.0 / 255.0, blue: 255.0 / 255.0),
        "firebrick": Components(canonical: "firebrick", red: 178.0 / 255.0, green: 34.0 / 255.0, blue: 34.0 / 255.0),
        "floralwhite": Components(canonical: "floralwhite", red: 255.0 / 255.0, green: 250.0 / 255.0, blue: 240.0 / 255.0),
        "forestgreen": Components(canonical: "forestgreen", red: 34.0 / 255.0, green: 139.0 / 255.0, blue: 34.0 / 255.0),
        "fuchsia": Components(canonical: "fuchsia", red: 255.0 / 255.0, green: 0.0 / 255.0, blue: 255.0 / 255.0),
        "gainsboro": Components(canonical: "gainsboro", red: 220.0 / 255.0, green: 220.0 / 255.0, blue: 220.0 / 255.0),
        "ghostwhite": Components(canonical: "ghostwhite", red: 248.0 / 255.0, green: 248.0 / 255.0, blue: 255.0 / 255.0),
        "gold": Components(canonical: "gold", red: 255.0 / 255.0, green: 215.0 / 255.0, blue: 0.0 / 255.0),
        "goldenrod": Components(canonical: "goldenrod", red: 218.0 / 255.0, green: 165.0 / 255.0, blue: 32.0 / 255.0),
        "gray": Components(canonical: "gray", red: 128.0 / 255.0, green: 128.0 / 255.0, blue: 128.0 / 255.0),
        "green": Components(canonical: "green", red: 0.0 / 255.0, green: 128.0 / 255.0, blue: 0.0 / 255.0),
        "greenyellow": Components(canonical: "greenyellow", red: 173.0 / 255.0, green: 255.0 / 255.0, blue: 47.0 / 255.0),
        "grey": Components(canonical: "grey", red: 128.0 / 255.0, green: 128.0 / 255.0, blue: 128.0 / 255.0),
        "honeydew": Components(canonical: "honeydew", red: 240.0 / 255.0, green: 255.0 / 255.0, blue: 240.0 / 255.0),
        "hotpink": Components(canonical: "hotpink", red: 255.0 / 255.0, green: 105.0 / 255.0, blue: 180.0 / 255.0),
        "indianred": Components(canonical: "indianred", red: 205.0 / 255.0, green: 92.0 / 255.0, blue: 92.0 / 255.0),
        "indigo": Components(canonical: "indigo", red: 75.0 / 255.0, green: 0.0 / 255.0, blue: 130.0 / 255.0),
        "ivory": Components(canonical: "ivory", red: 255.0 / 255.0, green: 255.0 / 255.0, blue: 240.0 / 255.0),
        "khaki": Components(canonical: "khaki", red: 240.0 / 255.0, green: 230.0 / 255.0, blue: 140.0 / 255.0),
        "lavender": Components(canonical: "lavender", red: 230.0 / 255.0, green: 230.0 / 255.0, blue: 250.0 / 255.0),
        "lavenderblush": Components(canonical: "lavenderblush", red: 255.0 / 255.0, green: 240.0 / 255.0, blue: 245.0 / 255.0),
        "lawngreen": Components(canonical: "lawngreen", red: 124.0 / 255.0, green: 252.0 / 255.0, blue: 0.0 / 255.0),
        "lemonchiffon": Components(canonical: "lemonchiffon", red: 255.0 / 255.0, green: 250.0 / 255.0, blue: 205.0 / 255.0),
        "lightblue": Components(canonical: "lightblue", red: 173.0 / 255.0, green: 216.0 / 255.0, blue: 230.0 / 255.0),
        "lightcoral": Components(canonical: "lightcoral", red: 240.0 / 255.0, green: 128.0 / 255.0, blue: 128.0 / 255.0),
        "lightcyan": Components(canonical: "lightcyan", red: 224.0 / 255.0, green: 255.0 / 255.0, blue: 255.0 / 255.0),
        "lightgoldenrodyellow": Components(canonical: "lightgoldenrodyellow", red: 250.0 / 255.0, green: 250.0 / 255.0, blue: 210.0 / 255.0),
        "lightgray": Components(canonical: "lightgray", red: 211.0 / 255.0, green: 211.0 / 255.0, blue: 211.0 / 255.0),
        "lightgreen": Components(canonical: "lightgreen", red: 144.0 / 255.0, green: 238.0 / 255.0, blue: 144.0 / 255.0),
        "lightgrey": Components(canonical: "lightgrey", red: 211.0 / 255.0, green: 211.0 / 255.0, blue: 211.0 / 255.0),
        "lightpink": Components(canonical: "lightpink", red: 255.0 / 255.0, green: 182.0 / 255.0, blue: 193.0 / 255.0),
        "lightsalmon": Components(canonical: "lightsalmon", red: 255.0 / 255.0, green: 160.0 / 255.0, blue: 122.0 / 255.0),
        "lightseagreen": Components(canonical: "lightseagreen", red: 32.0 / 255.0, green: 178.0 / 255.0, blue: 170.0 / 255.0),
        "lightskyblue": Components(canonical: "lightskyblue", red: 135.0 / 255.0, green: 206.0 / 255.0, blue: 250.0 / 255.0),
        "lightslategray": Components(canonical: "lightslategray", red: 119.0 / 255.0, green: 136.0 / 255.0, blue: 153.0 / 255.0),
        "lightslategrey": Components(canonical: "lightslategrey", red: 119.0 / 255.0, green: 136.0 / 255.0, blue: 153.0 / 255.0),
        "lightsteelblue": Components(canonical: "lightsteelblue", red: 176.0 / 255.0, green: 196.0 / 255.0, blue: 222.0 / 255.0),
        "lightyellow": Components(canonical: "lightyellow", red: 255.0 / 255.0, green: 255.0 / 255.0, blue: 224.0 / 255.0),
        "lime": Components(canonical: "lime", red: 0.0 / 255.0, green: 255.0 / 255.0, blue: 0.0 / 255.0),
        "limegreen": Components(canonical: "limegreen", red: 50.0 / 255.0, green: 205.0 / 255.0, blue: 50.0 / 255.0),
        "linen": Components(canonical: "linen", red: 250.0 / 255.0, green: 240.0 / 255.0, blue: 230.0 / 255.0),
        "magenta": Components(canonical: "magenta", red: 255.0 / 255.0, green: 0.0 / 255.0, blue: 255.0 / 255.0),
        "maroon": Components(canonical: "maroon", red: 128.0 / 255.0, green: 0.0 / 255.0, blue: 0.0 / 255.0),
        "mediumaquamarine": Components(canonical: "mediumaquamarine", red: 102.0 / 255.0, green: 205.0 / 255.0, blue: 170.0 / 255.0),
        "mediumblue": Components(canonical: "mediumblue", red: 0.0 / 255.0, green: 0.0 / 255.0, blue: 205.0 / 255.0),
        "mediumorchid": Components(canonical: "mediumorchid", red: 186.0 / 255.0, green: 85.0 / 255.0, blue: 211.0 / 255.0),
        "mediumpurple": Components(canonical: "mediumpurple", red: 147.0 / 255.0, green: 112.0 / 255.0, blue: 219.0 / 255.0),
        "mediumseagreen": Components(canonical: "mediumseagreen", red: 60.0 / 255.0, green: 179.0 / 255.0, blue: 113.0 / 255.0),
        "mediumslateblue": Components(canonical: "mediumslateblue", red: 123.0 / 255.0, green: 104.0 / 255.0, blue: 238.0 / 255.0),
        "mediumspringgreen": Components(canonical: "mediumspringgreen", red: 0.0 / 255.0, green: 250.0 / 255.0, blue: 154.0 / 255.0),
        "mediumturquoise": Components(canonical: "mediumturquoise", red: 72.0 / 255.0, green: 209.0 / 255.0, blue: 204.0 / 255.0),
        "mediumvioletred": Components(canonical: "mediumvioletred", red: 199.0 / 255.0, green: 21.0 / 255.0, blue: 133.0 / 255.0),
        "midnightblue": Components(canonical: "midnightblue", red: 25.0 / 255.0, green: 25.0 / 255.0, blue: 112.0 / 255.0),
        "mintcream": Components(canonical: "mintcream", red: 245.0 / 255.0, green: 255.0 / 255.0, blue: 250.0 / 255.0),
        "mistyrose": Components(canonical: "mistyrose", red: 255.0 / 255.0, green: 228.0 / 255.0, blue: 225.0 / 255.0),
        "moccasin": Components(canonical: "moccasin", red: 255.0 / 255.0, green: 228.0 / 255.0, blue: 181.0 / 255.0),
        "navajowhite": Components(canonical: "navajowhite", red: 255.0 / 255.0, green: 222.0 / 255.0, blue: 173.0 / 255.0),
        "navy": Components(canonical: "navy", red: 0.0 / 255.0, green: 0.0 / 255.0, blue: 128.0 / 255.0),
        "oldlace": Components(canonical: "oldlace", red: 253.0 / 255.0, green: 245.0 / 255.0, blue: 230.0 / 255.0),
        "olive": Components(canonical: "olive", red: 128.0 / 255.0, green: 128.0 / 255.0, blue: 0.0 / 255.0),
        "olivedrab": Components(canonical: "olivedrab", red: 107.0 / 255.0, green: 142.0 / 255.0, blue: 35.0 / 255.0),
        "orange": Components(canonical: "orange", red: 255.0 / 255.0, green: 165.0 / 255.0, blue: 0.0 / 255.0),
        "orangered": Components(canonical: "orangered", red: 255.0 / 255.0, green: 69.0 / 255.0, blue: 0.0 / 255.0),
        "orchid": Components(canonical: "orchid", red: 218.0 / 255.0, green: 112.0 / 255.0, blue: 214.0 / 255.0),
        "palegoldenrod": Components(canonical: "palegoldenrod", red: 238.0 / 255.0, green: 232.0 / 255.0, blue: 170.0 / 255.0),
        "palegreen": Components(canonical: "palegreen", red: 152.0 / 255.0, green: 251.0 / 255.0, blue: 152.0 / 255.0),
        "paleturquoise": Components(canonical: "paleturquoise", red: 175.0 / 255.0, green: 238.0 / 255.0, blue: 238.0 / 255.0),
        "palevioletred": Components(canonical: "palevioletred", red: 219.0 / 255.0, green: 112.0 / 255.0, blue: 147.0 / 255.0),
        "papayawhip": Components(canonical: "papayawhip", red: 255.0 / 255.0, green: 239.0 / 255.0, blue: 213.0 / 255.0),
        "peachpuff": Components(canonical: "peachpuff", red: 255.0 / 255.0, green: 218.0 / 255.0, blue: 185.0 / 255.0),
        "peru": Components(canonical: "peru", red: 205.0 / 255.0, green: 133.0 / 255.0, blue: 63.0 / 255.0),
        "pink": Components(canonical: "pink", red: 255.0 / 255.0, green: 192.0 / 255.0, blue: 203.0 / 255.0),
        "plum": Components(canonical: "plum", red: 221.0 / 255.0, green: 160.0 / 255.0, blue: 221.0 / 255.0),
        "powderblue": Components(canonical: "powderblue", red: 176.0 / 255.0, green: 224.0 / 255.0, blue: 230.0 / 255.0),
        "purple": Components(canonical: "purple", red: 128.0 / 255.0, green: 0.0 / 255.0, blue: 128.0 / 255.0),
        "rebeccapurple": Components(canonical: "rebeccapurple", red: 102.0 / 255.0, green: 51.0 / 255.0, blue: 153.0 / 255.0),
        "red": Components(canonical: "red", red: 255.0 / 255.0, green: 0.0 / 255.0, blue: 0.0 / 255.0),
        "rosybrown": Components(canonical: "rosybrown", red: 188.0 / 255.0, green: 143.0 / 255.0, blue: 143.0 / 255.0),
        "royalblue": Components(canonical: "royalblue", red: 65.0 / 255.0, green: 105.0 / 255.0, blue: 225.0 / 255.0),
        "saddlebrown": Components(canonical: "saddlebrown", red: 139.0 / 255.0, green: 69.0 / 255.0, blue: 19.0 / 255.0),
        "salmon": Components(canonical: "salmon", red: 250.0 / 255.0, green: 128.0 / 255.0, blue: 114.0 / 255.0),
        "sandybrown": Components(canonical: "sandybrown", red: 244.0 / 255.0, green: 164.0 / 255.0, blue: 96.0 / 255.0),
        "seagreen": Components(canonical: "seagreen", red: 46.0 / 255.0, green: 139.0 / 255.0, blue: 87.0 / 255.0),
        "seashell": Components(canonical: "seashell", red: 255.0 / 255.0, green: 245.0 / 255.0, blue: 238.0 / 255.0),
        "sienna": Components(canonical: "sienna", red: 160.0 / 255.0, green: 82.0 / 255.0, blue: 45.0 / 255.0),
        "silver": Components(canonical: "silver", red: 192.0 / 255.0, green: 192.0 / 255.0, blue: 192.0 / 255.0),
        "skyblue": Components(canonical: "skyblue", red: 135.0 / 255.0, green: 206.0 / 255.0, blue: 235.0 / 255.0),
        "slateblue": Components(canonical: "slateblue", red: 106.0 / 255.0, green: 90.0 / 255.0, blue: 205.0 / 255.0),
        "slategray": Components(canonical: "slategray", red: 112.0 / 255.0, green: 128.0 / 255.0, blue: 144.0 / 255.0),
        "slategrey": Components(canonical: "slategrey", red: 112.0 / 255.0, green: 128.0 / 255.0, blue: 144.0 / 255.0),
        "snow": Components(canonical: "snow", red: 255.0 / 255.0, green: 250.0 / 255.0, blue: 250.0 / 255.0),
        "springgreen": Components(canonical: "springgreen", red: 0.0 / 255.0, green: 255.0 / 255.0, blue: 127.0 / 255.0),
        "steelblue": Components(canonical: "steelblue", red: 70.0 / 255.0, green: 130.0 / 255.0, blue: 180.0 / 255.0),
        "tan": Components(canonical: "tan", red: 210.0 / 255.0, green: 180.0 / 255.0, blue: 140.0 / 255.0),
        "teal": Components(canonical: "teal", red: 0.0 / 255.0, green: 128.0 / 255.0, blue: 128.0 / 255.0),
        "thistle": Components(canonical: "thistle", red: 216.0 / 255.0, green: 191.0 / 255.0, blue: 216.0 / 255.0),
        "tomato": Components(canonical: "tomato", red: 255.0 / 255.0, green: 99.0 / 255.0, blue: 71.0 / 255.0),
        "turquoise": Components(canonical: "turquoise", red: 64.0 / 255.0, green: 224.0 / 255.0, blue: 208.0 / 255.0),
        "violet": Components(canonical: "violet", red: 238.0 / 255.0, green: 130.0 / 255.0, blue: 238.0 / 255.0),
        "wheat": Components(canonical: "wheat", red: 245.0 / 255.0, green: 222.0 / 255.0, blue: 179.0 / 255.0),
        "white": Components(canonical: "white", red: 255.0 / 255.0, green: 255.0 / 255.0, blue: 255.0 / 255.0),
        "whitesmoke": Components(canonical: "whitesmoke", red: 245.0 / 255.0, green: 245.0 / 255.0, blue: 245.0 / 255.0),
        "yellow": Components(canonical: "yellow", red: 255.0 / 255.0, green: 255.0 / 255.0, blue: 0.0 / 255.0),
        "yellowgreen": Components(canonical: "yellowgreen", red: 154.0 / 255.0, green: 205.0 / 255.0, blue: 50.0 / 255.0)
    ]
}
