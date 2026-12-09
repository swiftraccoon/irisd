//! The binding of the Apple viewer: the part of `iris-client` that its Swift
//! calls, exported through UniFFI in proc-macro mode. Every rule it applies
//! is one of `iris-client`. It gives Swift the origin of the daemon's API
//! under the plain-HTTP policy of the app. It gives the request of the
//! camera list with its rule for what to read of an answer, and the check of
//! that answer. A refusal of a request crosses as a [`ClientError`] with the
//! text a viewer shows.
//!
//! For a live view it gives the URL of a feed ([`ApiOrigin::live_url`]), the
//! limit of a message ([`live_message_bytes`]), and the limit of silence
//! ([`live_silence`]). It gives the live
//! decoder ([`LiveDecoder`]), whose refusals say whether a session ends
//! ([`LiveRefusal`]). It gives the policy that says when a feed connects
//! again ([`Reconnect`]).
//!
//! For the sound of a view it gives the clock that places the picture and
//! the sound of a camera together ([`SoundClock`]). The clock places a feed
//! by the media time of each fragment, which is the decode time of its
//! [`LiveSample`].
//!
//! For a recording it gives a time window ([`TimeWindow`]), and the request
//! and the check of the spans a stream recorded in one
//! ([`ApiOrigin::segments`], [`ApiOrigin::check_segments`]). It gives the
//! pages of the events of a camera in one
//! ([`ApiOrigin::event_pages`], [`EventPages`]). It gives the
//! request and the check of the VOD playlist of a stream
//! ([`ApiOrigin::vod_playlist`], [`ApiOrigin::check_vod_playlist`]), and the
//! bodies a player is handed for a window, each under its name
//! ([`PlaybackSelection`]). It gives the timeline of a window, which maps a
//! time to a position of the playlist and places what was recorded on a bar
//! ([`Timeline`]).
//!
//! To find cameras it gives the request and the check of a discovery probe
//! of the daemon ([`ApiOrigin::discover`], [`ApiOrigin::check_discover`]).
//! To add one it gives the lookup of its stream URLs, from the form as typed
//! ([`ApiOrigin::stream_urls`], [`ApiOrigin::check_stream_urls`]), and the
//! request that adds it ([`ApiOrigin::add_camera`],
//! [`ApiOrigin::check_add_camera`]). A form that breaks a rule of
//! `iris-client` is refused as [`ClientError::Form`]. A password is an
//! argument of these functions and a field of no record. To remove a camera
//! that the API added it gives [`ApiOrigin::remove_camera`] and
//! [`ApiOrigin::check_remove_camera`].
//!
//! To keep an event it gives the request with its body and the check of its
//! answer ([`ApiOrigin::retain_event`], [`ApiOrigin::check_retain_event`]),
//! and the timeline with the event as the daemon answers it
//! ([`Timeline::replacing`]).
//!
//! For the thumbnails of a window it gives the slots of a strip that show a
//! recording ([`thumbnail_times`]), and the request and the check of the
//! keyframe of one ([`ApiOrigin::keyframe`], [`ApiOrigin::check_keyframe`]).
//!
//! For an export it gives the range between the two marks a person sets
//! ([`export_window`]), and where that range lies on the bar
//! ([`Timeline::extent`]). It gives the request and the check of the export
//! of a window ([`ApiOrigin::export`], [`ApiOrigin::check_export`]) and the
//! name of its file ([`export_name`]). It says whether a downloaded file is
//! the whole export ([`check_export_file`]), which is the one place the crate
//! reads a file.
//!
//! `docs/research/15-apple-clients.md` (§3.7 and §4) records what crosses and
//! why. The crate holds no hand-written `unsafe`: the scaffolding that the
//! macros of UniFFI write is the only `unsafe` code in it.
//!
//! # Example
//!
//! ```
//! use std::time::Duration;
//!
//! use iris_ffi::{AnswerHead, ApiOrigin, BodyRead, ClientError};
//!
//! let origin = ApiOrigin::parse("https://nvr.example:8443")?;
//! assert_eq!(origin.url(), "https://nvr.example:8443/");
//! assert!(origin.is_encrypted());
//!
//! // The transport sends the request and waits this long for progress.
//! let cameras = origin.cameras();
//! assert_eq!(cameras.method(), "GET");
//! assert_eq!(cameras.url(), "https://nvr.example:8443/api/cameras");
//! assert_eq!(cameras.read_idle(), Duration::from_secs(30));
//!
//! // The head of an answer decides what the transport reads of its body: up
//! // to a mebibyte of camera list, or up to 16 KiB of a refusal's message.
//! let json = Some("application/json".to_owned());
//! let value = cameras.body_to_read(200, json.clone());
//! assert_eq!(value, BodyRead::Value { max_bytes: 1 << 20 });
//! let message = cameras.body_to_read(401, json.clone());
//! assert_eq!(message, BodyRead::Message { max_bytes: 16 << 10 });
//!
//! // The transport hands back the head it received and the body it holds.
//! let head = AnswerHead {
//!     status: 200,
//!     content_type: json,
//!     final_url: cameras.url(),
//! };
//! let body = br#"[{"id":"cam1","name":"Front","provisioned":false}]"#;
//! let listed = origin.check_cameras(&head, Some(body.to_vec()))?;
//! assert_eq!(listed[0].id.as_str(), "cam1");
//! assert_eq!(listed[0].name, "Front");
//!
//! // A refused status keeps its number, and its text holds the message of
//! // the daemon.
//! let head = AnswerHead {
//!     status: 401,
//!     ..head
//! };
//! let body = br#"{"error":"the bearer is not valid"}"#;
//! let refused = origin.check_cameras(&head, Some(body.to_vec()));
//! let expected = ClientError::Refused {
//!     status: 401,
//!     message: "listing the cameras failed with 401 Unauthorized: \
//!               the bearer is not valid"
//!         .to_owned(),
//! };
//! assert_eq!(refused, Err(expected));
//!
//! // A text that is no origin is refused with the text to show.
//! let refused = ApiOrigin::parse("ftp://nvr.example").err();
//! let shown = refused.map(|refusal| refusal.to_string());
//! assert_eq!(shown.as_deref(), Some("the API URL must use http or https"));
//! # Ok::<(), ClientError>(())
//! ```

mod camera;
mod error;
mod events;
mod export;
mod live;
mod origin;
mod playback;
mod provisioning;
mod reconnect;
mod request;
mod segments;
mod sound;
mod stream;
mod thumbnails;
mod timeline;
mod window;

pub use error::ClientError;
pub use events::{EventPages, event_label};
pub use export::{check_export_file, export_name, export_window};
pub use iris_client::api::{
    BodyRead, Camera, DiscoveredDevice, EventId, EventKind, EventRecord, Segment,
};
pub use iris_client::forms::DeviceScheme;
pub use iris_client::live::SessionEnd;
pub use iris_client::sound_clock::{Engagement, Medium, Placement};
pub use iris_client::timeline_model::SpanExtent;
pub use iris_core::id::StreamKind;
pub use live::{
    LiveConfig, LiveDecoder, LiveItem, LiveRefusal, LiveSample, live_message_bytes, live_silence,
    media_timescale,
};
pub use origin::ApiOrigin;
pub use playback::{PlaybackSelection, VodPlaylist};
pub use provisioning::{CameraFields, LookupFields, StreamProfiles, device_label, port_for_scheme};
pub use reconnect::{Next, Reconnect};
pub use request::{AnswerHead, HttpRequest};
pub use sound::SoundClock;
pub use thumbnails::{ThumbnailSlot, thumbnail_times};
pub use timeline::Timeline;
pub use window::TimeWindow;

uniffi::setup_scaffolding!();

/// Compiles and runs the example of `README.md` as a doctest.
#[cfg(doctest)]
#[doc = include_str!("../README.md")]
struct ReadmeDoctests;
