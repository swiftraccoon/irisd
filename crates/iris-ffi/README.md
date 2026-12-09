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
- `live_silence()` — the longest a live session waits for anything to arrive, `LIVE_SILENCE`
  of `iris-client`. Swift ends a session as failed when nothing arrives for it.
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
  `SoundClock::new()` holds the picture from the first fragment of the sound on, and
  `SoundClock::holding_picture()` from the first fragment of the picture.
- `TimeWindow` — a time window `[from, to)` of a recording, the window of `iris-client`
  behind an object. It is made from two counts of microseconds since the Unix epoch, and a
  window the API does not take is refused as it is made. A wall-clock time crosses as that
  count.
- `ApiOrigin::segments(camera, kind, window)` and `check_segments(head, body, window)` — the
  request of the spans a stream recorded in a window, and the check of its answer. The check
  gives each `Segment`: its start, its end, and whether the daemon has closed its file.
- `ApiOrigin::event_pages(camera, window)` and `EventPages` — the pages of the events of a
  camera in a window. `EventPages::request()` gives the request of the next page, and
  `answer()` takes its answer. `events()` gives the events read so far, and
  `reached_limit()` says whether the list stopped at the most events of a window that
  `iris-client` reads (`MAX_WINDOW_EVENTS`, 100,000), in pages of its `EVENT_PAGE` (2,000).
  The pages give each `EventRecord`: its id, its `EventKind`, its time, and until when its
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
  tick. `extent(from, to, width)` gives the extent of any range, held to the window, for the
  range between two export marks.
- `export_window(mark_in, mark_out)` — the range of an export from the two marks a person
  sets, as a `TimeWindow`. There is none unless both are set and the out mark is after the in
  mark. Marks over seven days apart are refused with the text to show.
- `ApiOrigin::export(camera, kind, window)` and `ApiOrigin::check_export(head, body)` — the
  request of the MP4 export of a window and the check of its answer. The check reads the
  head alone: 200 and `video/mp4`. The body of an answer that passes is the file.
  `export_name(camera, kind, from)` gives the name of the file.
- `check_export_file(path)` — whether the file at a path is a whole export of a picture, by
  `export_file::check` of `iris-client`. The binding opens the file and scans it with
  `iris-mp4`, every checksum verified. It is the one place the crate reads a file. A system
  can end a download without an error on a body the daemon cut short
  (`docs/research/15-apple-clients.md` §3.11), so a viewer keeps a file once this passes.
- `ApiOrigin::retain_event(id, until)` and `ApiOrigin::check_retain_event(head, body, id)` —
  the request that keeps the footage around an event until a time, or releases it when
  there is none, and the check of its answer. The check gives the event as the daemon lists
  it after. The request has a body, which `HttpRequest::body` gives. `Timeline::events` gives
  the events of a timeline, and `Timeline::replacing(event)` the timeline with that event
  in place of the one with its id.
- `ApiOrigin::discover(wait_ms)` and `ApiOrigin::check_discover(head, body)` — the request
  of the cameras that a WS-Discovery probe of the daemon finds, and the check of its
  answer, which gives each as a `DiscoveredDevice`. A device holds no credential.
- `ApiOrigin::stream_urls(fields, rtsp_url, password)` and `check_stream_urls(head, body)` —
  the lookup of the stream URLs of one camera, from the lookup part of the form as typed,
  and the check of its answer. The check gives a `StreamProfiles` object: `names()`, and the
  `main_url()` and `sub_url()` that fill the form.
- `ApiOrigin::add_camera(fields, rtsp_url, sub_url, password)` and
  `check_add_camera(head, body, id)` — the request that adds a camera, from the form as
  typed, and the check of its answer, which gives the `Camera`.
  `ApiOrigin::remove_camera(camera)` and `check_remove_camera(head, body)` remove one that
  the API added. The rules of both forms are `iris_client::forms`, and a form that breaks
  one is refused as `ClientError::Form` with the words of the rule.
- `LookupFields` and `CameraFields` — the two forms as records, without what may be a
  secret. A password and a stream URL are arguments of a function and fields of no record,
  since a generated Swift struct prints each field. They reach the body of a request, whose
  `Debug` output shows its length alone. A profile of an answer stays behind
  `StreamProfiles`, whose `Debug` output redacts the query of each URL.
- `device_label(device)` and `port_for_scheme(port, scheme)` — the label of a discovered
  camera, and the port of a device service after its `DeviceScheme` changes.
- `thumbnail_times(window, segments, slots)` — the slots of a strip of thumbnails that show
  a recording, each a `ThumbnailSlot` with its number and its time.
  `ApiOrigin::keyframe(camera, kind, time)` and `ApiOrigin::check_keyframe(head, body)` are
  the request of the keyframe a thumbnail is made from and the check of its answer. The
  check says whether the body is the keyframe, or nothing is recorded there.
- `ClientError` — a refusal of `iris-client` as Swift takes it, with the text to show. The
  text holds the text of each source below the error, joined by a colon and a space. A status
  the daemon refused with keeps its number. A file that is not whole, or cannot be read, is
  the variant `File`. A form that breaks a rule of `iris-client` is the variant `Form`.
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
