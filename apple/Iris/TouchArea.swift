import SwiftUI

/// The least side of what takes a touch: 44 points each way, the guideline of an iPhone for
/// a control.
let touchSide: CGFloat = 44

extension View {
    /// Gives the label of a control the least area that a finger needs on an iPhone: 44
    /// points each way, the guideline of the platform for a control. A control takes a touch
    /// over its label, so the area is set on the label. The picture or the words of the
    /// label keep their size and stand in the middle of the area. On a Mac, where a pointer
    /// needs no more than the label, the view stays as it is.
    func touchArea() -> some View {
        #if os(iOS)
            return frame(minWidth: touchSide, minHeight: touchSide)
                .contentShape(.rect)
        #else
            return self
        #endif
    }

    /// Gives each button in the view the area of `touchArea()`, and leaves the look of a
    /// button in the content of a screen as the system draws it. The style is written for
    /// a plain button. A menu or a share link in the view keeps the style of the system,
    /// set on it with `buttonStyle(.automatic)`, and its label takes `touchArea()` itself.
    /// On a Mac the view stays as it is.
    func touchAreaForButtons() -> some View {
        #if os(iOS)
            return buttonStyle(TouchAreaButtonStyle())
        #else
            return self
        #endif
    }
}

#if os(iOS)
    /// The style that gives the label of a button the area of `touchArea()`. It makes the
    /// button again around the wider label, in the borderless style that the system gives a
    /// button in the content of a screen, so the system draws it, pressed and disabled too.
    private struct TouchAreaButtonStyle: PrimitiveButtonStyle {
        func makeBody(configuration: Configuration) -> some View {
            Button(role: configuration.role) {
                configuration.trigger()
            } label: {
                configuration.label
                    .touchArea()
            }
            .buttonStyle(.borderless)
        }
    }
#endif
