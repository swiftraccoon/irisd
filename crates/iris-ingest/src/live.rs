//! The live ring: fan-out of frames to live viewers without copying.
//!
//! Every frame pushed into the assembler is also published here as soon as it
//! arrives, with a provisional duration, so that WebSocket and LL-HLS clients
//! see it without waiting for the fragment to close. Late joiners get the
//! current init segment and the frames since the last sync frame.

use std::collections::VecDeque;
use std::fmt;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use bytes::Bytes;
use iris_core::id::StreamKey;
use iris_core::time::WallUs;
use iris_mp4::init::SampleEntry;
use thiserror::Error;
use tokio::sync::Notify;

/// Longest run of frames kept for fast start; a GOP longer than this is not
/// replayed to late joiners, who then wait for the next sync frame.
const MAX_RECENT_FRAMES: usize = 600;
/// Most payload retained for fast-start replay by one stream.
const MAX_RECENT_PAYLOAD_BYTES: usize = 64 * 1_024 * 1_024;

/// The longest the fast-start cache stays replayable after its last frame.
///
/// A camera that stalls leaves its last frames in the cache, and a session
/// opened during the stall waits for the next frame instead of being sent
/// them as if they were live. A stream that is well publishes a frame many
/// times a second, so the limit withholds nothing from it.
pub const RECENT_AGE: Duration = Duration::from_secs(5);
/// Most payload retained for slow live subscribers by one stream.
const MAX_FANOUT_PAYLOAD_BYTES: usize = 64 * 1_024 * 1_024;

/// One frame as published to live viewers. `Debug` prints the payload's
/// length, not its bytes.
#[derive(Clone)]
pub struct LiveFrame {
    /// The stream it belongs to.
    pub key: StreamKey,
    /// Codec configuration in force for this frame.
    pub sample_entry: Arc<SampleEntry>,
    /// Length-prefixed NAL units without parameter sets.
    pub data: Bytes,
    /// Provisional duration in 90 kHz ticks (the regulariser's nominal).
    pub duration: u32,
    /// Whether the frame is a random access point.
    pub is_sync: bool,
    /// Provisional decode time: the pending fragment's start plus the frame's
    /// index times the nominal duration, and inside a run never at or below
    /// the frame before, which follows by one tick when a shortened fragment
    /// ended before the provisional times of its last frames.
    pub decode_time: u64,
    /// NVR wall time of the frame's first packet.
    pub wall: WallUs,
}

impl fmt::Debug for LiveFrame {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("LiveFrame")
            .field("key", &self.key)
            .field("sample_entry", &self.sample_entry)
            .field("data", &format_args!("<{} bytes>", self.data.len()))
            .field("duration", &self.duration)
            .field("is_sync", &self.is_sync)
            .field("decode_time", &self.decode_time)
            .field("wall", &self.wall)
            .finish()
    }
}

/// Why a subscription produced no frame.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Error)]
pub enum LiveError {
    /// The subscriber fell behind and `0` frames were skipped; resume at the
    /// next sync frame.
    #[error("live subscriber lagged by {0} frames")]
    Lagged(u64),
    /// The ring was dropped; the stream is gone.
    #[error("live ring closed")]
    Closed,
}

struct QueuedFrame {
    sequence: u64,
    frame: Arc<LiveFrame>,
}

struct Shared {
    init: Option<Bytes>,
    recent: Vec<Arc<LiveFrame>>,
    recent_at: Option<Instant>,
    recent_payload_bytes: usize,
    fanout: VecDeque<QueuedFrame>,
    fanout_payload_bytes: usize,
    capacity: usize,
    next_sequence: u64,
    rings: usize,
    subscribers: usize,
    closed: bool,
}

impl Shared {
    fn clear_recent(&mut self) {
        self.recent.clear();
        self.recent_at = None;
        self.recent_payload_bytes = 0;
    }

    fn clear_fanout(&mut self) {
        self.fanout.clear();
        self.fanout_payload_bytes = 0;
    }
}

struct Inner {
    shared: Mutex<Shared>,
    notify: Notify,
}

/// Fan-out point for one stream's frames. Cloning shares the ring. `Debug`
/// summarises the windows (frame and byte counts) without their payload and
/// without waiting for the lock.
pub struct LiveRing {
    inner: Arc<Inner>,
}

impl fmt::Debug for LiveRing {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let mut ring = f.debug_struct("LiveRing");
        match self.inner.shared.try_lock() {
            Ok(shared) => ring
                .field("rings", &shared.rings)
                .field("subscribers", &shared.subscribers)
                .field("recent_frames", &shared.recent.len())
                .field("recent_payload_bytes", &shared.recent_payload_bytes)
                .field("fanout_frames", &shared.fanout.len())
                .field("fanout_payload_bytes", &shared.fanout_payload_bytes)
                .field("closed", &shared.closed)
                .finish_non_exhaustive(),
            Err(_) => ring.finish_non_exhaustive(),
        }
    }
}

impl Clone for LiveRing {
    fn clone(&self) -> Self {
        if let Ok(mut shared) = self.inner.shared.lock() {
            shared.rings += 1;
        }
        Self {
            inner: Arc::clone(&self.inner),
        }
    }
}

impl Drop for LiveRing {
    fn drop(&mut self) {
        if let Ok(mut shared) = self.inner.shared.lock() {
            shared.rings -= 1;
            if shared.rings == 0 {
                shared.closed = true;
            }
        }
        self.inner.notify.notify_waiters();
    }
}

impl LiveRing {
    /// Creates a ring whose subscribers may lag by up to `capacity` frames.
    #[must_use]
    pub fn new(capacity: usize) -> Self {
        Self {
            inner: Arc::new(Inner {
                shared: Mutex::new(Shared {
                    init: None,
                    recent: Vec::new(),
                    recent_at: None,
                    recent_payload_bytes: 0,
                    fanout: VecDeque::new(),
                    fanout_payload_bytes: 0,
                    capacity: capacity.max(1),
                    next_sequence: 0,
                    rings: 1,
                    subscribers: 0,
                    closed: false,
                }),
                notify: Notify::new(),
            }),
        }
    }

    /// Subscribes to frames published from now on.
    #[must_use]
    pub fn subscribe(&self) -> LiveSubscription {
        let cursor = self.inner.shared.lock().map_or(0, |mut shared| {
            shared.subscribers += 1;
            shared.next_sequence
        });
        LiveSubscription {
            inner: Arc::clone(&self.inner),
            cursor,
            needs_sync: false,
        }
    }

    /// The current initialization segment (`ftyp` + `moov`), once known.
    #[must_use]
    pub fn init_segment(&self) -> Option<Bytes> {
        self.inner
            .shared
            .lock()
            .ok()
            .and_then(|shared| shared.init.clone())
    }

    /// Frames since the last sync frame, oldest first; empty before the first
    /// sync frame, when the run since it exceeded the replay limit, or when its
    /// newest frame is older than [`RECENT_AGE`].
    #[must_use]
    pub fn recent_from_sync(&self) -> Vec<Arc<LiveFrame>> {
        self.recent_from_sync_at(Instant::now())
    }

    fn recent_from_sync_at(&self, now: Instant) -> Vec<Arc<LiveFrame>> {
        self.inner
            .shared
            .lock()
            .ok()
            .map(|shared| {
                let replayable = shared
                    .recent_at
                    .is_none_or(|at| now.saturating_duration_since(at) <= RECENT_AGE);
                if replayable {
                    shared.recent.clone()
                } else {
                    Vec::new()
                }
            })
            .unwrap_or_default()
    }

    /// Number of live subscribers.
    #[must_use]
    pub fn subscriber_count(&self) -> usize {
        self.inner
            .shared
            .lock()
            .map_or(0, |shared| shared.subscribers)
    }

    /// Replaces the initialization segment; later subscribers see it.
    pub fn set_init_segment(&self, bytes: Bytes) {
        if let Ok(mut shared) = self.inner.shared.lock() {
            shared.init = Some(bytes);
        }
    }

    /// Publishes a frame to every subscriber and to the fast-start buffer.
    pub fn publish(&self, frame: Arc<LiveFrame>) {
        self.publish_at(frame, Instant::now());
    }

    fn publish_at(&self, frame: Arc<LiveFrame>, at: Instant) {
        if let Ok(mut shared) = self.inner.shared.lock() {
            if frame.is_sync {
                shared.clear_recent();
            }
            if frame.is_sync || !shared.recent.is_empty() {
                match shared.recent_payload_bytes.checked_add(frame.data.len()) {
                    Some(bytes)
                        if shared.recent.len() < MAX_RECENT_FRAMES
                            && bytes <= MAX_RECENT_PAYLOAD_BYTES =>
                    {
                        shared.recent_payload_bytes = bytes;
                        shared.recent.push(Arc::clone(&frame));
                        shared.recent_at = Some(at);
                    }
                    _ => shared.clear_recent(),
                }
            }

            let sequence = shared.next_sequence;
            shared.next_sequence += 1;
            if shared.subscribers == 0 || frame.data.len() > MAX_FANOUT_PAYLOAD_BYTES {
                shared.clear_fanout();
            } else {
                while shared.fanout.len() >= shared.capacity
                    || shared
                        .fanout_payload_bytes
                        .checked_add(frame.data.len())
                        .is_none_or(|bytes| bytes > MAX_FANOUT_PAYLOAD_BYTES)
                {
                    let removed = shared
                        .fanout
                        .pop_front()
                        .expect("a fitting frame only overflows a non-empty queue");
                    shared.fanout_payload_bytes -= removed.frame.data.len();
                }
                shared.fanout_payload_bytes += frame.data.len();
                shared.fanout.push_back(QueuedFrame { sequence, frame });
            }
        }
        self.inner.notify.notify_waiters();
    }
}

/// One subscriber's view of a [`LiveRing`].
pub struct LiveSubscription {
    inner: Arc<Inner>,
    cursor: u64,
    needs_sync: bool,
}

impl fmt::Debug for LiveSubscription {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("LiveSubscription").finish_non_exhaustive()
    }
}

impl LiveSubscription {
    /// Waits for the next frame.
    ///
    /// # Errors
    ///
    /// [`LiveError::Lagged`] when frames were skipped (the next call resumes
    /// with the oldest retained frame; wait for a sync frame before decoding)
    /// and [`LiveError::Closed`] when the ring is gone.
    pub async fn next(&mut self) -> Result<Arc<LiveFrame>, LiveError> {
        loop {
            let inner = Arc::clone(&self.inner);
            let notified = inner.notify.notified();
            tokio::pin!(notified);
            notified.as_mut().enable();
            let action = match inner.shared.lock() {
                Ok(shared) => self.next_action(&shared),
                Err(_) => NextAction::Closed,
            };
            match action {
                NextAction::Frame(frame) => return Ok(frame),
                NextAction::Lagged(skipped) => return Err(LiveError::Lagged(skipped)),
                NextAction::Closed => return Err(LiveError::Closed),
                NextAction::Continue => {}
                NextAction::Wait => notified.as_mut().await,
            }
        }
    }

    fn next_action(&mut self, shared: &Shared) -> NextAction {
        let next = shared
            .fanout
            .iter()
            .find(|queued| queued.sequence >= self.cursor);
        let available = next.map_or(shared.next_sequence, |queued| queued.sequence);
        if available > self.cursor {
            let skipped = available - self.cursor;
            self.cursor = available;
            self.needs_sync = true;
            return NextAction::Lagged(skipped);
        }
        if let Some(queued) = next {
            self.cursor += 1;
            if self.needs_sync && !queued.frame.is_sync {
                return NextAction::Continue;
            }
            self.needs_sync = false;
            return NextAction::Frame(Arc::clone(&queued.frame));
        }
        if shared.closed {
            NextAction::Closed
        } else {
            NextAction::Wait
        }
    }
}

impl Drop for LiveSubscription {
    fn drop(&mut self) {
        if let Ok(mut shared) = self.inner.shared.lock() {
            shared.subscribers -= 1;
            if shared.subscribers == 0 {
                shared.clear_fanout();
            }
        }
    }
}

enum NextAction {
    Frame(Arc<LiveFrame>),
    Lagged(u64),
    Closed,
    Continue,
    Wait,
}

#[cfg(test)]
mod tests {
    use iris_core::id::{CameraId, StreamKind};

    use super::*;

    fn frame(index: u64, is_sync: bool) -> Arc<LiveFrame> {
        sized_frame(index, is_sync, 6)
    }

    fn frame_from_bytes(index: u64, is_sync: bool, data: Bytes) -> Arc<LiveFrame> {
        Arc::new(LiveFrame {
            key: StreamKey {
                camera: CameraId::try_new("cam1").unwrap(),
                kind: StreamKind::Sub,
            },
            sample_entry: Arc::new(SampleEntry::new(
                Bytes::from_static(b"\0\0\0\x08hvc1"),
                "hvc1.1.6.L150.B0".into(),
                704,
                480,
            )),
            data,
            duration: 3000,
            is_sync,
            decode_time: index * 3000,
            wall: WallUs::new(1_000_000 + index as i64 * 33_333),
        })
    }

    fn sized_frame(index: u64, is_sync: bool, payload_len: usize) -> Arc<LiveFrame> {
        frame_from_bytes(index, is_sync, Bytes::from(vec![index as u8; payload_len]))
    }

    #[tokio::test]
    async fn publishes_to_subscribers_in_order() {
        let ring = LiveRing::new(8);
        let mut sub = ring.subscribe();
        ring.publish(frame(0, true));
        ring.publish(frame(1, false));
        assert_eq!(sub.next().await.unwrap().decode_time, 0);
        assert_eq!(sub.next().await.unwrap().decode_time, 3000);
        assert_eq!(ring.subscriber_count(), 1);
    }

    #[test]
    fn recent_frames_start_at_the_last_sync() {
        let ring = LiveRing::new(8);
        assert!(ring.recent_from_sync().is_empty());
        ring.publish(frame(0, false)); // before any sync frame: not retained
        assert!(ring.recent_from_sync().is_empty());
        ring.publish(frame(1, true));
        ring.publish(frame(2, false));
        ring.publish(frame(3, false));
        ring.publish(frame(4, true));
        ring.publish(frame(5, false));
        let recent = ring.recent_from_sync();
        assert_eq!(recent.len(), 2);
        assert!(recent[0].is_sync);
        assert_eq!(recent[1].decode_time, 5 * 3000);
    }

    #[test]
    fn an_overlong_run_is_not_replayed() {
        let ring = LiveRing::new(8);
        ring.publish(frame(0, true));
        for i in 1..=(MAX_RECENT_FRAMES as u64 + 5) {
            ring.publish(frame(i, false));
        }
        assert!(ring.recent_from_sync().is_empty());
        ring.publish(frame(999, true));
        assert_eq!(ring.recent_from_sync().len(), 1);
    }

    #[test]
    fn fast_start_payload_is_bounded_and_waits_for_a_new_sync() {
        const MIB: usize = 1_024 * 1_024;
        const PAYLOAD_LIMIT: usize = 64 * MIB;
        let ring = LiveRing::new(256);
        let mut weak = Vec::new();
        for index in 0..=64 {
            let frame = sized_frame(index, index == 0, MIB);
            weak.push(Arc::downgrade(&frame));
            ring.publish(frame);
        }
        let retained: usize = ring
            .recent_from_sync()
            .iter()
            .map(|frame| frame.data.len())
            .sum();
        assert!(retained <= PAYLOAD_LIMIT, "retained {retained} bytes");
        assert!(weak.iter().all(|frame| frame.strong_count() == 0));

        let oversized_sync = sized_frame(65, true, PAYLOAD_LIMIT + 1);
        let oversized_sync_weak = Arc::downgrade(&oversized_sync);
        ring.publish(oversized_sync);
        assert!(ring.recent_from_sync().is_empty());
        assert_eq!(oversized_sync_weak.strong_count(), 0);

        ring.publish(sized_frame(66, false, 1));
        assert!(ring.recent_from_sync().is_empty());
        ring.publish(sized_frame(67, true, 1));
        assert_eq!(ring.recent_from_sync().len(), 1);
    }

    #[tokio::test]
    async fn a_slow_subscriber_sees_lag_then_resumes() {
        let ring = LiveRing::new(2);
        let mut sub = ring.subscribe();
        for i in 0..5 {
            ring.publish(frame(i, i == 0));
        }
        match sub.next().await {
            Err(LiveError::Lagged(n)) => assert!(n >= 1),
            other => panic!("expected lag, got {other:?}"),
        }
        ring.publish(frame(5, true));
        let resumed = loop {
            match sub.next().await {
                Ok(frame) => break frame,
                Err(LiveError::Lagged(_)) => {}
                Err(error) => panic!("unexpected live error: {error}"),
            }
        };
        assert!(resumed.is_sync);
    }

    #[tokio::test]
    async fn slow_subscriber_payload_is_bounded_and_resumes_at_sync() {
        const MIB: usize = 1_024 * 1_024;
        const PAYLOAD_LIMIT: usize = 64 * MIB;
        let ring = LiveRing::new(256);
        let mut sub = ring.subscribe();
        let mut weak = Vec::new();
        for index in 0..=64 {
            let frame = sized_frame(index, false, MIB);
            weak.push(Arc::downgrade(&frame));
            ring.publish(frame);
        }
        let retained = weak.iter().filter(|frame| frame.strong_count() > 0).count() * MIB;
        assert!(retained <= PAYLOAD_LIMIT, "retained {retained} bytes");
        assert!(matches!(sub.next().await, Err(LiveError::Lagged(n)) if n >= 1));

        ring.publish(sized_frame(65, false, 1));
        ring.publish(sized_frame(66, true, 1));
        let resumed = loop {
            match sub.next().await {
                Ok(frame) => break frame,
                Err(LiveError::Lagged(_)) => {}
                Err(error) => panic!("unexpected live error: {error}"),
            }
        };
        assert!(resumed.is_sync);
    }

    #[test]
    fn fanout_retains_nothing_without_subscribers() {
        let ring = LiveRing::new(256);
        let frame = sized_frame(0, false, 1_024);
        let weak = Arc::downgrade(&frame);
        ring.publish(frame);
        assert_eq!(weak.strong_count(), 0);
    }

    /// Subscribers are counted while they exist, and the frames kept for
    /// them go when the last one does.
    #[test]
    fn dropping_the_last_subscriber_releases_the_fan_out() {
        let ring = LiveRing::new(8);
        assert_eq!(ring.subscriber_count(), 0);
        let first = ring.subscribe();
        let second = ring.subscribe();
        assert_eq!(ring.subscriber_count(), 2);
        ring.publish(frame(0, true));
        ring.publish(frame(1, false));
        let kept = |ring: &LiveRing| {
            let shared = ring.inner.shared.lock().unwrap();
            (shared.fanout.len(), shared.fanout_payload_bytes)
        };
        assert_eq!(kept(&ring), (2, 12));
        drop(first);
        assert_eq!(ring.subscriber_count(), 1);
        assert_eq!(kept(&ring), (2, 12), "a subscriber is still reading");
        drop(second);
        assert_eq!(ring.subscriber_count(), 0);
        assert_eq!(kept(&ring), (0, 0));
        // The frames for fast start stay.
        assert_eq!(ring.recent_from_sync().len(), 2);
    }

    #[tokio::test]
    async fn dropped_ring_closes_subscriptions() {
        let ring = LiveRing::new(2);
        let mut sub = ring.subscribe();
        drop(ring);
        assert_eq!(sub.next().await.unwrap_err(), LiveError::Closed);
    }

    #[test]
    fn init_segment_updates_are_visible() {
        let ring = LiveRing::new(2);
        assert!(ring.init_segment().is_none());
        ring.set_init_segment(Bytes::from_static(b"one"));
        assert_eq!(ring.init_segment().as_deref(), Some(&b"one"[..]));
        let other = ring.clone();
        other.set_init_segment(Bytes::from_static(b"two"));
        assert_eq!(ring.init_segment().as_deref(), Some(&b"two"[..]));
    }

    #[test]
    fn a_run_older_than_the_limit_is_not_replayed() {
        let ring = LiveRing::new(8);
        let t0 = Instant::now();
        ring.publish_at(frame(0, true), t0);
        ring.publish_at(frame(1, false), t0);
        ring.publish_at(frame(2, false), t0);
        let recent = ring.recent_from_sync_at(t0 + RECENT_AGE + Duration::from_nanos(1));
        assert!(recent.is_empty(), "replayed {} frames", recent.len());
    }

    #[test]
    fn a_run_as_old_as_the_limit_is_replayed() {
        let ring = LiveRing::new(8);
        let t0 = Instant::now();
        ring.publish_at(frame(0, true), t0);
        ring.publish_at(frame(1, false), t0);
        ring.publish_at(frame(2, false), t0);
        let recent = ring.recent_from_sync_at(t0 + RECENT_AGE);
        assert_eq!(recent.len(), 3, "replayed {} frames", recent.len());
    }

    #[test]
    fn a_frame_after_a_pause_makes_its_run_replayable() {
        let ring = LiveRing::new(8);
        let t0 = Instant::now();
        ring.publish_at(frame(0, true), t0);
        ring.publish_at(frame(1, false), t0 + Duration::from_secs(60));
        let recent = ring.recent_from_sync_at(t0 + Duration::from_secs(61));
        assert_eq!(recent.len(), 2, "replayed {} frames", recent.len());
        assert_eq!(recent[0].decode_time, 0);
        assert_eq!(recent[1].decode_time, 3_000);
    }

    #[test]
    fn a_stale_run_is_withheld_from_a_reader_but_kept() {
        let ring = LiveRing::new(8);
        let t0 = Instant::now();
        ring.publish_at(frame(0, true), t0);
        let stale = ring.recent_from_sync_at(t0 + Duration::from_secs(6));
        assert!(stale.is_empty(), "replayed {} frames", stale.len());
        ring.publish_at(frame(1, false), t0 + Duration::from_secs(7));
        let recent = ring.recent_from_sync_at(t0 + Duration::from_secs(7));
        assert_eq!(recent.len(), 2, "replayed {} frames", recent.len());
    }

    #[test]
    fn a_sync_frame_after_a_stale_run_starts_the_replay_afresh() {
        let ring = LiveRing::new(8);
        let t0 = Instant::now();
        ring.publish_at(frame(0, true), t0);
        ring.publish_at(frame(1, false), t0);
        ring.publish_at(frame(2, true), t0 + Duration::from_secs(60));
        let recent = ring.recent_from_sync_at(t0 + Duration::from_secs(60));
        assert_eq!(recent.len(), 1, "replayed {} frames", recent.len());
        assert!(recent[0].is_sync);
    }

    #[test]
    fn the_limit_of_a_replayable_run_is_five_seconds() {
        assert_eq!(RECENT_AGE, Duration::from_secs(5));
    }

    #[test]
    fn a_reader_before_the_clock_of_a_frame_is_given_the_run() {
        let ring = LiveRing::new(8);
        let t0 = Instant::now();
        ring.publish_at(frame(0, true), t0 + Duration::from_secs(1));
        let recent = ring.recent_from_sync_at(t0);
        assert_eq!(recent.len(), 1, "replayed {} frames", recent.len());
    }

    #[test]
    fn a_run_of_six_hundred_frames_is_replayed_whole() {
        let ring = LiveRing::new(8);
        ring.publish(frame(0, true));
        for index in 1..MAX_RECENT_FRAMES as u64 {
            ring.publish(frame(index, false));
        }
        let recent = ring.recent_from_sync();
        assert_eq!(recent.len(), MAX_RECENT_FRAMES);
        assert!(recent[0].is_sync);
        let last = MAX_RECENT_FRAMES as u64 - 1;
        assert_eq!(recent.last().unwrap().decode_time, last * 3000);
    }

    #[test]
    fn a_run_one_frame_past_six_hundred_is_not_replayed() {
        let ring = LiveRing::new(8);
        ring.publish(frame(0, true));
        for index in 1..=MAX_RECENT_FRAMES as u64 {
            ring.publish(frame(index, false));
        }
        assert!(ring.recent_from_sync().is_empty());
    }

    #[test]
    fn a_run_of_sixty_four_mebibytes_is_replayed_whole() {
        const MIB: usize = 1_024 * 1_024;
        let payload = Bytes::from(vec![0; MIB]);
        let ring = LiveRing::new(8);
        // Cloning Bytes shares the one MiB allocation, so 64 frames cost one MiB.
        for index in 0..64 {
            ring.publish(frame_from_bytes(index, index == 0, payload.clone()));
        }
        let recent = ring.recent_from_sync();
        assert_eq!(recent.len(), 64);
        let total: usize = recent.iter().map(|frame| frame.data.len()).sum();
        assert_eq!(total, 64 * MIB);
    }

    #[test]
    fn a_run_one_byte_past_sixty_four_mebibytes_is_not_replayed() {
        const MIB: usize = 1_024 * 1_024;
        let payload = Bytes::from(vec![0; MIB]);
        let ring = LiveRing::new(8);
        for index in 0..64 {
            ring.publish(frame_from_bytes(index, index == 0, payload.clone()));
        }
        ring.publish(frame_from_bytes(64, false, payload.slice(0..1)));
        assert!(ring.recent_from_sync().is_empty());
    }

    #[tokio::test]
    async fn a_frame_of_sixty_four_mebibytes_reaches_a_subscriber() {
        const MIB: usize = 1_024 * 1_024;
        let ring = LiveRing::new(8);
        let mut sub = ring.subscribe();
        let frame = frame_from_bytes(0, true, Bytes::from(vec![0; 64 * MIB]));
        ring.publish(frame);
        match sub.next().await {
            Ok(frame) => assert_eq!(frame.data.len(), 64 * MIB),
            Err(error) => panic!("expected a frame, got {error}"),
        }
    }

    #[tokio::test]
    async fn a_frame_one_byte_past_sixty_four_mebibytes_empties_the_fan_out() {
        const MIB: usize = 1_024 * 1_024;
        let ring = LiveRing::new(8);
        let mut sub = ring.subscribe();
        let frame = frame_from_bytes(0, true, Bytes::from(vec![0; 64 * MIB + 1]));
        ring.publish(frame);
        assert!(matches!(sub.next().await, Err(LiveError::Lagged(1))));
    }

    #[tokio::test]
    async fn the_fan_out_holds_sixty_four_mebibytes_for_a_subscriber_that_waits() {
        const MIB: usize = 1_024 * 1_024;
        let ring = LiveRing::new(256);
        let mut sub = ring.subscribe();
        let payload = Bytes::from(vec![0; MIB]);
        // Cloning Bytes shares the one MiB allocation, so 64 frames cost one MiB.
        for index in 0..64 {
            ring.publish(frame_from_bytes(index, index == 0, payload.clone()));
        }
        for index in 0..64 {
            match sub.next().await {
                Ok(frame) => assert_eq!(frame.decode_time, index * 3000),
                Err(error) => panic!("expected frame {index}, got {error}"),
            }
        }
    }

    #[tokio::test]
    async fn one_byte_past_sixty_four_mebibytes_evicts_the_oldest_frame() {
        const MIB: usize = 1_024 * 1_024;
        let ring = LiveRing::new(256);
        let mut sub = ring.subscribe();
        let payload = Bytes::from(vec![0; 32 * MIB + 1]);
        let oldest = frame_from_bytes(0, true, payload.slice(0..32 * MIB));
        let past = frame_from_bytes(1, true, payload.clone());
        ring.publish(oldest);
        ring.publish(past);
        assert!(matches!(sub.next().await, Err(LiveError::Lagged(1))));
        match sub.next().await {
            Ok(frame) => assert_eq!(frame.decode_time, 3000),
            Err(error) => panic!("expected the past frame, got {error}"),
        }
    }

    #[tokio::test]
    async fn the_fan_out_counts_what_an_eviction_freed() {
        const MIB: usize = 1_024 * 1_024;
        let ring = LiveRing::new(256);
        let mut sub = ring.subscribe();
        let payload = Bytes::from(vec![0; 48 * MIB]);
        // Slices of one buffer share its allocation, so four frames cost 48 MiB.
        let first = frame_from_bytes(0, true, payload.slice(0..48 * MIB));
        let second = frame_from_bytes(1, false, payload.slice(0..16 * MIB));
        let third = frame_from_bytes(2, true, payload.slice(0..16 * MIB));
        let fourth = frame_from_bytes(3, false, payload.slice(0..40 * MIB));
        ring.publish(first);
        ring.publish(second);
        ring.publish(third);
        ring.publish(fourth);
        assert!(matches!(sub.next().await, Err(LiveError::Lagged(2))));
        match sub.next().await {
            Ok(frame) => assert_eq!(frame.decode_time, 6000),
            Err(error) => panic!("expected frame 2, got {error}"),
        }
        match sub.next().await {
            Ok(frame) => assert_eq!(frame.decode_time, 9000),
            Err(error) => panic!("expected frame 3, got {error}"),
        }
    }

    #[tokio::test]
    async fn a_subscriber_that_lags_is_told_how_many_frames_it_missed() {
        let ring = LiveRing::new(2);
        let mut sub = ring.subscribe();
        ring.publish(frame(0, true));
        match sub.next().await {
            Ok(frame) => assert_eq!(frame.decode_time, 0),
            Err(error) => panic!("expected frame 0, got {error}"),
        }
        for index in 1..=4 {
            ring.publish(frame(index, false));
        }
        assert!(matches!(sub.next().await, Err(LiveError::Lagged(2))));
    }

    #[test]
    fn a_frame_prints_its_length_without_its_payload() {
        let frame = frame_from_bytes(7, true, Bytes::from_static(b"marker-payload"));
        let text = format!("{frame:?}");
        assert!(text.contains("LiveFrame"));
        assert!(text.contains("data: <14 bytes>"));
        assert!(text.contains("duration: 3000"));
        assert!(text.contains("decode_time: 21000"));
        assert!(!text.contains("marker-payload"));
    }

    #[test]
    fn a_ring_prints_without_its_payloads() {
        let ring = LiveRing::new(8);
        let _sub = ring.subscribe();
        let frame = frame_from_bytes(0, true, Bytes::from_static(b"marker-payload"));
        ring.publish(frame);
        let text = format!("{ring:?}");
        assert!(text.contains("rings: 1"));
        assert!(text.contains("subscribers: 1"));
        assert!(text.contains("recent_frames: 1"));
        assert!(text.contains("recent_payload_bytes: 14"));
        assert!(text.contains("fanout_frames: 1"));
        assert!(text.contains("fanout_payload_bytes: 14"));
        assert!(text.contains("closed: false"));
        assert!(!text.contains("marker-payload"));
    }

    #[test]
    fn a_subscription_prints_its_name_alone() {
        let ring = LiveRing::new(8);
        let sub = ring.subscribe();
        let text = format!("{sub:?}");
        assert_eq!(text, "LiveSubscription { .. }");
        assert!(!text.contains("cursor"));
    }
}
