import SwiftUI

/// Strata's colors and shapes: ultramarine walls, pale paper and glass.
enum Look {
    static func color(_ light: UInt32, _ dark: UInt32) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: Double(hex >> 16 & 255) / 255, green: Double(hex >> 8 & 255) / 255, blue: Double(hex & 255) / 255, alpha: 1)
        })
    }

    static let accent = color(0x1F1BE0, 0x7F9BFF)
    static let paper = LinearGradient(colors: [color(0xF3F4FA, 0x0B0D22), color(0xDCE1F4, 0x11143A)], startPoint: .top, endPoint: .bottom)
    static let shelf = LinearGradient(colors: [color(0xE2E6F6, 0x0F1230), color(0xC6D0F0, 0x161B4C)], startPoint: .top, endPoint: .bottom)
    static let wall = LinearGradient(colors: [color(0x3A2BF2, 0x3024E6), color(0x1409D6, 0x140AB8), color(0x0A0592, 0x090460)], startPoint: .topLeading, endPoint: .bottomTrailing)
    static let glow = LinearGradient(colors: [color(0x2B6BFF, 0x3E7BFF), color(0x1A12E2, 0x2A1FE6)], startPoint: .topLeading, endPoint: .bottomTrailing)
    static let bar = color(0xEEF1FB, 0x10132F)
    static let card = color(0xFFFFFF, 0x1D2250)

    /// A picture from the app's Art folder.
    static func art(_ name: String) -> NSImage {
        if let image = Bundle.main.url(forResource: name, withExtension: "png", subdirectory: "Art").flatMap(NSImage.init(contentsOf:)) { return image }
        #if DEBUG
        return NSImage(contentsOf: URL(fileURLWithPath: #filePath).appending(path: "../../../Resources/Art/\(name).png").standardizedFileURL) ?? NSImage()
        #else
        return NSImage()
        #endif
    }

    @MainActor static let block = art("block")
}

extension Font {
    static let display = Font.system(size: 26, weight: .bold).width(.expanded)
    static let heading = Font.system(size: 15, weight: .semibold).width(.expanded)
}

struct PillButton: ButtonStyle {
    var isMain = false
    var onWall = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.body.weight(.semibold)).lineLimit(1)
            .padding(.horizontal, 16).padding(.vertical, 8)
            .foregroundStyle(isMain ? (onWall ? Color(red: 0.08, green: 0.04, blue: 0.8) : .white) : (onWall ? .white : Look.accent))
            .floating(Capsule(), isMain ? (onWall ? AnyShapeStyle(.white) : AnyShapeStyle(Look.glow)) : (onWall ? AnyShapeStyle(.white.opacity(0.16)) : AnyShapeStyle(Look.card)))
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.45)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .contentShape(.capsule)
    }
}

/// The versions as the dial of an old radio: drag along it to move through time.
struct Dial: View {
    let dates: [Date], marked: Set<Int>
    @Binding var index: Int
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        GeometryReader { space in
            let inset: CGFloat = 26, width = space.size.width - inset * 2
            let step = dates.count > 1 ? width / CGFloat(dates.count - 1) : 0
            let place = { (i: Int) in dates.count > 1 ? inset + CGFloat(i) * step : space.size.width / 2 }
            ZStack(alignment: .topLeading) {
                Canvas { context, size in
                    // With very many versions the marks would run together.
                    let every = max(1, Int((3 / max(step, 0.01)).rounded(.up)))
                    for i in stride(from: 0, to: dates.count, by: every) {
                        let near = max(0, 1 - abs(place(i) - place(index)) / 120), height = 10 + 16 * near + (marked.contains(i) ? 6 : 0)
                        let rect = CGRect(x: place(i) - 1.25, y: 40 - height, width: 2.5, height: height)
                        context.fill(Path(roundedRect: rect, cornerRadius: 1.2), with: .color(marked.contains(i) ? .white : Color(red: 0.42, green: 0.62, blue: 1).opacity(0.45 + 0.55 * near)))
                    }
                    context.stroke(Path { $0.move(to: CGPoint(x: 14, y: 46.5)); $0.addLine(to: CGPoint(x: size.width - 14, y: 46.5)) }, with: .color(.white.opacity(0.25)))
                }
                Capsule().fill(Color(red: 1, green: 0.27, blue: 0.22)).frame(width: 4, height: 42).shadow(color: .red.opacity(0.8), radius: 5)
                    .offset(x: place(index) - 2, y: 8)
                    .animation(reduceMotion ? nil : .snappy(duration: 0.2), value: index)
                HStack {
                    Text(label(dates.first)); Spacer()
                    if dates.count > 1 { Text(label(dates.last)) }
                }
                .font(.system(size: 10, weight: .medium).width(.expanded)).foregroundStyle(.white.opacity(0.7)).padding(.horizontal, 16).offset(y: 53)
            }
            .contentShape(.rect)
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                guard dates.count > 1 else { return }
                let new = min(dates.count - 1, max(0, Int(((value.location.x - inset) / step).rounded())))
                if new != index { index = new }
            })
        }
        .frame(height: 74)
        .floating(RoundedRectangle(cornerRadius: Measure.card, style: .continuous), LinearGradient(colors: [Color(red: 0.03, green: 0.03, blue: 0.10), Color(red: 0.06, green: 0.05, blue: 0.24)], startPoint: .top, endPoint: .bottom))
        .environment(\.colorScheme, .dark)
        .help("Drag to move through the versions")
        .accessibilityElement().accessibilityLabel("Versions").accessibilityValue(dates.indices.contains(index) ? "\(index + 1) of \(dates.count), \(dates[index].formatted(date: .abbreviated, time: .shortened))" : "")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: index = min(dates.count - 1, index + 1)
            case .decrement: index = max(0, index - 1)
            @unknown default: break
            }
        }
    }

    private func label(_ date: Date?) -> String { date?.formatted(.dateTime.month(.abbreviated).day().hour().minute()) ?? "" }
}

/// Turns off the list's own gray or blue selection box, for rows that draw theirs.
/// Selecting with the arrow keys keeps working.
struct OwnSelection: NSViewRepresentable {
    final class Finder: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            var view = superview
            while let next = view, !(next is NSTableView) { view = next.superview }
            (view as? NSTableView)?.selectionHighlightStyle = .none
        }
    }
    func makeNSView(context: Context) -> Finder { Finder() }
    func updateNSView(_ view: Finder, context: Context) {}
}
