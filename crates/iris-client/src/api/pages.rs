//! The state of a viewer's loop over the pages of one window's events. The
//! crate does no input or output, so the loop lives in the viewer's
//! transport: it asks [`EventPages::request`] for the next request, sends
//! it, and hands the answer to [`EventPages::answer`], until no request is
//! left. The list asks [`EVENT_PAGE`] events a page and reads at most
//! [`MAX_WINDOW_EVENTS`] events of the window.

use std::collections::HashSet;

use iris_core::id::CameraId;

use crate::api::{
    Answer, ApiError, EVENT_PAGE, EventCursor, EventId, EventRecord, HttpRequest, MAX_EVENTS,
    MAX_WINDOW_EVENTS, Rule, Window, answer, validate,
};
use crate::origin::ApiOrigin;

const _: () = assert!(
    EVENT_PAGE >= 1 && EVENT_PAGE <= MAX_EVENTS && EVENT_PAGE <= MAX_WINDOW_EVENTS,
    "EVENT_PAGE must be one to MAX_EVENTS and MAX_WINDOW_EVENTS"
);

/// The state of a viewer's loop over the pages of one window's events. The
/// viewer asks [`EventPages::request`] for the next request, sends it, and
/// hands the answer to [`EventPages::answer`], until no request is left.
///
/// The cursor of a request is the cursor of the last event held, and none
/// before any event. Its limit is [`EVENT_PAGE`], or what is left to
/// [`MAX_WINDOW_EVENTS`] when that is less. A page shorter than its limit
/// does not finish the list: only a page with no event does, or the
/// [`MAX_WINDOW_EVENTS`] events held. A window of exactly that many events
/// is treated as having reached the limit, though nothing follows.
///
/// # Example
///
/// ```
/// # use std::error::Error;
/// #
/// use iris_client::api::{Answer, EventId, EventPages, Window};
/// use iris_client::origin::{ApiOrigin, PlainHttp};
/// use iris_core::id::CameraId;
/// use iris_core::time::WallUs;
///
/// let api = "https://nvr.example:8443";
/// let origin = ApiOrigin::parse(api, PlainHttp::LoopbackOnly)?;
/// let camera = CameraId::try_new("cam1")?;
/// let window = Window::try_new(WallUs::new(0), WallUs::new(60_000_000))?;
/// let mut pages = EventPages::new(camera, window);
/// let Some(request) = pages.request(&origin) else {
///     return Err("the list has a first request".into());
/// };
/// let first = br#"[{"id":7,"kind":"motion","nvr_time":5}]"#;
/// let received = Answer {
///     status: 200,
///     content_type: Some("application/json"),
///     final_url: request.url(),
///     body: Some(first),
/// };
/// pages.answer(&origin, &received)?;
/// assert_eq!(pages.events()[0].id, EventId::try_new(7)?);
/// let Some(request) = pages.request(&origin) else {
///     return Err("a page of one event leaves a request".into());
/// };
/// let received = Answer {
///     status: 200,
///     content_type: Some("application/json"),
///     final_url: request.url(),
///     body: Some(b"[]"),
/// };
/// pages.answer(&origin, &received)?;
/// assert!(pages.is_finished());
/// assert!(!pages.reached_limit());
/// assert!(pages.request(&origin).is_none());
/// assert_eq!(pages.events().len(), 1);
/// assert_eq!(pages.into_events()[0].id, EventId::try_new(7)?);
/// # Ok::<(), Box<dyn Error>>(())
/// ```
#[derive(Debug)]
pub struct EventPages {
    /// The camera whose events the list holds.
    camera: CameraId,
    /// The window the events fall in.
    window: Window,
    /// The events asked for in one page.
    page: usize,
    /// The most events of the window that the list reads.
    most: usize,
    /// The events held, oldest first.
    events: Vec<EventRecord>,
    /// The ids of the events held.
    ids: HashSet<EventId>,
    /// Whether no request is left.
    finished: bool,
    /// Whether the list finished at `most` events.
    reached_limit: bool,
}

impl EventPages {
    /// A list of no page read for the events of `camera` in `window`: it asks
    /// [`EVENT_PAGE`] events a page and reads at most [`MAX_WINDOW_EVENTS`]
    /// events of the window. The example on [`EventPages`] makes it.
    #[must_use]
    pub fn new(camera: CameraId, window: Window) -> Self {
        Self::with_limits(camera, window, EVENT_PAGE, MAX_WINDOW_EVENTS)
    }

    /// A list that asks `page` events a page and reads at most `most` events
    /// of the window.
    fn with_limits(camera: CameraId, window: Window, page: usize, most: usize) -> Self {
        Self {
            camera,
            window,
            page,
            most,
            events: Vec::new(),
            ids: HashSet::new(),
            finished: false,
            reached_limit: false,
        }
    }

    /// The cursor and limit of the next page: the cursor of the last event
    /// held, or `None` before any event, and [`EVENT_PAGE`], or what is left
    /// to [`MAX_WINDOW_EVENTS`] when that is less.
    fn next_page(&self) -> (Option<EventCursor>, usize) {
        let after = self.events.last().map(EventRecord::cursor);
        let limit = self.page.min(self.most - self.events.len());
        (after, limit)
    }

    /// The request of the next page, or `None` once the list is finished.
    /// Its cursor is `None` before any event is held, and otherwise the
    /// cursor of the last event held ([`EventRecord::cursor`]). Its limit is
    /// [`EVENT_PAGE`], or what is left to [`MAX_WINDOW_EVENTS`] when that is
    /// less. [`ApiOrigin::events`](crate::origin::ApiOrigin::events) takes
    /// such a limit, so the builder's `Result` becomes this `Option`. The
    /// example on [`EventPages`] runs it.
    #[must_use]
    pub fn request(&self, origin: &ApiOrigin) -> Option<HttpRequest> {
        if self.finished {
            return None;
        }
        let (after, limit) = self.next_page();
        // The limit is one to EVENT_PAGE, so ApiOrigin::events takes it.
        origin.events(&self.camera, self.window, after, limit).ok()
    }

    /// Takes the answer to the request that [`EventPages::request`] gave
    /// last, and checks it with [`answer::events`](crate::api::answer::events)
    /// for the window, cursor, and limit that request names. A page with no
    /// event finishes the list. A page with events is appended, and the list
    /// finishes when the events held reach [`MAX_WINDOW_EVENTS`]. A page
    /// shorter than its limit does not finish it. A page that repeats an id
    /// of an earlier page is refused. A refused answer leaves the pages as
    /// they were. After the end, this reads nothing and returns `Ok(())`.
    /// The example on [`EventPages`] runs it.
    ///
    /// # Errors
    ///
    /// The first rule of the [`answer`](crate::api::answer) module the
    /// answer breaks, and [`ApiError::Invalid`] with
    /// [`Rule::DuplicateEventId`], "duplicate event id in response", for an
    /// id an earlier page held.
    pub fn answer(&mut self, origin: &ApiOrigin, answer: &Answer<'_>) -> Result<(), ApiError> {
        if self.finished {
            return Ok(());
        }
        let (after, limit) = self.next_page();
        let page = answer::events(origin, answer, self.window, after, limit)?;
        validate::require(
            page.iter().all(|event| !self.ids.contains(&event.id)),
            Rule::DuplicateEventId,
        )?;
        let empty = page.is_empty();
        self.ids.extend(page.iter().map(|event| event.id));
        self.events.extend(page);
        if empty {
            self.finished = true;
        } else if self.events.len() >= self.most {
            self.finished = true;
            self.reached_limit = true;
        }
        Ok(())
    }

    /// Whether no request is left: the list finished at a page with no event
    /// or at [`MAX_WINDOW_EVENTS`] events. The example on [`EventPages`]
    /// reads it.
    #[must_use]
    pub fn is_finished(&self) -> bool {
        self.finished
    }

    /// Whether the list finished at [`MAX_WINDOW_EVENTS`] events, not at a
    /// page with no event. A window of exactly that many events is treated as
    /// having reached the limit, though nothing follows. The example on
    /// [`EventPages`] reads it.
    #[must_use]
    pub fn reached_limit(&self) -> bool {
        self.reached_limit
    }

    /// The events held, oldest first, whether or not the list is finished.
    /// The example on [`EventPages`] reads it.
    #[must_use]
    pub fn events(&self) -> &[EventRecord] {
        &self.events
    }

    /// The events held, oldest first, as one owned list, whether or not the
    /// list is finished. The example on [`EventPages`] runs it.
    #[must_use]
    pub fn into_events(self) -> Vec<EventRecord> {
        self.events
    }
}

#[cfg(test)]
mod tests {
    use iris_core::id::CameraId;
    use iris_core::time::WallUs;

    use super::*;
    use crate::api::{Answer, EventId, EventKind, EventRecord, HttpRequest, Window};
    use crate::origin::{ApiOrigin, PlainHttp};

    const ORIGIN: &str = "https://nvr.example:8443";

    fn origin() -> ApiOrigin {
        ApiOrigin::parse(ORIGIN, PlainHttp::LoopbackOnly).unwrap()
    }

    fn camera() -> CameraId {
        CameraId::try_new("cam1").unwrap()
    }

    fn window() -> Window {
        Window::try_new(WallUs::new(0), WallUs::new(100)).unwrap()
    }

    fn event(id: i64, micros: i64) -> EventRecord {
        EventRecord {
            id: EventId::try_new(id).unwrap(),
            kind: EventKind::Named("motion".to_owned()),
            nvr_time: WallUs::new(micros),
            retain_until: None,
        }
    }

    /// The answer to `request` holding a page of each `(id, time)` pair, whose
    /// body is written into `body`.
    fn answer<'received>(
        request: &'received HttpRequest,
        pairs: &[(i64, i64)],
        body: &'received mut Vec<u8>,
    ) -> Answer<'received> {
        let page = pairs
            .iter()
            .map(|&(id, micros)| event(id, micros))
            .collect::<Vec<_>>();
        *body = serde_json::to_vec(&page).unwrap();
        Answer {
            status: 200,
            content_type: Some("application/json"),
            final_url: request.url(),
            body: Some(body.as_slice()),
        }
    }

    #[test]
    fn the_first_request_asks_for_a_page_without_a_cursor() {
        let request = EventPages::new(camera(), window())
            .request(&origin())
            .unwrap();
        let url = request.url().as_str();
        assert_eq!(EVENT_PAGE, 2_000);
        assert!(url.ends_with("&limit=2000"), "{url}");
        assert!(!url.contains("after_us"), "{url}");
        assert!(!url.contains("after_id"), "{url}");
    }

    #[test]
    fn the_request_after_a_page_names_its_last_event() {
        let mut pages = EventPages::new(camera(), window());
        let request = pages.request(&origin()).unwrap();
        let mut body = Vec::new();
        let received = answer(&request, &[(1, 5), (2, 6)], &mut body);
        pages.answer(&origin(), &received).unwrap();
        let request = pages.request(&origin()).unwrap();
        let url = request.url().as_str();
        assert!(url.ends_with("&limit=2000&after_us=6&after_id=2"), "{url}");
    }

    #[test]
    fn an_empty_page_finishes_the_list() {
        let mut pages = EventPages::new(camera(), window());
        let request = pages.request(&origin()).unwrap();
        let mut body = Vec::new();
        let received = answer(&request, &[(1, 5)], &mut body);
        pages.answer(&origin(), &received).unwrap();
        let request = pages.request(&origin()).unwrap();
        let mut body = Vec::new();
        let received = answer(&request, &[], &mut body);
        pages.answer(&origin(), &received).unwrap();
        assert!(pages.is_finished());
        assert!(!pages.reached_limit());
        assert!(pages.request(&origin()).is_none());
        assert_eq!(pages.events().len(), 1);
        assert_eq!(pages.events()[0].id.get(), 1);
    }

    #[test]
    fn a_short_page_does_not_finish_the_list() {
        let mut pages = EventPages::with_limits(camera(), window(), 3, 100);
        let request = pages.request(&origin()).unwrap();
        let mut body = Vec::new();
        let received = answer(&request, &[(1, 5)], &mut body);
        pages.answer(&origin(), &received).unwrap();
        assert!(!pages.is_finished());
        assert!(pages.request(&origin()).is_some());
    }

    #[test]
    fn a_refused_page_leaves_the_pages_as_they_were() {
        let mut pages = EventPages::new(camera(), window());
        let request = pages.request(&origin()).unwrap();
        let mut body = Vec::new();
        let received = answer(&request, &[(1, 5), (2, 6)], &mut body);
        pages.answer(&origin(), &received).unwrap();
        let held = pages.events().to_vec();
        let current = pages.request(&origin()).unwrap();
        let before = current.url().as_str().to_owned();
        let failed = Answer {
            status: 500,
            content_type: Some("application/json"),
            final_url: current.url(),
            body: Some(br#"{"error":"failed"}"#),
        };
        assert!(pages.answer(&origin(), &failed).is_err());
        assert_eq!(pages.events(), held.as_slice());
        assert_eq!(pages.request(&origin()).unwrap().url().as_str(), before);
        let mut body = Vec::new();
        let out_of_order = answer(&current, &[(3, 4)], &mut body);
        assert!(pages.answer(&origin(), &out_of_order).is_err());
        assert_eq!(pages.events(), held.as_slice());
        assert_eq!(pages.request(&origin()).unwrap().url().as_str(), before);
    }

    #[test]
    fn a_page_that_repeats_an_id_of_an_earlier_page_is_refused() {
        let mut pages = EventPages::new(camera(), window());
        let request = pages.request(&origin()).unwrap();
        let mut body = Vec::new();
        let received = answer(&request, &[(7, 5)], &mut body);
        pages.answer(&origin(), &received).unwrap();
        let current = pages.request(&origin()).unwrap();
        let mut body = Vec::new();
        let repeated = answer(&current, &[(8, 6), (7, 9)], &mut body);
        let refused = pages.answer(&origin(), &repeated).unwrap_err();
        assert_eq!(refused.to_string(), "duplicate event id in response");
        assert_eq!(
            pages
                .events()
                .iter()
                .map(|event| event.id.get())
                .collect::<Vec<_>>(),
            [7]
        );
        let mut body = Vec::new();
        let good = answer(&current, &[(8, 6)], &mut body);
        pages.answer(&origin(), &good).unwrap();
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
    fn a_page_that_does_not_follow_its_cursor_is_refused() {
        let mut pages = EventPages::new(camera(), window());
        let request = pages.request(&origin()).unwrap();
        let mut body = Vec::new();
        let received = answer(&request, &[(7, 5)], &mut body);
        pages.answer(&origin(), &received).unwrap();
        let current = pages.request(&origin()).unwrap();
        let mut body = Vec::new();
        let repeated = answer(&current, &[(7, 5)], &mut body);
        let refused = pages.answer(&origin(), &repeated).unwrap_err();
        assert_eq!(refused.to_string(), "events are out of order in response");
        assert_eq!(
            pages
                .events()
                .iter()
                .map(|event| event.id.get())
                .collect::<Vec<_>>(),
            [7]
        );
        let mut body = Vec::new();
        let earlier = answer(&current, &[(3, 4)], &mut body);
        let refused = pages.answer(&origin(), &earlier).unwrap_err();
        assert_eq!(refused.to_string(), "events are out of order in response");
        assert_eq!(
            pages
                .events()
                .iter()
                .map(|event| event.id.get())
                .collect::<Vec<_>>(),
            [7]
        );
    }

    #[test]
    fn the_list_stops_at_the_most_events_of_a_window() {
        let mut pages = EventPages::with_limits(camera(), window(), 2, 5);
        let request = pages.request(&origin()).unwrap();
        assert!(
            request.url().query().unwrap().contains("limit=2"),
            "{request:?}"
        );
        let mut body = Vec::new();
        let received = answer(&request, &[(1, 1), (2, 2)], &mut body);
        pages.answer(&origin(), &received).unwrap();
        let request = pages.request(&origin()).unwrap();
        assert!(
            request.url().query().unwrap().contains("limit=2"),
            "{request:?}"
        );
        let mut body = Vec::new();
        let received = answer(&request, &[(3, 3), (4, 4)], &mut body);
        pages.answer(&origin(), &received).unwrap();
        let request = pages.request(&origin()).unwrap();
        assert!(
            request.url().query().unwrap().contains("limit=1"),
            "{request:?}"
        );
        let mut body = Vec::new();
        let received = answer(&request, &[(5, 5)], &mut body);
        pages.answer(&origin(), &received).unwrap();
        assert!(pages.is_finished());
        assert!(pages.reached_limit());
        assert!(pages.request(&origin()).is_none());
        assert_eq!(pages.events().len(), 5);
    }

    #[test]
    fn a_page_longer_than_what_is_left_is_refused() {
        let mut pages = EventPages::with_limits(camera(), window(), 2, 5);
        let request = pages.request(&origin()).unwrap();
        let mut body = Vec::new();
        let received = answer(&request, &[(1, 1), (2, 2)], &mut body);
        pages.answer(&origin(), &received).unwrap();
        let request = pages.request(&origin()).unwrap();
        let mut body = Vec::new();
        let received = answer(&request, &[(3, 3), (4, 4)], &mut body);
        pages.answer(&origin(), &received).unwrap();
        let request = pages.request(&origin()).unwrap();
        assert!(
            request.url().query().unwrap().contains("limit=1"),
            "{request:?}"
        );
        let mut body = Vec::new();
        let longer = answer(&request, &[(5, 5), (6, 6)], &mut body);
        let refused = pages.answer(&origin(), &longer).unwrap_err();
        assert_eq!(refused.to_string(), "too many events in response");
        assert_eq!(pages.events().len(), 4);
        assert!(!pages.is_finished());
        let next = pages.request(&origin()).unwrap();
        assert!(next.url().query().unwrap().contains("limit=1"), "{next:?}");
    }

    #[test]
    fn an_answer_after_the_end_is_not_read() {
        let mut pages = EventPages::new(camera(), window());
        let request = pages.request(&origin()).unwrap();
        let mut body = Vec::new();
        let received = answer(&request, &[(1, 5)], &mut body);
        pages.answer(&origin(), &received).unwrap();
        let request = pages.request(&origin()).unwrap();
        let mut body = Vec::new();
        let received = answer(&request, &[], &mut body);
        pages.answer(&origin(), &received).unwrap();
        assert!(pages.is_finished());
        let held = pages.events().to_vec();
        let failed = Answer {
            status: 500,
            content_type: Some("application/json"),
            final_url: request.url(),
            body: Some(br#"{"error":"failed"}"#),
        };
        assert!(pages.answer(&origin(), &failed).is_ok());
        assert_eq!(pages.events(), held.as_slice());
        assert!(pages.is_finished());
    }

    #[test]
    fn the_events_come_out_oldest_first() {
        let mut pages = EventPages::new(camera(), window());
        let request = pages.request(&origin()).unwrap();
        let mut body = Vec::new();
        let received = answer(&request, &[(1, 5), (2, 6)], &mut body);
        pages.answer(&origin(), &received).unwrap();
        let request = pages.request(&origin()).unwrap();
        let mut body = Vec::new();
        let received = answer(&request, &[(3, 7)], &mut body);
        pages.answer(&origin(), &received).unwrap();
        assert_eq!(
            pages
                .into_events()
                .iter()
                .map(|event| (event.id.get(), event.nvr_time.get()))
                .collect::<Vec<_>>(),
            [(1, 5), (2, 6), (3, 7)]
        );
    }
}
