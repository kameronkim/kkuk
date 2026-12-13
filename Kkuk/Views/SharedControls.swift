import SwiftUI

enum KkukTheme {
    static let background = Color(red: 18 / 255, green: 25 / 255, blue: 33 / 255)
    static let text = Color(red: 243 / 255, green: 247 / 255, blue: 252 / 255)
    static let secondary = Color(red: 166 / 255, green: 181 / 255, blue: 199 / 255)
    static let line = Color(red: 48 / 255, green: 65 / 255, blue: 85 / 255)
    static let accent = Color(red: 117 / 255, green: 185 / 255, blue: 251 / 255)
    static let githubURL = URL(string: "https://github.com/kameronkim/kkuk")!
}

struct InputRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

struct QuietActionStyle: ButtonStyle {
    var secondary = false
    var focused = false
    func makeBody(configuration: Configuration) -> some View {
        ActionBody(configuration: configuration, secondary: secondary, focused: focused)
    }
    private struct ActionBody: View {
        let configuration: ButtonStyle.Configuration
        let secondary: Bool
        let focused: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hovering = false
        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(enabled && (hovering || focused || configuration.isPressed) ? KkukTheme.accent : (secondary ? KkukTheme.secondary : KkukTheme.text))
                .padding(.horizontal, 12).frame(minWidth: 96, minHeight: 32)
                .background(configuration.isPressed ? KkukTheme.accent.opacity(0.1) : (hovering && enabled ? KkukTheme.accent.opacity(0.05) : Color.clear))
                .overlay(RoundedRectangle(cornerRadius: 2).stroke(enabled && (hovering || focused) ? KkukTheme.accent : KkukTheme.line, lineWidth: focused ? 2 : 1))
                .contentShape(RoundedRectangle(cornerRadius: 2))
                .opacity(enabled ? 1 : 0.4)
                .onHover { hovering = $0 }
                .animation(.easeOut(duration: 0.14), value: hovering)
        }
    }
}

struct OperationDivider: View {
    let busy: Bool
    let progress: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        GeometryReader { geometry in
            TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !busy || progress != nil || reduceMotion)) { context in
                ZStack(alignment: .leading) {
                    Rectangle().fill(KkukTheme.line).frame(height: 1)
                    if busy {
                        Group {
                            if let progress {
                                Rectangle().fill(KkukTheme.accent)
                                    .frame(width: geometry.size.width * min(max(progress, 0), 1), height: 2)
                            } else {
                                let segment = min(60.0, geometry.size.width)
                                let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.8) / 1.8
                                Rectangle().fill(KkukTheme.accent).frame(width: segment, height: 2)
                                    .offset(x: reduceMotion ? (geometry.size.width - segment) / 2 : phase * (geometry.size.width + segment) - segment)
                            }
                        }.transition(.opacity)
                    }
                }.frame(width: geometry.size.width, height: 2).clipped()
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: busy)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(L10n.text("Progress"))
        .accessibilityValue(progress.map { "\(Int(min(max($0, 0), 1) * 100))%" } ?? L10n.text("In progress"))
        .accessibilityHidden(!busy)
    }
}
