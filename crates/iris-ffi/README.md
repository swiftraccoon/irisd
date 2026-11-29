# iris-ffi

The binding of the Apple viewer: the part of `iris-client` that its Swift calls, exported
through UniFFI 0.32.2 in proc-macro mode. The crate adds no rule to those of `iris-client`. It
adapts a shape that UniFFI cannot export, and it fixes the plain-HTTP policy of the app.
`docs/research/15-apple-clients.md` (§3.7, §4) is its design.

## What it provides

- `ApiOrigin` — the origin of the daemon's API, parsed under `PlainHttp::PrivateAddresses`:
  `https` at any host, and plain HTTP only on the loopback or at an address of a private or
  shared range. It gives its URL as text, whether it is encrypted, and the request of the
  camera list. It checks the answer to that request as `iris-client` does, from the head and
  the body that the transport hands back. It gives the URL of the live feed of a stream of a
  camera, under `ws` or `wss`.
- `HttpRequest` — a request that `iris-client` built. It gives its method and its URL as text,
  and how long the transport waits for the answer. From the status and the content type of an
  answer, it says what the transport reads of the body.
- `BodyRead` — that decision, the enum of `iris-client`: nothing, the message of a refusal up
  to a bound, or the value of the call up to a bound.
- `AnswerHead` — the head of an answer as a record of owned values: the status, the content
  type, and the URL the answer came from, as text.
- `Camera` — a camera of the list, the record of `iris-client`. Its id crosses as text.
- `StreamKind` — which stream of a camera a live feed carries, the enum of `iris-core`: the
  main stream, the sub stream, or the audio.
- `live_message_bytes()` — the most bytes of one message of a live feed, `LIVE_MESSAGE_BYTES`
  of `iris-client`, which the transport of the viewer sets as its limit.
- `LiveDecoder` — the live decoder of `iris-client` behind a lock. `decode(message)` reads one
  message of a feed, which crosses without a copy, and gives a `LiveItem`: the `LiveConfig` of
  an init segment, or the `LiveSample` of a fragment. `reset()` forgets the configuration as a
  session opens.
- `LiveConfig` — what a platform decoder is configured with: the parameter sets and the
  picture size of an HEVC stream, or the `AudioSpecificConfig`, the sampling rate, and the
  channel count of an AAC stream.
- `LiveSample` — the one sample of a fragment as an offset and a length into the message that
  Swift holds. It carries its decode time and duration in ticks, its sync flag, and the wall
  time of the daemon. `media_timescale()` gives the ticks in a second.
- `LiveRefusal` — why a message gave nothing: `Ended` when the viewer ends the session, and
  `Dropped` when it drops one fragment and reads on, as `LiveError::ends_session` of
  `iris-client` decides.
- `Reconnect` — when a live feed connects again, the policy of `iris-client` behind a lock.
  `after(end)` takes a `SessionEnd`, how a session ended, and answers with `Next`: connect
  again after a pause, or connect no more. `delivered()` and `is_backing_off()` are those of
  `iris-client`.
- `SoundClock` — the placement of the picture and the sound of one camera on one clock, the
  rule of `iris-client` behind a lock. `fragment(feed, media_ticks, running_ns)` takes a
  fragment of a `Medium`, the picture or the sound, with its media time in ticks and the
  running time of its arrival in nanoseconds. It answers with a `Placement` when the offsets
  of the feeds move: the offset of each in nanoseconds, and an `Engagement` that says whether
  the mapping comes into force with it. `restart(feed)` starts a feed over as its session
  opens again. The media time of a fragment is the decode time of its `LiveSample`.
- `TimeWindow` — a time window `[from, to)` of a recording, the window of `iris-client`
  behind an object. It is made from two counts of microseconds since the Unix epoch, and a
  window the API does not take is refused as it is made. A wall-clock time crosses as that
  count.
- `ApiOrigin::segments(camera, kind, window)` and `check_segments(head, body, window)` — the
  request of the spans a stream recorded in a window, and the check of its answer. The check
  gives each `Segment`: its start, its end, and whether the daemon has closed its file.
- `ApiOrigin::events(camera, window, limit)` and `check_events(head, body, window, limit)` —
  the request of a page of the events of a camera in a window, and the check of its answer.
  The check gives each `EventRecord`: its id, its `EventKind`, its time, and until when its
  footage is kept. `event_label(kind)` gives the text a viewer shows for a kind.
- `ApiOrigin::vod_playlist(camera, kind, window)` and `check_vod_playlist(head, body, window)`
  — the request of the VOD playlist of a stream for a window, and the check of its answer.
  The check gives a `VodPlaylist`: the playlist with its timing read and each reference an
  absolute URL on the origin. The daemon answers 404 for a window in which nothing was
  recorded.
- `PlaybackSelection` — the bodies a player is handed for a window, made from the playlist
  of the picture and, when there is one, of the sound. `entry()` names the body a player
  opens, `names()` lists each name, `body(name)` gives a body, copied, and `has_audio()`
  says whether the entry is the multivariant playlist of the two.
- `Timeline` — the timeline of a window, the model of `iris-client` behind an object, made
  from the window, its segments, its events, and the selection it plays. It maps a
  wall-clock time to a position of the playlist in microseconds and back, and finds the
  event nearest a time. On a bar of a width it gives the x of a time and the time at an x.
  It gives the extent of each span as a `SpanExtent`, the x of each event, and the x of each
  tick.
- `ClientError` — a refusal of `iris-client` as Swift takes it, with the text to show. The
  text holds the text of each source below the error, joined by a colon and a space. A status
  the daemon refused with keeps its number.
- The binary `uniffi-bindgen-swift`, behind the feature `bindgen` — the Swift generator of
  UniFFI, built at the release the library is built with.

## How it is used

Swift calls the generated bindings. From Rust the same calls read:

```rust
use iris_ffi::{ApiOrigin, ClientError};

fn main() -> Result<(), ClientError> {
    let origin = ApiOrigin::parse("https://nvr.example:8443")?;
    assert_eq!(origin.url(), "https://nvr.example:8443/");
    assert!(origin.is_encrypted());
    assert_eq!(origin.cameras().url(), "https://nvr.example:8443/api/cameras");
    Ok(())
}
```

## Invariants and limits

- The crate holds no hand-written `unsafe`. The scaffolding that the macros of UniFFI write
  holds `unsafe`, which `unsafe_code = "forbid"` does not read in code a macro of another crate
  writes (`docs/research/15-apple-clients.md` §3.5).
- The bearer never enters the crate: no function takes it.
- Every exported enum is exhaustive. UniFFI lowers a non-exhaustive enum with an arm that
  panics, and the release profile aborts on a panic.
- No export takes a `CameraId` from Swift. The lift of one refuses a text that is no camera
  id, and UniFFI reports that failure as an internal error, which a function that cannot
  throw turns into a crash in Swift. `ApiOrigin::live_url` therefore takes the id as text and
  refuses a text that is no camera id as `ClientError::Answer`.
- An answer whose URL does not parse is refused as an answer from another origin: a text that
  is no URL is on no origin.
- The crate names `iris-mp4` for one type, the decoder configuration that the live decoder of
  `iris-client` gives. Every rule it applies stays one of `iris-client`.
- A decoder configuration of a kind this crate does not know ends the session. `iris-mp4` has
  two kinds, so no test reaches that arm.
- The crate depends on no networking, TLS, or C crate. `uniffi` is pinned to one release,
  because the generated Swift and the scaffolding must come from the same one.

## Tests and measurements

The `tests` module of each source file holds one test for each behaviour. They parse an origin
under the policy at an `https` host, on the loopback, at a private address, and at a public one.
They read the text of a refusal with its sources. They read the request of the camera list, and
what is read of an answer that is a list, a refusal, and a redirect. One test wraps a keyframe
request of `iris-client` to show that the content type reaches its rule, since the content type
changes nothing for a camera list. They check a camera list and a refused status with the
message of the daemon. They check an answer from another origin, a URL that does not parse, a
value with no body, and a body that does not decode. Two tests lower and lift a camera id
through the traits of UniFFI. The example of the crate documentation and the example above run
as doctests. `cargo test -p iris-ffi --locked` builds the crate alone, so the features it is
tested with are those of the Apple build and not those another crate of the workspace turns on.

## Further reading

- `docs/research/15-apple-clients.md` §3.5 and §3.7 (what was probed), §4 (the decisions)
- `crates/iris-client/README.md` (the rules the binding exports)
