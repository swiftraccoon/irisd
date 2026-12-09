//! The thumbnails of a recorded window, as Swift asks for them: where each
//! slot of a strip lies in time, and the request and the check of the
//! keyframe a thumbnail is made from. The example of [`thumbnail_times`]
//! places a strip.

use std::sync::Arc;

use iris_client::api::{Call, Segment, answer};
use iris_client::playback;
use iris_core::id::{CameraId, StreamKind};
use iris_core::time::WallUs;
use uniffi::Record;

use crate::error::ClientError;
use crate::origin::ApiOrigin;
use crate::request::{AnswerHead, HttpRequest};
use crate::window::TimeWindow;

/// A slot of a strip of thumbnails that shows a recording, with its time:
/// [`ThumbnailTime`](playback::ThumbnailTime) of `iris-client`, with the
/// slot as a number Swift counts in. The example of [`thumbnail_times`]
/// reads two.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Record)]
pub struct ThumbnailSlot {
    /// The slot, counted from 0 at the start of the window.
    pub slot: u32,
    /// The time at the middle of the part of the window the slot stands for.
    pub time: WallUs,
}

/// The slots of a strip of `slots` thumbnails along `window` that show a
/// recording, in slot order, each with its time, as
/// [`thumbnail_times`](playback::thumbnail_times) of `iris-client` gives
/// them. A slot is left out when none of `segments` holds its time.
///
/// # Example
///
/// ```
/// use iris_core::time::WallUs;
/// use iris_ffi::{
///     ClientError, Segment, ThumbnailSlot, TimeWindow, thumbnail_times,
/// };
///
/// // A minute, of which the second half was recorded.
/// let window = TimeWindow::new(0, 60_000_000)?;
/// let recorded = Segment {
///     start: WallUs::new(30_000_000),
///     end: WallUs::new(60_000_000),
///     sealed: true,
/// };
/// let strip = thumbnail_times(&window, vec![recorded], 4);
/// // Of four slots the last two show a recording, each at its middle.
/// let third = ThumbnailSlot {
///     slot: 2,
///     time: WallUs::new(37_500_000),
/// };
/// let fourth = ThumbnailSlot {
///     slot: 3,
///     time: WallUs::new(52_500_000),
/// };
/// assert_eq!(strip, [third, fourth]);
/// # Ok::<(), ClientError>(())
/// ```
#[must_use]
#[uniffi::export]
#[expect(
    clippy::needless_pass_by_value,
    reason = "UniFFI lifts each argument by value"
)]
pub fn thumbnail_times(
    window: &TimeWindow,
    segments: Vec<Segment>,
    slots: u32,
) -> Vec<ThumbnailSlot> {
    playback::thumbnail_times(window.0, &segments, slots as usize)
        .into_iter()
        .filter_map(|kept| {
            // A slot is below `slots`, which is a `u32`.
            let slot = u32::try_from(kept.slot).ok()?;
            Some(ThumbnailSlot {
                slot,
                time: kept.time,
            })
        })
        .collect()
}

#[uniffi::export]
impl ApiOrigin {
    /// The request of the keyframe of the stream `kind` of `camera` at or
    /// before `time`, as [`keyframe`](iris_client::origin::ApiOrigin::keyframe)
    /// of `iris-client` builds it. The example of
    /// [`ApiOrigin::check_keyframe`] builds one.
    ///
    /// # Errors
    ///
    /// [`ClientError::Answer`] when `camera` is no camera id.
    pub fn keyframe(
        &self,
        camera: &str,
        kind: StreamKind,
        time: WallUs,
    ) -> Result<Arc<HttpRequest>, ClientError> {
        let camera = CameraId::try_new(camera)?;
        let request = self.0.keyframe(&camera, kind, time);
        Ok(Arc::new(HttpRequest::new(request)))
    }

    /// Checks the answer to [`ApiOrigin::keyframe`], as [`answer::keyframe`]
    /// of `iris-client` checks it. `true` says that `body` is the keyframe:
    /// an init segment and one fragment of one sample, which a viewer hands
    /// to a decoder whole. `false` says that nothing is recorded there, which
    /// a 404 tells from its head alone.
    ///
    /// # Errors
    ///
    /// [`ClientError::Refused`] for any other status that is no `2xx`, and
    /// [`ClientError::Answer`] for an answer from another origin, of another
    /// content type, with no body, or with a body past its limit.
    ///
    /// # Example
    ///
    /// ```
    /// use iris_core::time::WallUs;
    /// use iris_ffi::{AnswerHead, ApiOrigin, BodyRead, ClientError, StreamKind};
    ///
    /// let origin = ApiOrigin::parse("https://nvr.example:8443")?;
    /// let time = WallUs::new(5_000_000);
    /// let keyframe = origin.keyframe("cam1", StreamKind::Main, time)?;
    /// assert_eq!(
    ///     keyframe.url(),
    ///     "https://nvr.example:8443/api/streams/cam1/main/keyframe?t=5000000"
    /// );
    /// // A 404 says that nothing is recorded there, and none of it is read.
    /// assert_eq!(keyframe.body_to_read(404, None), BodyRead::Nothing);
    /// let head = AnswerHead {
    ///     status: 404,
    ///     content_type: None,
    ///     final_url: keyframe.url(),
    /// };
    /// assert_eq!(origin.check_keyframe(&head, None), Ok(false));
    /// # Ok::<(), ClientError>(())
    /// ```
    #[expect(
        clippy::needless_pass_by_value,
        reason = "UniFFI lifts each argument by value"
    )]
    pub fn check_keyframe(
        &self,
        head: &AnswerHead,
        body: Option<Vec<u8>>,
    ) -> Result<bool, ClientError> {
        head.checked(Call::Keyframe, body.as_deref(), |answer| {
            Ok(answer::keyframe(&self.0, answer)?.is_some())
        })
    }
}

#[cfg(test)]
mod tests {
    use iris_client::api::BodyRead;

    use super::*;

    /// The origin of these tests.
    fn origin() -> Arc<ApiOrigin> {
        ApiOrigin::parse("https://nvr.example:8443").expect("an origin")
    }

    /// The URL that the keyframe of the main stream of `cam1` at 5 s is asked
    /// at.
    const URL: &str = "https://nvr.example:8443/api/streams/cam1/main/keyframe?t=5000000";

    /// The head of an answer with `status` and `content_type` from [`URL`].
    fn head(status: u16, content_type: &str) -> AnswerHead {
        AnswerHead {
            status,
            content_type: Some(content_type.to_owned()),
            final_url: URL.to_owned(),
        }
    }

    /// A span from `start` to `end` seconds.
    fn span(start: i64, end: i64) -> Segment {
        Segment {
            start: WallUs::new(start * 1_000_000),
            end: WallUs::new(end * 1_000_000),
            sealed: true,
        }
    }

    /// The slots of a strip of `slots` along the first minute, each with its
    /// time in seconds.
    fn strip(segments: Vec<Segment>, slots: u32) -> Vec<(u32, i64)> {
        let window = TimeWindow::new(0, 60_000_000).expect("a window");
        thumbnail_times(&window, segments, slots)
            .iter()
            .map(|slot| (slot.slot, slot.time.get() / 1_000_000))
            .collect()
    }

    #[test]
    fn a_window_recorded_whole_has_every_slot_at_its_middle() {
        assert_eq!(strip(vec![span(0, 60)], 3), [(0, 10), (1, 30), (2, 50)]);
    }

    #[test]
    fn a_slot_whose_time_was_not_recorded_is_left_out() {
        assert_eq!(
            strip(vec![span(0, 15), span(45, 60)], 3),
            [(0, 10), (2, 50)]
        );
    }

    #[test]
    fn a_window_with_nothing_recorded_has_no_slot() {
        assert_eq!(strip(Vec::new(), 12), []);
    }

    #[test]
    fn a_strip_of_no_slots_has_none() {
        assert_eq!(strip(vec![span(0, 60)], 0), []);
    }

    #[test]
    fn a_keyframe_is_asked_of_its_stream_at_its_time() {
        let request = origin().keyframe("cam1", StreamKind::Main, WallUs::new(5_000_000));
        assert_eq!(request.map(|request| request.url()).as_deref(), Ok(URL));
    }

    #[test]
    fn a_keyframe_of_the_sub_stream_is_asked_at_its_path() {
        let request = origin().keyframe("cam1", StreamKind::Sub, WallUs::new(5_000_000));
        assert_eq!(
            request.map(|request| request.url()).as_deref(),
            Ok("https://nvr.example:8443/api/streams/cam1/sub/keyframe?t=5000000")
        );
    }

    #[test]
    fn a_text_that_is_no_camera_id_gives_no_keyframe_request() {
        let refused = origin().keyframe("Front Door", StreamKind::Main, WallUs::new(0));
        assert_eq!(
            refused.err().map(|refusal| refusal.to_string()).as_deref(),
            Some("camera id \"Front Door\" must be 1-32 characters from [a-z0-9_-]")
        );
    }

    #[test]
    fn the_body_of_a_keyframe_is_read_up_to_its_limit() {
        let request = origin()
            .keyframe("cam1", StreamKind::Main, WallUs::new(0))
            .expect("a request");
        let read = request.body_to_read(200, Some("video/mp4".to_owned()));
        assert_eq!(
            read,
            BodyRead::Value {
                max_bytes: 71 << 20
            }
        );
    }

    #[test]
    fn a_keyframe_answer_with_a_body_is_a_keyframe() {
        let checked = origin().check_keyframe(&head(200, "video/mp4"), Some(vec![1, 2, 3]));
        assert_eq!(checked, Ok(true));
    }

    #[test]
    fn a_404_says_that_nothing_is_recorded_there() {
        let checked = origin().check_keyframe(&head(404, "application/json"), None);
        assert_eq!(checked, Ok(false));
    }

    #[test]
    fn a_keyframe_answer_with_an_empty_body_is_refused() {
        let refused = origin().check_keyframe(&head(200, "video/mp4"), Some(Vec::new()));
        assert_eq!(
            refused.err().map(|refusal| refusal.to_string()).as_deref(),
            Some("keyframe response is empty")
        );
    }

    #[test]
    fn a_keyframe_answer_of_another_content_type_is_refused() {
        let refused = origin().check_keyframe(&head(200, "text/html"), None);
        assert_eq!(
            refused.err().map(|refusal| refusal.to_string()).as_deref(),
            Some("response is not video/mp4")
        );
    }

    #[test]
    fn a_keyframe_refused_with_another_status_keeps_its_status() {
        let refused = origin().check_keyframe(&head(401, "application/json"), None);
        assert!(
            matches!(refused, Err(ClientError::Refused { status: 401, .. })),
            "{refused:?}"
        );
    }
}
