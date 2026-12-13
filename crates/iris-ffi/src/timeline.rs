//! The timeline of a recorded window, as Swift draws it and seeks through
//! it: the model of `iris_client::timeline_model` behind an object.

use std::sync::Arc;
use std::time::Duration;

use iris_client::api::{EventRecord, Segment};
use iris_client::timeline_model::{PlaylistOffset, SpanExtent, TimelineModel};
use iris_core::time::WallUs;
use uniffi::Object;

use crate::error::ClientError;
use crate::playback::PlaybackSelection;
use crate::window::TimeWindow;

/// Where a span of time lies on a bar: [`SpanExtent`] of `iris-client`,
/// declared here so that UniFFI exports it as a record. The example on
/// [`Timeline`] reads one.
#[uniffi::remote(Record)]
pub struct SpanExtent {
    /// The x coordinate of the start of the span, or of the start of the
    /// window for a span that starts before it.
    pub start_x: f64,
    /// The x coordinate of the end of the span, or of the end of the window
    /// for a span that ends after it.
    pub end_x: f64,
}

/// What a timeline draws and maps through: the
/// [`TimelineModel`] of `iris-client` behind an object, for one recorded
/// window. It maps a wall-clock time to a position of the playlist of the
/// window and back, finds the event nearest a time, and places times, spans,
/// and ticks on a bar of a given width. A wall-clock time is a count of
/// microseconds since the Unix epoch. A position is a count of microseconds
/// from the start of the playlist, which plays the recorded fragments back
/// to back and no gap.
///
/// The object holds no playhead: a viewer places the time its player shows
/// with [`Timeline::time_to_x`].
///
/// # Example
///
/// ```
/// use iris_core::time::WallUs;
/// use iris_ffi::{
///     AnswerHead, ApiOrigin, ClientError, EventId, EventKind, EventRecord,
///     PlaybackSelection, Segment, StreamKind, TimeWindow, Timeline,
/// };
///
/// // A minute in which a stream recorded one span, from 10 s to 12 s. The
/// // playlist of the window plays that span and nothing else.
/// let window = TimeWindow::new(0, 60_000_000)?;
/// let span = Segment {
///     start: WallUs::new(10_000_000),
///     end: WallUs::new(12_000_000),
///     sealed: true,
/// };
/// let origin = ApiOrigin::parse("https://nvr.example:8443")?;
/// let head = AnswerHead {
///     status: 200,
///     content_type: Some("application/vnd.apple.mpegurl".to_owned()),
///     final_url: origin.vod_playlist("cam1", StreamKind::Sub, &window)?.url(),
/// };
/// let body = "#EXTM3U\n\
///             #IRIS-FRAGMENT:WALL-US=10000000,DURATION-TICKS=180000\n\
///             #EXTINF:2.00000,\n/api/segments/1/file.mp4\n#EXT-X-ENDLIST\n";
/// let video = origin.check_vod_playlist(&head, Some(body.into()), &window)?;
/// let selection = PlaybackSelection::new(&video, None);
/// // The one event of the window, a motion at 5 s.
/// let motion = EventRecord {
///     id: EventId::try_new(7).map_err(ClientError::from)?,
///     kind: EventKind::Named("motion".to_owned()),
///     nvr_time: WallUs::new(5_000_000),
///     retain_until: None,
/// };
/// let (played, events) = (Some(selection), vec![motion.clone()]);
/// let timeline = Timeline::new(&window, vec![span], played, events)?;
///
/// // The time 10.5 s lies half a second into the playlist, and half a second
/// // into the playlist is 10.5 s.
/// let time = WallUs::new(10_500_000);
/// assert_eq!(timeline.playlist_offset_us(time), 500_000);
/// assert_eq!(timeline.wall_time(500_000), time);
///
/// // On a bar 600 wide the span lies from 100 to 120, and the motion at 50.
/// let extents = timeline.span_extents(600.0);
/// assert_eq!((extents[0].start_x, extents[0].end_x), (100.0, 120.0));
/// assert_eq!(timeline.event_xs(600.0), [50.0]);
/// // A range marked from 15 s to 45 s lies from 150 to 450.
/// let (from, to) = (WallUs::new(15_000_000), WallUs::new(45_000_000));
/// let marked = timeline.extent(from, to, 600.0);
/// assert_eq!((marked.start_x, marked.end_x), (150.0, 450.0));
/// // The middle of the window lies at the middle of the bar, and a touch
/// // there is the middle of the window.
/// let middle = WallUs::new(30_000_000);
/// assert_eq!(timeline.time_to_x(middle, 600.0), 300.0);
/// assert_eq!(timeline.time_at_x(300.0, 600.0), middle);
/// // A minute holds no five-minute mark, so its bar has no tick. A window
/// // of twenty minutes has a tick at each of the three inside it.
/// assert!(timeline.tick_xs(600.0).is_empty());
/// let longer = TimeWindow::new(0, 1_200_000_000)?;
/// let longer = Timeline::new(&longer, Vec::new(), None, Vec::new())?;
/// assert_eq!(longer.tick_xs(1200.0), [300.0, 600.0, 900.0]);
///
/// // The motion is the event nearest 5.4 s within a second, and no event
/// // lies within a second of 7 s.
/// let near = timeline.nearest_event(WallUs::new(5_400_000), 1_000_000);
/// assert_eq!(near, Some(motion.clone()));
/// let far = timeline.nearest_event(WallUs::new(7_000_000), 1_000_000);
/// assert_eq!(far, None);
///
/// // The daemon answers that it keeps the motion until 90 s. The timeline
/// // with that answer holds the event as kept, and this one stays as it was.
/// let kept = EventRecord {
///     retain_until: Some(WallUs::new(90_000_000)),
///     ..motion.clone()
/// };
/// let replaced = timeline.replacing(kept.clone())?;
/// assert_eq!(replaced.events(), [kept]);
/// assert_eq!(timeline.events(), [motion]);
/// # Ok::<(), ClientError>(())
/// ```
#[derive(Debug, Object)]
pub struct Timeline(TimelineModel);

#[uniffi::export]
impl Timeline {
    /// The timeline of `window` with the recorded spans `segments` and the
    /// events `events`, each as the check of its answer gave it:
    /// [`ApiOrigin::check_segments`](crate::ApiOrigin::check_segments) the
    /// spans, and the pages of
    /// [`ApiOrigin::event_pages`](crate::ApiOrigin::event_pages) the events.
    /// It maps through the timing of `selection`, the playlists that a player
    /// is handed for the window. Without a selection nothing plays, as in a
    /// window in which nothing was recorded. The example on [`Timeline`]
    /// makes one that plays a span, and one that plays nothing.
    ///
    /// # Errors
    ///
    /// [`ClientError::Answer`] with "invalid event id" for an event whose id
    /// is not positive, which no check gives.
    #[uniffi::constructor]
    pub fn new(
        window: &TimeWindow,
        segments: Vec<Segment>,
        selection: Option<Arc<PlaybackSelection>>,
        events: Vec<EventRecord>,
    ) -> Result<Arc<Self>, ClientError> {
        let playback = selection.map_or_else(Vec::new, |selection| selection.fragments.clone());
        Ok(Arc::new(Self(TimelineModel {
            from: window.0.from(),
            to: window.0.to(),
            segments,
            playback,
            events,
            ..TimelineModel::new()
        })))
    }

    /// The position in the playlist of the wall-clock time `time`, in
    /// microseconds from the start of the playlist, as
    /// [`playlist_offset`](TimelineModel::playlist_offset) of `iris-client`
    /// maps it. A time in a gap maps to the start of the next fragment, and a
    /// time after the last fragment to the end of the playlist. The example
    /// on [`Timeline`] maps a time inside a fragment.
    #[must_use]
    pub fn playlist_offset_us(&self, time: WallUs) -> u64 {
        let offset = self.0.playlist_offset(time).get().as_micros();
        u64::try_from(offset).unwrap_or(u64::MAX)
    }

    /// The wall-clock time at the position `offset_us` of the playlist, in
    /// microseconds from its start, as
    /// [`wall_time`](TimelineModel::wall_time) of `iris-client` maps it. A
    /// position past the playlist gives the end of the last fragment, and a
    /// timeline that plays nothing the end of the window. The example on
    /// [`Timeline`] maps a position back to its time.
    #[must_use]
    pub fn wall_time(&self, offset_us: u64) -> WallUs {
        let position = PlaylistOffset::new(Duration::from_micros(offset_us));
        self.0.wall_time(position)
    }

    /// The event nearest to `time`, when it lies at most `within_us`
    /// microseconds away, as
    /// [`nearest_event`](TimelineModel::nearest_event) of `iris-client`
    /// finds it. Of events equally near, it is the first listed. The example
    /// on [`Timeline`] finds an event from one time, and none from another.
    #[must_use]
    pub fn nearest_event(&self, time: WallUs, within_us: u64) -> Option<EventRecord> {
        let within = Duration::from_micros(within_us);
        self.0.nearest_event(time, within).cloned()
    }

    /// The x coordinate of `time` on a bar `width` wide, as
    /// [`time_to_x`](TimelineModel::time_to_x) of `iris-client` places it:
    /// the start of the window at 0 and its end at `width`. The example on
    /// [`Timeline`] places the middle of a window.
    #[must_use]
    pub fn time_to_x(&self, time: WallUs, width: f64) -> f64 {
        self.0.time_to_x(time, width)
    }

    /// The time at the x coordinate `x` on a bar `width` wide, as
    /// [`time_at_x`](TimelineModel::time_at_x) of `iris-client` reads it,
    /// with `x` clamped to the bar. The example on [`Timeline`] turns a touch
    /// into a time.
    #[must_use]
    pub fn time_at_x(&self, x: f64, width: f64) -> WallUs {
        self.0.time_at_x(x, width)
    }

    /// The extent on a bar `width` wide of the range from `from` to `to`, as
    /// [`span_extent`](TimelineModel::span_extent) of `iris-client` places
    /// it: the part of the range that lies inside the window. A viewer draws
    /// the range between two export marks with it. The example on
    /// [`Timeline`] places one.
    #[must_use]
    pub fn extent(&self, from: WallUs, to: WallUs, width: f64) -> SpanExtent {
        self.0.span_extent(from, to, width)
    }

    /// The extent of each recorded span on a bar `width` wide, in the order
    /// of the spans the timeline was made with, as
    /// [`span_extent`](TimelineModel::span_extent) of `iris-client` places
    /// each. The example on [`Timeline`] reads one.
    #[must_use]
    pub fn span_extents(&self, width: f64) -> Vec<SpanExtent> {
        let extent = |span: &Segment| self.0.span_extent(span.start, span.end, width);
        self.0.segments.iter().map(extent).collect()
    }

    /// The x coordinate of each event on a bar `width` wide, in the order of
    /// the events the timeline was made with, each where
    /// [`Timeline::time_to_x`] places its time. The example on [`Timeline`]
    /// places one.
    #[must_use]
    pub fn event_xs(&self, width: f64) -> Vec<f64> {
        let place = |event: &EventRecord| self.0.time_to_x(event.nvr_time, width);
        self.0.events.iter().map(place).collect()
    }

    /// The events of the timeline, in the order it was made with. The example
    /// on [`Timeline`] reads them.
    #[must_use]
    pub fn events(&self) -> Vec<EventRecord> {
        self.0.events.clone()
    }

    /// The timeline with `event` in place of the event with its id, as
    /// [`replace_event`](TimelineModel::replace_event) of `iris-client` puts
    /// it: what the API answers when an event is kept or released. A timeline
    /// without that event is given back as it is. The example on [`Timeline`]
    /// replaces one.
    ///
    /// # Errors
    ///
    /// The function refuses nothing. An event whose id is none fails its
    /// lift, which UniFFI returns as the error of this call.
    pub fn replacing(&self, event: EventRecord) -> Result<Arc<Self>, ClientError> {
        let mut model = self.0.clone();
        model.replace_event(event);
        Ok(Arc::new(Self(model)))
    }

    /// The x coordinates of the ticks on a bar `width` wide, in order, as
    /// [`tick_xs`](TimelineModel::tick_xs) of `iris-client` gives them: one
    /// every five minutes up to a window of two hours, and every hour beyond.
    /// The example on [`Timeline`] reads the ticks of two windows.
    #[must_use]
    pub fn tick_xs(&self, width: f64) -> Vec<f64> {
        self.0.tick_xs(width).collect()
    }
}

#[cfg(test)]
mod tests {
    use iris_client::api::{EventId, EventKind};
    use iris_core::id::StreamKind;

    use super::*;
    use crate::origin::ApiOrigin;
    use crate::request::AnswerHead;

    /// The first minute of time.
    fn minute() -> Arc<TimeWindow> {
        TimeWindow::new(0, 60_000_000).expect("a window")
    }

    /// The selection of a window that recorded two seconds from 10 s and one
    /// second from 30 s.
    fn selection() -> Arc<PlaybackSelection> {
        let origin = ApiOrigin::parse("https://nvr.example:8443").expect("an origin");
        let request = origin.vod_playlist("cam1", StreamKind::Main, &minute());
        let head = AnswerHead {
            status: 200,
            content_type: Some("application/vnd.apple.mpegurl".to_owned()),
            final_url: request.expect("a request").url(),
        };
        let body = "#EXTM3U\n\
                    #IRIS-FRAGMENT:WALL-US=10000000,DURATION-TICKS=180000\n\
                    #EXTINF:2.00000,\n/api/segments/1/file.mp4\n\
                    #IRIS-FRAGMENT:WALL-US=30000000,DURATION-TICKS=90000\n\
                    #EXTINF:1.00000,\n/api/segments/2/file.mp4\n#EXT-X-ENDLIST\n";
        let video = origin
            .check_vod_playlist(&head, Some(body.into()), &minute())
            .expect("a playlist");
        PlaybackSelection::new(&video, None)
    }

    /// A span from `start` to `end`, in seconds.
    fn span(start: i64, end: i64) -> Segment {
        Segment {
            start: WallUs::new(start * 1_000_000),
            end: WallUs::new(end * 1_000_000),
            sealed: true,
        }
    }

    /// The event `id`, a motion at `seconds`.
    fn motion(id: i64, seconds: i64) -> EventRecord {
        EventRecord {
            id: EventId::try_new(id).expect("an id"),
            kind: EventKind::Named("motion".to_owned()),
            nvr_time: WallUs::new(seconds * 1_000_000),
            retain_until: None,
        }
    }

    /// The timeline of the first minute with the recording of [`selection`],
    /// its two spans, and a motion at 5 s and at 31 s.
    fn timeline() -> Arc<Timeline> {
        Timeline::new(
            &minute(),
            vec![span(10, 12), span(30, 31)],
            Some(selection()),
            vec![motion(7, 5), motion(8, 31)],
        )
        .expect("a timeline")
    }

    /// The timeline of the first minute with nothing recorded.
    fn empty() -> Arc<Timeline> {
        Timeline::new(&minute(), Vec::new(), None, Vec::new()).expect("a timeline")
    }

    #[test]
    fn a_time_inside_a_fragment_maps_to_its_place_in_the_playlist() {
        let offset = timeline().playlist_offset_us(WallUs::new(30_500_000));
        assert_eq!(offset, 2_500_000);
    }

    #[test]
    fn a_time_in_a_gap_maps_to_the_start_of_the_next_fragment() {
        let offset = timeline().playlist_offset_us(WallUs::new(20_000_000));
        assert_eq!(offset, 2_000_000);
    }

    #[test]
    fn a_time_after_the_last_fragment_maps_to_the_end_of_the_playlist() {
        let offset = timeline().playlist_offset_us(WallUs::new(50_000_000));
        assert_eq!(offset, 3_000_000);
    }

    #[test]
    fn a_position_of_the_playlist_maps_back_to_its_time() {
        assert_eq!(timeline().wall_time(2_500_000), WallUs::new(30_500_000));
    }

    #[test]
    fn a_position_past_the_playlist_is_the_end_of_the_last_fragment() {
        assert_eq!(timeline().wall_time(9_000_000), WallUs::new(31_000_000));
    }

    #[test]
    fn a_position_past_what_microseconds_count_is_past_the_playlist() {
        assert_eq!(timeline().wall_time(u64::MAX), WallUs::new(31_000_000));
    }

    #[test]
    fn a_timeline_with_nothing_recorded_maps_every_time_to_the_start() {
        assert_eq!(empty().playlist_offset_us(WallUs::new(30_000_000)), 0);
    }

    #[test]
    fn a_timeline_with_nothing_recorded_maps_a_position_to_the_end_of_the_window() {
        assert_eq!(empty().wall_time(0), WallUs::new(60_000_000));
    }

    #[test]
    fn the_middle_of_the_window_lies_at_the_middle_of_the_bar() {
        let x = timeline().time_to_x(WallUs::new(30_000_000), 600.0);
        assert!((x - 300.0).abs() < 1e-9);
    }

    #[test]
    fn the_middle_of_the_bar_is_the_middle_of_the_window() {
        assert_eq!(timeline().time_at_x(300.0, 600.0), WallUs::new(30_000_000));
    }

    #[test]
    fn each_span_has_its_extent_on_the_bar() {
        let extents = timeline().span_extents(600.0);
        let ends: Vec<(i64, i64)> = extents
            .iter()
            .map(|extent| (extent.start_x.round() as i64, extent.end_x.round() as i64))
            .collect();
        assert_eq!(ends, [(100, 120), (300, 310)]);
    }

    /// The motion `id` at `seconds`, kept until two minutes.
    fn kept(id: i64, seconds: i64) -> EventRecord {
        EventRecord {
            retain_until: Some(WallUs::new(120_000_000)),
            ..motion(id, seconds)
        }
    }

    #[test]
    fn a_timeline_gives_its_events_in_their_order() {
        assert_eq!(timeline().events(), [motion(7, 5), motion(8, 31)]);
    }

    #[test]
    fn an_event_takes_the_place_of_the_one_with_its_id() {
        let replaced = timeline().replacing(kept(8, 31)).expect("a timeline");
        assert_eq!(replaced.events(), [motion(7, 5), kept(8, 31)]);
    }

    #[test]
    fn replacing_an_event_leaves_the_timeline_it_was_asked_of() {
        let before = timeline();
        let _ = before.replacing(kept(8, 31)).expect("a timeline");
        assert_eq!(before.events(), [motion(7, 5), motion(8, 31)]);
    }

    #[test]
    fn an_event_that_the_timeline_does_not_hold_changes_nothing() {
        let same = timeline().replacing(kept(9, 31)).expect("a timeline");
        assert_eq!(same.events(), [motion(7, 5), motion(8, 31)]);
    }

    #[test]
    fn a_timeline_with_an_event_replaced_maps_as_before() {
        let replaced = timeline().replacing(kept(8, 31)).expect("a timeline");
        assert_eq!(
            replaced.playlist_offset_us(WallUs::new(11_000_000)),
            timeline().playlist_offset_us(WallUs::new(11_000_000))
        );
        assert_eq!(replaced.event_xs(600.0).len(), 2);
    }

    #[test]
    fn a_range_inside_the_window_has_its_extent_on_the_bar() {
        let (from, to) = (WallUs::new(15_000_000), WallUs::new(45_000_000));
        let extent = timeline().extent(from, to, 600.0);
        assert!(
            (extent.start_x - 150.0).abs() < 1e-9 && (extent.end_x - 450.0).abs() < 1e-9,
            "{extent:?}"
        );
    }

    #[test]
    fn a_range_that_passes_the_window_ends_at_its_edges() {
        let (from, to) = (WallUs::new(-5_000_000), WallUs::new(90_000_000));
        let extent = timeline().extent(from, to, 600.0);
        assert!(
            extent.start_x.abs() < 1e-9 && (extent.end_x - 600.0).abs() < 1e-9,
            "{extent:?}"
        );
    }

    #[test]
    fn a_span_that_starts_before_the_window_starts_at_its_edge() {
        let window = TimeWindow::new(11_000_000, 71_000_000).expect("a window");
        let timeline =
            Timeline::new(&window, vec![span(10, 12)], None, Vec::new()).expect("a timeline");
        let extents = timeline.span_extents(600.0);
        assert!(extents[0].start_x.abs() < 1e-9 && (extents[0].end_x - 10.0).abs() < 1e-9);
    }

    #[test]
    fn each_event_has_its_place_on_the_bar() {
        let xs: Vec<i64> = timeline()
            .event_xs(600.0)
            .iter()
            .map(|x| x.round() as i64)
            .collect();
        assert_eq!(xs, [50, 310]);
    }

    #[test]
    fn the_event_nearest_a_time_is_found_within_the_reach() {
        let found = timeline().nearest_event(WallUs::new(5_400_000), 1_000_000);
        assert_eq!(found, Some(motion(7, 5)));
    }

    #[test]
    fn an_event_at_the_edge_of_the_reach_is_found() {
        let found = timeline().nearest_event(WallUs::new(6_000_000), 1_000_000);
        assert_eq!(found, Some(motion(7, 5)));
    }

    #[test]
    fn an_event_past_the_reach_is_not_found() {
        let found = timeline().nearest_event(WallUs::new(6_000_001), 1_000_000);
        assert_eq!(found, None);
    }

    #[test]
    fn the_nearer_of_two_events_is_found() {
        let found = timeline().nearest_event(WallUs::new(25_000_000), 30_000_000);
        assert_eq!(found, Some(motion(8, 31)));
    }

    #[test]
    fn a_window_of_twenty_minutes_has_a_tick_every_five() {
        let window = TimeWindow::new(1_000_000, 1_201_000_000).expect("a window");
        let timeline = Timeline::new(&window, Vec::new(), None, Vec::new()).expect("a timeline");
        let xs: Vec<i64> = timeline
            .tick_xs(1200.0)
            .iter()
            .map(|x| x.round() as i64)
            .collect();
        assert_eq!(xs, [299, 599, 899, 1199]);
    }
}
