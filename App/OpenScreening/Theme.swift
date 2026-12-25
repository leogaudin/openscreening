import ScreeningKit
import SwiftUI

extension Color {
    /// One colour for light, one for dark, following the window's appearance.
    init(light: Color, dark: Color) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? NSColor(dark) : NSColor(light)
        })
    }

    init(_ hex: UInt32) {
        self.init(red: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255)
    }
}

/// A small cinema: warm black walls, a paper-white foyer by day, and marquee-bulb yellow for the one thing to press.
enum Palette {
    static let wall = Color(light: Color(0xF1EEE7), dark: Color(0x100F0E))
    static let panel = Color(light: Color(0xFBF9F5), dark: Color(0x1A1917))
    static let field = Color(light: .white, dark: Color(0x252320))
    static let hairline = Color(light: Color(0xDDD8CD), dark: Color(0x322F2B))
    static let ink = Color(light: Color(0x1B1916), dark: Color(0xF5F1E8))
    static let quiet = Color(light: Color(0x746D61), dark: Color(0x9E968A))
    static let bulb = Color(0xFFC83A)
    static let onBulb = Color(0x1B1406)
    /// Yellow text can't be read on paper, so words use a darker one by day.
    static let bulbText = Color(light: Color(0x8A6100), dark: Color(0xFFC83A))
    static let bad = Color(light: Color(0xB3341B), dark: Color(0xFF8468))
    static let good = Color(0x4FB477)
    static let radius: CGFloat = 10
}

struct Primary: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var large = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: large ? 15 : 13, weight: .semibold)).lineLimit(1)
            .foregroundStyle(Palette.onBulb)
            .padding(.horizontal, large ? 22 : 16).frame(maxWidth: large ? .infinity : nil).frame(height: large ? 44 : 34)
            .background(Palette.bulb.opacity(configuration.isPressed ? 0.8 : 1), in: .capsule)
            .opacity(isEnabled ? 1 : 0.35)
            .contentShape(.capsule)
    }
}

struct Secondary: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    var large = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: large ? 15 : 13, weight: .medium)).lineLimit(1)
            .foregroundStyle(Palette.ink)
            .padding(.horizontal, large ? 20 : 14).frame(height: large ? 44 : 34)
            .background(Palette.ink.opacity(configuration.isPressed ? 0.14 : 0.07), in: .capsule)
            .opacity(isEnabled ? 1 : 0.4)
            .contentShape(.capsule)
    }
}

/// A text field with its name above it.
struct Field: View {
    let name: String
    @Binding var text: String
    var hint = ""
    var secret = false
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(name).font(.system(size: 12, weight: .medium)).foregroundStyle(Palette.quiet)
            Group {
                let prompt = Text(hint).foregroundStyle(Palette.quiet.opacity(0.75))
                if secret { SecureField("", text: $text, prompt: prompt) } else { TextField("", text: $text, prompt: prompt) }
            }
            .accessibilityLabel(name)
            .textFieldStyle(.plain).font(.system(size: 14)).foregroundStyle(Palette.ink)
            .focused($isFocused)
            .padding(.horizontal, 12).frame(height: 36)
            .background(Palette.field, in: .rect(cornerRadius: Palette.radius))
            .overlay(RoundedRectangle(cornerRadius: Palette.radius).stroke(isFocused ? Palette.bulb : Palette.hairline, lineWidth: isFocused ? 1.5 : 1))
            .contentShape(.rect)
            .onTapGesture { isFocused = true }
        }
    }
}

/// Bulbs around a sign that light up one after the other. Shows progress in this app.
struct Marquee: View {
    var share: Double
    var count = 36

    var body: some View {
        HStack(spacing: 0) {
            ForEach(0..<count, id: \.self) { i in
                let lit = Double(i) < share * Double(count)
                Circle()
                    .fill(lit ? Palette.bulb : Palette.ink.opacity(0.12))
                    .frame(width: 8, height: 8)
                    .shadow(color: lit ? Palette.bulb.opacity(0.75) : .clear, radius: 5)
                    .frame(maxWidth: .infinity)
            }
        }
        .animation(.easeOut(duration: 0.25), value: share)
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue("\(Int(share * 100)) percent")
    }
}

extension Film.Kind {
    var name: String {
        switch self {
        case .link: "Only with the link"
        case .password: "With a password"
        case .open: "Anyone"
        }
    }

    func explanation(at place: Film.Place) -> String {
        switch self {
        case .link: place == .mac ? "The key is inside the link. We never see it." : "The key is inside the link. Your storage never sees it."
        case .password: "Viewers type a password you choose."
        case .open: "A public page. Your title shows in previews and search."
        }
    }

    var icon: String {
        switch self {
        case .link: "link"
        case .password: "lock"
        case .open: "globe"
        }
    }
}

func clock(_ seconds: Double) -> String {
    Duration.seconds(seconds).formatted(.time(pattern: seconds >= 3600 ? .hourMinuteSecond : .minuteSecond))
}

extension Relay.State {
    var isOnline: Bool { self == .online }
}

/// A choice between a few things, all of them visible.
struct Choice<Value: Hashable>: View {
    let options: [(Value, String)]
    @Binding var selection: Value

    var body: some View {
        HStack(spacing: 8) {
            ForEach(options, id: \.0) { value, name in
                let isOn = selection == value
                Button { selection = value } label: {
                    Text(name).font(.system(size: 13, weight: isOn ? .semibold : .regular)).lineLimit(1)
                        .frame(maxWidth: .infinity).frame(height: 38)
                        .background(isOn ? Palette.bulb.opacity(0.15) : Palette.panel, in: .rect(cornerRadius: Palette.radius))
                        .overlay(RoundedRectangle(cornerRadius: Palette.radius).stroke(isOn ? Palette.bulb : Palette.hairline, lineWidth: isOn ? 1.5 : 1))
                        .contentShape(.rect)
                }
                .buttonStyle(.plain).accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
    }
}

extension Int {
    var fileSize: String { formatted(.byteCount(style: .file)) }
}

/// Puts its views next to each other, and goes on in a new row when one is full.
struct Flow: Layout {
    var spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let places = places(subviews, width: proposal.width ?? .infinity)
        return CGSize(width: places.map(\.maxX).max() ?? 0, height: places.map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, place) in zip(subviews, places(subviews, width: bounds.width)) {
            view.place(at: CGPoint(x: bounds.minX + place.minX, y: bounds.minY + place.minY), proposal: ProposedViewSize(place.size))
        }
    }

    private func places(_ views: Subviews, width: CGFloat) -> [CGRect] {
        var (x, y, row) = (CGFloat.zero, CGFloat.zero, CGFloat.zero)
        return views.map { view in
            var size = view.sizeThatFits(.unspecified)
            size.width = min(size.width, width)
            if x > 0, x + size.width > width { (x, y, row) = (0, y + row + spacing, 0) }
            defer { (x, row) = (x + size.width + spacing, max(row, size.height)) }
            return CGRect(origin: CGPoint(x: x, y: y), size: size)
        }
    }
}
