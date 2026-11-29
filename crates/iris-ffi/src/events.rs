//! The events of a camera in a window, as Swift asks them: the request of a
//! page of events and the check of its answer.

use std::sync::Arc;

use iris_client::api::{Call, EventId, EventKind, EventRecord, answer};
use iris_core::id::CameraId;
use iris_core::time::WallUs;

use crate::error::ClientError;
use crate::origin::ApiOrigin;
use crate::request::{AnswerHead, HttpRequest};
use crate::window::TimeWindow;

// An event id crosses as its number. An id that is not positive is none, and
// its lift fails with a `ClientError`: UniFFI returns that as the error of a
// call that returns one. Every export that takes an event returns one.
uniffi::custom_type!(EventId, i64, {
    remote,
    lower: |id| id.get(),
    try_lift: |id| Ok(EventId::try_new(id).map_err(ClientError::from)?),
});

/// What happened in an event: [`EventKind`] of `iris-client`, declared here
/// so that UniFFI exports it. A variant that `iris-client` adds fails this
/// declaration at compile time. [`event_label`] gives the text a viewer
/// shows for either, and its example makes both.
#[uniffi::remote(Enum)]
pub enum EventKind {
    /// A kind the recorder names, such as `motion`.
    Named(String),
    /// A code of the maker of the camera.
    Other {
        /// The code.
        other: String,
    },
}

/// An event as the daemon lists it: [`EventRecord`] of `iris-client`,
/// declared here so that UniFFI exports it as a record. A field that
/// `iris-client` adds fails this declaration at compile time. The example on
/// [`ApiOrigin::check_events`] reads one.
#[uniffi::remote(Record)]
pub struct EventRecord {
    /// The id the catalog of the daemon gives the event.
    pub id: EventId,
    /// What happened.
    pub kind: EventKind,
    /// The time of the event by the clock of the recorder, in microseconds
    /// since the Unix epoch.
    pub nvr_time: WallUs,
    /// Until when the footage around the event is kept, when it is retained.
    pub retain_until: Option<WallUs>,
}

/// The text a viewer shows for `kind`: the name of a kind the recorder names,
/// or the code of the maker, as [`label`](EventKind::label) of `iris-client`
/// gives it.
///
/// # Example
///
/// ```
/// use iris_ffi::{EventKind, event_label};
///
/// assert_eq!(event_label(EventKind::Named("motion".to_owned())), "motion");
/// let code = EventKind::Other {
///     other: "NewFile".to_owned(),
/// };
/// assert_eq!(event_label(code), "NewFile");
/// ```
#[must_use]
#[uniffi::export]
#[expect(
    clippy::needless_pass_by_value,
    reason = "UniFFI lifts each argument by value"
)]
pub fn event_label(kind: EventKind) -> String {
    kind.label().to_owned()
}

#[uniffi::export]
impl ApiOrigin {
    /// The request of the events of `camera` inside `window`, oldest first,
    /// at most `limit` of them: `GET /api/events`, as
    /// [`events`](iris_client::origin::ApiOrigin::events) of `iris-client`
    /// builds it. `camera` is the id of a camera of the list, as text.
    ///
    /// # Errors
    ///
    /// [`ClientError::Answer`] when `camera` is no camera id, and with
    /// "invalid event page limit" when `limit` is not 1 to 10,000.
    ///
    /// # Example
    ///
    /// ```
    /// use iris_ffi::{ApiOrigin, ClientError, TimeWindow};
    ///
    /// let origin = ApiOrigin::parse("https://nvr.example:8443")?;
    /// let window = TimeWindow::new(0, 60_000_000)?;
    /// let request = origin.events("cam1", &window, 100)?;
    /// assert_eq!(
    ///     request.url(),
    ///     "https://nvr.example:8443/api/events?camera=cam1&from=0&to=60000000&limit=100"
    /// );
    /// # Ok::<(), ClientError>(())
    /// ```
    pub fn events(
        &self,
        camera: &str,
        window: &TimeWindow,
        limit: u32,
    ) -> Result<Arc<HttpRequest>, ClientError> {
        let camera = CameraId::try_new(camera)?;
        let request = self.0.events(&camera, window.0, page(limit))?;
        Ok(Arc::new(HttpRequest::new(request)))
    }

    /// Checks the answer to [`ApiOrigin::events`] for `window` and `limit`,
    /// as [`answer::events`] of `iris-client` does. `head` and `body` are
    /// those of [`ApiOrigin::check_cameras`].
    ///
    /// # Errors
    ///
    /// The refusals of [`ApiOrigin::check_cameras`], for this call. A page
    /// that breaks a rule of `iris-client` is a [`ClientError::Answer`]: more
    /// events than `limit`, an event outside the window, or an id twice.
    ///
    /// # Example
    ///
    /// ```
    /// use iris_ffi::{AnswerHead, ApiOrigin, ClientError, TimeWindow, event_label};
    ///
    /// let origin = ApiOrigin::parse("https://nvr.example:8443")?;
    /// let window = TimeWindow::new(0, 60_000_000)?;
    /// let head = AnswerHead {
    ///     status: 200,
    ///     content_type: Some("application/json".to_owned()),
    ///     final_url: origin.events("cam1", &window, 100)?.url(),
    /// };
    /// let body = br#"[{"id":7,"kind":"motion","nvr_time":5000000,
    ///                  "retain_until_us":null}]"#;
    /// let events = origin.check_events(&head, Some(body.to_vec()), &window, 100)?;
    /// assert_eq!(events[0].nvr_time.get(), 5_000_000);
    /// assert_eq!(event_label(events[0].kind.clone()), "motion");
    /// # Ok::<(), ClientError>(())
    /// ```
    #[expect(
        clippy::needless_pass_by_value,
        reason = "UniFFI lifts each argument by value"
    )]
    pub fn check_events(
        &self,
        head: &AnswerHead,
        body: Option<Vec<u8>>,
        window: &TimeWindow,
        limit: u32,
    ) -> Result<Vec<EventRecord>, ClientError> {
        head.checked(Call::Events, body.as_deref(), |answer| {
            answer::events(&self.0, answer, window.0, page(limit))
        })
    }
}

/// The length of a page of `limit` events as `iris-client` counts it. A
/// `usize` holds every `u32` on the targets of the binding, and a count it
/// could not hold is past every page the API takes.
fn page(limit: u32) -> usize {
    usize::try_from(limit).unwrap_or(usize::MAX)
}

#[cfg(test)]
mod tests {
    use uniffi::{Lift, Lower};

    use super::*;
    use crate::UniFfiTag;

    /// The origin of these tests.
    fn origin() -> Arc<ApiOrigin> {
        ApiOrigin::parse("https://nvr.example:8443").expect("an origin")
    }

    /// The first minute of time.
    fn minute() -> Arc<TimeWindow> {
        TimeWindow::new(0, 60_000_000).expect("a window")
    }

    /// The URL that the request of a page of 100 events of `cam1` is sent to.
    const URL: &str = "https://nvr.example:8443/api/events\
                       ?camera=cam1&from=0&to=60000000&limit=100";

    /// The head of an answer with `status` from [`URL`].
    fn head(status: u16) -> AnswerHead {
        AnswerHead {
            status,
            content_type: Some("application/json".to_owned()),
            final_url: URL.to_owned(),
        }
    }

    /// The check of an answer of 200 with `body` for a page of `limit`.
    fn checked(body: &str, limit: u32) -> Result<Vec<EventRecord>, ClientError> {
        origin().check_events(&head(200), Some(body.as_bytes().to_vec()), &minute(), limit)
    }

    /// The text of the refusal of `result`.
    fn refusal<T>(result: Result<T, ClientError>) -> Option<String> {
        result.err().map(|refusal| refusal.to_string())
    }

    /// A motion at 5 s, and a vendor's event at 6 s that is retained.
    const PAGE: &str = r#"[
        {"id":7,"kind":"motion","nvr_time":5000000,"retain_until_us":null},
        {"id":8,"kind":{"other":"NewFile"},"nvr_time":6000000,
         "retain_until_us":90000000}
    ]"#;

    #[test]
    fn the_events_are_asked_of_the_camera_for_the_window() {
        let request = origin().events("cam1", &minute(), 100);
        assert_eq!(request.map(|request| request.url()).as_deref(), Ok(URL));
    }

    #[test]
    fn a_text_that_is_no_camera_id_gives_no_request() {
        let refused = origin().events("Front Door", &minute(), 100);
        assert_eq!(
            refusal(refused).as_deref(),
            Some("camera id \"Front Door\" must be 1-32 characters from [a-z0-9_-]")
        );
    }

    #[test]
    fn a_page_of_no_events_is_refused() {
        let refused = origin().events("cam1", &minute(), 0);
        assert_eq!(
            refusal(refused).as_deref(),
            Some("invalid event page limit")
        );
    }

    #[test]
    fn a_page_of_the_most_events_is_asked() {
        assert!(origin().events("cam1", &minute(), 10_000).is_ok());
    }

    #[test]
    fn a_page_past_the_most_events_is_refused() {
        let refused = origin().events("cam1", &minute(), 10_001);
        assert_eq!(
            refusal(refused).as_deref(),
            Some("invalid event page limit")
        );
    }

    #[test]
    fn an_event_of_the_answer_is_given_as_the_daemon_listed_it() {
        let motion = EventRecord {
            id: EventId::try_new(7).expect("an id"),
            kind: EventKind::Named("motion".to_owned()),
            nvr_time: WallUs::new(5_000_000),
            retain_until: None,
        };
        assert_eq!(checked(PAGE, 100).map(|page| page[0].clone()), Ok(motion));
    }

    #[test]
    fn a_retained_event_is_given_with_the_time_it_is_kept_until() {
        let kept = checked(PAGE, 100).map(|page| page[1].retain_until);
        assert_eq!(kept, Ok(Some(WallUs::new(90_000_000))));
    }

    #[test]
    fn a_page_longer_than_was_asked_is_refused() {
        assert_eq!(
            refusal(checked(PAGE, 1)).as_deref(),
            Some("too many events in response")
        );
    }

    #[test]
    fn a_refused_status_keeps_its_number() {
        let body = br#"{"error":"the bearer is not valid"}"#.to_vec();
        let refused = origin().check_events(&head(401), Some(body), &minute(), 100);
        assert_eq!(
            refused,
            Err(ClientError::Refused {
                status: 401,
                message: "listing the events failed with 401 Unauthorized: \
                          the bearer is not valid"
                    .to_owned(),
            })
        );
    }

    #[test]
    fn an_answer_whose_url_is_no_url_is_refused_as_from_another_origin() {
        let mut head = head(200);
        head.final_url = "no url".to_owned();
        let refused = origin().check_events(&head, Some(b"[]".to_vec()), &minute(), 100);
        assert_eq!(
            refusal(refused).as_deref(),
            Some("the answer to listing the events came from another origin")
        );
    }

    #[test]
    fn the_label_of_a_named_kind_is_its_name() {
        assert_eq!(event_label(EventKind::Named("motion".to_owned())), "motion");
    }

    #[test]
    fn the_label_of_a_code_of_the_maker_is_the_code() {
        let kind = EventKind::Other {
            other: "NewFile".to_owned(),
        };
        assert_eq!(event_label(kind), "NewFile");
    }

    #[test]
    fn an_event_id_crosses_as_its_number() {
        let id = EventId::try_new(7).expect("an id");
        let lowered = <EventId as Lower<UniFfiTag>>::lower(id);
        assert_eq!(<i64 as Lift<UniFfiTag>>::try_lift(lowered).ok(), Some(7));
    }

    #[test]
    fn a_number_that_is_no_event_id_fails_its_lift_with_a_client_error() {
        let lowered = <i64 as Lower<UniFfiTag>>::lower(0);
        let refused = <EventId as Lift<UniFfiTag>>::try_lift(lowered).expect_err("a refusal");
        assert_eq!(
            refused
                .downcast_ref::<ClientError>()
                .map(ToString::to_string)
                .as_deref(),
            Some("invalid event id")
        );
    }
}
