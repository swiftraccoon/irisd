//! When a live feed connects again, as Swift asks it: the policy of
//! `iris-client` behind an object. The feed of the viewer keeps one for its
//! life, tells it how each session ended, and does what it answers.

use std::sync::{Arc, Mutex};
use std::time::Duration;

use iris_client::live::{self, SessionEnd};
use iris_core::id::StreamKind;
use uniffi::{Enum, Object};

/// How a live session ended: [`SessionEnd`] of `iris-client`, declared here
/// so that UniFFI exports it. A variant that `iris-client` adds fails this
/// declaration at compile time. The example on [`Reconnect`] hands over three.
#[uniffi::remote(Enum)]
pub enum SessionEnd {
    /// The daemon closed the socket, or the connection ended.
    Closed,
    /// A message exceeded the limit of a message: the daemon closed the
    /// socket with code 1009, or the transport refused the message.
    Oversized,
    /// The session failed: the connection or its handshake failed, a message
    /// broke the protocol, or the view refused one.
    Failed,
    /// The daemon answered the handshake with `status` in place of an
    /// upgrade.
    Refused {
        /// The HTTP status of the answer.
        status: u16,
    },
}

/// What a feed does once a session has ended: [`Next`](live::Next) of
/// `iris-client`, with a name for the pause. The example on [`Reconnect`]
/// compares two.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, Enum)]
pub enum Next {
    /// Connect again after the pause.
    Retry {
        /// How long the feed waits before it connects again.
        pause: Duration,
    },
    /// Connect no more: the stream has no live feed.
    Stop,
}

/// The policy that decides when a live feed connects again: the
/// [`Reconnect`](live::Reconnect) of `iris-client` behind a lock, since an
/// object of UniFFI is shared. A feed connects 2 s after a session ends.
/// While the frames of the stream exceed the limit of a message, the pause
/// starts at 2 s and doubles to 60 s. An audio feed that the daemon answers
/// with 404 connects no more.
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
/// use std::time::Duration;
///
/// use iris_ffi::{Next, Reconnect, SessionEnd, StreamKind};
///
/// let pause = |seconds| Next::Retry {
///     pause: Duration::from_secs(seconds),
/// };
/// let policy = Reconnect::new(StreamKind::Main);
/// assert_eq!(policy.after(SessionEnd::Oversized), pause(2));
/// assert_eq!(policy.after(SessionEnd::Oversized), pause(4));
/// assert!(policy.is_backing_off());
/// // The next session delivers video, and the back-off ends with it.
/// policy.delivered();
/// assert_eq!(policy.after(SessionEnd::Closed), pause(2));
///
/// // The daemon answers 404 for the sound of a camera that records none.
/// let sound = Reconnect::new(StreamKind::Audio);
/// let refused = SessionEnd::Refused { status: 404 };
/// assert_eq!(sound.after(refused), Next::Stop);
/// ```
#[derive(Debug, Object)]
pub struct Reconnect(Mutex<live::Reconnect>);

#[uniffi::export]
impl Reconnect {
    /// The policy of a feed of `kind`, not backing off. The example on
    /// [`Reconnect`] makes two.
    #[must_use]
    #[uniffi::constructor]
    pub fn new(kind: StreamKind) -> Arc<Self> {
        Arc::new(Self(Mutex::new(live::Reconnect::new(kind))))
    }

    /// Ends the back-off from an oversized frame, as
    /// [`delivered`](live::Reconnect::delivered) of `iris-client` does. A
    /// feed calls it when the view took a fragment of the session, before
    /// [`Reconnect::after`] for that session. The example on [`Reconnect`]
    /// calls it.
    ///
    /// # Panics
    ///
    /// When the lock is poisoned (see [`Reconnect`]).
    pub fn delivered(&self) {
        self.0.lock().expect("reconnect policy").delivered();
    }

    /// Whether the feed backs off from an oversized frame, as
    /// [`is_backing_off`](live::Reconnect::is_backing_off) of `iris-client`
    /// says. The example on [`Reconnect`] reads it.
    ///
    /// # Panics
    ///
    /// When the lock is poisoned (see [`Reconnect`]).
    #[must_use]
    pub fn is_backing_off(&self) -> bool {
        self.0.lock().expect("reconnect policy").is_backing_off()
    }

    /// What the feed does after a session that ended as `end`, as
    /// [`after`](live::Reconnect::after) of `iris-client` decides. The
    /// example on [`Reconnect`] hands it three endings.
    ///
    /// # Panics
    ///
    /// When the lock is poisoned (see [`Reconnect`]).
    #[must_use]
    pub fn after(&self, end: SessionEnd) -> Next {
        let next = self.0.lock().expect("reconnect policy").after(end);
        match next {
            live::Next::Retry(pause) => Next::Retry { pause },
            live::Next::Stop => Next::Stop,
        }
    }
}

#[cfg(test)]
mod tests {
    use std::thread;

    use super::*;

    /// A retry after `seconds`.
    fn retry(seconds: u64) -> Next {
        Next::Retry {
            pause: Duration::from_secs(seconds),
        }
    }

    #[test]
    fn a_closed_session_connects_again_after_two_seconds() {
        let policy = Reconnect::new(StreamKind::Main);
        assert_eq!(policy.after(SessionEnd::Closed), retry(2));
    }

    #[test]
    fn a_failed_session_connects_again_after_two_seconds() {
        let policy = Reconnect::new(StreamKind::Sub);
        assert_eq!(policy.after(SessionEnd::Failed), retry(2));
    }

    #[test]
    fn the_pause_after_an_oversized_frame_doubles() {
        let policy = Reconnect::new(StreamKind::Main);
        let pauses = [(); 3].map(|()| policy.after(SessionEnd::Oversized));
        assert_eq!(pauses, [retry(2), retry(4), retry(8)]);
    }

    #[test]
    fn the_pause_after_an_oversized_frame_stops_at_a_minute() {
        let policy = Reconnect::new(StreamKind::Main);
        let pauses = [(); 7].map(|()| policy.after(SessionEnd::Oversized));
        assert_eq!(pauses[5..], [retry(60), retry(60)]);
    }

    #[test]
    fn a_feed_backs_off_after_an_oversized_frame() {
        let policy = Reconnect::new(StreamKind::Main);
        let _ = policy.after(SessionEnd::Oversized);
        assert!(policy.is_backing_off());
    }

    #[test]
    fn a_feed_that_has_ended_no_session_does_not_back_off() {
        assert!(!Reconnect::new(StreamKind::Main).is_backing_off());
    }

    #[test]
    fn a_delivered_fragment_ends_the_back_off() {
        let policy = Reconnect::new(StreamKind::Main);
        let _ = policy.after(SessionEnd::Oversized);
        policy.delivered();
        assert!(!policy.is_backing_off());
    }

    #[test]
    fn the_pause_starts_afresh_once_a_fragment_was_delivered() {
        let policy = Reconnect::new(StreamKind::Main);
        let _ = policy.after(SessionEnd::Oversized);
        let _ = policy.after(SessionEnd::Oversized);
        policy.delivered();
        assert_eq!(policy.after(SessionEnd::Oversized), retry(2));
    }

    /// A policy whose lock is poisoned: a thread panicked while it held the
    /// lock.
    fn poisoned() -> Arc<Reconnect> {
        let policy = Reconnect::new(StreamKind::Main);
        let held = Arc::clone(&policy);
        let holder = thread::spawn(move || {
            let _guard = held.0.lock().expect("reconnect policy");
            panic!("a panic that holds the lock");
        });
        assert!(holder.join().is_err());
        policy
    }

    /// Whether `call` panics.
    fn panics(call: impl FnOnce() + Send + 'static) -> bool {
        thread::spawn(call).join().is_err()
    }

    #[test]
    fn a_policy_whose_lock_is_poisoned_notes_no_delivery() {
        let policy = poisoned();
        assert!(panics(move || policy.delivered()));
    }

    #[test]
    fn a_policy_whose_lock_is_poisoned_does_not_say_whether_it_backs_off() {
        let policy = poisoned();
        assert!(panics(move || {
            let _ = policy.is_backing_off();
        }));
    }

    #[test]
    fn a_policy_whose_lock_is_poisoned_decides_nothing() {
        let policy = poisoned();
        assert!(panics(move || {
            let _ = policy.after(SessionEnd::Closed);
        }));
    }

    #[test]
    fn an_audio_feed_answered_404_connects_no_more() {
        let policy = Reconnect::new(StreamKind::Audio);
        let refused = SessionEnd::Refused { status: 404 };
        assert_eq!(policy.after(refused), Next::Stop);
    }

    #[test]
    fn a_video_feed_answered_404_keeps_trying() {
        let policy = Reconnect::new(StreamKind::Sub);
        let refused = SessionEnd::Refused { status: 404 };
        assert_eq!(policy.after(refused), retry(2));
    }

    #[test]
    fn an_audio_feed_answered_401_keeps_trying() {
        let policy = Reconnect::new(StreamKind::Audio);
        let refused = SessionEnd::Refused { status: 401 };
        assert_eq!(policy.after(refused), retry(2));
    }
}
