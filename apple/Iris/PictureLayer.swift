import QuartzCore
import SwiftUI

/// Puts `picture` in `host` at the size of `host`, with no animation.
@MainActor private func place(_ picture: CALayer, in host: CALayer) {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    if picture.superlayer !== host {
        host.addSublayer(picture)
    }
    picture.frame = host.bounds
    CATransaction.commit()
}

/// Takes `picture` out of `host`, unless another view hosts it by then.
@MainActor private func remove(_ picture: CALayer, from host: CALayer?) {
    if picture.superlayer === host {
        picture.removeFromSuperlayer()
    }
}

#if os(macOS)
    import AppKit

    /// The view that hosts the layer of a live picture and keeps it at its size.
    final class PictureHost: NSView {
        /// The layer of the picture.
        var picture: CALayer {
            didSet {
                if oldValue !== picture {
                    remove(oldValue, from: layer)
                    needsLayout = true
                }
            }
        }

        init(picture: CALayer) {
            self.picture = picture
            super.init(frame: .zero)
            wantsLayer = true
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            nil
        }

        override func layout() {
            super.layout()
            if let layer {
                place(picture, in: layer)
            }
        }
    }

    /// The layer that a live picture is drawn in, as a view.
    struct PictureLayer: NSViewRepresentable {
        let layer: CALayer

        func makeNSView(context: Context) -> PictureHost {
            PictureHost(picture: layer)
        }

        func updateNSView(_ view: PictureHost, context: Context) {
            view.picture = layer
        }
    }
#else
    import UIKit

    /// The view that hosts the layer of a live picture and keeps it at its size.
    final class PictureHost: UIView {
        /// The layer of the picture.
        var picture: CALayer {
            didSet {
                if oldValue !== picture {
                    remove(oldValue, from: layer)
                    setNeedsLayout()
                }
            }
        }

        init(picture: CALayer) {
            self.picture = picture
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            nil
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            place(picture, in: layer)
        }
    }

    /// The layer that a live picture is drawn in, as a view.
    struct PictureLayer: UIViewRepresentable {
        let layer: CALayer

        func makeUIView(context: Context) -> PictureHost {
            PictureHost(picture: layer)
        }

        func updateUIView(_ view: PictureHost, context: Context) {
            view.picture = layer
        }
    }
#endif

extension View {
    /// Keeps the title of a view in its bar on an iPhone, where a large title would take the
    /// room of the picture under it.
    func titleInTheBar() -> some View {
        #if os(iOS)
            return self.navigationBarTitleDisplayMode(.inline)
        #else
            return self
        #endif
    }
}
