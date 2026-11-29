//! A time window of a recording, as Swift names one.

use std::sync::Arc;

use iris_client::api::Window;
use iris_core::time::WallUs;
use uniffi::Object;

use crate::error::ClientError;

// A wall-clock time crosses as its microseconds since the Unix epoch. Every
// count is a time, so the lift cannot fail.
uniffi::custom_type!(WallUs, i64, {
    remote,
    lower: |time| time.get(),
    try_lift: |micros| Ok(WallUs::new(micros)),
});

/// A time window `[from, to)` of a recording: the [`Window`] of `iris-client`
/// behind an object, so that Swift holds only a window the API takes. It ends
/// after it starts and spans seven days at most.
///
/// # Example
///
/// ```
/// use iris_ffi::{ClientError, TimeWindow};
///
/// let window = TimeWindow::new(0, 60_000_000)?;
/// assert_eq!((window.from_us(), window.to_us()), (0, 60_000_000));
/// // A window that ends where it starts is refused with the text to show.
/// let refused = TimeWindow::new(5, 5).err();
/// let shown = refused.map(|refusal| refusal.to_string());
/// assert_eq!(shown.as_deref(), Some("invalid time range"));
/// # Ok::<(), ClientError>(())
/// ```
#[derive(Debug, Object)]
pub struct TimeWindow(pub(crate) Window);

#[uniffi::export]
impl TimeWindow {
    /// The window from `from_us` to before `to_us`, each in microseconds
    /// since the Unix epoch, as [`Window::try_new`] of `iris-client` makes
    /// it. The example on [`TimeWindow`] makes one.
    ///
    /// # Errors
    ///
    /// [`ClientError::Answer`] with "invalid time range" when the window does
    /// not end after it starts, and with "time range exceeds seven days" when
    /// it is longer than that.
    #[uniffi::constructor]
    pub fn new(from_us: i64, to_us: i64) -> Result<Arc<Self>, ClientError> {
        let window = Window::try_new(WallUs::new(from_us), WallUs::new(to_us))?;
        Ok(Arc::new(Self(window)))
    }

    /// The first instant of the window, in microseconds since the Unix
    /// epoch. The example on [`TimeWindow`] reads it.
    #[must_use]
    pub fn from_us(&self) -> i64 {
        self.0.from().get()
    }

    /// The instant the window ends before, in microseconds since the Unix
    /// epoch. The example on [`TimeWindow`] reads it.
    #[must_use]
    pub fn to_us(&self) -> i64 {
        self.0.to().get()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Microseconds in seven days.
    const SEVEN_DAYS_US: i64 = 7 * 86_400 * 1_000_000;

    /// The text of the refusal of the window from `from_us` to `to_us`.
    fn refusal(from_us: i64, to_us: i64) -> Option<String> {
        TimeWindow::new(from_us, to_us)
            .err()
            .map(|refusal| refusal.to_string())
    }

    #[test]
    fn a_window_keeps_its_two_instants() {
        let window = TimeWindow::new(1_000, 61_000).expect("a window");
        assert_eq!((window.from_us(), window.to_us()), (1_000, 61_000));
    }

    #[test]
    fn a_window_of_one_microsecond_is_made() {
        assert_eq!(refusal(5, 6), None);
    }

    #[test]
    fn a_window_that_ends_where_it_starts_is_refused() {
        assert_eq!(refusal(5, 5).as_deref(), Some("invalid time range"));
    }

    #[test]
    fn a_window_that_ends_before_it_starts_is_refused() {
        assert_eq!(refusal(6, 5).as_deref(), Some("invalid time range"));
    }

    #[test]
    fn a_window_of_seven_days_is_made() {
        assert_eq!(refusal(0, SEVEN_DAYS_US), None);
    }

    #[test]
    fn a_window_one_microsecond_past_seven_days_is_refused() {
        assert_eq!(
            refusal(0, SEVEN_DAYS_US + 1).as_deref(),
            Some("time range exceeds seven days")
        );
    }

    #[test]
    fn a_window_across_the_whole_range_of_time_is_refused() {
        assert_eq!(
            refusal(i64::MIN, i64::MAX).as_deref(),
            Some("time range exceeds seven days")
        );
    }

    #[test]
    fn a_refused_window_crosses_as_an_answer_refused() {
        let refused = TimeWindow::new(5, 5).expect_err("a refusal");
        assert!(matches!(refused, ClientError::Answer { .. }));
    }
}
