# 15 — Apple clients

A viewer for iOS and macOS: a SwiftUI front end, Apple's media frameworks for decode and
display, and the Rust library crate `iris-client`, which the Linux viewer uses. The tree holds the
binding `iris-ffi`, the Swift package over it, and an app. The app connects to a daemon and shows
its cameras live, in a grid and one at a time, with the sound of the one. It plays the recordings
of a camera under a timeline. This document is the research that `AGENTS.md` rule 11 asks for.
§4 lists each decision with the check that settles it. §9 lists what the checks found in the daemon
and in other documents. §10 lists what stays **unverified**, which includes much of what the app
does on an iOS device. §11 records what is built, in Rust and in Swift, and what that code was
checked against.

## 1. What the standards and the platform require

Local text is under `docs/standards/ietf/`, and clause numbers are those of that text. ITU-T H.265
is cited by the clauses of edition V11 (01/2026), read from ITU's free download. The tree holds no
copy of ITU-T H.265 or of ISO/IEC 14496; `docs/standards/README.md` records what stands in for each.
Apple's interface text is quoted from the macOS 27.0 and iOS 27.0 SDKs of Xcode 27.0 (27A5209h).
Most quotations come from the SDK headers, which carry the documentation comments. Swift alone has
the receivers that a render synchronizer gives and the sample buffers they take. Those are quoted
from the Swift interfaces of AVFoundation and CoreMedia in each SDK (`AVFoundation.swiftmodule`,
`CoreMedia.swiftmodule`). Each header cited below is the same file in both SDKs, and both Swift
interfaces declare the receivers and those buffers alike. The SDK files are not in the tree; a
reader checks a quotation against the SDKs of that Xcode build.

| Topic | Source | What it says | Consequence |
|---|---|---|---|
| Fragment timing | draft-pantos-hls-rfc8216bis-22 §3.1.2 | "every Track Fragment Box MUST contain a Track Fragment Decode Time Box ('tfdt'). fMP4 Segments MUST use movie-fragment-relative addressing." | A client parser can rely on `tfdt` and on offsets relative to the `moof`, as the reader in `crates/iris-mp4/src/reader.rs` does |
| Box syntax | ISO/IEC 14496-12 (`tfhd`, `tfdt`, `trun`, `prft`) | Not read; the tree holds no copy (`docs/standards/README.md`). MPEG's conformance material (Sources) publishes the box syntax and not the meaning of the flags | `LiveDecoder` reads a fragment with the daemon's reader, `iris_mp4::reader::parse_fragment` (`crates/iris-client/src/live/decoder.rs`). `iris_client::live::media_time` reads the 32-byte version-1 `prft` itself (`crates/iris-client/src/live/media_time.rs`). How the reader treats the flags is **unverified** against the standard's text |
| Decoder configuration | ISO/IEC 14496-15 (`hvcC`), ISO/IEC 14496-14 (`esds`), ISO/IEC 14496-1 (the ES_Descriptor, DecoderConfigDescriptor, and DecoderSpecificInfo inside `esds`, and their lengths of one to four bytes), ISO/IEC 14496-3 (AudioSpecificConfig and its sampling frequency indices) | Not read; the tree holds no copy (`docs/standards/README.md`). The readers take the layouts that the vendored retina writes for the daemon (`third_party/retina/src/codec/h265/record.rs`, `third_party/retina/src/codec/aac.rs`) and that ffmpeg writes (§11). That MPEG's reference software publishes the `hvcC` layout is **unverified**: no source is recorded for it | The rule that `hvc1` carries every parameter set in `hvcC` is **unverified** against the standard's text; §3.1 shows a hardware decoder taking the sets of the daemon's `hvcC`. The descriptors that the `esds` reader walks, and the rates it gives the frequency indices, are **unverified** against the standards' text. §3.6 shows ffmpeg decoding the daemon's audio by the configuration the reader gives. §11 shows the reader taking an `esds` that ffmpeg wrote, whose descriptor lengths are four bytes each. The bound on the sets of each type that the `hvcC` reader reads comes from the identifier ranges of ITU-T H.265 (the next row); no clause of ISO/IEC 14496-15 was read for it |
| Parameter-set identifiers | ITU-T H.265 (V11) §7.3.2.1, §7.4.3.2.1, §7.4.3.3.1, §7.4.2.4.2 | `vps_video_parameter_set_id` is u(4); "The value of sps_seq_parameter_set_id shall be in the range of 0 to 15, inclusive."; "The value of pps_pic_parameter_set_id shall be in the range of 0 to 63, inclusive."; a slice segment, a set, or an SEI message refers to a set by its identifier, which activates it | A decoder tells apart at most 16 VPSs, 16 SPSs, and 64 PPSs, the most of each that `iris_mp4::decoder_config::parse_hvcc` reads. The bound is the reader's, drawn from these ranges; no clause of ISO/IEC 14496-15 was read for it |
| Playlist comments | RFC 8216 §4.1 | "All other lines that begin with '#' are comments and SHOULD be ignored." | A player never sees `#IRIS-FRAGMENT`; the client reads the playlist text itself to map position to wall time |
| A playlist's listed URIs | RFC 8216 §6.2.1 | "The server MUST NOT change the Media Playlist file, except to" do one of four things. It may "Append lines to it". It may "Remove Media Segment URIs from the Playlist in the order that they appear". It may increment the value of the `EXT-X-MEDIA-SEQUENCE` or the `EXT-X-DISCONTINUITY-SEQUENCE` tag. It may "Add an EXT-X-ENDLIST tag to the Playlist" | A URI listed in one reload stays the same in the next (§9.1) |
| Low-latency delivery | draft-22 Appendix B.1 | "HTTP-delivered Playlists and Segments are served via HTTP/2 [RFC9113] or HTTP/3 [RFC9114]." | The daemon serves HTTP/1.1, so a player may fall back to ordinary latency (§3.3) |
| HEVC NAL units | RFC 7798 §1.1.4, §3.1.1 | "HEVC uses a two-byte NAL unit header"; its first bit is `forbidden_zero_bit`, "Required to be zero in [HEVC]", and a type "less than 32" marks "a VCL NAL unit"; an IRAP picture is one "for which each VCL NAL unit has nal_unit_type in the range of BLA_W_LP (16) to RSV_IRAP_VCL23 (23), inclusive" | A sample's NAL units are checked against these (§3.6); the parameter sets are the types 32 to 34 that `CMFormatDescription.h` names (below) |
| A message too big | RFC 6455 §7.4.1 | "1009 indicates that an endpoint is terminating the connection because it has received a message that is too big for it to process." | The daemon closes a live feed with 1009 when a sync frame passes the message ceiling (`crates/iris-api/src/live.rs`). A viewer ends that session as `SessionEnd::Oversized`, which `iris_client::live::Reconnect` answers with a pause that doubles from 2 s to 60 s (`crates/iris-client/src/live/reconnect.rs`) |
| Private and shared addresses | RFC 1918 §3; RFC 6598 §1, §4, and §7 | RFC 1918 reserves three blocks "for private internets", written "(10/8 prefix)", "(172.16/12 prefix)", and "(192.168/16 prefix)". RFC 6598 §7 records "an IPv4 /10 for use as Shared Address Space", `100.64/10`. Its §4 designates the range "for Service Provider use with the purpose of facilitating CGN deployment". Its §1 says: "Shared Address Space can only be used in Service Provider networks or on routing equipment that is able to do address translation across router interfaces when the addresses are identical on two different interfaces." | The plain-HTTP policy admits these four ranges beside the loopback, and no other address (§4). A tunnel or an overlay network that numbers its peers from the shared range uses it outside the purpose that RFC 6598 gives it |
| HEVC format description | `CMFormatDescription.h` | "The supported NAL unit types to be included in the format description are 32 (video parameter set), 33 (sequence parameter set), 34 (picture parameter set), 39 (prefix SEI) and 40 (suffix SEI)"; the length size: "Pass 1, 2 or 4." | The three sets of `hvcC` and its length size are all the decoder needs |
| Enqueueing samples | `AVSampleBufferDisplayLayer.h`, `AVQueuedSampleBufferRendering.h`, `AVSampleBufferVideoRenderer.h` | The layer's `enqueueSampleBuffer:`, `flush`, and `status` are deprecated from iOS 18 and macOS 15, each in favor of the same member of `sampleBufferRenderer` ("Use sampleBufferRenderer's enqueueSampleBuffer: instead"). That renderer, `AVSampleBufferVideoRenderer`, is available from iOS 17 and macOS 14. For Swift the renderer's methods are deprecated in turn from iOS 27 and macOS 27, in favor of a receiver obtained from the render synchronizer | At the deployment targets, iOS 27 and macOS 27 (§4), the client enqueues through that receiver |
| A receiver's input | AVFoundation's and CoreMedia's Swift interfaces | `Receiver.enqueue(_:)` and `enqueueImmediately(_:)` take a `CMReadySampleBuffer<CMSampleBuffer.DynamicContent>`. CoreMedia, from iOS 26 and macOS 26, makes one from a `CMSampleBuffer` with `init(unsafeBuffer:)`. It also makes one from a `CMReadySampleBuffer<CMReadOnlyDataBlockBuffer>` with `init(_:)`. That buffer comes from a `CMSampleBuffer` with `init(unsafeWithDataBuffer:)`. It also comes from a `CMReadOnlyDataBlockBuffer` with a format description and sample properties (`init(dataBuffer:formatDescription:sampleProperties:)`). A `CMReadOnlyDataBlockBuffer` comes from a `CMBlockBuffer` (`init(unsafeBlockBuffer:)`), `Data`, or `DispatchData` | A sample reaches a receiver through a `CMSampleBuffer` or a `CMReadOnlyDataBlockBuffer` made over its bytes; whether any of these routes holds a range of the message without copying it is **unverified** (§10) |
| Display timing | `AVSampleBufferDisplayLayer.h` | "The combination of either a non-NULL controlTimebase or an AVSampleBufferRenderSynchronizer with the use of kCMSampleAttachmentKey_DisplayImmediately ... is not recommended." | A view with sound uses a synchronizer and real timestamps; a view without may display on arrival; never the two together |
| One clock for sound and picture | `AVSampleBufferRenderSynchronizer.h` | "By default, this timebase will be driven by the clock of an added AVSampleBufferAudioRenderer. If no AVSampleBufferAudioRenderer has been added, the source clock will be the host time clock" | One synchronizer holds the audio renderer and the video renderer |
| Attaching renderers | `AVSampleBufferRenderSynchronizer.h`, `AVSampleBufferAudioRenderer.h`; AVFoundation's Swift interface | For Swift, from iOS 27 and macOS 27, the synchronizer's `addRenderer:` is deprecated: "Get an AVQueuedSampleBufferRenderingReceiver from an audio or video renderer with sampleBufferReceiver() and add it to the synchronizer with addReceiver(_:) instead"; so are `removeRenderer:atTime:completionHandler:` ("Use removeReceiver(_:at:) instead") and `renderers`. The audio renderer's `status`, `error`, and `flushFromSourceTime:completionHandler:` give way to its receiver's results and `flush(fromSourceTime:)`. Its automatic-flush and output-configuration notifications give way to the results "for .successWithSuggestedFlushReason", and its `enqueueSampleBuffer:` and `flush`, the protocol's, to the receiver's (`AVQueuedSampleBufferRendering.h`). Neither SDK's Swift interface declares `addReceiver(_:)`, a renderer's `sampleBufferReceiver()`, or `AVQueuedSampleBufferRenderingReceiver`. In each interface the synchronizer gives the receiver of the video or the audio renderer with `sampleBufferReceiver(adding:)`. It takes the receiver back with `removeReceiver`, labelled `(_:at:)` for audio and `(receiver:at:)` for video. The audio receiver's `EnqueueResult` has `enqueuedWithSuggestedFlush`, where the messages name `.successWithSuggestedFlushReason` | From 27 each renderer joins the synchronizer through `sampleBufferReceiver(adding:)`, which gives the receiver its samples go through; the route the header names, a renderer's `sampleBufferReceiver()` and the synchronizer's `addReceiver(_:)`, is **unverified**, neither interface declaring it |
| Losing the decoder | `AVSampleBufferVideoRenderer.h`; AVFoundation's Swift interface | For Swift, from iOS 27 and macOS 27, the header deprecates `requiresFlushToResumeDecoding` and `AVSampleBufferVideoRendererRequiresFlushToResumeDecodingDidChangeNotification`: "Use the result of AVSampleBufferVideoRenderer.Receiver enqueue(_:) and enqueueImmediately(_:) for .requiresFlushToResumeDecoding instead"; and `AVSampleBufferVideoRendererDidFailToDecodeNotification` with the same words "for .successWithDecodeFailure instead". The renderer's `status` and `error` give way to the receiver's `Receiver.EnqueueResult` and `Receiver.RenderingEvent`: "EnqueueResult from enqueue(_:) and enqueueImmediately(_:), and RenderingEvent from renderingEventsAfterFinishedEnqueuing", and `flushWithRemovalOfDisplayedImage:completionHandler:` to "the receiver's flush(removingDisplayedImage:)": "A flush resets decoder state. The next frame passed to enqueueSampleBuffer: should be an IDR frame". The Swift interface names the results otherwise: `Receiver.EnqueueResult` has `enqueuedWithDecodeFailures` and `cancelledDueToFlushRequiredToResume`, and `Receiver.RenderingEvent`, the elements of `renderingEventsAfterFinishedEnqueuing`, has `didFailToDecode` and `requiresFlushToResumeDecoding` | From 27 the receiver reports a lost decoder and a failed decode, in the result of each `enqueue(_:)` and in its rendering events; the renderer's property and notifications are deprecated there and not used. Recovery is the receiver's flush and then a sync frame |
| Request headers on media | Apple engineer, developer forums thread 20421 | "`AVURLAssetHTTPHeaderFieldsKey` is not a supported API, so you should not use it ... you can use AVAssetResourceLoader." | The bearer cannot ride on the requests AVPlayer makes |
| Plain HTTP to an address | `NSAllowsLocalNetworking` reference | "In iOS 17, iPadOS 17, and macOS 14, ATS no longer allows connections to IP addresses by default. Add individual IP addresses and classless inter-domain routing (CIDR) ranges in the `NSExceptionDomains` dictionary." | The app declares the address ranges it may reach over plain HTTP |
| Local Network privacy | TN3179 | "A local network is an IP network associated with a broadcast-capable network interface. Such interfaces include Wi-Fi and Ethernet, but not cellular (WWAN) or VPN."; the checks "apply to all networking APIs" | The prompt arises on the daemon's own subnet and not through a tunnel; the app needs `NSLocalNetworkUsageDescription` either way |

## 2. How others do it

- No surveyed recorder documents a native client that feeds fragmented MP4 from a WebSocket
  to a sample-buffer renderer. Frigate, Moonfire NVR, and go2rtc play the same kind of feed
  through Media Source Extensions in a browser; go2rtc ranks its transports WebRTC, then
  MSE, then HLS for latency.
- Home Assistant's iOS app plays HLS through AVPlayer and carries a per-stream token in the
  URL path. Its source records the cost of anything more than a URL credential:
  "AVFoundation does its networking outside `URLSession` delegates", worked around there
  with undocumented asset options.
- Grids use reduced streams: Moonfire's live view is always the sub stream. That a commercial
  recorder's phone client limits itself to six feeds is **unverified**: no source is recorded
  for it. So is the statement that a recorder that composites a grid on the server re-encodes.
  This recorder never re-encodes.
- Of the open-source Swift players read in source (Sources), one displays each frame on arrival
  and plays sound against a separate clock. Another holds video a fixed quarter second against a
  host-clock timebase, because frames "shown on arrival" stuttered. A third drives an audio
  renderer and the video renderer from one `AVSampleBufferRenderSynchronizer`. It recovers
  through the renderer's flush notification, which the SDKs of §1 deprecate for Swift from 27.
  The last, one synchronizer for both renderers, is the shape `13-audio.md` §10.4 needs.
- Two of them build the HEVC format description from the `hvcC` box as it stands, and one
  that rebuilds it from parameter sets hard-codes the length size it had parsed.
- Firefox for iOS takes Rust components through Swift bindings that UniFFI generates, packaged
  as an XCFramework inside a Swift package (Mozilla application-services, Sources). That
  Element X ships Rust the same way is **unverified**: no source is recorded for it.

## 3. What a real decoder and a real build showed (2026-11-15)

The test machine is a Mac with Apple silicon, on macOS 27 with Xcode 27, Swift 6.4, and Rust 1.99.1.
For §3.1 to §3.5 the test daemon was a build of this repository's `irisd` whose commit was not
recorded. It recorded H.265 Main at 3840×2160 and 1920×1080 at 30 frames a second, and AAC-LC at
64 kHz in one channel. The probes reached it over plain HTTP on the daemon's network. Every result
here is from macOS 27; none is from iOS, and none from an earlier macOS.

The probes of §3.1 to §3.5 were throwaway programs written for these runs. They were not kept, so no
reader can run them again. Those of §3.1 to §3.4 were Swift command-line programs compiled with
`swiftc -O` and run from a terminal. The probe of §3.4 also ran as an app bundle that the system
started. The probe of §3.5 was a Rust crate, a Swift package, and an XcodeGen description, built by
one shell script. Its call costs were taken by a release build of a benchmark program on macOS and
of a harness spawned inside the simulator. Each paragraph says what its probe did and measured. The
probes ran on the date in this section's heading, in two sittings some hours apart, on different
streams of the same kinds. A figure given as a range spans every run of both sittings unless it says
otherwise. The figures are dated observations of the test machine, not measurements a reader can
repeat. A decision of §4 that rests on one names a second support or carries the word
**unverified**. §3.6 is a separate sitting, with the date in its heading and its conditions in its
text. Its scratch program is not in the tree, and its text names the ffmpeg commands that the
program ran.

### 3.1 The live feed into the hardware decoder

A `URLSessionWebSocketTask` with the bearer in its handshake read the init segment and the
fragments of `/api/streams/{camera}/{kind}/live`. The probe took the parameter sets from
`hvcC`, built the description with `CMVideoFormatDescriptionCreateFromHEVCParameterSets`,
wrapped each fragment's one sample in a `CMSampleBuffer`, and decoded it in a
`VTDecompressionSession` created with
`kVTVideoDecoderSpecification_RequireHardwareAcceleratedVideoDecoder`. A frame counts as
decoded when the session returns an image and no error.

| Stream | Sessions | Decoded | Decode time, median | Decode time, p95 | Receipt after the frame's `prft` wall time, steady median |
|---|---:|---|---:|---:|---:|
| 1920×1080, first sitting | 2 | 150 of 150 each | 0.77 ms | 1.80 to 1.81 ms | 13 ms |
| 1920×1080, second sitting | 2 | 150 of 150 each | 0.74 to 0.80 ms | 1.34 to 1.56 ms | 5 ms |
| 3840×2160, first sitting | 1 | 90 of 90 | 1.90 ms | 3.91 ms | 60 ms |
| 3840×2160, second sitting | 2 | 90 of 90 each | 2.80 to 3.10 ms | 6.15 to 6.52 ms | 4 to 12 ms |

- **One session went wrong and is not in the table.** The first 1920×1080 session of the
  first sitting delivered its 150 fragments at 15.7 frames a second, and the receipt lag grew
  to a median of 2.6 s. Its decode time was 4.88 ms at the median and 26.53 ms at p95. Every
  frame decoded. It did not recur in the sessions after it and is unexplained.
- The first fragment of a session is a sync frame. The session then delivers the 1.3 to 1.9 s
  of picture recorded since that frame, faster than it was recorded. The feed is level with the
  camera 0.5 to 1.5 s later.
- Live `trun` durations are always 3000 ticks; a gap shows only as a step in `tfdt`, the
  longest seen 193 ms. A client times a frame by its decode time, never by a running sum.
- A live fragment holds one sample, and when that sample is a sync frame the flag is in
  `tfhd` alone (`crates/iris-mp4/src/fragment.rs`); the daemon's reader reports it as
  `starts_with_sync`.
- Three 1920×1080 streams decoded at once, in three runs of 300 frames a stream: 27.2 to
  29.8 frames a second each, every frame decoded but one, which failed with `-12909`. The
  probe's own process used 5.3 to 5.7 % of one core; the system's decoder service was not
  measured.
- The audio feed's init segment is `mp4a` with an AudioSpecificConfig of two bytes; its 400
  frames decoded through `AVAudioConverter` with no error. Frames arrive in bursts, the
  longest gap 176 ms. One session.

### 3.2 Recorded playback through AVPlayer

The probe fetched the playlist with the bearer, made each reference absolute, and gave the
text to AVPlayer; AVPlayer fetched the media itself with the capabilities the daemon had
written into the URIs. It then fetched the played byte ranges again and matched each
sample's time against the frames an `AVPlayerItemVideoOutput` delivered.

| Way the playlist reaches AVPlayer | 1920×1080 | 3840×2160 |
|---|---|---|
| `AVAssetResourceLoaderDelegate` under a custom scheme | plays, both sittings | plays, first sitting |
| A listener on the loopback address | plays, first sitting | plays, both sittings |
| The unsupported header option, for comparison | plays, first sitting | plays, first sitting |

- A media playlist was ready to play in 0.7 to 1.1 s, with no entry in the error log and no
  stall. A first frame came 0.04 to 0.90 s after a seek.
- **Segments whose byte range spans several fragments play, every sample presented.** A segment held
  `prft moof mdat free` three times over. Every source sample was displayed: 406 to 417 samples in
  each of four runs of the first sitting, 325 and 335 in the second, and 795 across an
  `EXT-X-DISCONTINUITY` with a second `EXT-X-MAP`. On macOS 27 this answers open question 1 of
  `06-clients.md` §6: playlists need not map one fragment to a segment. On iOS it is **unverified**
  (§10).
- A recorded fragment's last sample carries the time to the next fragment, so a longer gap
  there shows as a step of 67 to 167 ms on screen. The step is in the recording.
- The resource loader is asked for each playlist twice, and accepts the content type
  `public.m3u-playlist`.
- The camera's multivariant playlist with its audio rendition played with the audio track enabled in
  three runs, its media relayed through a proxy. It was ready in 1.8 to 1.9 s, and a first frame
  came 0.9 to 2.4 s after a seek through that proxy. Every source sample was displayed, 378 to 388
  in a run. Sound against picture was not heard. AVPlayer opened four to five connections at once
  for it. Fetching its media from the daemon directly was not measured.
- Of the media routes only `/api/segments/{id}/file.mp4` reads `Range`. `/keyframe` and
  `/export.mp4` answer a range request with 200 and the whole body, and `AVURLAsset` given
  such a URL fails (`-11850`). Downloaded to a file, both open: `AVAssetImageGenerator`
  made one image from a keyframe in 30 to 88 ms, and `AVAssetReader` read every frame
  inside the edit of a 20 s export.
- An export with two tracks opens with both, the audio at its 90 kHz timescale.
  AVFoundation takes 2112 samples (33 ms) off the audio's start as encoder priming although
  the edit list's media time is 0. One file.

### 3.3 The low-latency playlist

- Over plain HTTP/1.1 AVPlayer plays it and logs `-15410`, "Low Latency: Server must
  support http2 ECN and SACK". How far behind it then runs varied: 10.9 s and 11.7 s in the
  first sitting, at a 9 s offset from live; 4.4 s in the second, with one stall and two
  `-16832` warnings.
- Given through a resource loader under a custom scheme, the same playlist ran at its 1.5 s
  part hold-back, 1.75 to 2.3 s behind, with blocking reloads answered in about half a
  second. Three runs, first sitting.
- At a change of minute in each of those runs AVPlayer logged `-12312` and stalled. Two then
  ran 2.7 s and 3.0 s further behind; the third ended 1.1 s further behind (§9.1).
- The audio playlist is not served low-latency (`13-audio.md` §10.5).

### 3.4 Transport security and Local Network privacy

- Run from a terminal, a program reached the daemon over plain HTTP by address through
  `URLSession`, `URLSessionWebSocketTask`, and AVPlayer whatever its `Info.plist` held. TN3179
  exempts command-line tools run from a terminal, so this shows nothing about an app.
- The same program, as an app bundle started by the system with no Local Network permission,
  failed every request with `NSURLErrorDomain -1009`, "The Internet connection appears to be
  offline". The system log read "Local network prohibited". That is the code of any offline
  failure. One run.
- A block by transport security, and an app that holds the permission, were not observed.

### 3.5 A Rust library under a Swift app

A throwaway crate depended on `iris-core` and `iris-mp4` by path, copied the workspace's lint tables
and release profile as they stand, and exported the fragment reader through UniFFI 0.32.2 in
proc-macro mode. One script built it for five targets, generated the Swift, assembled an XCFramework
and a Swift package, and built an app from an XcodeGen description. Run twice from an empty build
directory, it finished in 129 s and 145 s.

| Product | Built | Ran |
|---|---|---|
| macOS app, arm64 and x86-64 | yes | On arm64: Rust tests, Swift package tests, and app tests pass |
| iOS simulator app, arm64 and x86-64 | yes | On arm64, iOS 26: the same checks pass as a program spawned inside the simulator; `xcodebuild test` never started its test process on this Xcode |
| iOS device app, arm64, unsigned | yes, links | not run |

- `iris-core`, `iris-h265`, `iris-mp4`, and `iris-tls` compile with no change to their source for
  `aarch64-apple-ios`, `aarch64-apple-ios-sim`, and `aarch64-apple-darwin`.
- **`unsafe_code = "forbid"` passes and does not read the generated code.** The expansion
  holds 121 `#[unsafe(no_mangle)]` items, 69 `unsafe impl`, and 11 `unsafe` blocks, and no
  lint reports them. A hand-written `unsafe` block and a hand-written `#[unsafe(no_mangle)]`
  in the same crate are both refused. Clippy with warnings as errors and rustdoc pass.
- With `crate-type = ["lib", "staticlib"]` cargo applies no link-time optimisation: the
  release archive was 29.5 MB. Built as `cargo rustc --crate-type staticlib` it is 6.4 MB.
  The unstripped iOS executable of the test app is 918 KB.
- Cargo does not rebuild when a deployment target changes; linking objects built for a
  later OS than the app's draws a warning for each. A target directory keyed by the
  deployment targets avoids the mix.
- The generated Swift compiles in Swift 6 mode with complete concurrency checking and no warning,
  and fails with four errors under a default of main-actor isolation, which an app target may set.
  It belongs in a separate package target.
- A second copy of the generated Swift in one process, as a test bundle hosted in an app
  would carry, re-registers the callback table on its first call, and the first copy's next
  callback aborts. Shown with a program arranged that way; a hosted test bundle itself did
  not run.
- A record with a secret in it would print it: the generated Swift struct prints every
  field.
- Three things were seen once, and their output was not kept. An app built from a changed Rust
  signature and stale generated Swift passes the link step. It then stops at start with "UniFFI API
  checksum mismatch". The app builds with no Rust toolchain on the path once the XCFramework and the
  generated Swift exist. Under the `panic = "abort"` of the release profile, a panic in Rust ends
  the process.

Cost of one call from Swift, release build, mean of 10,000:

| Call | macOS | iOS simulator |
|---|---:|---:|
| Parse a fragment of 4 KiB passed as `Vec<u8>` | 4.2 to 4.6 µs | 8.2 to 17.0 µs |
| Parse a fragment of 200 KiB passed as `Vec<u8>` | 103 to 143 µs | 114 to 201 µs |
| The same fragments passed as `&[u8]` | 1.6 to 3.1 µs | 1.3 to 2.4 µs |
| The parse alone, inside Rust | 36 to 49 ns | 44 to 72 ns |
| Returning a record of four integers | 0.7 to 1.5 µs | 0.6 to 0.7 µs |

`Vec<u8>` is copied three times on the way in; `&[u8]` is not copied, and Rust reads at the
address Swift holds. Bytes from Rust to Swift are always copied. Cancelling a Swift `Task`
does not stop a Rust `async fn` it awaits.

### 3.6 The live decoder of `iris-client` on the daemon's feeds (2026-11-16)

Each live feed of the test daemon was read for 12 s over the network on the same Mac. The feeds
were the H.265 main and sub streams at a nominal 30 frames a second, and AAC-LC audio at 64 kHz in
one channel.

A scratch program, not in the tree, opened `/api/streams/{camera}/{kind}/live` with the bearer in
the handshake. It handed each binary message, type byte included, to one
`iris_client::live::LiveDecoder` for each feed. For each sample it took the bytes of the message
that the sample names: `len()` bytes from `offset()`. It made these checks:

- A video sample had to walk as NAL units behind four-byte lengths that cover it exactly. Each NAL
  unit had to hold at least the two bytes of its header, with its `forbidden_zero_bit` clear (RFC
  7798 §1.1.4 in §1).
- The first VCL NAL unit of a video sample, of a type below 32, had to be of an IRAP picture, a type
  from 16 to 21, exactly when `is_sync()` was set. RFC 7798 §3.1.1 puts the IRAP types at 16 to 23,
  the last of them `RSV_IRAP_VCL23`.
- The parameter sets (types 32 to 34) inside samples were counted.
- `decode_time()` had to rise from one sample to the next, and the steps larger than the sample's
  duration were counted.

The program then wrote each feed to a file. For video it wrote the parameter sets of the
configuration and every NAL unit as an Annex B stream. For audio it wrote each sample behind an ADTS
header built from the AudioSpecificConfig. ffmpeg 9.0.2 decoded each file. `ffprobe -count_frames`
gave the frame count and the picture size, or the rate and the channels.
`ffmpeg -v error -i FILE -f null -` gave the decode errors.

- Each feed gave exactly one `LiveItem::Config`, from its init segment, and then a sample from
  every fragment after it. There was no refusal of any kind: no `AwaitingSync`, since each
  session's first fragment is a sync frame (as in §3.1), and no other `LiveError`.
- Every sample lay inside its message, and every video sample walked exactly as length-prefixed
  NAL units, its sync flag matching an IRAP picture. No sample carried a parameter set, as
  `hvc1` has it.
- ffmpeg decoded every sample the decoder placed: on every feed the frames decoded equal the
  samples given, with no decode error. The picture size ffmpeg read from the parameter sets
  equals the configuration's width and height on every video feed, and every audio feed decoded
  at 64,000 Hz in one channel, as its configuration says.
- Video `trun` durations were always 3000 ticks. On video feeds `decode_time` stepped past the
  duration at times, the longest step 12,600 ticks (140 ms) more than the duration: a gap shows only
  in `tfdt`, as §3.1 found. Audio durations were always 1440 ticks (1024 samples at 64 kHz), with no
  such step in 12 s.
- Every sample carried a `prft` wall time. On audio feeds it never fell. On video feeds it fell
  between consecutive frames at times, never by more than 1 µs and never on a sync frame. It rose
  by up to about 220 ms at a time across stalls.

The fall comes from two clock readings in the daemon (§9.3). A viewer orders and times frames by
`decode_time()`, as §3.1 says, and treats the wall time as a label.

### 3.7 The binding at the deployment targets (2026-11-16 and 2026-11-22)

Throwaway programs on the test machine, none of them in the tree, gave these findings on
2026-11-16. Three were run again on 2026-11-22 with Rust 1.99.1, Swift 6.4, and Xcode 27.0,
because a decision of §4 rests on each and no check of the tree shows it. Their records give the
command and the output that settles them. One finding is of 2026-11-22 alone and says so. Each
other finding is a dated observation of 2026-11-16, **unverified** beyond it.

- **What crossed.** A crate over `iris-client` exported three things through UniFFI 0.32.2 under
  the workspace's lints: the origin, the camera list's request with its rule for what to read of
  an answer, and the camera list's check. Clippy with warnings as errors and rustdoc passed. Each
  argument lifted by value took one `expect` of `needless_pass_by_value`, and a record argument
  could be borrowed. With the `cli` feature of `uniffi` off, the crate checked with Rust 1.90.0,
  below the workspace's 1.92.
- **Deployment targets.** Built with `IPHONEOS_DEPLOYMENT_TARGET` and `MACOSX_DEPLOYMENT_TARGET`
  at 27.0, each of the five archives held objects whose `LC_BUILD_VERSION` names iOS, the iOS
  simulator, or macOS with a minimum of 27.0.
- **Generated records.** With `generate_immutable_records` in the crate's `uniffi.toml`, the
  fields of a generated record are `let`.
- **What UniFFI refuses to export (run again).** With `uniffi` 0.32.2, `cargo check` built a crate
  with a function that takes `&[u8]` and a method that takes `self: &Arc<Self>`. It refused each
  of these exports, added to that crate one at a time:
  - an argument of type `Option<&[u8]>`: "the trait bound `&[u8]: Lift<UniFfiTag>` is not
    satisfied";
  - a return of `usize`: "the trait bound `usize: LowerReturn<UniFfiTag>` is not satisfied";
  - a return of `i128` and a return of the tuple `(u8, u8)`, each with that message for its type;
  - a return of `impl Iterator<Item = u8>`: "`impl Trait` is not allowed in paths".
- **A name that collides (run again).** A crate exported one enum named `Method` and one named
  `Verb`. Its own generator wrote the Swift, which compiled as a module. A file that imports that
  module and Foundation compiled with a value of type `Verb` (`swiftc -typecheck`). With a value
  of type `Method` the compiler stopped: "'Method' is ambiguous for type lookup in this context".
  It named two candidates: the generated enum, and `Method` of the Objective-C runtime
  (`objc/runtime.h`).
- **The C module's name (2026-11-22).** The generated Swift imports the C module under the crate's
  name with `FFI` appended. It compiled only when the generator wrote the module map under that
  name (`--module-name`).
- **The package.** A Swift package with the platforms `.iOS("27.0")` and `.macOS("27.0")` around
  the XCFramework passed `swift test` on macOS. With tools version 6.2,
  `.treatAllWarnings(as: .error)` turned a warning of a target into an error.
- **The app.** An app generated by XcodeGen built for macOS, for the iOS simulator (arm64 and
  x86-64 in Release), and for an unsigned iOS device. Its settings file included an absent
  `Signing.local.xcconfig` through `#include?` without an error. The macOS app built that way
  carried no `CFBundleIdentifier`.
- **A program in the simulator.** `swift build --triple arm64-apple-ios27.0-simulator` built a
  program over the package, and `xcrun simctl spawn` ran it in an iOS 27.0 simulator. Environment
  variables reached it under the `SIMCTL_CHILD_` prefix. The Keychain refused it with
  `errSecMissingEntitlement` (-34018). The Keychain allowed it once an application identifier and
  the same keychain access group were linked into the section `__TEXT,__entitlements`, as Xcode
  does for a simulator build. An item was then added, read back, and deleted. An ad hoc signature
  with the same entitlements was refused at spawn ("Security policy issue"). No decision of §4
  rests on a program in the simulator.
- **The data protection keychain on macOS (run again).** A program signed ad hoc, with no team,
  added one generic password and deleted it. `codesign -dvv` read "Signature=adhoc" and
  "TeamIdentifier=not set" for it. Without `kSecUseDataProtectionKeychain`, `SecItemAdd` returned
  0, and a lookup after the delete returned -25300, which is no such item. With
  `kSecUseDataProtectionKeychain`, `SecItemAdd` returned -34018, `errSecMissingEntitlement`. A
  Swift Testing test that `swift test` ran got the same -34018 for the same query.
- **Tests in a simulator.** `xcodebuild test` on an iOS 27.0 simulator did not start its test
  process within five minutes. It stopped at "DTServiceHubClient failed to bless service hub", as
  it did for iOS 26 in §3.5. No decision of §4 needs it shown again.

### 3.8 A WebSocket task at the limits of a live session (2026-11-29)

Two programs ran on macOS 27.0, built with `swiftc -O -parse-as-library` of Xcode 27.0
(27A5209h). Each opened a `URLSessionWebSocketTask` of an ephemeral session to a server on the
loopback, with a bearer in `Authorization` on its request, and printed what `receive()` gave. The
first server was an `NWListener` with `NWProtocolWebSocket`. The second was a plain TCP listener
that answered the request of the handshake with a status line. The programs are not in the tree.

| What the server did | What the task gave |
|---|---|
| Nothing asked of it: the task was read as made | `maximumMessageSize` was 1,048,576 |
| Sent a binary message of 16,777,217 bytes, with the limit of the task set to that | `.data` of 16,777,217 bytes |
| Sent one of 16,777,218 bytes, with the same limit | `receive()` threw `NSPOSIXErrorDomain` 40, and `closeCode` stayed 0 |
| Sent one of 1,048,577 bytes, with no limit set | The same error 40 |
| Sent a message of three bytes and closed with code 1009 | `.data` of three bytes, then `NSPOSIXErrorDomain` 57 with `closeCode` 1009 |
| Closed with code 1000 | `NSPOSIXErrorDomain` 57 with `closeCode` 1000 |
| Sent three bytes and dropped the connection | `.data`, then `NSPOSIXErrorDomain` 57 with `closeCode` 0 |
| Sent a text message | `.string` |
| Read the headers of the handshake | `Authorization` held the bearer |
| Answered the handshake with 404, with 401, and with 200 | `receive()` threw `NSURLErrorDomain` -1011 within 5 ms, and the response of the task held the status. A body, and a connection left open, changed nothing |
| Answered the handshake with 301 and a `Location` on a port where nothing listens | `receive()` threw `NSURLErrorDomain` -1004: the task had followed the redirect |
| Did not listen | `NSURLErrorDomain` -1004 |

One case of the first program showed nothing of the task. When the `NWProtocolWebSocket` listener
rejected a handshake, `receive()` had not returned after eight seconds. A status line from the
plain listener ended it at once, so the wait was that listener's way of rejecting.

These are observations of one day on one system. Each is **unverified** on iOS.

### 3.9 A live feed drawn through a receiver (2026-11-29)

A probe ran the live transport, the feed, and the live decoder of the tree against the test
daemon, on macOS 27.0 with Xcode 27.0 (27A5209h). It ran twice: as a test of the Swift package,
with a display layer that is in no window, and inside the signed Mac app, with its layers in a
window. The streams were a test camera's sub stream, 1920×1080 at 30 frames a second, and its
main stream, 3840×2160 at the same rate. The probe is not in the tree. It printed counts and
times alone.

It built each sample as §4 designs. The format description came from the parameter sets with a
NAL length of four bytes (`CMVideoFormatDescription(hevcParameterSets:nalUnitHeaderLength:)`). A
`CMBlockBuffer` was made over the bytes of the message
(`CMBlockBufferCreateWithMemoryBlock` with `kCFAllocatorNull` and a block source that holds the
message). A `CMSampleBuffer` of one sample took the decode time as its presentation time, and
`kCMSampleAttachmentKey_NotSync` when the sample was no sync sample. `CMReadySampleBuffer`
wrapped it with `init(unsafeBuffer:)`. The receiver came from a render synchronizer with
`sampleBufferReceiver(adding:)`.

| Question | What the probe showed |
|---|---|
| Does a renderer made by itself take samples? | No. The first enqueue raised an exception: "An AVSampleBufferDisplayLayer or video target must be added to the AVSampleBufferVideoRenderer prior to enqueueing sample buffers." Every run below used the `sampleBufferRenderer` of an `AVSampleBufferDisplayLayer` |
| Does the receiver take the samples of a feed? | Yes. In eight sessions of 12 s, each of 360 to 412 samples gave `.enqueued`. The performance metrics of the renderer counted each, with none dropped and none corrupted |
| Is a picture displayed? | With the layer in a window, `displayedPixelBuffer()` gave a buffer of the size of the stream, 1920×1080 or 3840×2160, after some seconds. With the layer in no window it gave none. A person who looked at four tiles in the window saw live pictures that moved |
| Frames enqueued for immediate display (`enqueueImmediately`, with `kCMSampleAttachmentKey_DisplayImmediately`, and no rate set) | 4 tiles and then 16 tiles of 1920×1080 in a window, 25 s each: 30 frames a second for each tile, and none dropped |
| Frames timed by the synchronizer (rate 1 from the time of the first frame, `enqueue(_:)`, no hold) | One tile of 3840×2160: 37 of 765 frames dropped. Six tiles of 1920×1080: 180 of 4649 dropped. A frame that arrives after its time is dropped, and 4 to 5 % did |
| How long does `enqueue(_:)` wait? | 0.02 to 0.04 ms at the mean: the renderer was never seen to make a feed wait |
| Does the sample buffer hold the bytes of the message? | The data pointer of each block buffer was the address of the `NSData` that the message was bridged to, plus the offset of the sample. A separate check on the same date read the address of a `Data` of 200,000 bytes, of a slice of one, and of one made from an `NSData`: the bridge kept each. It moved a `Data` of ten bytes, which the value holds inline. What the renderer does with the bytes after that was not seen |
| How does a session open? | With a sync frame, then 0.27 to 1.90 s of media in 10 to 80 ms: 8 to 57 frames. §3.1 saw 1.3 to 1.9 s |
| How evenly do frames arrive after that? | Against the least lag of the session, the lag was 25 to 45 ms at the median and 223 to 371 ms at the 95th percentile. The longest gap between two frames was 270 to 537 ms |
| Does the audio renderer take the sound? | The format description was made from the `AudioSpecificConfig` of two bytes as its magic cookie (AAC at 64 kHz in one channel), and 785 frames in 12 s gave `.enqueued`, with the renderer muted. The longest gap between two frames was 240 ms |
| Do both receivers work under one synchronizer? | One synchronizer gave the receiver of the video renderer and that of the audio renderer. In 12 s the first took 369 samples and the second 753, at rate 1. Nothing was heard: the renderer was muted |

On the same date the probe ran inside the signed app on an iPhone, with its layers in the window
of the app and frames enqueued for immediate display unless said otherwise. It was launched with
`xcrun devicectl device process launch --console`, which carried what it printed.

| Question | What the probe showed on the iPhone |
|---|---|
| How many streams at once? | 6, then 9, then 16 tiles of 1920×1080, 25 s each: 30 frames a second for each tile, and none dropped. `displayedPixelBuffer()` gave a buffer of 1920×1080 |
| The main stream | One tile of 3840×2160: 30 frames a second and none dropped, enqueued for immediate display and also timed by the synchronizer. The timed runs on the Mac dropped 4 to 5 %; this one dropped none in 25 s |
| What does the background do? | `devicectl` put another app in front for 35 s and then this one again. The scene went inactive, to the background, and back to active. Every session had ended, failed with "Software caused connection abort". The feeds connected again by the policy, each fresh session flushed its receiver, and four tiles returned to 30 frames a second with none dropped. No enqueue gave `cancelledDueToFlushRequiredToResume` |
| Is a picture seen? | A person who looked at six tiles on the iPhone saw live pictures that moved |

Nothing was heard on either device: the audio renderer ran muted, on the Mac alone.

One answer of a receiver could not be made by hand. A program built with the SDK of Xcode 27.0
(27A5209h) made a value of `EnqueueResult.cancelledDueToFlushRequiredToResume`, with an error
and with none, and stopped with a segmentation fault where the value was released. It ran on
macOS 27.3 (26C5035r), a later system than the SDK. Each other case was made and matched in the
same program. So no test hands a view that answer, and no run met it.

### 3.10 Recorded playback through what the tree builds (2026-11-29)

The app was built by `just apple-mac` and by `just apple-device` with a probe that is not in the
tree. It ran on the test Mac and on an iPhone against the test daemon, over plain HTTP at a
private address. The probe fetched a window of a test camera through `RecordingLoader`, held its
selection in `PlaylistLoader`, and gave an `AVPlayer` the entry under the scheme of the app. The
player fetched the media from the daemon itself. The windows were the last 15 minutes and the
last hour: a main stream of 3840×2160 with its AAC sound, and a sub stream of 1920×1080. The
player was muted. The probe printed counts and times alone.

| Question | Mac | iPhone |
|---|---|---|
| Does the entry play through the loader, with media from the daemon directly? | The item was ready 0.4 to 1.1 s after it was set, in four runs, with no event in its error log | Ready after 0.2 and 0.5 s, in two runs, with no event in its error log |
| Does the multivariant playlist that `iris-client` builds play both? | The item had a video track and a sound track, both enabled, at 3840×2160 | The same |
| Is the position of the player the sum of the fragments' ticks? | The duration of the item was 1 ms under the sum for 15 minutes, and equal for an hour. After each of 40 seeks with no tolerance the position was the target, and mapped back to the wall time asked | 1 ms under for 15 minutes. The same at 20 seeks |
| How long does a seek with no tolerance take? | 0.49 to 1.9 s on the main stream, 0.10 to 0.29 s on the sub stream | 0.85 to 2.2 s on the main stream, 0.21 to 0.32 s on the sub stream |
| And a seek with half a second of tolerance each way? | 0.10 to 0.69 s on the main stream, and it landed within the half second | 0.33 to 0.68 s, and it landed half a second before the target |
| And a seek with any tolerance? | 0.05 to 0.51 s, and it landed up to 6.0 s before the target | 0.05 to 0.37 s, up to 4.5 s before |
| Does it play? | In 10 s of the clock the position moved 9.7 to 10.0 s, with no stall and no dropped frame | 10.0 and 10.6 s, with none |
| What does transport security do to the player's own requests in an app? | Nothing was refused | Nothing was refused: the exceptions of the app (§4) cover the media |

The three or four requests of a window and their checks took 25 to 200 ms. The playlist of 15
minutes was 56 KiB. Nothing was seen or heard in these runs. No run changed the bearer or
stopped the daemon during playback, so what the item reports then is **unverified**. Whether
every sample is presented, which §3.2 counted on a Mac, was not counted.

In the SDK of 27.0 the synchronous `accessLog()` and `errorLog()` of a player item, and the
pixel-buffer calls of `AVPlayerItemVideoOutput` that §3.2 used, are deprecated. The probe read
the logs through `fetchAccessLog` and `fetchErrorLog`, and used no video output.

## 4. Decisions and what settles each

| Decision | Basis | Check |
|---|---|---|
| The interface and all decode and display are Swift, in one SwiftUI target for iOS and macOS | Hardware HEVC is reached through AVFoundation and VideoToolbox; from Rust every such call is `unsafe` | §3.5 built a macOS app, an iOS simulator app, and an unsigned iOS device app from one XcodeGen description, each over a Rust library. The app of §11 is a SwiftUI interface in one target, built and signed for both platforms. It decodes nothing. Display on either platform is **unverified** |
| The rules a viewer applies are in the Rust library crate `iris-client`. The Linux viewer uses it, and the Apple viewer takes it under UniFFI | One implementation of answer validation, playlist rewriting, the timeline, and fragment parsing; rule 8's fuzz targets come with it | §3.5 put `iris-core` and `iris-mp4` under a Swift app through UniFFI. The Linux viewer uses every part of `iris-client` but the live decoder (§5), with its transport in `iris-transport` (`crates/iris-gui/Cargo.toml`). The binding `iris-ffi` exports the origin of `iris-client` through UniFFI, with tests that call it from Rust (§11). `iris-client` in a Swift app is **unverified** |
| A binding crate `iris-ffi` is the one place generated `unsafe` lives, and holds no hand-written `unsafe` | The code that UniFFI generates contains `unsafe` (§3.5). `STANDARDS.md` §6 says: "`unsafe` is forbidden. If a need appears, it goes in its own crate with a `SAFETY:` comment and a benchmark that justifies it." | §3.5: `forbid` refuses hand-written `unsafe` in such a crate and does not read the generated code, a dated observation. The crate `iris-ffi` builds under that lint with the scaffolding of UniFFI in it (§11). `STANDARDS.md` §6 names the crate beside the one hand-written need for `unsafe`, in the vendored retina |
| `iris-client` does no input or output: it builds requests and checks answers, and Swift's `URLSession` carries them | The media is fetched by AVPlayer whatever the library does; a background `URLSession` finishes a download after the app is suspended; the bearer stays out of Rust; the crate keeps no C dependency | §3.1 read the live feed and §3.2 the playlists through `URLSession`; `cargo tree` lists no networking, TLS, or C crate under `iris-client` (§11); background downloads **unverified** |
| The Linux viewer's transport is Rust, in the crate `iris-transport`, which depends on `iris-client` | The Linux viewer has no `URLSession`. The request builders and the answer checks stay in `iris-client`, where a Swift transport would use the same ones, and `iris-client` keeps one concern, the rules (`STANDARDS.md` §4) | On 2026-11-18 `cargo tree --locked --workspace -i iris-transport` listed `iris-gui` alone. The transport against a daemon is **unverified** in this document: its tests run against fixture servers and loopback WebSockets in the same crate (§11) |
| A plain-HTTP origin is accepted only for a host on the loopback or at an address in a private or shared range. The app says that the bearer and the video travel unencrypted there. An `https` origin is verified by the system's trust | The Linux viewer refuses plain HTTP off the loopback without `--allow-insecure-http`; the Apple viewer is for the daemon's network or a tunnel to it | RFC 1918 §3 and RFC 6598 §7 give the ranges (§1), and `PlainHttp::PrivateAddresses` admits them (`crates/iris-client/src/origin.rs`). That a tunnel or an overlay network numbers its peers from `100.64/10` is **unverified**: no source is recorded for it. RFC 6598 §1 says of that range: "Shared Address Space can only be used in Service Provider networks or on routing equipment that is able to do address translation across router interfaces when the addresses are identical on two different interfaces." By that text an address in the range can be a host in a service provider's network, and the policy would send it the bearer and the video unencrypted. The app's statement and the system's trust are **unverified** |
| A reverse proxy under a private certificate authority is outside the first client | AVPlayer fetches media itself and takes no trust from the app (§2) | **unverified**; it would need the resource loader to carry the media |
| Live picture: WebSocket, `iris_client::live::LiveDecoder` over the daemon's fragment reader, `CMSampleBuffer`, `AVSampleBufferVideoRenderer` | The feed is one sample per fragment; the hardware decoder takes it as it is | §3.1 for decode. §3.6 ran every live feed of the test daemon through `LiveDecoder`, and ffmpeg decoded each sample it placed. The fuzz target `live_sample` runs the decoder on arbitrary bytes. §3.9 drew feeds through the receiver of a display layer's renderer, in a window on a Mac and in the app on an iPhone, and a person saw the pictures move on both |
| A frame is timed by its `tfdt` decode time | Live durations are constant and gaps show only in `tfdt` | §3.1, and §3.6 through `LiveDecoder`, both dated observations |
| The format description comes from the three parameter sets of `hvcC`, which `iris_mp4::decoder_config` reads and checks; a length size other than four bytes is refused | `CMFormatDescription.h`; the daemon writes four (`third_party/retina/src/codec/h265/record.rs`), and `iris_mp4::decoder_config::parse_hvcc` refuses any other | §3.1 |
| The readers of `hvcC` and of `esds` are in `iris-mp4`. `LiveDecoder` uses both, and the replay server uses the `hvcC` reader | Each reads a decoder configuration, and each reader faces the network (rule 8) | `DecoderConfig::parse` read the test daemon's init segments (§11). ffmpeg decoded the daemon's samples by the parameter sets and the AudioSpecificConfig that it gave (§3.6). It also read an `hev1` and an `mp4a` init segment that ffmpeg wrote (§11). The fuzz target `decoder_config` runs both readers |
| A live message crosses into Rust as `&[u8]` without a copy, which UniFFI allows in argument position alone (§3.7). A sample comes back as an offset and a length into the message Swift holds. A value in an `Option` or in a record is copied, as the body of an answer is (the body row below) | No copy in, and nothing but a small record out | The record is `iris_client::live::LiveSample`, whose `offset()` counts from the first byte of the message (`crates/iris-client/src/live/decoder.rs`). That `&[u8]` crosses without a copy, at 1.3 to 3.1 µs a frame, is a dated observation of §3.5, **unverified** beyond it |
| The view shows the frames a session opens with as they arrive, and holds no rule that hides them | A session opens with up to 1.9 s of media since the last sync frame, and all of it arrives in under 0.1 s (§3.9). Shown on arrival, those frames pass in a few refreshes of the display. A rule that hid them until the session is level with the camera would add state to every view for that tenth of a second | §3.9 measured how eight sessions opened: 0.27 to 1.90 s of media in 10 to 80 ms. That a person sees no fast run at the start of a session is **unverified**: no one watched the runs of §3.9 for it |
| A view without sound shows each frame as it decodes | `13-audio.md` §10.4 holds the picture only once the audio feed delivers; the Linux viewer does the same | §3.9: frames enqueued for immediate display were all taken and none was dropped, with 16 tiles in a window on a Mac. Frames timed by the synchronizer with no hold lost 4 to 5 % as late. Receipt is uneven (§3.1, §3.9), and one player in §2 added a hold for that reason. A person who watched six tiles on an iPhone and four on a Mac, shown on arrival, kept this way for views without sound. No measure of how evenly a picture moves is recorded |
| Live sound: the audio feed goes into `AVSampleBufferAudioRenderer` through a receiver. One `AVSampleBufferRenderSynchronizer` gives that receiver and the video renderer's, each with `sampleBufferReceiver(adding:)`. `iris_client::sound_clock` places sound against picture by the rule of `13-audio.md` §10.4 | The SDK's guidance (§1). For Swift from 27 the synchronizer's `addRenderer:` and the audio renderer's `enqueue` and `flush` are deprecated in favor of the receivers (§1). The Linux viewer and the Apple viewer place sound by one rule | decode in §3.1. The Linux viewer places its feeds through `iris_client::sound_clock` (`crates/iris-gui/src/sound.rs`). §3.9 gave one synchronizer the receivers of both renderers on a Mac, and each took its samples, muted. The sink of the sound takes its receiver from the synchronizer of the sink of the picture, and the focused view plays the sound behind a button (§11). A person heard it on an iPhone and on a Mac (§11). How far the sound is from its picture is **unverified**. So is the route the header names through `addReceiver(_:)`, which neither SDK's interface declares |
| On a lost decoder, which the receiver's `enqueue` result reports (`cancelledDueToFlushRequiredToResume`, §1), the view flushes the receiver and opens a fresh session | A session opens at a sync frame; waiting in the running one may take a whole group of pictures | §3.9: after 35 s in the background on an iPhone every session had failed, the feeds connected again, each fresh session flushed its receiver, and the pictures returned. No enqueue reported a lost decoder in that run, so the report itself is **unverified** |
| The grid plays sub streams, one decoder per visible tile, up to sixteen tiles at once. A focused camera plays its main stream alone. Nothing plays while the scene of the app is in the background | §2; a tile's decoder is released when it leaves the screen | §3.9 drew 16 streams of 1920×1080 at once in a window on a Mac, each at 30 frames a second with none dropped, and 16 in the app on an iPhone at the same rate. Neither run met a ceiling |
| Recorded playback: the client fetches playlists with the bearer, `iris-client` checks and rewrites them, and an `AVAssetResourceLoaderDelegate` hands them to AVPlayer | The bearer cannot ride on AVPlayer's requests (§1); the media URIs carry capabilities | §3.2, whose probe made the references absolute itself. `iris_client::playback` gives each playlist body the name a player requests (`crates/iris-client/src/playback.rs`). §3.10 played the playlists that `iris_client::vod` rewrites, through the loader of the tree, on a Mac and on an iPhone |
| Playback of a main stream with recorded audio plays its sound, through a multivariant playlist that `iris_client::vod` builds, as the Linux viewer's playback does | `crates/iris-client/src/vod.rs` builds it and names its two media playlists | §3.2 played the daemon's multivariant playlist through a proxy. §3.10 played the playlist that `iris_client::vod` builds, with direct media and both tracks enabled, muted. Sound against picture is **unverified** |
| A client plays one recorded window at a time | §3.2: four to five connections for one playlist with audio, against the daemon's bound on streaming media answers shared by every client | **unverified** against that bound |
| The unsupported header option is not used | Apple's statement (§1) | the statement; §3.2 shows the supported way suffices |
| Position maps to wall time through `#IRIS-FRAGMENT`, read by `iris_client::vod` and mapped by `iris_client::timeline_model` | RFC 8216 §4.1; a recorded playlist carries no `EXT-X-PROGRAM-DATE-TIME` | The Linux viewer seeks and draws its playhead through the model (`crates/iris-gui/src/timeline.rs`, `crates/iris-gui/src/playback.rs`). §3.10: the duration of an item was within 1 ms of the sum of the fragments' ticks, and a position after a seek with no tolerance was its target |
| A keyframe or an export is downloaded to a file before it is opened | Those routes read no `Range` | §3.2, a dated observation. In the daemon only the route of a recording file reads the `Range` header (`crates/iris-api/src/segments.rs`) |
| The app does not play the low-latency playlist, which is outside this design (§6) | §3.3: 4 to 12 s behind over HTTP/1.1, a stall at each change of minute, and no sound | draft-22 Appendix B.1, whose low-latency delivery is over HTTP/2 or HTTP/3 where the daemon serves HTTP/1.1 (§1), and RFC 8216 §6.2.1, which the renaming at each minute breaks (§9.1); §3.3's figures are dated observations |
| The app declares `NSAllowsLocalNetworking`, the address ranges of RFC 1918 §3 and RFC 6598 §7 as exceptions, and `NSLocalNetworkUsageDescription`. A tunnel that numbers its peers outside those ranges needs an `https` origin or a change of the policy of `iris-client`: `PlainHttp::PrivateAddresses` refuses plain HTTP to such an address whatever the exceptions name | §1 | The plist of the built app holds the keys (§11). On 2026-11-22 the app loaded the camera list from a plain-HTTP origin at an address of RFC 1918, on an iPhone and on a Mac (§11). A load at an address of the shared range is **unverified** in an app. That tunnels and overlay networks number their peers from those ranges is **unverified** too: no source is recorded for it. RFC 6598 §1 keeps the shared range to service provider networks and to equipment that translates addresses (the plain-HTTP row above) |
| The bearer is kept in the Keychain, passed as an argument, and never placed in a UniFFI record | §3.5: a generated Swift struct prints its fields | §3.5 for the hazard. The store makes its queries over a fake layer in its tests (§11). In the signed app, on an iPhone and on a Mac, a bearer that was handed over was saved. The app remembers an origin only once the save succeeds, and it then listed the cameras (§11). A bearer read back at a later launch is **unverified** |
| The deployment targets are iOS 27 and macOS 27 | The receiver that replaces the renderer's `enqueue` and `flush` for Swift starts there. It reports a lost decoder and a failed decode in its results (§1). So one code path serves both platforms, and nothing that path calls is deprecated there. The renderer's `requiresFlushToResumeDecoding`, its notification, and `AVSampleBufferVideoRendererDidFailToDecodeNotification`, which the SDKs deprecate for Swift from 27, are not used. A build is for the builder's devices (§6) | The SDKs' declarations (§1); §3 ran on macOS 27; iOS 27 **unverified** |
| Samples are enqueued through the receiver a render synchronizer gives for the renderer, each as a `CMReadySampleBuffer<CMSampleBuffer.DynamicContent>` made over the sample's range of the message (§1) | §1 | §3.9 enqueued each sample that way on a Mac, over a block buffer that points into the message. The renderer is that of a display layer: one made by itself takes no sample (§3.9). What the renderer does with the bytes after that is listed in §10 |
| The XCFramework is built by `cargo rustc --crate-type staticlib` for five targets and wrapped in a Swift package; the Xcode project is generated from a description | §3.5 | `iris-tools apple ffi` builds the library that way and assembles the XCFramework, and the Swift package `apple/IrisKit` wraps it (§11). `apple/project.yml` is that description, and `iris-tools apple check` writes the project from it and builds the app (§11) |
| Signing identifiers stay in a file git ignores | Rule 9 keeps a team and a bundle identifier out of the tree | The builds of §11 are signed for macOS and for iOS with the team and the identifier of that file, and git tracks neither. §11 records one installed and launched on an iPhone |
| The generated Swift is a separate package target, and Swift tests are not hosted in the app | §3.5: the generated Swift fails to compile under a default of main-actor isolation, and a second copy of it in one process aborts | `apple/IrisKit/Package.swift` makes the generated Swift the target `IrisFFI`, and `swift test` runs the tests of the package outside any app (§11). The two hazards are dated observations of §3.5, the second from a program arranged to hold two copies |
| The interface of `iris-client` is synchronous | The crate does no input or output, so the cancellation gap of §3.5 does not arise | `git grep async crates/iris-client` finds nothing, and the crate depends on no async runtime (`crates/iris-client/Cargo.toml`). The gap is a dated observation of §3.5 |
| The Swift tree sits outside `crates/`; its build steps are `iris-tools` subcommands behind one-line `just` recipes | Every directory under `crates/` is a package of the Cargo workspace (`Cargo.toml`), and a Swift tree is not a Cargo package. `AGENTS.md`: "Implement project-owned tools and automation in Rust." | The `doc` recipe is built that way (`crates/iris-tools/src/doc.rs`). `just apple-ffi` is such a recipe over `iris-tools apple ffi` (§11). `just apple-check` and `just apple-signing` are two more, over the hand-written Swift of `apple/` (§11) |
| The binding exports a part of `iris-client` together with the Swift that first calls it and a Swift test that calls it. The app shell brings the origin, the camera list's request with its rule for what to read of an answer, and the camera list's check. The live views bring the live decoder and the sound clock. Playback brings the playback selection and the timeline | §5 bounds what the binding wraps. An export that no Swift calls is checked against nothing but its author's reading (rule 11). Every export joins the checksums that a stale build fails on (§3.5) | Each export of `iris-ffi` has a Swift test in `apple/IrisKit/Tests/IrisFFITests/` (§11). The connection of the app calls the origin, the request of the camera list, and its check (§11). The live URL, the live decoder, and the reconnect policy are exported, and Swift tests call each (§11). The feed and the picture of a live view call them (§11). The sound clock is exported, and Swift tests call it (§11). The pairing of a view with sound calls it (§11). Of a recording, the time window, the requests and checks of the segments, of the events, and of the VOD playlist, the playback selection, and the timeline are exported, and Swift tests call each (§11). The loader of a recording and the model of playback call them (§11). The media time of a fragment does not cross: it is the decode time of the sample, since the encoder of `iris-mp4` writes one value into the `prft` and the `tfdt` of a fragment (`crates/iris-mp4/src/fragment.rs`) |
| A shape that is wrong for Rust too is fixed in `iris-client`. A shape that is only foreign to UniFFI is adapted in `iris-ffi`, in the change that brings the Swift that first calls it. For the app shell the binding adapts three. `Answer<'_>` crosses as a record of its head and the body. A URL crosses as its text. The wait for an answer, a `Duration`, crosses as the duration of UniFFI, which is a `TimeInterval` in Swift | UniFFI 0.32.2 refuses `usize`, `i128`, a tuple, `impl Iterator`, and `Option<&[u8]>` at compile time (§3.7). A record holds owned values. Rust lets no crate declare a method on a type of another crate. The Swift generator of UniFFI gives a duration the type `TimeInterval` (`uniffi_bindgen` 0.32.2, `DurationHelper.swift`) | §3.7 for the refusals, and the source of `uniffi_bindgen` 0.32.2, read on 2026-11-22, for the duration. The tests of `crates/iris-ffi/src/request.rs` read the URL as text and the wait as a `Duration` from Rust, and make the `Answer` of `iris-client` from the record of a head (§11). The Swift tests read the URL as a `String` and the wait as 30, and hand a head over as a record (§11) |
| The body of an answer crosses as `Option<Vec<u8>>`, copied | `&[u8]` crosses only in argument position, and not inside an `Option` (§3.7). The byte limit of a call bounds its body. A call that passed 200 KiB as `Vec<u8>` took 103 to 143 µs on macOS (§3.5). The check of a VOD playlist took 4 ms for a body of 1 MiB, 29 ms for 16 MiB, and 114 ms for 63 MiB at the most. A body handed back out took up to 2 ms, 22 ms, and 77 ms (§11) | §3.5, a dated observation. The tests of `crates/iris-ffi/src/origin.rs` hand the check a body and no body, and the Swift tests hand it `Data` and `nil` (§11). The cost for the body of a camera list is **unverified** |
| The binding exports the check of a call, never its validator. Each enum it exports is exhaustive. An enum of `iris-client` marked `#[non_exhaustive]` crosses through an enum that the binding declares, converted by a `match` with an arm for any later variant. The method of a request is such an enum, with no variant to fall back to. It crosses as the name a request line gives it, which the `Display` of `Method` writes | The check of the camera list runs its validator after its other rules (`crates/iris-client/src/api/answer.rs`). UniFFI lowers a non-exhaustive enum with an arm that panics: "Unexpected variant in non-exhaustive enum" (`uniffi_macros` 0.32.2, `enum_.rs` and `error.rs`). Under the `panic = "abort"` of the release profile, a panic ends the process (§3.5) | The source of `uniffi_macros` 0.32.2, read on 2026-11-22. A test of `crates/iris-ffi/src/request.rs` reads the method as `GET` (§11). The tests of `crates/iris-ffi/src/error.rs` convert an `ApiError` by a `match` with an arm for any other variant. The Swift tests catch each variant of the refusal with its text (§11) |
| No name the binding exports collides with a type of Foundation, SwiftUI, AVFoundation, or the Objective-C runtime. A name that would collide is changed in the binding. The method of a request crosses as a string (the row above), so the binding exports no type named `Method` | §3.7: an exported `Method` is ambiguous beside Foundation | §3.7 for `Method`. A Swift test names every exported type in a file that imports Foundation (§11). The app's views import SwiftUI beside the binding and compile (§11). Beside AVFoundation the names are **unverified**: no Swift of the tree imports it |
| The binding parses an origin under `PlainHttp::PrivateAddresses` and exports no policy | The plain-HTTP row above is the policy of the app | The tests of `crates/iris-ffi/src/origin.rs` (§11) |
| The bearer stays in Swift: the transport sets `Authorization`, and no function of the binding takes the bearer | The bearer row above; `iris-client` does no input or output (§5) | No function of `iris-ffi` takes a bearer (`crates/iris-ffi/src/origin.rs`). A test of the Swift transport reads `Authorization: Bearer` with the token at a fixture (§11) |
| The bearer is a generic password in the data protection keychain (`kSecUseDataProtectionKeychain`), on macOS as on iOS. Its service is `irisd API bearer` and its account is the URL of the origin, so a bearer belongs to its origin. Its data is readable only while the device is unlocked, and it moves to no other device (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, not synchronizable). The app declares the keychain access group `$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)` in its entitlements, so that its signed macOS build carries the application identifier that keychain asks for. The logic of the store is tested over an injected layer of the four `SecItem` calls | `SecItem.h` of the macOS 27.0 SDK: `kSecUseDataProtectionKeychain` lets `kSecAttrAccessGroup` and `kSecAttrAccessible` apply on macOS. By the same header, the access groups of an application come from its `application-identifier` and `keychain-access-groups` entitlements. Every build is signed with a team (the signing row below). An ad hoc signed program and a `swift test` binary are refused (§3.7) | §3.7 for the refusals, which a test of the store repeats in the test binary. The tests of `KeychainTests.swift` read each query over a fake layer (§11). A save in the signed app ran on an iPhone and on a Mac (§11). The read at a later launch is **unverified** there |
| The app tells refusals apart by these signals. `NSURLErrorAppTransportSecurityRequiresSecureConnection` (-1022) is a block by transport security. The codes -1001, -1003, -1004, -1005, and -1006 are a daemon that does not answer. The code -1200 is a secure connection that failed, and the codes -1201 to -1204 are a certificate the system does not trust. A 401 is a refused bearer. Another refused status shows the message of the daemon, and any other refusal shows the text of `iris-client` | `NSURLError.h` of the macOS 27.0 SDK gives each code its name | The header for the codes. The tests of `RefusalTests.swift` map each code to its refusal and read the message and the advice of each (§11). What a person sees in the app is **unverified** |
| On `NSURLErrorNotConnectedToInternet` (-1009) an `NWConnection` probes the host and port of the origin. It waits through its `waiting` states, while the app says it is waiting to reach the local network. When the probe is ready, the request runs once more. When the probe fails, the app is offline. The probe ends with the wait that `iris-client` gives the call for its answer, 30 s for the camera list (`READ_IDLE`). Its last unsatisfied reason then decides: `localNetworkDenied` is a Local Network denial, and any other is offline. The wait leaves a person time to answer the alert. A person who turned access off earlier is told where to turn it on, and the probe goes on by itself once they do | §3.4: a denial carries the code of any offline failure. `path.h` of the Network framework has `nw_path_unsatisfied_reason_local_network_denied`: "The user has disabled local network access". `connection.h` says of the waiting state: "The connection is waiting for a usable network before re-attempting". TN3179 says the system "may deny the operation immediately, before the user has responded to the alert". It says that, once access is granted, "the system automatically retries the connection" | The headers and TN3179 for the signals. The tests of `ProbeTests.swift` run the decision of the probe over scripted events (§11). The tests of the probe over a connection run on the loopback (§11). A denial on a device is **unverified**, and a simulator cannot show one: "The simulator doesn’t support local network privacy" (TN3179). The path while the alert is on screen, and the move to ready when the person allows access, are **unverified** |
| Requests do not wait for connectivity: `waitsForConnectivity` stays off, and the probe on -1009 stands in for it | A request that waits would hold a denial until its resource timeout, so no refusal would show | **unverified** on a device |
| The transport-security exceptions also name `127.0.0.0/8` and `::1`, the loopback that the policy of `iris-client` admits | The plain-HTTP row above admits the loopback. Apple's `NSExceptionDomains` reference says that from iOS 17, iPadOS 17, and macOS 14 a domain can be "an IPv4 address", "an IPv6 address", or "a classless inter-domain routing (CIDR) range" | The plist of the built app holds both keys (§11). A load under them is **unverified** in an app. With the exceptions naming every host the policy admits, a block by transport security has no host left to arise for |
| The Swift tree is `apple/`. It holds the XcodeGen description `project.yml` and its settings file `Iris.xcconfig`. `Iris/` holds the sources of the app, `Info.plist`, and `Iris.entitlements`. The package `IrisKit/` holds the binary target and the generated Swift under `Generated/`, the hand-written Swift, and their tests. Git ignores `Generated/`, the Xcode project, the build directories and user data of SwiftPM and Xcode, and the signing file | The Swift tree sits outside `crates/`, by the row above that places it; §6; rule 9 | The tree holds each of these, and `just apple-check` builds the app from them (§11). After that step, `git status` lists none of the files this row says git ignores |
| Every build of the app is signed, by automatic signing with the team of the builder's Apple Development identity, for macOS as for iOS. The team and the bundle identifier live in `apple/Signing.local.xcconfig`, which git ignores and the tracked settings file includes with `#include?`. A subcommand of `iris-tools` writes that file when it is absent. It reads the team from the certificate of the identity, the organizational unit of its subject, and never prints it. The bundle identifier is a fixed prefix with a random suffix. It names no one, though free provisioning registers it with Apple. The subcommand stops when the identities name more than one team, and the build steps stop when the file is absent | Rule 9. An app built without the file has no bundle identifier (§3.7). The data protection keychain (the keychain row above) and Local Network privacy both follow the signature: TN3179 says "sign it with an Apple-issued code-signing identity". On 2026-11-22 each Apple Development certificate on the test machine had an organizational unit in its subject | §3.7 and the certificates read on 2026-11-22. `iris-tools apple signing` is the subcommand: its tests give it the subjects of certificates and read what it writes and prints, and §11 records a run. §11 records the signed builds |
| One build step builds the binding alone for the five targets, at the deployment targets, in a target directory keyed by them. It stops when `cargo tree` shows a networking, TLS, or C crate. It generates the Swift with the generator of UniFFI built from `iris-ffi`, and so at the UniFFI release of the library, from the macOS arm64 archive of the same build. It writes the XCFramework and the Swift under `apple/IrisKit/Generated/`, which git ignores. A stale pair stops at its first call with "UniFFI API checksum mismatch", and every Swift check makes a call | §3.5: the stale build, and the finding on deployment targets. The step is a subcommand of `iris-tools`, by the row above that places the Swift tree | §3.5 and §3.7 for the findings. The step is `iris-tools apple ffi`. Its tests run it as a process with a script in place of cargo, `lipo`, and `xcodebuild`, and §11 records a run of it on a Mac. The Swift package compiles against what it writes and its tests call it (§11) |
| Swift is checked on a Mac by `swift test` of the package. Its tests cover the round trip through the binding and the logic of the app, with the Keychain behind its fake layer. The app is checked as built and signed: one step builds it for macOS, the iOS simulator, and an iOS device. Another installs it with `xcrun devicectl` on the one paired physical iPhone and launches it, where the builder tests it. `devicectl` lists simulators too, so the physical one is chosen by `hardwareProperties.reality`. No test is hosted in the app, and no program runs in the simulator | §3.7: `xcodebuild test` does not start, and a test binary is refused the data protection keychain. A build is for the builder's devices (§6). On 2026-11-22 the JSON that `xcrun devicectl list devices` wrote on the test machine gave each device a `hardwareProperties.reality` of `physical` or `simulated` | §3.7 and the listing of 2026-11-22. `iris-tools apple check` runs the tests and the three builds (§11). `iris-tools apple device` built the app for a paired iPhone and installed it there, and launched it once the phone was unlocked (§11). The checks on a device are **unverified** until the builder runs them |
| The live check is a macOS suite of the package. It reads `IRISD_API` and `IRISD_TOKEN` from the environment of the shell that runs it, as the Linux viewer takes `IRISD_TOKEN`. `IRIS_LIVE=1` enables it, and nothing prints either value | Rule 2 | The suite is `LiveDaemon` of the package, and `iris-tools apple live` runs it. §11 records its tests and a run against the test daemon |
| The build tool hands the origin of a daemon and its bearer to the app as a file of JSON, `handoff.json`, in the Application Support of the app. The app takes the file at launch, removes it, saves the bearer in the Keychain for the origin, and connects as with typed values. A phone app takes one when it comes to the front too. The Mac app watches the directory and takes a file when it arrives. On iOS the file is in the container of the app, where `devicectl` copies it. On macOS the app has no container, so the file is in the directory of Application Support named by the bundle identifier. Without a handoff, coming to the front connects nothing | No one types an origin or a bearer after a build. A file in the container is read by the app alone, and the bearer is no argument of a command. An alert of the system sends the app to the back and to the front while an attempt waits behind it, so a connection made on each return would end that attempt | On 2026-11-22 `xcrun devicectl device copy to` with `--domain-type appDataContainer` wrote a file under `Library/Application Support/` of the app on an iPhone, and `devicectl device info files` listed it there. On the same date a signed Mac app that was open did not take a file left for it. It took none when it was opened again, and none when it came back to the front from behind another app. SwiftUI's scene phase reported neither, so the Mac app watches the directory. The tests of the package cover the file, the watch, and what the connection does with a handoff (§11). `iris-tools apple device` and `iris-tools apple mac` write the file, and §11 records a run of each: the app on an iPhone and the app on a Mac each took its file and listed the cameras |
| A live session in Swift is a `URLSessionWebSocketTask` with the bearer in `Authorization` on its request. Its limit of a message is set to `LIVE_MESSAGE_BYTES`. A delegate answers each redirect with no request. A session ends as oversized on `NSPOSIXErrorDomain` 40 and on a close of 1009, and as refused with the status on `NSURLErrorDomain` -1011 with an HTTP response. It ends as closed on another close and on a connection that drops, and as failed on a text message and on any other error | §5 names the two parts of the policy that a transport applies to a live session. The task admits 1 MiB unless told otherwise, and it follows a redirect unless a delegate refuses it (§3.8). `iris_client::live::Reconnect` decides from these endings when a feed connects again | §3.8 for each signal, on macOS. `LiveSockets` of `apple/IrisKit` is that transport for one session, and its tests read each ending from a WebSocket fixture on the loopback (§11). The probe of §3.9 ran it against the test daemon, in the signed app on a Mac and on an iPhone. Of the endings, that run met one alone: a session that failed with a connection abort once the app had been in the background. The others are **unverified** against a daemon |

## 5. The library crate `iris-client`

The Linux viewer is a binary crate, so nothing can depend on its code. The rules a viewer applies
are therefore in the library crate `iris-client` (`crates/iris-client`). The Linux viewer's
transport is the crate `iris-transport` (`crates/iris-transport`), which depends on `iris-client`.
The Linux viewer uses every part below but the decoder configuration and the live decoder. Those two
serve a viewer that decodes the feed itself, which is the design of §4 for the Apple viewer.
A rule kept in one crate cannot come to differ between the Linux viewer and the Apple
viewer.

| Part | Where | What it gives a viewer | In the Linux viewer |
|---|---|---|---|
| Answer types, limits, and validators | `iris_client::api`: `types.rs`, `limits.rs`, and `validate.rs` under `crates/iris-client/src/api/` | A viewer decodes the daemon's answers into these types and checks them against the bounds of `limits.rs`. A bound has the daemon's value where the daemon has a limit. Each refusal is an `ApiError` whose text a viewer shows | used as they are |
| Request builders and answer checks | `iris_client::api`: `request.rs`, `answer.rs`, and `error.rs` | One table of each call's route, statuses, byte limit, and read idle timeout, without a transport, so `URLSession` and reqwest carry the same requests (§4) | sent and checked by its transport, `iris-transport` |
| The API origin | `iris_client::origin` | The plain-HTTP policy of §4, in the type that every request and live URL is built from. The type refuses a URL with a path prefix | built from the `--api` and `--allow-insecure-http` options; the viewer adds advice to two refusals |
| Playlist validation and rewriting | `iris_client::vod` | A player fetches only the references that the rewrite resolves onto the API origin, and the timeline reads the `#IRIS-FRAGMENT` timing of the same body | used as it is |
| The media time of a live fragment | `iris_client::live::media_time` | The sound placement takes a feed's media time from the `prft` box, in 90 kHz ticks | read from each payload on its way into the demuxer (`crates/iris-gui/src/sound.rs`) |
| The timeline model | `iris_client::timeline_model` | One mapping between wall time and a player's position, and the geometry of a bar. A position is a `PlaylistOffset`, not a toolkit's clock time | drawn by the timeline widget, which keeps its drawing and its labels |
| The playback selection | `iris_client::playback` | The playlist bodies of one fetch, each under the name a player requests, with the thumbnail times and the export name. A resource loader can answer from them | served by the viewer's loopback endpoint |
| Sound placement | `iris_client::sound_clock` | The rule of `13-audio.md` §10.4, as the offsets a viewer sets | set on the GStreamer pads after the demuxers |
| The live protocol, reconnect policy, and byte budget | `iris_client::live`: `protocol.rs`, `reconnect.rs`, and `budget.rs` under `crates/iris-client/src/live/` | The framing of a message, when a feed connects again, the bound on live bytes, and the `LiveSink` trait that a feed pushes into | its source element implements `LiveSink` |
| Decoder configuration | `iris_mp4::decoder_config` (`crates/iris-mp4/src/decoder_config.rs`) | `LiveDecoder` reads `hvcC` and `esds` with it, and the replay server reads `hvcC`. Each reader faces the network (rule 8) | not used |
| A live decoder | `iris_client::live`: `decoder.rs` | A viewer that decodes the feed itself takes an init segment's configuration and a fragment's one sample, as an offset and a length into the message | not used: the viewer pushes its messages into GStreamer's demuxer |

The transport is outside `iris-client` (§4). `iris-transport` sends the requests of `iris-client`
over reqwest and tungstenite, downloads an export, and runs the live feed loop. Each of its failures
is a `thiserror` variant. The Linux viewer shows the text of a failed call or export, and the feed
logs the text of a failed session. A failure that another error caused keeps that error as its
source, or, with `#[error(transparent)]`, has that error's text and source. The binding crate of
§4, `iris-ffi` (`crates/iris-ffi`), wraps `iris-client` and nothing else (§11). `iris-client` has no
C dependency (`cargo tree`, §11). `just cross-test` runs its tests as
64-bit ARM code with those of the other crates without C dependencies (§11).

Each parser among these parts faces the network and has a fuzz target (rule 8). Five targets depend
on `iris-client`: `vod_playlist` (the playlist rules), `live_fragment` (the media time of a
fragment), `live_message` (the framing), `live_sample` (the live decoder), and `client_answers` (the
answer checks). The target `decoder_config` runs the readers of `iris-mp4`. The tests of
`iris-client` and of `iris-transport` need no toolkit, and they pass on Linux and on a Mac (§11).
The Linux viewer's tests need the GTK 4 and GStreamer development libraries, and its display checks
need a display (`just display-test`). The checks of a Swift tree would need a Mac with Xcode.

The Rust tests cannot check the policy that a Swift transport must apply itself. That policy has
five parts. It refuses redirects. It caps a body as it streams. It applies the read idle timeout. It
admits a WebSocket message of at most `LIVE_MESSAGE_BYTES`, 16 MiB and one byte. It ends a session
as `SessionEnd::Oversized` after a longer message or a 1009 close. RFC 6455 §7.4.1 gives that close
to an endpoint that "has received a message that is too big for it to process". `iris-client` gives
a transport what the policy needs. Each request names its read idle timeout
(`HttpRequest::read_idle`). From the head of an answer, `HttpRequest::body_to_read` says what to
read of the body: nothing, or the daemon's message or the value up to a limit. That gives a
transport a point to stop early. Each answer check takes the final URL, the status, the content
type, and the body that the transport read whole within that limit. On the Swift side the transport
of `apple/IrisKit` applies the first three parts, and its tests send to a fixture on the loopback
(§11). `LiveSockets` of the same package applies the two parts of a live session, and its tests
run against a WebSocket fixture on the loopback (§11).

## 6. The first client

Three views, on iOS and macOS alike:

- **Live grid.** One tile per camera on its sub stream, decoding only while visible.
- **Focus.** One camera on its main stream, with sound when it has an audio feed.
- **Playback.** A window of one camera through AVPlayer, with a timeline of recorded coverage and
  events drawn from `iris_client::timeline_model`, and the recording's sound.

The first client is complete when each of these holds. Each is measured on an iPhone and on a Mac,
except the grid, which is measured on an iPhone:

- A view without sound shows the camera within the 150 to 300 ms that `08-roadmap.md` sets
  for the daemon's network. A view with sound holds half a second by `13-audio.md` §10.4,
  so it is that much later and its sound is with its picture.
- A grid of six tiles decodes on an iPhone.
- A view recovers its picture after the app returns from the background.
- A seek in playback shows a frame within a second, and the timeline's wall time agrees
  with the recording's.
- Each item of §10 the client depends on is measured, or carries the word **unverified**.

The three views are built, the focus with sound behind a button (§11). §11 records the grid of six
tiles or more on an iPhone and the return from the background. §3.10 and §11 record a seek in
playback that showed its place within 0.7 s, when it may land half a second from the touch.
They record a position of the player that maps to the wall time of the recording. The time
from the camera to the screen is **unverified** (§10). A person saw the live pictures and heard
the live sound on an iPhone and on a Mac (§11). No person has looked at a recording in the app.

A refusal says what to do. A Local Network denial, a block by transport security, and a
daemon that does not answer must be told apart. §3.4 shows that the first carries the code
of any offline failure. §4 gives the signals that tell the three apart, and each is
**unverified** on a device.

Export, thumbnails, Picture in Picture, camera provisioning, and an event list follow. Outside this
design altogether: notifications, which nothing the daemon does calls for; AirPlay; the low-latency
playlist; a store, notarization, and the sandbox entitlements a store review asks for. A build is
made by the person who runs it, for that person's devices. Without a paid developer membership, an
iOS build is rebuilt and installed again every seven days, which this design accepts. Apple's
"Developer account overview" (Sources), read on 2026-11-18, says of an account without a membership:
"Provisioning profiles that enable apps to be installed on a device will expire 7 days from
issuance. You’ll need to rebuild and reinstall your app to your device after expiration."

In this design the Swift tree is `apple/`, with the XcodeGen description, the Swift package that
wraps the XCFramework, and the app's sources (§4). Its build steps are subcommands of `iris-tools`,
and each build of the app is signed with the builder's team (§4). In this design git ignores its
build output, the generated Swift, Xcode's user data, and the signing settings. The CI workflow has
no macOS runner, so CI checks no part of a Swift tree.

## 7. License

The workspace is GPL-3.0-or-later. A build a person makes for their own devices raises no
question. Distribution through an app store is a matter its copyright holder decides; this
is no legal advice. UniFFI is MPL-2.0, which `deny.toml` allows.

## 8. Against the roadmap

Phase 4 of `08-roadmap.md` is this design: one app for iOS and macOS over `iris-client`. The three
views of §6 come first. Export sharing, thumbnails, Picture in Picture, provisioning, and an event
list follow. The phase has three exit criteria, each a criterion of §6:

- live latency of 150 to 300 ms on the LAN for a view without sound;
- a grid of six tiles on an iPhone;
- a view's recovery of its picture after the app returns from the background.

§6 has the other criteria of the first client.

## 9. What the checks found beyond this design

### 9.1 The low-latency playlist renames what it has listed

The rolling capability's expiry is rounded to the minute so that reloads within one minute
write the same URIs (`crates/iris-api/src/auth.rs`). Across a minute every URI in the
playlist changes: one reload a minute after another listed the same `init.mp4` and the same
segments under a different expiry and signature. RFC 8216 §6.2.1 lets a server append and
remove, not rewrite, and AVPlayer answered with `-12312` and a stall (§3.3).

### 9.2 Media routes that read no ranges

Only the recording file route reads `Range` (§3.2). The Linux viewer downloads keyframes
and exports whole, so nothing depends on it; a player handed either URL fails.

### 9.3 A frame's wall time can fall by a microsecond

On the video feeds of §3.6 the `prft` wall time fell between consecutive frames at times, never by
more than 1 µs and never on a sync frame. The daemon maps the receipt `Instant` of a frame to wall
time through two clock readings, `Instant::now()` and `WallUs::now()`, taken as the frame is
processed (`WallClock::wall_at` in `crates/iris-ingest/src/session.rs`). The two readings are taken
one after the other and truncated to microseconds. So frames received together, as after a stall,
come out up to a microsecond apart in either order. A viewer orders and times frames by decode time
and treats the wall time as a label (§3.6).

### 9.4 Where the clients appendix differs

`appendix/C-clients.md` (A5, A6) names `kVTDecompressionPropertyKey_RealTime` and recovery on
`kVTInvalidSessionErr`. Those belong to a decompression session that the app creates. Behind a
render synchronizer the receiver reports a lost decoder as `cancelledDueToFlushRequiredToResume` in
the result of an `enqueue` (§1). The receiver then needs a flush. `06-clients.md` §2 says the same.

### 9.5 Questions of other documents that §3 answers

Three questions that other documents ask have a dated answer from §3, on macOS 27 alone. Each of
those documents records the answer, and each is **unverified** on iOS:

- `06-clients.md` §6, question 1: a segment whose byte range spans several fragments plays (§3.2).
- `13-audio.md` §1 and §4: AAC-LC at 64 kHz decodes (§3.1), and AVFoundation opens an audio track at
  the 90 kHz timescale (§3.2).
- `13-audio.md` §9.1: an export with two tracks opens in AVFoundation, which takes the 33 ms of §3.2
  off the start of the sound.

## 10. Unverified

- On an iOS device: whether decode is in hardware, the number of decoders a device grants
  beyond the sixteen of §3.9, and the Local Network prompt. Of playback there, §3.10 has the
  counts of a player and no word of a person.
- Display on either platform, beyond two records of §11 for an iPhone and a Mac. One is the
  frame counts of the grid and the focus. The other is the word of a person that the
  pictures play. No test draws a view. No record says that a caption, a refusal, or the wait
  on the local network was shown.
- The time from a camera to the screen in a live view (§6). §3.9 measured how late a message
  arrives. No program of the tree measures the rest.
- A tile past the cap of sixteen in the app. The runs of §11 held fewer tiles.
- How far the sound of a view is from its picture (§4). A person heard the sound of a camera
  in the app on an iPhone and on a Mac (§11). No one measured it against the picture.
- The audio session of an iPhone (`DeviceAudio`, §11), beyond a sound that a person heard
  there. No test takes it or gives it back, and no record says what the ring switch does to
  the sound, or that the sound of another app goes on once it is given back.
- Whether half a second holds the main stream of a camera (§11). On the test Mac the frames
  after a sync frame arrived up to half a second behind the least delay, and the platform
  dropped up to one frame in twenty of a view with sound.
- That the picture of a tile with sound is the input that its pairing places (§11). The
  tests show the pairing of two inputs made together, and the sound of a tile under the
  clock of its picture. No test decodes a picture through a tile.
- The report of a lost decoder in the `enqueue` results of a receiver (§1). The run of §3.9
  that put the app in the background met none, and a program cannot make that answer by hand
  on the test Mac (§3.9), so no test of the tree holds it.
- That a person sees no fast run when a session opens (§4).
- A view that decodes and hides the frames a session opens with, and shows the picture from the
  first frame that arrives no faster than it was recorded (§4).
- Recovery from a lost decoder by a flush of the receiver and a fresh session (§4).
- One decoder per visible tile in the views of an app, and the number of streams at which a
  device fails (§4). §3.9 drew 16 streams at once on a Mac and on an iPhone, and neither failed.
- What a renderer does with the bytes of a sample once it is enqueued. §3.9 made each sample
  buffer over a block buffer that points into the message, by one route of §1. The other routes
  of §1 were not tried.
- That `&[u8]` crosses from Swift into Rust without a copy, beyond the dated observation of §3.5
  (§4).
- Sound against picture, live and recorded, as heard.
- The route that the header of the synchronizer names for a renderer: its
  `sampleBufferReceiver()` and the synchronizer's `addReceiver(_:)`, which neither SDK's Swift
  interface declares (§1). §3.9 used `sampleBufferReceiver(adding:)` for both renderers.
- A measure of how evenly a view moves that shows frames on arrival. §4 keeps that way on the
  word of a person who watched it (§3.9).
- Whether AVPlayer presents every sample of a recording on an iPhone, and through the loader
  of the tree on either platform (§3.2 counted them on a Mac; §3.10 did not).
- What a player item reports when the daemon stops or refuses during playback (§3.10).
- The daemon's own multivariant playlist with its media fetched from the daemon directly. The
  viewer plays the one that `iris_client::vod` builds (§3.10).
- One recorded window at a time for each client, against the daemon's bound on streaming media
  answers shared by every client (§3.2, §4).
- The one live session that ran at half rate (§3.1).
- Whether Photos accepts an export.
- `mediastreamvalidator` on any playlist; the tool was not on the test machine.
- `xcodebuild test` on a simulator, which did not start for iOS 26 (§3.5) or for iOS 27.0 (§3.7).
- What the app does on an iOS device beyond a handoff, the grid, and the focus (§11): a typed
  origin and bearer, a refusal, and a launch that reads the bearer back from the Keychain.
- What an iPhone asks of the person before a first launch of the app, beyond being unlocked.
  The install of §11 ran on a phone that was paired and had Developer Mode on.
- The two hazards behind the separate package target of the generated Swift, beyond the dated
  observations of §3.5 (§4). One is that it fails to compile under a default of main-actor
  isolation. The other is that a second copy of it in one process aborts.
- The endings of a live session against a daemon, beyond a failure after the background (§5). The
  tests read each ending from a fixture on the loopback (§11). The probe of §3.9 ran the
  sessions against the test daemon, on a Mac and on an iPhone.
- The Swift transport in the app, beyond the request for the camera list and the live feeds
  that it carried on an iPhone and on a Mac (§11). Its tests send to a fixture on the
  loopback. The live check of §11 sent that request to a daemon and read a live feed of it,
  from a test process on macOS.
- An answer that carries a content coding though the request asks for none (§11).
- A background `URLSession` that finishes a download after the app is suspended (§4).
- A request with a method other than `GET`, or with a body, sent from Swift. The binding exports
  none (§11).
- The statement of the app that the bearer and the video travel unencrypted over plain HTTP, and
  the verification of an `https` origin by the system's trust (§4).
- A reverse proxy under a private certificate authority, which would need the resource loader to
  carry the media (§4).
- The effect of the declarations of the app, beyond a plain-HTTP load at an address of RFC 1918,
  which ran in the app on an iPhone and on a Mac (§11). A load at an address of the shared
  range or of the loopback did not run in an app. Whether the system asked about the local
  network in those runs is not recorded (§3.4, §4).
- How the app tells a Local Network denial, a block by transport security, and a daemon that does
  not answer apart, by the signals of §4 (§3.4, §6).
- A Local Network denial told apart, which only a device or a signed macOS app shows (TN3179).
- The path of the probe while the Local Network alert is on screen, and its move to ready when
  the person allows access (§4).
- A block by transport security, for which the exceptions of §4 leave no host that the policy
  admits.
- A bearer read back from the data protection keychain at a later launch of the signed app,
  on a device and on a Mac (§4). A save ran on both (§11). The tests of the store run over a
  fake layer.
- An `hev1` stream whose `hvcC` holds no parameter set and whose samples carry the sets.
  `DecoderConfig::parse` refuses such an init segment (§11). The daemon writes `hvc1` alone, and no
  stream of that kind was read.
- `DecoderConfig::parse` on the init segments of the test daemon, beyond the dated run of
  2026-11-15, whose command was not kept (§11).
- A recording as seen and heard in AVPlayer: §3.10 played muted, and no person looked.
- `iris-transport` against a daemon, and the answers of `iris_client::api` other than the camera
  list, in any record of this document (§11). The live check of §11 passed the camera list of a
  daemon through its check.
- That tunnels and overlay networks number their peers from the ranges of RFC 1918 and RFC 6598
  (§4). For `100.64/10` that is the reason §4 gives for admitting the range to plain HTTP.
- `iris-client` at work in the app, beyond an origin that it parsed, a camera list that it
  checked, and live feeds that it decoded on an iPhone and on a Mac (§11). A refusal of the
  library was not shown in the app.
- The clause text of ISO/IEC 14496-1, 14496-3, 14496-12, 14496-14, and 14496-15, none of which was
  read (`docs/standards/README.md`).
- Against that text, how the fragment reader treats the flags of the boxes it reads, and the rule
  that `hvc1` carries every parameter set in `hvcC` (§1).
- Against that text, the descriptors that the `esds` reader walks and the rates it gives the
  frequency indices (§1).
- That the reference software of MPEG publishes the `hvcC` layout (§1). No source is recorded for
  it.
- That a commercial recorder's phone client limits itself to six feeds (§2).
- That a recorder that composites a grid on the server re-encodes (§2).
- That Element X ships Rust through UniFFI as an XCFramework inside a Swift package (§2).

## 11. What is built

The Rust parts of §5 are built in `iris-mp4`, `iris-client`, and `iris-transport`. The Linux viewer
uses all of them but the decoder configuration and the live decoder. The `README.md` of each crate
states what the crate provides, its invariants, and how its tests run. The rustdoc of each item
states its contract. This section records what that code was checked against beyond fixtures
written with it: a daemon, a file that another program wrote, a tool, a clause, another crate's
document, or a platform. A record gives its date, and its command where one was kept.

The first part of the Apple viewer is built in `iris-ffi`, in the Swift tree `apple/`, and in the
`apple` subcommand of `iris-tools`. Its entries follow those of the Rust parts. `apple/README.md`
states what the Swift tree holds and how it is built and checked.

- **Decoder configuration** (§4, §5), in `iris_mp4::decoder_config`
  (`crates/iris-mp4/src/decoder_config.rs`). No clause of ISO/IEC 14496 was read for its readers
  (§1). The fuzz target `decoder_config` runs them on arbitrary bytes. They were checked against a
  daemon and against ffmpeg:
  - On 2026-11-15 `DecoderConfig::parse` read the init segments of the test daemon. The main and sub
    streams gave HEVC at the sizes the daemon's API reports for them, 3840×2160 and 1920×1080, each
    with a VPS, an SPS, and a PPS. The audio stream gave AAC-LC at 64,000 Hz in one channel, the
    configuration that §3.1 decoded. The tree records no command for this run and has no program
    that repeats it. The result is a dated observation, **unverified** beyond it. The daemon writes
    `hvc1` alone (`third_party/retina/src/codec/mod.rs`).
  - On 2026-11-17 `DecoderConfig::parse` read an `hev1` init segment that ffmpeg 9.0.2 wrote with
    libx265 4.3+1-e9b8812 from one synthetic 64×64 frame. Its `hvcC` holds the three sets in arrays
    whose `array_completeness` bit is clear. The reader gave HEVC at 64×64, with the VPS, SPS, and
    PPS of 24, 41, and 7 bytes that ffmpeg's `hevc_mp4toannexb` put before the frame. The test
    `crates/iris-mp4/tests/ffmpeg_hev1.rs` has the first 820 bytes of the file. These commands wrote
    the file and its Annex B stream:

    ```text
    ffmpeg -f lavfi -i testsrc=size=64x64:rate=1 -frames:v 1 -pix_fmt yuv420p \
        -c:v libx265 -x265-params log-level=error:info=0 -tag:v hev1 \
        -movflags +frag_keyframe+empty_moov -fflags +bitexact \
        -flags:v +bitexact -map_metadata -1 -f mp4 hev1.mp4
    ffmpeg -i hev1.mp4 -c:v copy -bsf:v hevc_mp4toannexb -f hevc annexb.hevc
    ```
  - An `hev1` entry whose `hvcC` holds no parameter set is refused with
    `HvccError::MissingParameterSet`, because the reader takes the sets from the record alone. No
    stream of that kind was read (§10).
  - On 2026-11-18 `DecoderConfig::parse` read an `mp4a` init segment that ffmpeg 9.0.2 wrote with
    its native AAC encoder from 0.1 s of a synthetic 440 Hz tone at 48 kHz in two channels. Its
    `esds` gives the length of every descriptor in four bytes, where the `esds` of the daemon gives
    each in one. The reader gave the AudioSpecificConfig `11 90 56 e5 00`, 48,000 Hz, and two
    channels. ffprobe reports the same for the stream, as its extradata, `sample_rate`, and
    `channels`. The test `crates/iris-mp4/tests/ffmpeg_mp4a.rs` has the first 696 bytes of the file.
    These commands wrote the file and gave ffprobe's report:

    ```text
    ffmpeg -f lavfi -i sine=frequency=440:sample_rate=48000:duration=0.1 -ac 2 \
        -c:a aac -b:a 128k -movflags +frag_keyframe+empty_moov \
        -fflags +bitexact -flags:a +bitexact -map_metadata -1 -f mp4 mp4a.mp4
    ffprobe -v error -show_streams -show_data mp4a.mp4
    ```

  - Mutation testing. On 2026-11-22, on Linux, `just mutants` ran over `decoder_config.rs` and
    `boxes.rs` under `crates/iris-mp4/src/`. It tested 164 mutants: 155 caught, 6 unviable, 3
    missed. No input tells a missed mutant from the code. Two put `^` for `|` between operands
    that share no bit, in `descriptor` and in `sampling_rate`. The third builds a `BoxWriter`
    without its initial capacity.
  - On 2026-11-16 ffmpeg 9.0.2 decoded the video and the audio of the test daemon by the parameter
    sets and the AudioSpecificConfig that `DecoderConfig::parse` gave (§3.6).
- **The live decoder** (§4, §5), `iris_client::live::LiveDecoder`
  (`crates/iris-client/src/live/decoder.rs`). On 2026-11-16 it read every live feed of the test
  daemon for 12 s. It refused nothing, and ffmpeg decoded every sample it placed (§3.6). Its unit
  tests run over messages built with the encoders of `iris-mp4`, not over a daemon's bytes. The fuzz
  target `live_sample` checks that each answer is the one a model of the decoder's rules expects,
  and that each sample lies inside its message. On 2026-11-22, on Linux, `just mutants` tested 23
  mutants of the file: 21 caught, 2 unviable, none missed.
- **The playlist and fragment rules** (§4, §5), in `iris_client::vod`
  (`crates/iris-client/src/vod.rs`) and `iris_client::live::media_time`. The Linux viewer uses both.
  The fuzz targets `vod_playlist` and `live_fragment` run them on arbitrary bytes. No record in this
  document runs the rewrite or the multivariant playlist of `iris_client::vod` through AVPlayer, so
  both are **unverified** there (§10). On 2026-11-22, on Linux, `just mutants` tested 35 mutants
  of `crates/iris-client/src/vod.rs`: 33 caught, 2 unviable, none missed.
- **The API origin** (§4, §5), in `iris_client::origin` (`crates/iris-client/src/origin.rs`). The
  tests of `PlainHttp::PrivateAddresses` take the first and the last address of each range from RFC
  1918 §3 and RFC 6598 §7 (§1), with the address on either side of each range.
- **The requests and answers of the API** (§4, §5), in `iris_client::api`
  (`crates/iris-client/src/api.rs` and the files under `crates/iris-client/src/api/`). Its tests
  check each request builder against the route table of `crates/iris-api/README.md`. The fuzz target
  `client_answers` runs `HttpRequest::body_to_read` and every answer check over any status, content
  type, and body. No record in this document runs the builders and the checks against a daemon:
  **unverified** there.
- **The Linux viewer's transport** (§4, §5), the crate `iris-transport` (`crates/iris-transport`).
  Its tests run against fixture servers and loopback WebSockets in the same crate
  (`crates/iris-transport/src/fixture.rs`). The transport against a daemon is **unverified** in this
  document. Three checks reach outside the crate:
  - The platform's certificate verifier. The test
    `a_wss_session_refuses_a_server_the_platform_does_not_trust` connects to a `wss` server with a
    self-signed certificate. On Linux the verifier refuses it with `UnknownIssuer`, which the test
    asserts on Linux alone. macOS refuses it with another reason. On 2026-11-21
    `cargo test --locked -p iris-transport` passed on a Mac: 176 unit tests and 7 doctests. On the
    same date `just check` passed on a Linux host, where the crate ran 178 unit tests.
  - The trace that tungstenite writes. A feed's bearer travels in its WebSocket handshake.
    tungstenite writes the whole request at trace level, `Authorization` included, under the target
    `tungstenite::handshake::client`. `iris_transport::is_sensitive_log_target`
    (`crates/iris-transport/src/feed.rs`) names that target, and the Linux viewer's output layer
    drops it. The tests `tungstenite_traces_the_bearer_under_the_sensitive_target_alone`,
    `a_layer_filtered_by_the_guard_holds_no_bearer`, and
    `a_layer_filtered_by_the_guard_keeps_the_handshakes_other_lines` run a handshake with a sentinel
    bearer against a loopback listener that answers 400. A subscriber records every target at trace
    level. The one line with the bearer is under that target, so a tungstenite that wrote the
    request elsewhere fails the first test.
  - Mutation testing. On 2026-11-22, on Linux, `just mutants` ran over the three source files with
    the client, the export, and the feed loop: `client.rs`, `export.rs`, and `feed.rs` under
    `crates/iris-transport/src/`. It tested 109 mutants: 77 caught, 32 unviable, none missed.
- **The timeline model** (§4, §5, §6), in `iris_client::timeline_model`
  (`crates/iris-client/src/timeline_model.rs`). The Linux viewer draws its timeline and seeks
  through the model. That the position of AVPlayer equals the sum of the fragments' ticks is
  **unverified** (§10).
- **The playback selection** (§4, §5, §6), in `iris_client::playback`
  (`crates/iris-client/src/playback.rs`). The Linux viewer serves each body of a `PlaybackSnapshot`
  at its name on a loopback endpoint, and GStreamer fetches it there. That a resource loader hands
  the same bodies to AVPlayer is **unverified** (§10). On 2026-11-22, on Linux, `just mutants`
  tested 40 mutants of the file: 37 caught, 3 unviable, none missed.
- **The sound placement rule** (§4, §5, §6), in `iris_client::sound_clock`
  (`crates/iris-client/src/sound_clock.rs`). `13-audio.md` §10.4 has the rule and its dated
  measurements in the Linux viewer. Sound against picture through Apple's renderers is
  **unverified** (§10).
- **The live protocol, the reconnect policy, and the byte budget** (§4, §5), in `iris_client::live`
  (`crates/iris-client/src/live.rs` and the files under `crates/iris-client/src/live/`).
  `LIVE_MESSAGE_BYTES` has the value of the daemon's `MAX_LIVE_MESSAGE_BYTES`
  (`crates/iris-api/src/live.rs`). `LiveDecoder` reads each message through `live_message`, so the
  run of §3.6 read every message of the daemon's feeds through the framing. The fuzz target
  `live_message` runs the framing on arbitrary bytes. No record in this document checks the
  reconnect policy or the byte budget against a daemon.
- **The dependencies of `iris-client`** (§4, §5), in `crates/iris-client/Cargo.toml`, which names no
  feature, no optional dependency, and no dev-dependency. The transport that needs networking and
  TLS is `iris-transport`. On 2026-11-16, and again on 2026-11-18, on a Mac,
  `cargo tree --locked -p iris-client -e normal` listed as the crate's direct dependencies `http`,
  `iris-core`, `iris-mp4`, `serde`, `serde_json`, `thiserror`, and `url`. With `-e normal,build,dev`
  the whole tree had no networking or TLS crate, no `-sys` crate, and no `cc`, so neither the crate
  nor its tests compile C. With `-e normal` it listed under `iris-mp4`, beyond `iris-core` and
  `thiserror`, the crates `bytes`, `crc-fast`, `digest`, `crypto-common`, `generic-array`,
  `typenum`, and `spin`, all Rust. On both dates
  `cargo check --locked --target aarch64-apple-ios -p iris-client` passed.
- **Mutation testing of `iris-client`** (§5). On 2026-11-22, on Linux, `just mutants` ran over
  sixteen source files of `crates/iris-client/src`: `vod.rs`, `timeline_model.rs`, `playback.rs`,
  `sound_clock.rs`, `origin.rs`, the six files of `api/`, and the five files of `live/`. It tested
  550 mutants: 492 caught, 58 unviable, none missed.
- **The tests of `iris-client` on three targets** (§5). On 2026-11-22
  `cargo test --locked -p iris-client` passed on a Mac, and `just check` passed on a Linux host: 455
  unit tests and 39 doctests of the crate on each. The `cross-test` recipe of the `justfile` runs
  the crate's tests as 64-bit ARM code, with the tests of the other crates without C dependencies.
  They run as `aarch64-unknown-linux-musl` code, on CI's 64-bit ARM runner, and elsewhere under
  user-mode emulation. On 2026-11-17
  `cargo tree --locked --target aarch64-unknown-linux-musl -e normal,dev,build -p iris-client`
  listed no `cc` crate and no `-sys` crate, so nothing in the crate's tests compiles C there. On the
  same date `just cross-test`, run on an x86-64 Linux host, passed 945 tests under
  `qemu-aarch64-static`. Of those, 282 were the crate's: 264 unit tests and 18 doctests. On
  2026-11-18 `just cross-test`, run on a Linux host, passed 1,097 tests. Of those, 420 were the
  crate's: 382 unit tests and 38 doctests. The log of that run does not record the host's
  architecture, so it does not say whether the tests ran as native code or under
  `qemu-aarch64-static`. The 1,097 is the sum of the `passed` counts on the
  `test result` lines of the run, with two lines left out. Two tests of `iris-store` each run their
  test binary again under `unshare`, and each of those second processes prints a line for its one
  test. The record of 2026-11-17 does not say how its 945 was counted. In both runs 3 tests of other
  crates were `#[ignore]`d.
- **The binding crate** (§4), `iris-ffi` (`crates/iris-ffi`). It exports through UniFFI 0.32.2 the
  API origin of `iris-client`, parsed under `PlainHttp::PrivateAddresses`, and the refusal
  `ClientError`. It exports the request of the camera list: its method and its URL as text, its
  wait for an answer, and its rule for what to read of an answer. It exports the check of the
  camera list, which takes the head of an answer as a record and the body as bytes. The check
  gives the cameras as records. Its tests call the exports from Rust. They show what the binding
  hands over and not the Swift that UniFFI generates, which is **unverified**. On 2026-11-22, on a
  Mac, the crate passed clippy with warnings as errors under `unsafe_code = "forbid"`, with its
  feature `bindgen` and without it. On the same date
  `cargo tree --locked -p iris-ffi -e normal,build --target aarch64-apple-ios --prefix none`
  listed no `reqwest`, `tokio`, or `rustls`, no `aws-lc` crate, no `cc`, and no `-sys` crate.
- **The packaging of the binding** (§4), `iris-tools apple ffi`
  (`crates/iris-tools/src/apple/ffi.rs`), which `just apple-ffi` runs. Its unit tests cover the
  crates it refuses in a graph and the name of its target directory. `tests/apple.rs` of the
  crate runs it as a process with a script in place of cargo, `lipo`, and `xcodebuild`, and
  reads the commands, their environment, and the files it leaves. On 2026-11-22, on a Mac with Xcode
  27.0, the step built `iris-ffi` for the five targets and wrote the generated Swift and an
  XCFramework with the slices `ios-arm64`, `ios-arm64_x86_64-simulator`, and
  `macos-arm64_x86_64`. On that date `xcrun vtool -show-build`, on one object taken from each
  static library with `ar -x`, named a minimum of 27.0 for each. The platform was iOS for
  `aarch64-apple-ios`, the iOS simulator for `aarch64-apple-ios-sim` and `x86_64-apple-ios`, and
  macOS for the two macOS targets. The fields of the records in the generated Swift are `let`.
- **The Swift package and the round trip through the binding** (§4), `apple/IrisKit`, which
  `iris-tools apple check` (`just apple-check`) lints and tests. The tests of
  `apple/IrisKit/Tests/IrisFFITests/BindingTests.swift` call each export of `iris-ffi` through
  the generated Swift, on macOS. They cover the origin under the plain-HTTP policy, the request
  of the camera list, what is read of an answer, and the check of the camera list with its
  refusals.
  The texts are those the tests of the crate assert in Rust. One test names every exported type
  in a file that imports Foundation, so a name that collided would not compile. On 2026-11-22,
  on a Mac with Xcode 27.0 and Swift 6.4, `just apple-check` passed: 17 tests. On that date,
  with each export of `iris-ffi` changed by hand and the binding packaged again, the 16 tests
  that call an export failed; the change was not kept. The tests run on macOS alone: on an iOS
  device and in an iOS simulator the binding is **unverified**.

  `LiveBindingTests.swift` calls the exports of a live view the same way: the live URL of a
  stream, the limit of a message, the live decoder, and the reconnect policy. Its messages
  are four literals of `apple/IrisKit/Tests/LiveBytes/LiveBytes.swift`, a target that both
  test targets read: two init messages and two fragments. A test of
  `iris-ffi` builds the same four with the encoder of `iris-mp4` and reads that file, so the
  Swift tests read what the daemon's encoder writes. On 2026-11-29 `just apple-check` passed
  with 42 tests of the binding. On that date each of these exports was changed by hand in
  two builds of the binding, and a Swift test failed under each change; no change was kept.
  On the same date, on Linux, `just mutants` went over the five files of the crate that
  these exports changed. It tested 27 mutants: 18 caught, 9 unviable, none missed. One arm of
  the live decoder has no test: a decoder configuration of a kind the crate does not know, of
  which `iris-mp4` has none.

  The same file calls the export of the sound of a view: the clock that places the picture
  and the sound of a camera (`SoundClock` of `crates/iris-ffi/src/sound.rs`). The clock
  takes the media time in ticks and the running time in nanoseconds, as integers: a time
  that Swift can build and the clock refuses gives nothing, and no lift fails. The Rust
  tests hold the example of `iris_client::sound_clock`, value for value. On 2026-11-29
  `just apple-check` passed with 48 tests of the binding. On that date four changes were
  made by hand in turn to the clock, and a Rust test failed under each. The binding was
  packaged again under two of them, and a Swift test failed under each. No change was kept.
  The pairing of a view with sound calls the clock (the entry of the pairing below).

  `RecordingBindingTests.swift` calls the exports of a recording. The first are the time
  window (`TimeWindow` of `crates/iris-ffi/src/window.rs`) and the request and the check of
  the spans a stream recorded (`crates/iris-ffi/src/segments.rs`). A window is an object that
  only its check makes, so Swift holds none that the API refuses, and no lift of one can
  fail. A wall-clock time crosses as its microseconds. On 2026-11-29 `just apple-check`
  passed with 56 tests of the binding. On that date six changes were made by hand in turn to
  these exports, and a Rust test failed under each; no change was kept. The loader of a
  recording calls them (the entry of the recording below).

  The same file calls the request and the check of a page of events
  (`crates/iris-ffi/src/events.rs`), and the label of the kind of an event. An event crosses
  as the record of `iris-client`. Its id crosses as its number, and a number that is no id
  fails its lift with a `ClientError`, which UniFFI returns as the error of a call that
  returns one. On 2026-11-29 `just apple-check` passed with 63 tests of the binding, and six
  changes made by hand in turn to these exports each failed a Rust test. The timeline takes
  events from Swift (below).

  The same file calls the request and the check of a VOD playlist and the playback selection
  (`crates/iris-ffi/src/playback.rs`). The checked playlist is an object that only its check
  makes. The selection holds the bodies a player asks for, each under its name, and hands
  each out as bytes, copied. The tests cover a selection without sound and with it, a name
  it does not hold, a reference on another origin, and a playlist without fragment timing,
  which `iris-client` refuses. The daemon answers 404 for a window in which nothing was
  recorded (`crates/iris-api/src/hls.rs`), so a viewer reads that from the segments, as the
  Linux viewer does. On 2026-11-29 `just apple-check` passed with 73 tests of the binding,
  and seven changes made by hand in turn to these exports each failed a Rust test.

  On that date a Swift test that is not in the tree timed these exports on the test Mac,
  five times each, with playlists of 10,000 fragments padded to a size. The check of a body
  of 1 MiB took 3.5 to 3.9 ms, of 16 MiB 27 to 29 ms, and of 63 MiB 100 to 114 ms. Making
  the selection took under 5 ms at each size. Handing a body back out took 1.0 to 1.6 ms,
  14 to 22 ms, and 70 to 77 ms. A playlist of an hour is far under 1 MiB.

  The same file calls the timeline (`Timeline` of `crates/iris-ffi/src/timeline.rs`), which
  is made from a window, its segments, its events, and the selection it plays. A position of
  the playlist and the reach of an event cross as counts of microseconds. The object holds
  no playhead: a viewer places the time its player shows. The tests cover a time inside a
  fragment, in a gap, and after the last. They cover a position back to its time and past
  the playlist, and a timeline that plays nothing. They cover the extent of each span, the
  place of each event, the nearest event at the edge of its reach, and the ticks. A Swift
  test hands the timeline an event whose id is none, and the call throws "invalid event
  id". So a lift that fails with a `ClientError` reaches Swift as the error of a call that
  returns one, as §4 says of such a type. On 2026-11-29 `just apple-check` passed with 86
  tests of the binding, and twelve changes made by hand in turn to the timeline each failed
  a Rust test.
- **The hand-written Swift of the viewer** (§4), the target `IrisKit` of the package. `Bearer`
  (`apple/IrisKit/Sources/IrisKit/Bearer.swift`) makes a bearer as the Linux viewer makes its
  own. It trims the text, takes an empty result as no bearer, and refuses a character outside
  visible ASCII. Its description, its debug description, and its mirror show `Bearer(<redacted>)`.
  The tests of `BearerTests.swift` probe the first and the last visible character and one past
  each, and read each way of printing a bearer. On 2026-11-22 each rule was broken by hand in
  turn, and each of the 13 tests failed under one break at least. `Transport.swift` makes the
  `URLRequest` for a request of `iris-client`. The tests of `RequestTests.swift` read its
  method, its URL, its timeout of 30 s, and `Authorization: Bearer` with the token, and find no
  body and no `Content-Type`. Each failed under a break made by hand on that date. Every request
  that the binding exports is a `GET` without a body. So a request with another method or with
  a body is **unverified** in Swift.
- **The Swift transport** (§4, §5), `Transport` of `apple/IrisKit/Sources/IrisKit/Transport.swift`,
  over `URLSession`. Its tests (`TransportTests.swift`) send the request of the camera list to
  `FixtureServer`, an HTTP server on the loopback written for them, so they show the transport
  against that fixture and not against a daemon. They cover these rules. A redirect is not
  followed, it is the answer, and the check refuses it as "listing the cameras failed with 302
  Found". A body is held whole at its limit, a mebibyte for the list and 16 KiB for the message
  of a refusal, and not at one byte past it, declared or streamed in chunks. A body past a
  declared limit is not read. A value cut short fails the call, and a message cut short leaves
  the refusal without it. The bearer travels in `Authorization`. No cookie is sent back, and no
  answer comes from a cache. On 2026-11-22 each rule was broken by hand in turn and a test
  failed under each. Two observations of `URLSession` on macOS 27, of that date, shaped the
  transport. `bytes(for:)` handed over the head of an answer only once the first byte of its
  body had arrived. It ended the bytes of a 403 answer without an error when the connection
  closed after 10 of 100 declared bytes. So the transport counts the bytes it holds against the
  declared length, and the request asks for no content coding (`Accept-Encoding: identity`), so
  that the declared length is that of the body. The transport sets the wait of the request as
  the timeout of the `URLRequest`, and a test reads it as 30 s. No test waits for it to pass. On
  that date a request with a timeout of 5 s, whose answer never sent a byte of its body, failed
  after 5.0 s with `NSURLErrorTimedOut`: a dated observation. The branch for an answer whose
  body is not to be read is **unverified**: no request the binding exports has such an answer.
- **The store of bearers** (§4), `KeychainStore` of
  `apple/IrisKit/Sources/IrisKit/KeychainStore.swift`. Its tests (`KeychainTests.swift`) run over
  a layer that answers the four `SecItem` calls from memory, so they show the queries the store
  makes and not what the Keychain does with them. Every call names a generic password, the
  service, the URL of the origin as the account, and the data protection keychain. An added
  item is readable only when unlocked on this device, and has no key that synchronizes it. A
  save updates the item and adds it only when there is none. A bearer saved for one origin is
  not read for another. A status the store does not expect is its error. One test calls the
  Keychain of the system from the test binary and reads the refusal -34018 of §3.7. On
  2026-11-22 each rule was broken by hand in turn and a test failed under each.
- **The refusals** (§4, §6), `Refusal` of `apple/IrisKit/Sources/IrisKit/Refusal.swift`. A test
  runs over one error for each line of the mapping of §4, with the codes at the edges of each
  range. The statuses are 400, 401, and 402. The codes are -1001, -1003 to -1006, -1200, and
  -1201 to -1204. The code -1205 is past the last of them and maps to no certificate. Two tests
  read the message and the advice of each case
  against the table of `apple/README.md`. On 2026-11-22 each line of the mapping was broken by
  hand in turn and a case of the test failed under each.
- **The decision of the probe** (§4), `ProbeDecision` of
  `apple/IrisKit/Sources/IrisKit/LocalNetworkProbe.swift`. Its tests (`ProbeTests.swift`) hand it
  the events of a connection in order, as a script. A connection that opens is reached, also
  after a wait on the local network. A connection that fails is unreachable at once. At the end
  of its time the last wait decides: a denial of the local network, or unreachable. On
  2026-11-22 each rule was broken by hand in turn and a test failed under each. The events are
  written by the test, so the tests show the decision and not what a connection reports.
- **The probe over a connection** (§4), `LocalNetworkProbe` of the same file, over `NWConnection`.
  Its tests run on the loopback of a Mac. A probe of a port where a fixture listens is reached
  well before its time is up. A probe of port 1, where nothing listens, is unreachable when its
  time of one second is up, and not before. So the tests show a connection that opens, a
  connection that waits, and the timer. They cannot show a path that is denied the local
  network, or a connection that fails: both are **unverified** until a device shows them (§10).
- **The connection of the app** (§4, §6), `Connection` of
  `apple/IrisKit/Sources/IrisKit/Connection.swift`, the model that the views show. Its tests
  (`ConnectionTests.swift`) give it a fetcher that answers from a queue, a store in memory, and
  a probe that runs the real decision over a script. So they show the model and not a network,
  a Keychain, or a device. They cover these rules. A refused origin sends nothing, saves
  nothing, and is not remembered. A typed bearer is saved for its origin before the request.
  An empty bearer field uses the bearer saved for the origin typed, and never that of another
  origin. A refusal of the Keychain sends nothing. A request that fails as not connected shows
  a wait and is probed, for the host and the port of the origin and for as long as the request
  waits. When the probe reaches the daemon, the request runs once more and a second failure is
  shown as it is. A denial is told from no network. An attempt that a sign-out follows sets no
  phase and sends no further request. On 2026-11-22 each rule was broken by hand in turn and a
  test failed under each.
- **The handoff of a connection** (§4), `Handoff` of
  `apple/IrisKit/Sources/IrisKit/Handoff.swift` and the two entries of `Connection` that take
  one. `HandoffTests.swift` writes files in a scratch directory. It covers a handoff that is
  taken and removed, a file that is no handoff and is removed, and the limit of 4096 bytes on
  each side. It covers a file that cannot be removed, and the directory for an app with a
  container and for one without. `ConnectionTests.swift` covers a launch with a handoff and
  without one, a handoff with an origin that is refused, and an app that comes to the front
  with a handoff and without one. On 2026-11-22 each rule was broken by hand in turn and a
  test failed under each. One break first left every test passing: a longer file cut at the
  limit. A test with blanks past the limit was added, and it failed under that break.

  `HandoffWatch` of `apple/IrisKit/Sources/IrisKit/HandoffWatch.swift` watches the directory
  for the Mac app. `HandoffWatchTests.swift` covers a watch that makes its directory, a file
  moved into it that is reported, a directory where nothing arrives, a watch that is dropped,
  and a directory that cannot be made. Each rule was broken by hand on 2026-11-22. One break
  left every test passing: a watch that is dropped without being cancelled reports nothing
  either. The cancel is what closes the descriptor of the directory, and no test shows that
  it does.
- **The handoff by the build steps** (§4), `crates/iris-tools/src/apple/handoff.rs`, with
  `iris-tools apple device` and `iris-tools apple mac`, which `just apple-device` and `just
  apple-mac` run. The environment names the daemon, as for the Linux viewer: `IRISD_API` and
  `IRISD_TOKEN`. A step hands over both or neither, and stops before any command when one is
  set alone. It writes the file for its owner alone under another name and moves it into
  place. The device step has `devicectl` copy it into the container of the app between the
  install and the launch, and removes its copy on the Mac whether the copy was made or not.
  The Mac step leaves it in the directory of Application Support named by the bundle
  identifier, and opens the app. The unit tests cover the two variables, the text of the
  file, its mode, and a part that cannot be moved. `tests/apple.rs` of the tool covers the
  commands of both steps, and shows that no argument and no message holds either value. On
  2026-11-22 each rule was broken by hand in turn, and a test failed under each.

  On 2026-11-22, with a test daemon at a plain-HTTP origin of RFC 1918 named in the
  environment, both steps ran:

  - `just apple-device` printed `apple-device: the daemon handed to the app`, and `devicectl`
    reported the launch. `devicectl device info files` then listed no `handoff.json` under
    `Library/Application Support/` of the container, and listed the preferences file of the
    app, which the app writes once a bearer is saved.
  - `just apple-mac` opened the app. The file it left was gone within seconds, and the
    origin in the defaults of the app was the one handed over. A second run, with the app
    still open, left a file that the same process took.
  - The app on the iPhone and the app on the Mac each showed the camera list of the daemon.

  So on both platforms the signed app took a handoff, saved its bearer, and loaded a list
  over plain HTTP under its transport-security exceptions. §10 lists what those runs do not
  show.
- **One session of a live feed** (§4, §5), `LiveSockets` of
  `apple/IrisKit/Sources/IrisKit/LiveSocket.swift`, over `URLSessionWebSocketTask`. A function
  names the ending of a session from the error, the close code, and the status that the task
  reports, and tests hand it each signal of §3.8. The other tests of `LiveSocketTests.swift`
  open sessions to `LiveFixture`, a WebSocket server on the loopback, and to the HTTP fixture
  of the transport for a handshake answered with a status. They cover a message of the limit
  and one byte past it, a close of 1009 and of 1000, a dropped connection, and a text
  message. They cover a handshake answered 404 and 401, a redirect that is not followed, the
  bearer in the handshake, and a second session without a cookie of the first. They cover a
  session closed while it waits, also before its handshake is answered, and a failed session
  that is closed toward the daemon. On 2026-11-29 each rule was broken by hand in turn and a
  test failed under each. One break at first left every test passing: a close code beside an
  error other than a lost connection. A test of the function was added for it. No test shows
  that the session does not wait for connectivity.
- **The feed of a live view** (§4, §5), `LiveFeed` of
  `apple/IrisKit/Sources/IrisKit/LiveFeed.swift`: the loop of `Feed::run` of `iris-transport`
  in Swift, over the `Reconnect` that the binding exports. `LiveFeedTests.swift` runs it over
  scripted sessions and a pause that no clock waits, as twins of the tests of
  `crates/iris-transport/src/feed.rs`. They cover the pause after a closed, an oversized, and
  a refused session, the doubling while frames are oversized, and its end once a fragment is
  taken. They cover an audio feed that the daemon answers with 404, which connects no more.
  They cover the reset before each session, the order of the messages, and the one
  announcement of a session's first fragment. They cover a refusal of the view, which ends
  the session with its text, and a cancelled feed, which closes its session and reports
  nothing more. One thing differs from the Linux viewer by design: its feed logs how a
  session ended, and this one tells its view, so a tile can say that the daemon refused the
  feed. On 2026-11-29 each rule was broken by hand in turn. A test failed under each, and
  under one the tests never ended, which a time limit on the run showed. The probe of §3.9
  ran the feed, the sockets, and the live decoder of the binding against the test daemon on
  a Mac.
- **The format description of a stream** (§4), `formatDescription(of:)` of
  `apple/IrisKit/Sources/IrisKit/SampleBuffers.swift`, from the configuration that the live
  decoder gives. `SampleBufferTests.swift` hands it the parameter sets that ffmpeg wrote for a
  stream of 64 by 64 pixels (`crates/iris-mp4/tests/ffmpeg_hev1.rs`) and an AAC configuration.
  It reads back the media type, the size of the picture, the three sets, the NAL length of
  four bytes, the sampling rate, the channels, the frames in a packet, and the
  `AudioSpecificConfig`. It covers three refusals with the status of the platform: an HEVC
  stream without sets, sets that are none, and an AAC stream with no sampling rate. On
  2026-11-29 each rule was broken by hand in turn and a test failed under each. The platform
  takes an AAC configuration with an empty `AudioSpecificConfig` or with no channel, and the
  function adds no rule to its own: `iris-mp4` reads both from the init segment.
- **The sample buffer of a sample** (§4), `sampleBuffer(of:in:format:showing:)` and
  `readySample` of the same file. The buffer holds one sample over its range of the message,
  through a block buffer that holds the message and frees it with the buffer.
  `SampleBufferTests.swift` reads back its bytes, the address they lie at, its one sample and
  its length, its presentation time and duration in the timescale of the binding, and its
  format. It covers a message that is a slice, a buffer that outlives its message, the mark
  of a sample that is no sync sample, and the mark for immediate display. It probes the end
  of the message at the bound and one byte past it, and refuses a sample of no bytes. On
  2026-11-29 each rule was broken by hand in turn and a test failed under each. No test
  shows that the message is released when the platform refuses a block buffer.
- **The pairing of picture and sound** (§4), `Pairing` of
  `apple/IrisKit/Sources/IrisKit/Pairing.swift`, over the sound clock that the binding
  exports. It says how each sample of the two feeds of a camera is shown. Until the first
  fragment of the sound, a sample of the picture is shown on arrival. From then a sample
  plays at a running time: its media time, less that of the first fragment of its feed since
  the feed started, plus the offset of its feed. A sample buffer shown at a running time
  carries that time in nanoseconds. `PairingTests.swift` holds the example of
  `iris_client::sound_clock` as play times. It covers a sample after the first of each feed,
  an early arrival that moves the sound, and a restart of each feed. It covers the times
  that the clock refuses, at the edge of its range, which leave the pairing as it was. On
  2026-11-29 each rule was broken by hand in turn. One break left every test passing: a
  fallback for an offset that the clock leaves out. It could never differ and was removed.
- **The picture's sink** (§4), `LayerSink` of `apple/IrisKit/Sources/IrisKit/PictureSink.swift`,
  behind the protocol `PictureSink` that the model of a view is tested through. It holds an
  `AVSampleBufferDisplayLayer` and the receiver of its renderer, and enqueues each sample for
  immediate display. A function names what an answer of the receiver means for a view.
  `PictureSinkTests.swift` hands that function each answer but one: the lost decoder, which
  a program cannot make (§3.9). The other tests use a layer in no window. They cover a sample
  taken by a configured sink, a sample before any configuration, and a sample outside its
  message. They cover a configuration of sound, a configuration that the platform refuses
  after one it took, and a sample after a flush. On 2026-11-29 each rule was broken by hand
  in turn and a test failed
  under each. No test shows what a flush does to the renderer, or that a frame is shown on
  arrival: the runs of §3.9 enqueued the same way in a window. The sink lives on the main
  actor, where the platform keeps a display layer. A first version did not, and the builds
  of the app warned of it while they ended with success. So `iris-tools apple check` stops
  on a warning of the tests or of a build, and a clean tree prints none.

  The sink takes a sample to show on arrival or at a running time. The first sample for a
  running time starts the synchronizer of the sink on the time of the host clock
  (`HostTime.swift`), and a sample on arrival leaves it stopped. The tests read the rate of
  the synchronizer and its time against the host clock, and the host time in nanoseconds. On
  2026-11-29 each of these rules was broken by hand in turn and a test failed under each.
  That a frame is shown at its running time is **unverified**: no test reads the screen, and
  §3.9 timed frames by a synchronizer that ran on media time.
- **The input of a view** (§4), `LivePicture` of
  `apple/IrisKit/Sources/IrisKit/LivePicture.swift`: the live decoder of the binding and a
  `PictureSink`, as the `LiveTaking` of a feed. `LivePictureTests.swift` hands it the messages
  of `LiveBytes` over a sink that records. It covers the configuration of an init segment,
  the sample of a fragment with its message, and a frame before the sync frame, which never
  reaches the sink. It covers what each answer of the sink leads to: a fragment taken, a
  sample dropped, and for a lost decoder a flush and the end of the session. It covers a
  configuration that the platform refuses, an empty message, and a reset. On 2026-11-29 each
  rule was broken by hand in turn and a test failed under each. The lost decoder is handed
  over by the fake sink alone: the platform's own report of one has no test (§3.9).

  With a pairing, the input reads the host clock as each message arrives and asks the
  pairing when the sample is shown. A reset starts the picture over in the pairing. The
  tests use a clock that reads listed times. They cover a picture before the sound, a
  picture after it, the arrival of each message, and a reset. On 2026-11-29 each of these
  rules was broken by hand in turn and a test failed under each.
- **The sound of a view** (§4), `AudioSink` of
  `apple/IrisKit/Sources/IrisKit/SoundSink.swift`, behind the protocol `SoundSink`, and
  `LiveSound` of `LiveSound.swift`, the input that feeds it. The sink holds an
  `AVSampleBufferAudioRenderer` and its receiver, which comes from the synchronizer of the
  picture of the view. It enqueues each sample for its running time, and the first starts
  the synchronizer on the time of the host clock. A function names what an answer of the
  receiver means. A flush that the receiver suggests because the output changed flushes the
  sink. One that it suggests because the system flushed leaves the sample as taken: a live
  feed goes on from the present. `SoundSinkTests.swift` hands that function each answer,
  made by hand. Its other tests use a renderer in the test process. They cover a sample
  taken, a sample before any configuration and outside its message, a configuration of a
  picture, and one that the platform refuses. `LiveSoundTests.swift` hands the input the messages of
  `LiveBytes` over a sink that records. It covers the configuration, the running time of a
  sample, each answer of the sink, a sample that is not placed, and a reset. On 2026-11-29
  each rule of both files was broken by hand in turn and a test failed under each. The
  input of a picture and the input of a sound read a message through one function
  (`LiveInput.swift`). No test hears a sample.
- **The sound of the focused view** (§4, §6). The tile of the main stream of a camera with
  sound has a switch of that sound (`Connection.tile(for:kind:)`, `LiveTile.sound`). Its
  audio feed plays through a sink under the synchronizer of the picture, and one pairing
  places both inputs (`pairedInputs` of `LiveSound.swift`). The grid suspends the sound of a
  focus while the scene is in the background, and turns it off as the focus is left. The
  focused view has a button that turns the sound on and off (`apple/Iris/PictureView.swift`).
  On iOS the app takes the audio session for playback while a sound plays (`DeviceAudio`).
  Once the sound has played, the picture stays held until the focus is left.

  `ConnectionTests.swift` covers which tile has a sound, the URL and the bearer of its
  audio feed, and the audio it takes. It reads the timebase of the layer of a tile: stopped
  before the sound, and running once a sample of the sound arrived. `LiveGridTests.swift`
  covers the sound of a focus that is left, of another camera focused, of the background,
  and of a closed grid. `LiveSoundTests.swift` covers two inputs made together: the picture
  is held once the sound plays. On 2026-11-29 each rule was broken by hand in turn and a
  test failed under each.

  On 2026-11-29 the app ran on the test Mac against the test daemon, built by
  `just apple-mac` with the probe of the entry of the live views, and with the output of
  the Mac muted. A camera with sound was focused, on a main stream of 3840×2160 at 30 frames
  a second, and its sound was turned on.

  - The clock of the picture ran from the sound's start, and the view showed 27 to 34 frames
    a second in each interval of five seconds.
  - In one run of 40 seconds the platform reported 58 frames dropped, about one in twenty.
    In another of 30 seconds it reported one. Before the sound, the same view dropped none.
  - In the second run the input scheduled each of 900 frames between 22 and 500 ms after
    its enqueue, and two behind it. Each frame played 33 ms after the one before, and none
    before it. The frames after a sync frame arrive late, as §3.9 measured, and the hold of
    `13-audio.md` §10.4 is half a second.

  Nothing was heard in these runs, and none of them was made on an iPhone.

  On 2026-11-29 a person used the app that `just apple-device` and `just apple-mac` built
  from this tree, on an iPhone and on the Mac, against the test daemon. They said that the
  picture and the sound of the cameras work on both. That is the one record of a picture
  seen and a sound heard in the app. It says nothing of how far the sound is from its
  picture, or of the frames that the platform dropped.
- **The switch of a sound** (§4, §6), `SoundSwitch` of
  `apple/IrisKit/Sources/IrisKit/SoundSwitch.swift`. The sound of a view is off at first.
  While it is on and not suspended, its feed runs and the app holds the audio of the device,
  through the protocol `AudioSession`. A suspension stops the feed and gives the audio back,
  and the sound stays on, so it plays again once it is resumed. `SoundSwitchTests.swift`
  covers each of these over a scripted session and a session of audio that counts. It
  covers a sound that the daemon does not have. On 2026-11-29 each rule was broken by hand
  in turn and a test failed under each.
- **The model of a live view** (§4, §6), `LiveView` of
  `apple/IrisKit/Sources/IrisKit/LiveView.swift`. `LiveViewTests.swift` runs it over scripted
  sessions. It covers what each event of the feed shows: a fragment taken, an oversized end
  with its pause, and a refusal with its status. It covers a failure with its text and
  without one, a closed session, and a stream without a feed. It covers a start, a second
  start, a stop, which closes the session and resets what took the messages, and a start
  after a stop. An
  event of a run that was stopped changes nothing. On 2026-11-29 each rule was broken by hand
  in turn and a test failed under each. Whether a stop releases the decoder of the platform
  is **unverified**: the stop flushes the receiver, and no run measured what the system then
  holds.
- **The caption of a live view** (§6), `LiveView.Phase.caption`. A view that is live and one
  that is not started have none. The others say what the view waits for or why it shows no
  picture. They carry the pause after a frame too large, in whole seconds and one at least.
  They carry the status of a refusal and the text of a failure. `LiveViewTests.swift` holds
  the words of each. On 2026-11-29 each was broken by hand in turn and a test failed under
  each.
- **The tiles of a connection** (§4), `Connection.tile(for:kind:)` and `LiveTile`. A
  connection that shows a camera list makes the tile of a stream of a camera: its feed at the
  origin, with the bearer, and a sink with its layer. The connection keeps the origin and the
  bearer as one value, so a sign-out forgets both. The tests of `ConnectionTests.swift` cover
  the URL and the bearer of the session a tile opens, for the sub and the main stream. They
  cover no tile without a camera list, after a refusal, after a sign-out, and for a camera
  whose id is none. On 2026-11-29 each rule was broken by hand in turn. One break at first
  left every test passing: a sign-out that kept the origin and the bearer. A test was added
  for it.
- **The grid of a connection** (§4), `Connection.grid` and `LiveGrid.close()`. A connection
  that shows a camera list holds the grid of it. When it leaves the list it closes the grid:
  every view stops, the focus is left, and the grid starts nothing again. So no feed outlives
  a sign-out or a refusal, and a connection that lists its cameras again makes its grid
  afresh. `ConnectionTests.swift` and `LiveGridTests.swift` cover each of these over scripted
  sessions. On 2026-11-29 each rule was broken by hand in turn and a test failed under each.
- **Which live views run** (§4, §6), `LiveGrid` of
  `apple/IrisKit/Sources/IrisKit/LiveGrid.swift`. The grid has a tile for each camera, on its
  sub stream. A tile runs while it is on screen, up to sixteen in the order of the list. A
  focused camera runs alone, on its main stream. Nothing runs from the moment the scene of
  the app is in the background until it is active again. A scene that is inactive changes
  nothing: it is passed on the way to the background and on the way back.
  `LiveGridTests.swift` covers each rule over tiles whose sessions are scripted, with the cap
  at two and a tile past it. On 2026-11-29 each rule was broken by hand in turn and a test
  failed under each. The cap is sixteen on an iPhone as on a Mac: §3.9 drew sixteen streams
  on each.
- **The live views in the app** (§4, §6), `apple/Iris/CamerasView.swift`, `PictureView.swift`,
  and `PictureLayer.swift`. The grid draws a tile for each camera, and each tile hosts the
  layer of its view under the caption of its state. A tile tells the grid when it comes on
  screen and when it leaves. A tap focuses its camera, and the focused view has the way back.
  On an iPhone the root view hands each phase of the scene to the grid. On a Mac it hands
  none, and a Mac app is not suspended. Which phases a Mac app is told of is **unverified**.
  No test draws these views.

  On 2026-11-29 the app ran on the test Mac and on an iPhone against the test daemon, built
  by `just apple-mac` and `just apple-device`. A probe that is not in the tree was built into
  it for the runs. Every five seconds it printed the state of each view and the frame counts
  of `loadVideoPerformanceMetrics` of each renderer. The grid held six tiles or more, on
  H.265 sub streams of up to 1920×1080 at 30 frames a second.

  - On each device every tile was live and showed between 28 and 33 frames a second in each
    interval, with none dropped, over 30 seconds or more. The first interval after sessions
    opened read up to 41: a session opens with media of the past (§3.9).
  - A focus showed a main stream of 3840×2160 at 30 to 32 frames a second, with none
    dropped, while every tile of the grid was stopped. All tiles were live again at the
    second reading after the focus was left.
  - On the iPhone another app was launched over the app for 35 seconds. Every view was
    stopped at the reading before the app was suspended, and every tile was live at the
    first reading after its return.
  - On the Mac a sign-out stopped every view, and the connection held no grid after it.

  No person looked at the screen in these runs, and nothing was heard.
- **The recording of a window** (§4, §6), `RecordingLoader` and `Recording` of
  `apple/IrisKit/Sources/IrisKit/Recording.swift`. The loader asks the daemon for the
  segments of a stream in a window, the events of the camera, and the playlists, and passes
  each answer through its check of the binding. It gives the selection a player is handed
  and the timeline of the window, or the first refusal as a `Refusal`. A window in which
  nothing was recorded is asked for no playlist and has no selection. The sound is asked for
  with the main stream of a camera with sound, and a sound that does not arrive leaves the
  picture to play alone, as in the Linux viewer (`crates/iris-gui/src/playback.rs`).
  `RecordingTests.swift` covers each of these over a fetcher that answers by path: the order
  of the requests, the bearer, the page of events, each refusal, and what the timeline maps
  through. On 2026-11-29 each rule was broken by hand in turn and a test failed under each.
  The model of playback holds the recording of its window.
- **The loader of the playlists** (§4), `PlaylistLoader` of
  `apple/IrisKit/Sources/IrisKit/PlaylistLoader.swift`, an `AVAssetResourceLoaderDelegate`.
  A player asks it for each playlist under the scheme `iris-playlist`, with the name of the
  playlist as the one component of the path. A function gives the answer: the body of that
  name from the selection the loader holds, under the content type `public.m3u-playlist`,
  or nothing. The loader holds one selection, replaced whole, and none once it is dropped.
  `PlaylistLoaderTests.swift` covers each name of a selection and a name it does not hold.
  It covers nine URLs that are none of the loader: another scheme or host, a user, a port, a
  query, a fragment, a deeper path, and no path. On 2026-11-29 each rule was broken by hand in turn
  and a test failed under each. The method of the delegate that finishes a request of a
  player has no test: no test can make such a request. §3.10 records a player that played
  what it answers, on a Mac and on an iPhone.
- **The model of playback** (§4, §6), `Playback` of
  `apple/IrisKit/Sources/IrisKit/Playback.swift`. It holds the window a person picked, and
  fetches the recording of that window: the main stream of the camera, with its sound when
  the camera records sound. A window that was recorded is handed to the loader of the
  playlists and opened in the player, which plays. A window with nothing recorded says so
  and keeps its timeline, and a refused window shows its refusal. A window that loads closes
  what played before it. The answer of a request that another followed sets nothing, and
  neither does one that arrives after playback was left. Leaving closes the player and
  leaves the loader no selection. The player is behind the protocol `RecordedPlayer`, and
  `PlaybackTests.swift` runs the model over a player that records and loads that a test
  answers. On 2026-11-29 each rule was broken by hand in turn and a test failed under each.

  The model reads the player every quarter second, as the Linux viewer does. The playhead is
  the wall time that the timeline maps the place of the player to, so it never rests in a
  gap. A player that failed is closed, and playback shows its failure. A touch on the
  timeline seeks to its time: to an event within five seconds of it, and in a gap to the
  next recorded instant. The player may land within half a second of the place, since a
  seek to the very frame took up to two seconds (§3.10), and the playhead then shows where
  the player is. The tests cover each of these with a player whose place a test sets. On
  2026-11-29 each of these rules was broken by hand in turn and a test failed under each.

  The player of the platform is `AVRecordedPlayer` of `RecordedPlayer.swift`: an `AVPlayer`
  and the `AVPlayerLayer` its picture is drawn in. It sets the loader as the delegate of its
  asset, reads its place once its item is ready, and gives the description of the error of
  an item that failed. It holds the audio of the device while it plays.
  `RecordedPlayerTests.swift` runs a player in the test process with no media. It covers a
  player that opened nothing, the audio taken once and given back, and a player whose loader
  holds no playlist, which fails. One test hands a player the playlist of a recording whose
  media is at a host that does not exist. It requires another failure than that of a player
  handed none, so the player asked its loader. On 2026-11-29 each rule was broken by
  hand in turn. One break at first left every test passing, a player that asks no loader,
  and that test was added for it. No test plays media: §3.10 records a player that did.

  The grid holds the playback of the recordings of a camera while they are open
  (`LiveGrid.openRecordings(of:)`, `leaveRecordings()`). No live view runs meanwhile: the
  tiles and the focused view stop, and the sound of the focus is suspended. Leaving the
  recordings closes their playback and starts the live views that were shown. The
  background pauses the playback, and a closed grid closes it, so a sign-out leaves no
  player and no playlist. `LiveGridTests.swift` covers each of these over playbacks with a
  player that records. On 2026-11-29 each rule was broken by hand in turn. One break at
  first left every test passing, a pause that left the model saying it plays, and a test
  was added for it.

  The connection makes the playback of a camera of its grid (`Connection.playback(of:)`):
  the loader of recordings at its origin with its bearer, and the player of the platform.
  It opens on the hour before the present. `ConnectionTests.swift` covers the request of a
  window with its URL and its bearer, the hour it opens on, a sign-out, which closes the
  playback, and a connection without a camera list, which makes none. On 2026-11-29 each
  rule was broken by hand in turn and a test failed under each. The playback view of the
  app shows it (the entry of playback in the app below).
- **The window a person picks** (§6), `WindowChoice` of
  `apple/IrisKit/Sources/IrisKit/WindowChoice.swift`. A choice opens on the last hour before
  the present. A person picks 15 minutes, an hour, six hours, or 24 hours, and steps the
  window one length earlier or later. A later step never ends past the present and never
  moves the window back. The present is handed in, so the choice reads no clock.
  `WindowChoiceTests.swift` covers each length and its label, each step, the present as a
  bound, and the edges of the range of time, where a step stays and a window is cut. On
  2026-11-29 each rule was broken by hand in turn and a test failed under each. The model
  of playback holds the choice.
- **Playback in the app** (§4, §6), `apple/Iris/PlaybackView.swift`. A button of the focused
  view opens the recordings of its camera. The view hosts the layer of the player under the
  caption of its phase (`Playback.Phase.caption`, with a test of each). It draws the
  timeline in a `Canvas` as the Linux viewer draws its own. That is the spans, the events, a
  tick at each step, and the playhead, each where the timeline of the binding places it. A
  touch
  seeks to the time under it. A menu picks the length of the window, two buttons step it,
  and one pauses and plays. The view opens the window and reads the player while it is
  shown. No test draws these views.

  On 2026-11-29 the app ran on the test Mac and on an iPhone against the test daemon, built
  by `just apple-mac` and `just apple-device` with a probe that is not in the tree. The
  probe drove the models as a person does and printed their states. The output of the Mac
  was muted, and on the iPhone the probe paused each window as it was ready.

  - On each device a camera was focused and its recordings opened. The focused view stopped,
    and playback was ready within two seconds. On the Mac its place moved 2.0 s in each 2 s.
  - A seek to the middle of an hour took 0.33 s on the Mac and 0.53 s on the iPhone, and
    landed 0.31 and 0.50 s before the place asked.
  - A step one hour earlier and a pick of 15 minutes each gave a ready window.
  - Leaving the recordings started the focused view again, and leaving the focus every tile.

  Nothing was seen or heard in these runs.
- **The signing settings** (§4), `iris-tools apple signing`
  (`crates/iris-tools/src/apple/signing.rs`), which `just apple-signing` runs. Its unit tests
  give it the subjects of certificates. They cover the team as a unit of ten capital letters
  and digits, with nine and eleven refused, and the count in the refusal for no team and for
  two. They cover the mode of the file, a file that is there, and that no message holds the
  team. `tests/apple.rs` of the crate runs it with a script in place of `security` and
  `openssl`. On 2026-11-22, on a Mac, the step wrote the file from the certificates of that
  Mac and printed its path alone. The file had the mode `-rw-------` and the three settings,
  and a second run left it as it was. The entry below records the builds signed with it.
- **The app** (§4, §6), `apple/Iris/` with `apple/project.yml` and `apple/Iris.xcconfig`. Four
  views draw the phases of `Connection`. One is the form for an origin and a bearer, with the
  refusal of the last attempt under it. The others are a progress view, the wait on the local
  network, and the live views of the cameras, which say so when the origin is plain HTTP. No
  test draws a view. `iris-tools apple check` stops before any other step when the signing
  file is absent.
  After the tests of the package it writes the Xcode project and builds the app for macOS, the
  iOS simulator, and iOS. `tests/apple.rs` of the tool pins the arguments of each command, with
  a script in place of `xcodegen` and `xcodebuild`. On 2026-11-22 each rule of that step was
  broken by hand in turn, and a test failed under each.

  On 2026-11-22, on a Mac, `just apple-check` built the three apps with Swift warnings as
  errors and ended with `apple-check: the Swift tree checked`. These commands then read the
  apps under `target/apple-xcode/Build/Products/`:

  - `codesign -d -vv` printed one line that starts `Authority=Apple Development`, for the macOS
    app and for the iOS app. `codesign --verify --strict` exited with 0 for each.
  - `codesign -d --entitlements - --xml` printed `keychain-access-groups` once for each of the
    two. The simulator app is signed ad hoc.
  - `plutil -extract NSAppTransportSecurity.NSExceptionDomains json -o -` printed six keys for
    the plist of the simulator app and of the macOS app. They are the four ranges, `127.0.0.0/8`,
    and `::1`.
  - The macOS app, started from its binary, ran for six seconds and was then stopped.

  The app was shown no daemon, and no one looked at a screen of it: both are **unverified**
  (§10).
- **The app on an iPhone** (§4), `iris-tools apple device`
  (`crates/iris-tools/src/apple/device.rs`), which `just apple-device` runs. Its unit tests
  give it lists of devices as `devicectl` writes them. They cover the three conditions of a
  paired physical iPhone, a device with a property missing, and the choice among none, one,
  and two. They cover a named device chosen without a list, and the form of an identifier.
  `tests/apple.rs` of the tool runs the step with a script in place of each command. It pins
  the arguments and the order of the commands, the order of the three sources of a device,
  and the error of each command that fails. It shows that the list is removed once read and
  that no message holds a device. On 2026-11-22 each rule of the step was broken by hand in
  turn. One break left every test passing: a signing file that cannot be read was called
  absent. A test was added, and it failed under that break.

  On 2026-11-22, on a Mac with one paired iPhone, `just apple-device` chose that phone from
  the list of `devicectl`. In that list the simulators carry the pairing state `paired` as the
  physical devices do, and `hardwareProperties.reality` tells them apart. The step built the
  signed app for the phone and installed it: `devicectl` printed `App installed:`. The phone
  was locked, and `devicectl` ended the launch with "the device was not, or could not be,
  unlocked". On the same date, with the phone unlocked, the step installed the app again.
  `devicectl` printed `Launched application with`, the bundle identifier, and `bundle
  identifier.`, and the step ended with `apple-device: the app installed and launched`. What
  the app showed there is **unverified** (§10).
- **The live check** (§4), the suite `LiveDaemon` of
  `apple/IrisKit/Tests/IrisKitTests/LiveDaemonTests.swift` and `iris-tools apple live`
  (`crates/iris-tools/src/apple/live.rs`), which `just apple-live` runs. The suite sends the
  request for the camera list to the daemon that `IRISD_API` names, with the bearer of
  `IRISD_TOKEN`, through `Transport`. It passes the answer through `checkCameras` and requires
  one camera or more. It is off unless `IRIS_LIVE` is `1`. The step stops before any command
  when a variable is missing or empty. It runs that suite alone and puts neither value in an
  argument or a message.

  A second check of the suite opens the live feed of the sub stream of the first camera the
  daemon lists, through `LiveSockets`. It hands each message to the live decoder and requires
  thirty samples within thirty seconds. The decoder refuses a fragment before its
  configuration, so the samples came after one. No message of the suite names a camera.

  A third check fetches the last ten minutes of the sub stream of that camera through
  `RecordingLoader`, so each answer passes its check of the binding. When the window
  recorded something, it requires that the entry of the selection lists media on the
  origin. A window in which nothing was recorded passes too, so the check does not show
  which window the daemon was asked for. No message holds a URL of the entry, whose
  references carry capabilities.

  `swift test --filter` with a name that matches no test printed "No matching test cases were
  run" and exited with 0, on 2026-11-22. A suite that was renamed would pass that way. So
  each check leaves its line in the file that `IRIS_LIVE_PASSED` names once it has passed,
  and the step fails without the line of each. `tests/apple.rs` of the tool covers each of
  these rules with a script in place of `swift`. On 2026-11-22 each rule of the step was
  broken by hand in turn, and a test failed under each. On 2026-11-29 the rules of the lines
  were broken the same way.

  On 2026-11-22, on a Mac, with the suite on and no variable set, the suite failed with the
  issue that names `IRISD_API`. With the suite off it was skipped. Then `just apple-live` ran
  with the origin and the bearer of the test daemon in its environment. The origin was plain
  HTTP at a private address. The suite passed, and the step ended with `apple-live: the camera
  list of the daemon passed the check`. That run shows the transport, the bearer, and the
  check against a daemon from a test process on macOS. It shows nothing of the app, of
  transport security in an app, or of iOS: those are **unverified** (§10).

  On 2026-11-29, on a Mac, `just apple-live` ran against the test daemon with both checks.
  The suite passed, and the step ended with `apple-live: the camera list and a live feed of
  the daemon passed the check`. That run shows a live session of the Swift transport and the
  live decoder of the binding against a daemon, from a test process on macOS. The suite was
  then broken by hand in five ways in turn, and the step failed under each. They were a
  sample more than the feed reads, no line of either check, a line that replaces the lines
  before it, and a feed read without its init segment.

  On that date `just apple-live` ran with the third check, and the step ended with
  `apple-live: the camera list, a live feed, and a recording of the daemon passed the check`.
  That run shows the three requests of a recording and their checks against a daemon, from a
  test process on macOS. The check was broken by hand in three ways. With no line left, and
  with media required at another origin, the step failed. With a window a week ahead it
  passed, by the rule for a window in which nothing was recorded.
- **Mutation testing of the binding and of the build steps** (§4). On 2026-11-22, on Linux,
  `just mutants` ran over the Rust files of this part of the viewer, in three runs:
  - `error.rs`, `origin.rs`, `request.rs`, and `camera.rs` of `crates/iris-ffi/src/`. It tested
    20 mutants: 13 caught, 7 unviable, none missed.
  - `crates/iris-tools/src/apple.rs` and the five modules of `crates/iris-tools/src/apple/`. It
    tested 98 mutants: 95 caught, 3 unviable, none missed. Earlier runs of that day missed
    mutants in these files, and each got a test before this run. A later run of that day,
    with the handoff added, went over `handoff.rs`, `mac.rs`, `device.rs`, and `signing.rs`
    of that directory and `apple.rs`. It tested 92 mutants: 88 caught, 4 unviable, none
    missed.
  - `crates/iris-tools/src/standards/swift.rs`, which reads the Swift of the tree for `just
    standards`, with three of the files above as they then were. It tested 106 mutants: 91
    caught, 3 unviable, 11 timed out, 1 missed. Each of the eleven changes the arithmetic that
    moves the reader forward, so a test ran until its time was up. The one missed turns the
    bound of the loop in `classify` from `<` into `<=`. At the end of the bytes nothing starts,
    so the loop ends as it did: the mutant changes no result.

  On 2026-11-29, on Linux, `just mutants` ran over the Rust files that the live views changed
  after the runs of the round trip above, in three runs:

  - `crates/iris-tools/src/apple.rs` and the modules `check.rs`, `device.rs`, `mac.rs`, and
    `live.rs` beside it, once a warning of a build stops a step. It tested 57 mutants: 55
    caught, 2 unviable, none missed.
  - `sound.rs` and `lib.rs` of `crates/iris-ffi/src/`. It tested 3 mutants: 2 caught, 1
    unviable, none missed.
  - `crates/iris-tools/src/apple/live.rs`, with the line of each check in its mark. A first
    run missed one of 17 mutants: a mark that cannot be read counted as a mark that is
    absent. A test was added, and the run after it caught all 17.

  On that date four more runs went over the Rust files that playback changed:

  - `window.rs`, `segments.rs`, `request.rs`, and `origin.rs` of `crates/iris-ffi/src/`. It
    tested 27 mutants: 19 caught, 8 unviable, none missed.
  - `events.rs` and `playback.rs` of that directory. It tested 20 mutants: 16 caught, 4
    unviable, none missed.
  - `timeline.rs`, and `playback.rs` once the selection kept its timing. It tested 32
    mutants: 28 caught, 4 unviable, none missed.
  - `crates/iris-tools/src/apple/live.rs`, with the line of a recording in its mark. It
    tested 17 mutants and caught each.

  Swift has no such tool in this tree. For the hand-written Swift, the entries above record
  the rules that were broken by hand instead.

## Sources

- Apple, "NSAllowsLocalNetworking":
  <https://developer.apple.com/documentation/bundleresources/information-property-list/nsapptransportsecurity/nsallowslocalnetworking>
- Apple, "NSExceptionDomains", read on 2026-11-22:
  <https://developer.apple.com/documentation/bundleresources/information-property-list/nsapptransportsecurity/nsexceptiondomains>
- Apple, TN3179 "Understanding local network privacy", whose passages in §4 were read on
  2026-11-22:
  <https://developer.apple.com/documentation/technotes/tn3179-understanding-local-network-privacy>
- Apple developer forums, thread 20421 (the unsupported header option) and thread 764636
  (low-latency playlists through a resource loader):
  <https://developer.apple.com/forums/thread/20421>,
  <https://developer.apple.com/forums/thread/764636>
- UniFFI user guide for version 0.32, Swift bindings and futures:
  <https://mozilla.github.io/uniffi-rs/0.32/>
- Mozilla application-services, Swift package distribution:
  <https://mozilla.github.io/application-services/book/design/swift-package-manager.html>
- Home Assistant iOS, `CameraHLSAssetLoader.swift`:
  <https://github.com/home-assistant/iOS/tree/main/Sources/App/Cameras/CameraPlayer>
- Moonfire NVR, API reference:
  <https://github.com/scottlamb/moonfire-nvr/blob/master/ref/api.md>
- go2rtc: <https://github.com/AlexxIT/go2rtc>
- Frigate, live view: <https://docs.frigate.video/configuration/live>
- AetherEngine, `SampleBufferRenderer.swift`: <https://github.com/superuser404notfound/AetherEngine>
- Tender for Frigate, `NativeLivePlayer.swift`: <https://github.com/sweebee/tender-for-frigate>
- IPCamKit, the CameraViewer example: <https://github.com/steelbrain/IPCamKit>
- MPEG file format conformance, box syntax:
  <https://github.com/MPEGGroup/FileFormatConformance>
- ITU-T H.265 (V11) (01/2026), High efficiency video coding, freely available from ITU:
  <https://www.itu.int/rec/T-REC-H.265-202601-I>
- ITU, "ITU Copyright Information", read on 2026-11-18:
  <https://www.itu.int/home/copyright/index.html>
- Apple, "Developer account overview", read on 2026-11-18:
  <https://developer.apple.com/help/account/basics/about-your-developer-account>
