# AGENTS.md — iris-ffi

Scope: this crate only. Read the root `AGENTS.md` first, then
`docs/research/15-apple-clients.md` §3.7 and §4. The crate is the one place where code that
UniFFI generates is compiled. Keep it a thin adapter over `iris-client`.

## Invariants

- No hand-written `unsafe`, and no rule of a viewer: a rule belongs in `iris-client`, where
  the Linux viewer uses it too.
- Export the check of a call, never its validator.
- Fix a shape in `iris-client` when it is wrong for Rust. Adapt it here when it is only
  foreign to UniFFI, in the change that brings the Swift that first calls it.
- Every exported enum is exhaustive. A `#[non_exhaustive]` enum whose variants a caller
  tells apart crosses through an enum declared here, converted by a `match` with an arm for
  any later variant; one that crosses as its text needs none.
- No exported name collides with a type of Foundation, SwiftUI, AVFoundation, or the
  Objective-C runtime. An enum named `Method` does (`docs/research/15-apple-clients.md` §3.7).
- No function takes the bearer, and no record holds it: a generated Swift struct prints every
  field.
- A type that Swift can build with a refused value crosses only into a function that returns
  `Result<_, ClientError>`, and its lift fails with a `ClientError`. UniFFI returns that as the
  error of the call. Anywhere else the generated Swift calls with `try!`, and a failed lift
  ends the app. The event id has such a lift (`src/events.rs`). The camera id has none,
  because no export takes a `CameraId`. An export that names a camera takes the id as text,
  returns `Result<_, ClientError>`, and refuses a text that is no camera id as
  `ClientError::Answer`: `live_url`, `segments`, `event_pages`, `vod_playlist`, `keyframe`,
  `export`, `export_name`, and `remove_camera`. `check_add_camera` takes the typed id the same
  way.
- A lock is taken with `.lock().expect("<lock>")`, and no code reads a poisoned mutex
  (`STANDARDS.md` §6). The object documents the panic under `# Panics`, and each method that
  takes the lock points to it. A test of each method shows the panic.
- A read of a file is bounded by a named constant (`src/export.rs`): the most fragments of a
  scan, and the most bytes of an init segment, refused before it is read.
- `uniffi` stays pinned to one release (`=0.32.2` in the root `Cargo.toml`). A change of the
  release changes the generator with the library, since the binary `uniffi-bindgen-swift` is
  built from this crate.
- UniFFI refuses `usize`, `i128`, a tuple, `impl Iterator`, and `Option<&[u8]>` in an export
  at compile time. `&[u8]` crosses without a copy in argument position alone.

## Where things are

- `src/lib.rs` — the crate documentation with the shared example, and `setup_scaffolding!`.
- `src/error.rs` — `ClientError` and the text it carries.
- `src/origin.rs` — `ApiOrigin` over the origin of `iris-client`, and the requests it builds.
- `src/request.rs` — `HttpRequest` over the request of `iris-client`, the declaration that
  exports `BodyRead`, and `AnswerHead`, the head of an answer.
- `src/camera.rs` — the declarations that export `Camera` and its id.
- `src/stream.rs` — the declaration that exports `StreamKind`.
- `src/live.rs` — `LiveDecoder` over the live decoder of `iris-client`, with what it gives
  and what it refuses. It gives the limit of a message (`live_message_bytes`), the limit of
  silence (`live_silence`), and the ticks in a second of media time (`media_timescale`).
- `src/reconnect.rs` — `Reconnect` over the reconnect policy of `iris-client`.
- `src/sound.rs` — `SoundClock` over the sound clock of `iris-client`, and the declarations
  that export what it takes and gives.
- `src/window.rs` — `TimeWindow` over the window of `iris-client`, and the declaration that
  lets a wall-clock time cross as its microseconds.
- `src/segments.rs` — the request and the check of the spans a stream recorded, and the
  declaration that exports `Segment`.
- `src/events.rs` — the pages of a window's events, with the request of each page and the
  answer it takes, the declarations that export an event, its kind, and its id, and the
  label of a kind. It also holds the request that keeps an event or releases it, and the
  check of its answer.
- `src/playback.rs` — the request and the check of a VOD playlist, `VodPlaylist` over the
  checked playlist, and `PlaybackSelection` over the bodies a player is handed.
- `src/timeline.rs` — `Timeline` over the timeline model of `iris-client`, and the
  declaration that exports the extent of a span.
- `src/provisioning.rs` — the request and the check of a discovery probe, of a stream
  lookup, of adding a camera, and of removing one. It holds the records `LookupFields` and
  `CameraFields`, the object `StreamProfiles`, and the declarations that export a
  discovered device and a `DeviceScheme`. It gives the label of a discovered device and the
  port that follows a scheme. No record here has a field for a password or for a stream
  URL: each is an argument, so that no generated description prints one.
- `src/thumbnails.rs` — the slots of a strip of thumbnails, with the declaration of a slot,
  and the request and the check of a keyframe.
- `src/export.rs` — the range between two export marks, the request and the check of an
  export with the name of its file, and `check_export_file`. That function reads a
  downloaded file within its two bounds and asks `iris-client` whether it is whole. No other
  code of the crate reads a file.
- `src/bin/uniffi-bindgen-swift.rs` — the Swift generator, behind the feature `bindgen`.
- `uniffi.toml` — the generator's settings: the fields of a generated record are immutable.

## How to verify a change

```sh
cargo fmt -p iris-ffi -- --check
cargo clippy --locked -p iris-ffi --all-targets -- -D warnings
cargo clippy --locked -p iris-ffi --all-targets --features bindgen -- -D warnings
cargo test --locked -p iris-ffi
RUSTDOCFLAGS="-D warnings" cargo doc --locked -p iris-ffi --no-deps
just standards
```

On a Mac, `just apple-check` packages the binding and runs the Swift tests of
`apple/IrisKit/Tests/IrisFFITests/`, which call each export through the generated Swift. An
export gains its Swift test there in the change that adds it.

`just mutants` on the source files a change touches runs on the Linux host. The Apple build
holds only what this command lists, and it prints no networking, TLS, or C crate:

```sh
cargo tree --locked -p iris-ffi -e normal,build --target aarch64-apple-ios --prefix none
```

## Pitfalls

- `thiserror` and `uniffi` each have a derive named `Error`. `error.rs` imports each under
  another name and derives both bare.
- A derive or an attribute of UniFFI on an item expands to `unsafe` code. The lint
  `unsafe_code = "forbid"` passes it and still refuses an `unsafe` block written here.
- An argument that UniFFI lifts by value draws `clippy::needless_pass_by_value`. It takes an
  `expect` with that reason.
- `#[uniffi::remote(Enum)]` on a declaration exports a type of `iris-client` or `iris-core`
  and emits no type. The declaration repeats every variant and field, so a variant or field
  that either crate adds or renames stops the build here.
- A wrapper exports an accessor when Swift calls it. `HttpRequest` exports its body since the
  request that keeps an event has one.

## Related documents

- `docs/research/15-apple-clients.md` §3.5, §3.7, §4, §11.
- Depends on `iris-client`. Nothing in the workspace depends on this crate.
