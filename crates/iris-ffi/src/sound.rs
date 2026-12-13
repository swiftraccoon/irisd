//! The sound of a live view against its picture, as Swift asks it: the rule
//! of `iris_client::sound_clock` behind an object.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use iris_client::sound_clock::{self, Engagement, Medium, Placement};
use iris_core::time::MediaTicks;
use uniffi::Object;

/// One of the two feeds of a camera that play together: [`Medium`] of
/// `iris-client`, declared here so that UniFFI exports it. A variant that
/// `iris-client` adds fails this declaration at compile time. The example on
/// [`SoundClock`] names both.
#[uniffi::remote(Enum)]
pub enum Medium {
    /// The picture of the camera.
    Video,
    /// The sound of the camera, whose first fragment engages a clock that does
    /// not hold the picture.
    Audio,
}

/// Whether a [`Placement`] puts the mapping in force: [`Engagement`] of
/// `iris-client`, declared here so that UniFFI exports it. The example on
/// [`SoundClock`] checks both.
#[uniffi::remote(Enum)]
pub enum Engagement {
    /// The mapping was in force already and stays in force; the placement
    /// moves its offsets.
    Unchanged,
    /// The first fragment of the sound: the mapping comes into force with
    /// this placement, and the picture is held from here on. In a clock
    /// that holds the picture it is the first fragment of either feed.
    Engaged,
}

/// The offsets that a [`SoundClock`] puts in force, in nanoseconds of running
/// time: [`Placement`] of `iris-client`, declared here so that UniFFI exports
/// it as a record. A frame plays at its media time, less the media time of
/// the first fragment of its feed since the feed started, plus the offset of
/// its feed. A viewer sets each offset that is given, and a feed whose offset
/// is nothing keeps the one it has. The example on [`SoundClock`] checks two.
#[uniffi::remote(Record)]
pub struct Placement {
    /// The offset that the frames of the picture play at, or nothing while
    /// no fragment of the picture has placed it since it started.
    pub video_offset_ns: Option<i64>,
    /// The offset that the frames of the sound play at, or nothing while no
    /// fragment of the sound has placed it since it started.
    pub audio_offset_ns: Option<i64>,
    /// Whether the placement puts the mapping in force.
    pub engaged: Engagement,
}

/// The placement of the picture and the sound of one camera on one clock:
/// the [`SoundClock`](sound_clock::SoundClock) of `iris-client` behind a
/// lock, since an object of UniFFI is shared. Both feeds are held half a
/// second after their least-delay arrival, from the first fragment of the
/// sound on, or from the first fragment of either feed in a clock that holds
/// the picture. A viewer hands it each fragment of either feed and puts in
/// force each [`Placement`] it returns.
///
/// # Panics
///
/// A method panics when the lock is poisoned, which takes a panic in another
/// caller that holds it. The release profile aborts at that panic instead
/// (`panic = "abort"`).
///
/// # Example
///
/// ```
/// use iris_ffi::{Engagement, Medium, Placement, SoundClock};
///
/// let clock = SoundClock::new();
/// // The first fragment of the picture, 100 s into its run, arrives at 7 s.
/// let placed = clock.fragment(Medium::Video, 100 * 90_000, 7_000_000_000);
/// assert_eq!(placed, None);
/// // The sound's, on another timeline, arrives 40 ms later and puts both
/// // feeds in force, each half a second after its arrival.
/// assert_eq!(
///     clock.fragment(Medium::Audio, 250 * 90_000, 7_040_000_000),
///     Some(Placement {
///         video_offset_ns: Some(7_500_000_000),
///         audio_offset_ns: Some(7_540_000_000),
///         engaged: Engagement::Engaged,
///     })
/// );
/// // The feed of the sound reconnects. Its next fragment, on the timeline
/// // of another run, places it anew, and the mapping stays in force.
/// clock.restart(Medium::Audio);
/// assert_eq!(
///     clock.fragment(Medium::Audio, 3 * 90_000, 9_000_000_000),
///     Some(Placement {
///         video_offset_ns: Some(7_500_000_000),
///         audio_offset_ns: Some(9_500_000_000),
///         engaged: Engagement::Unchanged,
///     })
/// );
/// ```
#[derive(Debug, Default, Object)]
pub struct SoundClock(Mutex<sound_clock::SoundClock>);

#[uniffi::export]
impl SoundClock {
    /// A clock that has placed nothing. The example on [`SoundClock`] makes
    /// one.
    #[must_use]
    #[uniffi::constructor]
    pub fn new() -> Arc<Self> {
        Arc::new(Self::default())
    }

    /// A clock that has placed nothing and holds the picture from the first
    /// fragment of the picture, with sound or without. It is the clock of a
    /// view that shows one camera alone, as
    /// [`holding_picture`](sound_clock::SoundClock::holding_picture) of
    /// `iris-client` makes one.
    ///
    /// # Example
    ///
    /// ```
    /// use iris_ffi::{Engagement, Medium, Placement, SoundClock};
    ///
    /// let clock = SoundClock::holding_picture();
    /// // The first fragment of the picture arrives at 7 s and is placed
    /// // half a second after its arrival.
    /// assert_eq!(
    ///     clock.fragment(Medium::Video, 100 * 90_000, 7_000_000_000),
    ///     Some(Placement {
    ///         video_offset_ns: Some(7_500_000_000),
    ///         audio_offset_ns: None,
    ///         engaged: Engagement::Engaged,
    ///     })
    /// );
    /// ```
    #[must_use]
    #[uniffi::constructor]
    pub fn holding_picture() -> Arc<Self> {
        Arc::new(Self(Mutex::new(sound_clock::SoundClock::holding_picture())))
    }

    /// Notes a fragment of `feed` whose media time is `media_ticks`, in ticks
    /// of [`media_timescale`](crate::media_timescale), received
    /// at the running time `running_ns` in nanoseconds, as
    /// [`fragment`](sound_clock::SoundClock::fragment) of `iris-client` does.
    /// It returns the offsets to put in force, or nothing when the mapping
    /// stays as it is, and nothing before the fragment that engages the clock.
    /// That fragment is the sound's first, or the first of either feed in a
    /// clock that holds the picture. A media time below zero, and a time whose
    /// nanoseconds pass `i64::MAX`, give nothing and leave the clock as it was.
    /// The example on [`SoundClock`] notes three fragments.
    ///
    /// # Panics
    ///
    /// When the lock is poisoned (see [`SoundClock`]).
    #[must_use]
    pub fn fragment(&self, feed: Medium, media_ticks: i64, running_ns: u64) -> Option<Placement> {
        self.0.lock().expect("sound clock").fragment(
            feed,
            MediaTicks::new(media_ticks),
            Duration::from_nanos(running_ns),
        )
    }

    /// Starts `feed` over, as after its reconnection: its next fragment
    /// places it anew, as [`restart`](sound_clock::SoundClock::restart) of
    /// `iris-client` says. A viewer calls it before it hands over the first
    /// fragment of the next session of the feed. The example on
    /// [`SoundClock`] restarts the sound.
    ///
    /// # Panics
    ///
    /// When the lock is poisoned (see [`SoundClock`]).
    pub fn restart(&self, feed: Medium) {
        self.0.lock().expect("sound clock").restart(feed);
    }
}

#[cfg(test)]
mod tests {
    use std::thread;

    use super::*;

    /// Nanoseconds in a millisecond.
    const MS: u64 = 1_000_000;

    /// The ticks of `seconds` of media time.
    fn ticks(seconds: i64) -> i64 {
        seconds * 90_000
    }

    /// A clock that the first fragment of the picture, at 7 s, and of the
    /// sound, at 7.04 s, have engaged.
    fn engaged() -> Arc<SoundClock> {
        let clock = SoundClock::new();
        let _ = clock.fragment(Medium::Video, ticks(100), 7_000 * MS);
        let _ = clock.fragment(Medium::Audio, ticks(250), 7_040 * MS);
        clock
    }

    #[test]
    fn a_clock_that_holds_the_picture_places_it_alone() {
        let clock = SoundClock::holding_picture();
        assert_eq!(
            clock.fragment(Medium::Video, ticks(100), 7_000 * MS),
            Some(Placement {
                video_offset_ns: Some(7_500_000_000),
                audio_offset_ns: None,
                engaged: Engagement::Engaged,
            })
        );
    }

    #[test]
    fn the_picture_alone_places_nothing() {
        let clock = SoundClock::new();
        let placed = clock.fragment(Medium::Video, ticks(100), 7_000 * MS);
        assert_eq!(placed, None);
    }

    #[test]
    fn the_first_fragment_of_the_sound_engages_both_feeds() {
        let clock = SoundClock::new();
        let _ = clock.fragment(Medium::Video, ticks(100), 7_000 * MS);
        assert_eq!(
            clock.fragment(Medium::Audio, ticks(250), 7_040 * MS),
            Some(Placement {
                video_offset_ns: Some(7_500_000_000),
                audio_offset_ns: Some(7_540_000_000),
                engaged: Engagement::Engaged,
            })
        );
    }

    #[test]
    fn the_sound_without_a_picture_engages_alone() {
        let clock = SoundClock::new();
        assert_eq!(
            clock.fragment(Medium::Audio, ticks(250), 7_040 * MS),
            Some(Placement {
                video_offset_ns: None,
                audio_offset_ns: Some(7_540_000_000),
                engaged: Engagement::Engaged,
            })
        );
    }

    #[test]
    fn a_fragment_that_keeps_the_estimate_places_nothing() {
        let clock = engaged();
        // One second of media later, one second of running time later.
        let placed = clock.fragment(Medium::Audio, ticks(251), 8_040 * MS);
        assert_eq!(placed, None);
    }

    #[test]
    fn a_restarted_feed_is_placed_anew_while_the_mapping_stays_in_force() {
        let clock = engaged();
        clock.restart(Medium::Audio);
        assert_eq!(
            clock.fragment(Medium::Audio, ticks(3), 9_000 * MS),
            Some(Placement {
                video_offset_ns: Some(7_500_000_000),
                audio_offset_ns: Some(9_500_000_000),
                engaged: Engagement::Unchanged,
            })
        );
    }

    #[test]
    fn a_feed_that_was_not_restarted_is_not_placed_anew() {
        let clock = engaged();
        // The arrival that places a restarted feed anew. Without a restart
        // the least delay of the feed stays that of its first fragment, so
        // the mapping does not move.
        let placed = clock.fragment(Medium::Audio, ticks(3), 9_000 * MS);
        assert_eq!(placed, None);
    }

    #[test]
    fn a_restart_of_the_picture_leaves_the_sound_as_it_was() {
        let clock = engaged();
        clock.restart(Medium::Video);
        let placed = clock.fragment(Medium::Video, ticks(5), 9_000 * MS);
        assert_eq!(
            placed,
            Some(Placement {
                video_offset_ns: Some(9_500_000_000),
                audio_offset_ns: Some(7_540_000_000),
                engaged: Engagement::Unchanged,
            })
        );
    }

    /// A clock whose lock is poisoned: a thread panicked while it held the
    /// lock.
    fn poisoned() -> Arc<SoundClock> {
        let clock = SoundClock::new();
        let held = Arc::clone(&clock);
        let holder = thread::spawn(move || {
            let _guard = held.0.lock().expect("sound clock");
            panic!("a panic that holds the lock");
        });
        assert!(holder.join().is_err());
        clock
    }

    /// Whether `call` panics.
    fn panics(call: impl FnOnce() + Send + 'static) -> bool {
        thread::spawn(call).join().is_err()
    }

    #[test]
    fn a_clock_whose_lock_is_poisoned_notes_no_fragment() {
        let clock = poisoned();
        assert!(panics(move || {
            let _ = clock.fragment(Medium::Audio, ticks(250), 7_040 * MS);
        }));
    }

    #[test]
    fn a_clock_whose_lock_is_poisoned_restarts_no_feed() {
        let clock = poisoned();
        assert!(panics(move || clock.restart(Medium::Audio)));
    }

    #[test]
    fn a_media_time_below_zero_places_nothing() {
        let clock = SoundClock::new();
        assert_eq!(clock.fragment(Medium::Audio, -1, 7_000 * MS), None);
    }

    #[test]
    fn a_media_time_below_zero_leaves_the_clock_as_it_was() {
        let clock = SoundClock::new();
        let _ = clock.fragment(Medium::Audio, -1, 7_000 * MS);
        let placed = clock.fragment(Medium::Audio, ticks(250), 7_040 * MS);
        assert_eq!(
            placed.map(|placement| placement.engaged),
            Some(Engagement::Engaged)
        );
    }

    #[test]
    fn a_running_time_past_the_range_of_the_clock_places_nothing() {
        let clock = SoundClock::new();
        assert_eq!(clock.fragment(Medium::Audio, ticks(250), u64::MAX), None);
    }

    #[test]
    fn the_last_running_time_of_the_range_is_placed() {
        let clock = SoundClock::new();
        let last = i64::MAX.unsigned_abs();
        let placed = clock.fragment(Medium::Audio, 0, last);
        assert_eq!(
            placed.map(|placement| placement.engaged),
            Some(Engagement::Engaged)
        );
    }
}
