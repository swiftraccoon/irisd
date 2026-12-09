# iris-replay

A minimal RTSP server that serves irisd recordings, or synthetic ones, as any number of
H.265 cameras over TCP-interleaved RTP. It exists so the daemon can be benchmarked and
fault-tested without hardware: cost measurements, chaos runs, and the integration tests of
`iris-ingest` all use it.

## What it provides

- The `iris-replay` binary: `--mount NAME=PATH` serves a recording at
  `rtsp://<listen>/NAME`; `--synth NAME[=GOPS]` serves a synthetic 1080p stream built from
  real parameter sets and dummy slices, 30 frames per second in groups of 60 (GOPS defaults
  to 30, a 60-second loop); `--listen` (default `127.0.0.1:8554`; an address outside
  loopback also needs `--allow-remote`), `--max-connections N` (default 256), `--mtu`,
  `--once`, `--burst` or `--pace` (not both), `--drop-every N` (N at least 1),
  `--stall-after DURATION`, `--stall-for DURATION`, `--stall-reports` (sender reports go on
  through the stall), `--stall-sound` (sound goes on through the stall), `--base-rtp TICKS`
  (the RTP timestamp of each session's first frame, to put the 32-bit wrap inside a stream). A
  duration is a number with its unit, as `iris_core::duration::parse_duration` reads it: `30s`,
  `10m`.
  `Options` also offers
  a synthetic AAC stream (`audio_sample_rate`): a second media section, `trackID=1`, set up
  after the video in the same session, with one frame of known bytes
  (`server::audio_frame`) every 1,024 samples, stamped early and backwards as cameras do
  (`audio_timestamp_wander`), with one frame never sent (`audio_lose_frame`), or with sound
  left out by the camera (`audio_leave_out`), and clock
  faults for checks of what detects drift (`clocks`: a media clock fast against true time, an
  audio sample clock fast against the media clock, audio stamped by the sample clock or by
  the media clock, sender reports for the audio or none, sender reports stamped as a camera stamps
  the two it makes together; `report_interval`). Recordings
  load before the runtime starts; an unparsable `RUST_LOG` is reported and `info` applies.
- `media` — `Media` loads a recording into memory, extracts VPS, SPS, and PPS from its
  `hvcC` with `iris_mp4::decoder_config::parse_parameter_sets`, and indexes every frame with its
  decode time (relative to the file's first fragment, since stored decode times run on across
  the files of a run) and sync flag. Its validated state is private behind `frames`,
  `parameter_sets`, and `total_ticks`, and `sample` returns `None` for a frame that does not lie
  inside the recording. Times are `Ticks` of the 90 kHz clock; refusals are `MediaError`
  variants, and `MediaError::ParameterSets` carries the parser's
  `iris_mp4::decoder_config::HvccError`.
- `rtp` — `Packetizer` returns a fallible streaming iterator of RFC 7798 packets (single
  NAL units and fragmentation units, marker bit on the last) and builds RTCP sender
  reports from a `WallUs`; fallible `interleave` frames one packet for a TCP channel. SSRCs
  and RTP clock values are `Ssrc` and `RtpTimestamp`, which wraps at 32 bits.
- `rtsp` — a request parser and response builder for `OPTIONS`, `DESCRIBE`, `SETUP`, `PLAY`,
  `TEARDOWN`, `GET_PARAMETER`, and `SET_PARAMETER`, the `Transport` and `Session` header
  parsers (`interleaved_transport`, `session_id`), and `MountName`, a validated mount. `PAUSE`
  is deliberately unsupported: replay is start-once so its advertised RTP state remains
  truthful.
- `sdp` — the session description with `sprop-vps`, `sprop-sps`, `sprop-pps`.
- `server` — `Server` binds a listener and runs one session per connection; `Options`
  carries the delivery (`Delivery::PerPacket`, `Burst`, or `Paced`) and fault settings, the
  connection cap, and the request and idle deadlines. `Server::bind` binds any address it is
  given; refusing one outside loopback is the binary's decision. Refusals are `ServerError`
  variants.
- `synth` — `Plan` and fallible `recording` build a bounded, valid irisd recording in
  memory; `slice` builds one `SliceKind::Idr` or `SliceKind::Trail` NAL unit.

The library returns `thiserror` types; only the binary uses `anyhow`.

## How it is used

```sh
cargo build --release -p iris-replay
target/release/iris-replay --mount main=recording.mp4 --pace
ffprobe -rtsp_transport tcp rtsp://127.0.0.1:8554/main
```

Every connection gets its own paced session of the same mount, so one process stands in for
as many cameras as there are connections. `iris-tools replay-bench` starts the server
and the daemon together and reports the daemon's cost; see `crates/iris-tools/README.md`. From
code, `Server::bind` on `127.0.0.1:0` gives a port for tests, as `tests/loopback.rs` and
the two-mode recording test in `iris-ingest` do.

## Invariants and limits

- Packetization follows RFC 7798 §4.4.1 and §4.4.3 (single NAL unit packets and
  fragmentation units; no aggregation packets, no DONL), parameter sets are sent in-band
  before every sync sample as cameras do, and a sender report goes out every
  `Options::report_interval`, five seconds by default, with the stream's own SSRC. RTP MTU
  is admitted only in `256..=65535`; packets are produced one at a time and remain
  representable by RTSP interleaving. RTCP packet/octet
  fields use the low 32 bits of the continuing totals, rolling over instead of freezing.
- Frames are paced by decode time. Each RTP packet is written with its own system call by
  default, and `--pace` spreads a frame's packets over the frame interval; this reproduces
  the receiver's per-packet cost, which `--burst` understates by four times
  (`docs/research/12-ingest-cost.md §2`).
- A dropped packet (`--drop-every`) is simply not sent and keeps its sequence number, as a
  packet lost on the network does; a stall (`--stall-after`) pauses
  once and then sends the paused frames in a burst with their original timestamps, as a
  network stall would deliver them. With `--stall-reports`, the sender reports go on through
  the stall, as from a camera whose picture stops while its session lives. With `--stall-sound`,
  the sound goes on through the stall, as from a camera whose picture alone stops. Sender
  reports sample wall and RTP clocks at the same instant unless `Clocks::late_reports` sets them
  behind; this does not change the intentional catch-up burst.
- Only TCP interleaved transport is accepted (`SETUP` without it gets `461`); there is no
  authentication, so the binary refuses a `--listen` address outside loopback unless
  `--allow-remote` accepts serving every mount to whoever connects. At most
  `--max-connections` (default 256, the most cameras `replay-bench` drives) connections are
  served at once; the listener closes further connections as it accepts them. Before `PLAY`,
  each request must arrive complete within 10 s of the previous one, or of the connection,
  however slowly its bytes trickle in and whatever interleaved frames arrive meanwhile; after
  `PLAY`, a connection that sends no request or interleaved frame for 120 s is closed, four
  times the recorder's keepalive period (retina sends one every 30 s for the default 60-s
  session timeout). A reply that cannot be queued within the deadline in force, because the
  peer stopped reading and its queue filled, ends the connection instead of holding its slot.
  A request head is at most 64 KiB and a body at most 64 KiB; a `Content-Length` that is not
  a decimal count, or repeats with another value, refuses the request. A connection must
  select one mount, complete a valid `SETUP`, and return the issued `Session` before `PLAY`.
  Offered audio takes one further `SETUP` on that mount and in that session, after the
  video's and before `PLAY`. Cross-mount and repeated/finished plays fail closed,
  and `TEARDOWN` preserves prior control replies but bypasses stale queued media on a bounded,
  delivery-acknowledged terminal path.
- Mount names are one URI segment and must be unique. Recordings must be CRC-clean irisd files
  through exact EOF that start with a truthful sync sample and carry samples in every fragment.
  Their access units must be completely framed, and their timeline nonoverlapping and representable.
  Their `hvcC` must be version 1 with four-byte lengths and hold a VPS, an SPS, and a PPS. An
  `hvcC` with more than 16 VPSs, 16 SPSs, or 64 PPSs is refused (`HvccError::TooManyParameterSets`).
  Valid forward timeline gaps are retained.
- Synthetic plans are checked before generation: at most 100,000 GOPs, 65,535 frames per
  GOP, 1,000,000 frames and 1 GiB of sample payload in total; durations and NAL units must
  be nonzero/representable. The constructors return diagnostics instead of panicking.

## Tests and measurements

The unit tests are in the `mod tests` of each module:

- `media`: admission by CRC, exact EOF, access-unit framing, and timeline, a fragment without
  samples included.
- `rtp`: the MTU range, streaming fragmentation, rollover, the 32-bit clock wrap, and interleaving
  boundaries.
- `rtsp` and `server`: the RTSP head and `Content-Length` limits, the mount, session, channel, and
  state rules, and TEARDOWN behavior.
- `sdp`: grouped parameter sets.
- `synth`: every plan ceiling.
- `main`: the remote-bind opt-in and the exclusive delivery flags.
- `server`: per-packet, burst, and paced delivery and the drop interval, read from the player's
  queue. Also the audio stream's SETUP rules, its frames left out, and sender reports set behind
  their clocks.
- `server`, over loopback with shortened deadlines: the connection cap, and partial and trickled
  requests and bare interleaved frames closed at the pre-`PLAY` deadline. Also a reply to a peer
  that stopped reading ending the connection, and a playing session kept by keepalives and closed
  once they stop.

`tests/loopback.rs` serves a synthetic recording and receives it through the recorder's own
RTSP client, checking bytes, sync flags, and timestamps. The fidelity of the replay against
live cameras and the measurements it enabled are in `docs/research/12-ingest-cost.md`.

## Further reading

- [`docs/research/12-ingest-cost.md`](../../docs/research/12-ingest-cost.md) — harness
  fidelity and the measurements.
- [`docs/research/07-architecture.md`](../../docs/research/07-architecture.md) §7 — the
  benchmark harness plan.
- [`docs/research/05-ingest-events.md`](../../docs/research/05-ingest-events.md) §1 — what
  the client expects of a camera.
- [`crates/iris-tools/README.md`](../iris-tools/README.md) — the driver.
- [`STANDARDS.md`](../../STANDARDS.md).
