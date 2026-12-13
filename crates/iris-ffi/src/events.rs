//! The events of a camera, as Swift reads and keeps them. The pages of the
//! events of a window give the request of each page, take its answer, and
//! hold the events read so far. The pages read at most
//! [`MAX_WINDOW_EVENTS`](iris_client::api::MAX_WINDOW_EVENTS)
//! events of the window in pages of
//! [`EVENT_PAGE`](iris_client::api::EVENT_PAGE). To keep an event the module
//! gives the request that keeps the footage around it, or releases it, and
//! the check of its answer. The example on [`ApiOrigin::event_pages`] reads
//! the pages of a window, and the example on [`ApiOrigin::retain_event`]
//! keeps an event.

use std::sync::{Arc, Mutex};

use iris_client::api::{self, Call, EventId, EventKind, EventRecord, Retention, answer};
use iris_client::origin;
use iris_core::id::CameraId;
use iris_core::time::WallUs;
use uniffi::Object;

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
/// [`ApiOrigin::event_pages`] reads one.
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

/// The pages of the events of a camera in a window, as
/// [`EventPages`](api::EventPages) of `iris-client` reads them, behind a
/// lock. [`EventPages::request`] gives the request of the next page, or
/// nothing once the list is finished. [`EventPages::answer`] takes the
/// answer to the request it gave last. [`EventPages::events`] gives the
/// events read so far, oldest first. [`EventPages::reached_limit`] says
/// whether the list stopped at the most events a viewer reads. The example
/// on [`ApiOrigin::event_pages`] drives them to their end.
///
/// # Panics
///
/// A method panics when the lock is poisoned, which takes a panic in another
/// caller that holds it. The release profile aborts at that panic instead
/// (`panic = "abort"`).
#[derive(Debug, Object)]
pub struct EventPages {
    /// The origin of the daemon's API that the pages ask.
    origin: origin::ApiOrigin,
    /// The pages of the events of `iris-client`.
    pages: Mutex<api::EventPages>,
}

#[uniffi::export]
impl EventPages {
    /// The request of the next page, or nothing once the list is finished.
    /// The example on [`ApiOrigin::event_pages`] runs it.
    ///
    /// # Panics
    ///
    /// When the lock is poisoned (see [`EventPages`]).
    #[must_use]
    pub fn request(&self) -> Option<Arc<HttpRequest>> {
        self.pages
            .lock()
            .expect("event pages")
            .request(&self.origin)
            .map(|request| Arc::new(HttpRequest::new(request)))
    }

    /// Takes the answer to the request that [`EventPages::request`] gave
    /// last, as [`EventPages::answer`](api::EventPages::answer) of
    /// `iris-client` does. A page with no event finishes the list. A page
    /// that repeats an id of an earlier page is refused.
    ///
    /// # Errors
    ///
    /// [`ClientError::Refused`] for a status that is no `2xx`, and
    /// [`ClientError::Answer`] for an answer that breaks a rule of
    /// `iris-client`, or whose URL is no URL. A refused answer leaves the
    /// pages as they were. The example on [`ApiOrigin::event_pages`] runs it.
    ///
    /// # Panics
    ///
    /// When the lock is poisoned (see [`EventPages`]).
    #[expect(
        clippy::needless_pass_by_value,
        reason = "UniFFI lifts each argument by value"
    )]
    pub fn answer(&self, head: &AnswerHead, body: Option<Vec<u8>>) -> Result<(), ClientError> {
        let mut pages = self.pages.lock().expect("event pages");
        head.checked(Call::Events, body.as_deref(), |answer| {
            pages.answer(&self.origin, answer)
        })
    }

    /// Whether the list stopped at the most events of a window that a viewer
    /// reads, [`MAX_WINDOW_EVENTS`](iris_client::api::MAX_WINDOW_EVENTS).
    /// The example on [`ApiOrigin::event_pages`] reads it.
    ///
    /// # Panics
    ///
    /// When the lock is poisoned (see [`EventPages`]).
    #[must_use]
    pub fn reached_limit(&self) -> bool {
        self.pages.lock().expect("event pages").reached_limit()
    }

    /// The events read so far, oldest first, whether or not the list is
    /// finished. The example on [`ApiOrigin::event_pages`] reads one.
    ///
    /// # Panics
    ///
    /// When the lock is poisoned (see [`EventPages`]).
    #[must_use]
    pub fn events(&self) -> Vec<EventRecord> {
        self.pages.lock().expect("event pages").events().to_vec()
    }
}

#[uniffi::export]
impl ApiOrigin {
    /// The pages of the events of `camera` in `window`, with no page read:
    /// [`EventPages::new`](api::EventPages::new) of `iris-client` makes them.
    /// They read at most [`MAX_WINDOW_EVENTS`](iris_client::api::MAX_WINDOW_EVENTS)
    /// events of the window in pages of
    /// [`EVENT_PAGE`](iris_client::api::EVENT_PAGE). `camera` is the id of a
    /// camera of the list, as text.
    ///
    /// # Errors
    ///
    /// [`ClientError::Answer`] when `camera` is no camera id.
    ///
    /// # Example
    ///
    /// ```
    /// use iris_ffi::{AnswerHead, ApiOrigin, ClientError, TimeWindow, event_label};
    ///
    /// let origin = ApiOrigin::parse("https://nvr.example:8443")?;
    /// let window = TimeWindow::new(0, 60_000_000)?;
    /// let pages = origin.event_pages("cam1", &window)?;
    /// let request = pages.request().expect("a first request");
    /// assert_eq!(
    ///     request.url(),
    ///     "https://nvr.example:8443/api/events?camera=cam1&from=0&to=60000000&limit=2000"
    /// );
    /// let head = AnswerHead {
    ///     status: 200,
    ///     content_type: Some("application/json".to_owned()),
    ///     final_url: request.url(),
    /// };
    /// let body = br#"[{"id":7,"kind":"motion","nvr_time":5000000,
    ///                  "retain_until_us":null}]"#;
    /// pages.answer(&head, Some(body.to_vec()))?;
    /// let request = pages.request().expect("a request after a page");
    /// assert!(request.url().ends_with("&limit=2000&after_us=5000000&after_id=7"));
    /// let head = AnswerHead {
    ///     status: 200,
    ///     content_type: Some("application/json".to_owned()),
    ///     final_url: request.url(),
    /// };
    /// pages.answer(&head, Some(b"[]".to_vec()))?;
    /// assert!(pages.request().is_none());
    /// assert!(!pages.reached_limit());
    /// assert_eq!(pages.events().len(), 1);
    /// assert_eq!(pages.events()[0].id.get(), 7);
    /// assert_eq!(event_label(pages.events()[0].kind.clone()), "motion");
    /// # Ok::<(), ClientError>(())
    /// ```
    pub fn event_pages(
        &self,
        camera: &str,
        window: &TimeWindow,
    ) -> Result<Arc<EventPages>, ClientError> {
        let camera = CameraId::try_new(camera)?;
        Ok(Arc::new(EventPages {
            origin: self.0.clone(),
            pages: Mutex::new(api::EventPages::new(camera, window.0)),
        }))
    }
}

#[uniffi::export]
impl ApiOrigin {
    /// The request that keeps the footage around the event `id` from
    /// retention until `until`, or releases it when `until` is nothing:
    /// `POST /api/events/{id}/retain`, as
    /// [`retain_event`](iris_client::origin::ApiOrigin::retain_event) of
    /// `iris-client` builds it. The request has a body, which the transport
    /// sends.
    ///
    /// # Errors
    ///
    /// The function refuses nothing. An id that is none fails its lift, which
    /// UniFFI returns as the error of this call.
    ///
    /// # Example
    ///
    /// ```
    /// use iris_core::time::WallUs;
    /// use iris_ffi::{AnswerHead, ApiOrigin, ClientError, EventId};
    ///
    /// let origin = ApiOrigin::parse("https://nvr.example:8443")?;
    /// let id = EventId::try_new(7).map_err(ClientError::from)?;
    /// let keep = origin.retain_event(id, Some(WallUs::new(90_000_000)))?;
    /// assert_eq!(keep.method(), "POST");
    /// assert_eq!(keep.url(), "https://nvr.example:8443/api/events/7/retain");
    /// assert_eq!(keep.body(), Some(br#"{"until":"90000000"}"#.to_vec()));
    /// // The daemon answers with the event as its list gives it.
    /// let head = AnswerHead {
    ///     status: 200,
    ///     content_type: Some("application/json".to_owned()),
    ///     final_url: keep.url(),
    /// };
    /// let body = br#"{"id":7,"kind":"motion","nvr_time":5000000,
    ///                 "retain_until_us":90000000}"#;
    /// let kept = origin.check_retain_event(&head, Some(body.to_vec()), id)?;
    /// assert_eq!(kept.retain_until, Some(WallUs::new(90_000_000)));
    /// # Ok::<(), ClientError>(())
    /// ```
    pub fn retain_event(
        &self,
        id: EventId,
        until: Option<WallUs>,
    ) -> Result<Arc<HttpRequest>, ClientError> {
        let retention = until.map_or(Retention::Release, Retention::Until);
        let request = self.0.retain_event(id, retention);
        Ok(Arc::new(HttpRequest::new(request)))
    }

    /// Checks the answer to [`ApiOrigin::retain_event`] for the event `id`,
    /// as [`answer::retain_event`] of `iris-client` checks it, and gives the
    /// event as the daemon lists it after the change. The example of
    /// [`ApiOrigin::retain_event`] checks one.
    ///
    /// # Errors
    ///
    /// [`ClientError::Refused`] for a status that is no `2xx`, and
    /// [`ClientError::Answer`] for an answer that breaks a rule of
    /// `iris-client`, among them an event with another id.
    #[expect(
        clippy::needless_pass_by_value,
        reason = "UniFFI lifts each argument by value"
    )]
    pub fn check_retain_event(
        &self,
        head: &AnswerHead,
        body: Option<Vec<u8>>,
        id: EventId,
    ) -> Result<EventRecord, ClientError> {
        head.checked(Call::RetainEvent, body.as_deref(), |answer| {
            answer::retain_event(&self.0, answer, id)
        })
    }
}

#[cfg(test)]
mod tests {
    use std::fmt::Write;
    use std::thread;

    use iris_client::api::{EVENT_PAGE, MAX_WINDOW_EVENTS};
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

    /// The URL that the request of the first page of the events of `cam1` in
    /// the first minute is sent to.
    const URL: &str = "https://nvr.example:8443/api/events\
                       ?camera=cam1&from=0&to=60000000&limit=2000";

    /// The head of an answer with `status` from the URL `url`.
    fn head(status: u16, url: String) -> AnswerHead {
        AnswerHead {
            status,
            content_type: Some("application/json".to_owned()),
            final_url: url,
        }
    }

    /// The pages of the events of `cam1` in the first minute, with no page
    /// read.
    fn pages() -> Arc<EventPages> {
        origin().event_pages("cam1", &minute()).expect("pages")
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
    fn the_first_page_is_asked_of_the_camera_for_the_window() {
        let request = pages().request().expect("a request");
        assert_eq!(request.url(), URL);
    }

    #[test]
    fn a_text_that_is_no_camera_id_gives_no_pages() {
        let refused = origin().event_pages("Front Door", &minute());
        assert_eq!(
            refusal(refused).as_deref(),
            Some("camera id \"Front Door\" must be 1-32 characters from [a-z0-9_-]")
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
        let pages = pages();
        let request = pages.request().expect("a request");
        pages
            .answer(&head(200, request.url()), Some(PAGE.as_bytes().to_vec()))
            .expect("an answer");
        assert_eq!(pages.events()[0].clone(), motion);
        assert_eq!(
            pages
                .events()
                .iter()
                .map(|event| (event.id.get(), event.nvr_time.get()))
                .collect::<Vec<_>>(),
            [(7, 5_000_000), (8, 6_000_000)]
        );
    }

    #[test]
    fn a_retained_event_is_given_with_the_time_it_is_kept_until() {
        let pages = pages();
        let request = pages.request().expect("a request");
        pages
            .answer(&head(200, request.url()), Some(PAGE.as_bytes().to_vec()))
            .expect("an answer");
        assert_eq!(
            pages.events()[1].retain_until,
            Some(WallUs::new(90_000_000))
        );
    }

    #[test]
    fn the_page_after_a_page_is_asked_after_its_last_event() {
        let pages = pages();
        let request = pages.request().expect("a request");
        pages
            .answer(&head(200, request.url()), Some(PAGE.as_bytes().to_vec()))
            .expect("an answer");
        let request = pages.request().expect("a request");
        let url = request.url();
        assert!(
            url.ends_with("&limit=2000&after_us=6000000&after_id=8"),
            "{url}"
        );
    }

    #[test]
    fn an_empty_page_ends_the_pages() {
        let pages = pages();
        let request = pages.request().expect("a request");
        pages
            .answer(&head(200, request.url()), Some(PAGE.as_bytes().to_vec()))
            .expect("an answer");
        let request = pages.request().expect("a request");
        pages
            .answer(&head(200, request.url()), Some(b"[]".to_vec()))
            .expect("an answer");
        assert!(pages.request().is_none());
        assert!(!pages.reached_limit());
        assert_eq!(
            pages
                .events()
                .iter()
                .map(|event| (event.id.get(), event.nvr_time.get()))
                .collect::<Vec<_>>(),
            [(7, 5_000_000), (8, 6_000_000)]
        );
    }

    #[test]
    fn the_pages_stop_at_the_most_events_of_a_window() {
        let pages = pages();
        for answered in 0..MAX_WINDOW_EVENTS / EVENT_PAGE {
            let Some(request) = pages.request() else {
                panic!("page {} had no request", answered + 1);
            };
            let mut body = String::from("[");
            for n in 0..EVENT_PAGE {
                let id = answered * EVENT_PAGE + n + 1;
                let time = id;
                if n > 0 {
                    body.push(',');
                }
                write!(
                    body,
                    r#"{{"id":{id},"kind":"motion","nvr_time":{time},"retain_until_us":null}}"#
                )
                .expect("a body");
            }
            body.push(']');
            pages
                .answer(&head(200, request.url()), Some(body.into_bytes()))
                .expect("an answer");
        }
        assert!(pages.request().is_none());
        assert!(pages.reached_limit());
        assert_eq!(pages.events().len(), MAX_WINDOW_EVENTS);
    }

    #[test]
    fn a_page_that_repeats_the_page_before_is_refused() {
        let pages = pages();
        let request = pages.request().expect("a request");
        pages
            .answer(&head(200, request.url()), Some(PAGE.as_bytes().to_vec()))
            .expect("an answer");
        let current = pages.request().expect("a request");
        let refused = pages
            .answer(&head(200, current.url()), Some(PAGE.as_bytes().to_vec()))
            .expect_err("a refusal");
        assert!(matches!(refused, ClientError::Answer { .. }), "{refused:?}");
        assert_eq!(refused.to_string(), "events are out of order in response");
        assert_eq!(
            pages
                .events()
                .iter()
                .map(|event| event.id.get())
                .collect::<Vec<_>>(),
            [7, 8]
        );
    }

    #[test]
    fn a_refused_status_keeps_its_number() {
        let pages = pages();
        let request = pages.request().expect("a request");
        pages
            .answer(&head(200, request.url()), Some(PAGE.as_bytes().to_vec()))
            .expect("an answer");
        let current = pages.request().expect("a request");
        let before = current.url();
        let body = br#"{"error":"the bearer is not valid"}"#.to_vec();
        let refused = pages.answer(&head(401, current.url()), Some(body));
        assert_eq!(
            refused,
            Err(ClientError::Refused {
                status: 401,
                message: "listing the events failed with 401 Unauthorized: \
                          the bearer is not valid"
                    .to_owned(),
            })
        );
        assert_eq!(pages.request().expect("a request").url(), before);
    }

    #[test]
    fn an_answer_whose_url_is_no_url_is_refused_as_from_another_origin() {
        let pages = pages();
        let refused = pages.answer(&head(200, "no url".to_owned()), Some(b"[]".to_vec()));
        assert_eq!(
            refusal(refused).as_deref(),
            Some("the answer to listing the events came from another origin")
        );
    }

    /// Pages whose lock is poisoned: a thread panicked while it held the
    /// lock.
    fn poisoned() -> Arc<EventPages> {
        let pages = pages();
        let held = Arc::clone(&pages);
        let holder = thread::spawn(move || {
            let _guard = held.pages.lock().expect("event pages");
            panic!("a panic that holds the lock");
        });
        assert!(holder.join().is_err());
        pages
    }

    /// Whether `call` panics.
    fn panics(call: impl FnOnce() + Send + 'static) -> bool {
        thread::spawn(call).join().is_err()
    }

    #[test]
    fn pages_whose_lock_is_poisoned_give_no_request() {
        let pages = poisoned();
        assert!(panics(move || {
            let _ = pages.request();
        }));
    }

    #[test]
    fn pages_whose_lock_is_poisoned_take_no_answer() {
        let pages = poisoned();
        assert!(panics(move || {
            let _ = pages.answer(&head(200, URL.to_owned()), Some(b"[]".to_vec()));
        }));
    }

    #[test]
    fn pages_whose_lock_is_poisoned_do_not_say_whether_they_reached_the_limit() {
        let pages = poisoned();
        assert!(panics(move || {
            let _ = pages.reached_limit();
        }));
    }

    #[test]
    fn pages_whose_lock_is_poisoned_give_no_events() {
        let pages = poisoned();
        assert!(panics(move || {
            let _ = pages.events();
        }));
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

    /// The tests of keeping an event and of releasing it.
    mod keeping {
        use super::*;

        /// The event 7.
        fn seven() -> EventId {
            EventId::try_new(7).expect("an id")
        }

        /// The head of an answer with `status` from the URL of the request.
        fn head(status: u16) -> AnswerHead {
            AnswerHead {
                status,
                content_type: Some("application/json".to_owned()),
                final_url: "https://nvr.example:8443/api/events/7/retain".to_owned(),
            }
        }

        /// The event `id` as the daemon lists it, kept until `until`.
        fn event(id: i64, until: &str) -> Vec<u8> {
            format!(r#"{{"id":{id},"kind":"motion","nvr_time":5000000,"retain_until_us":{until}}}"#)
                .into_bytes()
        }

        #[test]
        fn an_event_is_kept_with_a_post_at_its_path() {
            let request = origin()
                .retain_event(seven(), Some(WallUs::new(90_000_000)))
                .expect("a request");
            assert_eq!(
                (request.method(), request.url()),
                (
                    "POST".to_owned(),
                    "https://nvr.example:8443/api/events/7/retain".to_owned()
                )
            );
        }

        #[test]
        fn the_body_of_a_keep_holds_the_time_as_text() {
            let request = origin()
                .retain_event(seven(), Some(WallUs::new(90_000_000)))
                .expect("a request");
            assert_eq!(request.body(), Some(br#"{"until":"90000000"}"#.to_vec()));
        }

        #[test]
        fn the_body_of_a_release_holds_null() {
            let request = origin().retain_event(seven(), None).expect("a request");
            assert_eq!(request.body(), Some(br#"{"until":null}"#.to_vec()));
        }

        #[test]
        fn a_request_that_sends_nothing_has_no_body() {
            assert_eq!(origin().cameras().body(), None);
        }

        #[test]
        fn the_answer_of_a_keep_gives_the_event_as_it_is_kept() {
            let kept = origin()
                .check_retain_event(&head(200), Some(event(7, "90000000")), seven())
                .expect("an event");
            assert_eq!(
                (kept.id, kept.retain_until),
                (seven(), Some(WallUs::new(90_000_000)))
            );
        }

        #[test]
        fn the_answer_of_a_release_gives_the_event_as_it_is_released() {
            let released = origin()
                .check_retain_event(&head(200), Some(event(7, "null")), seven())
                .expect("an event");
            assert_eq!(released.retain_until, None);
        }

        #[test]
        fn an_answer_with_another_event_is_refused() {
            let refused = origin().check_retain_event(&head(200), Some(event(8, "null")), seven());
            assert_eq!(
                refused.err().map(|refusal| refusal.to_string()).as_deref(),
                Some("retain response changed the event id")
            );
        }

        #[test]
        fn a_keep_that_the_daemon_refuses_keeps_its_status() {
            let body = Some(br#"{"error":"not found"}"#.to_vec());
            let refused = origin().check_retain_event(&head(404), body, seven());
            assert!(
                matches!(refused, Err(ClientError::Refused { status: 404, .. })),
                "{refused:?}"
            );
        }
    }
}
