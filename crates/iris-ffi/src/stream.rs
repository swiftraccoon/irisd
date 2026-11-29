//! The streams of a camera, as they cross to Swift.

use iris_core::id::StreamKind;

/// Which stream of a camera a live feed carries: [`StreamKind`] of
/// `iris-core`, declared here so that UniFFI exports it. A variant that
/// `iris-core` adds fails this declaration at compile time. The example of
/// [`ApiOrigin::live_url`](crate::ApiOrigin::live_url) names one.
#[uniffi::remote(Enum)]
pub enum StreamKind {
    /// The full-resolution video stream, which a focused view plays.
    Main,
    /// The low-resolution video stream, which a tile of the grid plays.
    Sub,
    /// The audio stream: the sound of the main stream.
    Audio,
}
