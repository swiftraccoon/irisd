//! What a stream recorded in a window, as Swift asks it: the request of the
//! segments of a stream and the check of its answer.

use std::sync::Arc;

use iris_client::api::{Call, Segment, answer};
use iris_core::id::{CameraId, StreamKind};
use iris_core::time::WallUs;

use crate::error::ClientError;
use crate::origin::ApiOrigin;
use crate::request::{AnswerHead, HttpRequest};
use crate::window::TimeWindow;

/// One recorded span of a stream: [`Segment`] of `iris-client`, declared
/// here so that UniFFI exports it as a record. A field that `iris-client`
/// adds fails this declaration at compile time. The example on
/// [`ApiOrigin::check_segments`] reads one.
#[uniffi::remote(Record)]
pub struct Segment {
    /// When the span starts, in microseconds since the Unix epoch.
    pub start: WallUs,
    /// When the span ends, in microseconds since the Unix epoch.
    pub end: WallUs,
    /// Whether the daemon has closed the file of the span. An open span
    /// still grows.
    pub sealed: bool,
}

#[uniffi::export]
impl ApiOrigin {
    /// The request of the recorded spans of the stream `kind` of `camera`
    /// that overlap `window`, `GET /api/streams/{camera}/{kind}/segments`, as
    /// [`segments`](iris_client::origin::ApiOrigin::segments) of
    /// `iris-client` builds it. `camera` is the id of a camera of the list,
    /// as text.
    ///
    /// # Errors
    ///
    /// [`ClientError::Answer`] when `camera` is no camera id, with the text
    /// of the refusal of `iris-core`.
    ///
    /// # Example
    ///
    /// ```
    /// use iris_ffi::{ApiOrigin, ClientError, StreamKind, TimeWindow};
    ///
    /// let origin = ApiOrigin::parse("https://nvr.example:8443")?;
    /// let window = TimeWindow::new(0, 60_000_000)?;
    /// let request = origin.segments("cam1", StreamKind::Main, &window)?;
    /// assert_eq!(
    ///     request.url(),
    ///     "https://nvr.example:8443/api/streams/cam1/main/segments?from=0&to=60000000"
    /// );
    /// # Ok::<(), ClientError>(())
    /// ```
    pub fn segments(
        &self,
        camera: &str,
        kind: StreamKind,
        window: &TimeWindow,
    ) -> Result<Arc<HttpRequest>, ClientError> {
        let camera = CameraId::try_new(camera)?;
        let request = self.0.segments(&camera, kind, window.0);
        Ok(Arc::new(HttpRequest::new(request)))
    }

    /// Checks the answer to [`ApiOrigin::segments`] for `window`, as
    /// [`answer::segments`] of `iris-client` does. It gives the spans that
    /// recorded something in the window. `head` and `body` are those of
    /// [`ApiOrigin::check_cameras`].
    ///
    /// # Errors
    ///
    /// The refusals of [`ApiOrigin::check_cameras`], for this call. A span
    /// that breaks a rule of `iris-client` is a [`ClientError::Answer`].
    ///
    /// # Example
    ///
    /// ```
    /// use iris_ffi::{AnswerHead, ApiOrigin, ClientError, StreamKind, TimeWindow};
    ///
    /// let origin = ApiOrigin::parse("https://nvr.example:8443")?;
    /// let window = TimeWindow::new(0, 60_000_000)?;
    /// let head = AnswerHead {
    ///     status: 200,
    ///     content_type: Some("application/json".to_owned()),
    ///     final_url: origin.segments("cam1", StreamKind::Main, &window)?.url(),
    /// };
    /// // One span, from 10 s to 12 s.
    /// let body = br#"[{"wall_start_us":10000000,
    ///                  "wall_end_us":12000000,"sealed":true}]"#;
    /// let spans = origin.check_segments(&head, Some(body.to_vec()), &window)?;
    /// assert_eq!(spans[0].end.get() - spans[0].start.get(), 2_000_000);
    /// # Ok::<(), ClientError>(())
    /// ```
    #[expect(
        clippy::needless_pass_by_value,
        reason = "UniFFI lifts each argument by value"
    )]
    pub fn check_segments(
        &self,
        head: &AnswerHead,
        body: Option<Vec<u8>>,
        window: &TimeWindow,
    ) -> Result<Vec<Segment>, ClientError> {
        head.checked(Call::Segments, body.as_deref(), |answer| {
            answer::segments(&self.0, answer, window.0)
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The origin of these tests.
    fn origin() -> Arc<ApiOrigin> {
        ApiOrigin::parse("https://nvr.example:8443").expect("an origin")
    }

    /// The first minute of time.
    fn minute() -> Arc<TimeWindow> {
        TimeWindow::new(0, 60_000_000).expect("a window")
    }

    /// The URL that the request of the segments of `cam1` is sent to.
    const URL: &str = "https://nvr.example:8443/api/streams/cam1/main/segments\
                       ?from=0&to=60000000";

    /// The head of an answer with `status` from [`URL`].
    fn head(status: u16) -> AnswerHead {
        AnswerHead {
            status,
            content_type: Some("application/json".to_owned()),
            final_url: URL.to_owned(),
        }
    }

    /// The check of an answer of 200 with `body` for the first minute.
    fn checked(body: &str) -> Result<Vec<Segment>, ClientError> {
        origin().check_segments(&head(200), Some(body.as_bytes().to_vec()), &minute())
    }

    /// A span from 10 s to 12 s, sealed, as the daemon writes it.
    const SPAN: &str = r#"[{"wall_start_us":10000000,"wall_end_us":12000000,"sealed":true}]"#;

    #[test]
    fn the_segments_are_asked_of_the_stream_for_the_window() {
        let request = origin().segments("cam1", StreamKind::Main, &minute());
        assert_eq!(request.map(|request| request.url()).as_deref(), Ok(URL));
    }

    #[test]
    fn the_segments_of_the_sub_stream_are_asked_at_its_path() {
        let request = origin().segments("cam1", StreamKind::Sub, &minute());
        assert_eq!(
            request.map(|request| request.url()).as_deref(),
            Ok("https://nvr.example:8443/api/streams/cam1/sub/segments?from=0&to=60000000")
        );
    }

    #[test]
    fn the_segments_are_asked_with_get() {
        let request = origin().segments("cam1", StreamKind::Main, &minute());
        assert_eq!(
            request.map(|request| request.method()).as_deref(),
            Ok("GET")
        );
    }

    #[test]
    fn a_text_that_is_no_camera_id_gives_no_request() {
        let refused = origin().segments("Front Door", StreamKind::Main, &minute());
        assert_eq!(
            refused.err().map(|refusal| refusal.to_string()).as_deref(),
            Some("camera id \"Front Door\" must be 1-32 characters from [a-z0-9_-]")
        );
    }

    #[test]
    fn a_span_of_the_answer_is_given_with_its_times() {
        let span = Segment {
            start: WallUs::new(10_000_000),
            end: WallUs::new(12_000_000),
            sealed: true,
        };
        assert_eq!(checked(SPAN), Ok(vec![span]));
    }

    #[test]
    fn an_answer_with_no_span_gives_none() {
        assert_eq!(checked("[]"), Ok(Vec::new()));
    }

    #[test]
    fn a_span_outside_the_window_is_refused() {
        let outside = r#"[{"wall_start_us":70000000,"wall_end_us":72000000,"sealed":true}]"#;
        assert!(matches!(checked(outside), Err(ClientError::Answer { .. })));
    }

    #[test]
    fn a_refused_status_keeps_its_number() {
        let body = br#"{"error":"the bearer is not valid"}"#.to_vec();
        let refused = origin().check_segments(&head(401), Some(body), &minute());
        assert_eq!(
            refused,
            Err(ClientError::Refused {
                status: 401,
                message: "listing the segments failed with 401 Unauthorized: \
                          the bearer is not valid"
                    .to_owned(),
            })
        );
    }

    #[test]
    fn an_answer_from_another_origin_is_refused() {
        let mut head = head(200);
        head.final_url = "https://other.example/api/streams/cam1/main/segments".to_owned();
        let refused = origin().check_segments(&head, Some(SPAN.as_bytes().to_vec()), &minute());
        assert_eq!(
            refused.err().map(|refusal| refusal.to_string()).as_deref(),
            Some("the answer to listing the segments came from another origin")
        );
    }

    #[test]
    fn an_answer_whose_url_is_no_url_is_refused_as_from_another_origin() {
        let mut head = head(200);
        head.final_url = "no url".to_owned();
        let refused = origin().check_segments(&head, Some(SPAN.as_bytes().to_vec()), &minute());
        assert_eq!(
            refused.err().map(|refusal| refusal.to_string()).as_deref(),
            Some("the answer to listing the segments came from another origin")
        );
    }

    #[test]
    fn an_answer_without_a_body_is_refused() {
        let refused = origin().check_segments(&head(200), None, &minute());
        assert!(matches!(refused, Err(ClientError::Answer { .. })));
    }
}
