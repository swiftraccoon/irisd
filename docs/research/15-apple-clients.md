# 15 — Apple clients

A viewer for iOS and macOS: a SwiftUI front end, Apple's media frameworks for decode and
display, and the Rust library crate `iris-client`, which the Linux viewer uses. The tree holds the
binding `iris-ffi`, the Swift package over it, and an app. The app connects to a daemon and shows
its cameras live, in a grid and one at a time, with the sound of the one. It plays the recordings
of a camera under a timeline. This document is the research that `AGENTS.md` rule 11 asks for.
§3 holds the dated records of what was measured. §4 lists each decision with the check that
settles it. §9 lists what the checks found beyond this design: in the daemon, in other
documents, and in the tests. §10 lists what stays **unverified**. §11 records what is built, in
Rust and in Swift, and what that code was checked against.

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
| Ping and Pong | RFC 6455 §5.5.2, §5.5.3 | "An endpoint MAY send a Ping frame any time after the connection is established and before the connection is closed."; "NOTE: A Ping frame may serve either as a keepalive or as a means to verify that the remote endpoint is still responsive."; "A Pong frame MAY be sent unsolicited. This serves as a unidirectional heartbeat." | The daemon sends no Ping; tungstenite answers a client's Ping with a Pong and the session goes on (`crates/iris-api/src/websocket.rs`) |
| Silence on a WebSocket | RFC 6455 §5.5.2, §5.5.3, §7.2.1 | The standard names no interval and no limit of silence: Ping and Pong are its only means of liveness, and when to give up on a peer is the endpoint's choice. "If at any point the underlying transport layer connection is unexpectedly lost, the client MUST _Fail the WebSocket Connection_." | A viewer sets its own limit of silence (§3.21, §4) |
| The request timeout of a URL loading system | Apple, "URLSessionConfiguration.timeoutIntervalForRequest", "URLRequest.timeoutInterval" | "The request timeout interval controls how long (in seconds) a task should wait for additional data to arrive before giving up. The timer associated with this value is reset whenever new data arrives. When the request timer reaches the specified interval without receiving any new data, it triggers a timeout. The default value is 60."; "If during a connection attempt the request remains idle for longer than the timeout interval, the request is considered to have timed out. The default timeout interval is 60 seconds." | Neither text names a WebSocket task, and neither says whether a Pong counts as data (§3.21) |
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
- Frigate's player of a live feed over Media Source Extensions holds a constant
  `RECONNECT_TIMEOUT` of 10000 ms on which its reconnect waits. It reports a stall when the
  buffered time passes 10 seconds, or when playback makes no progress for a timeout of 3 seconds
  by default. MediaMTX's WebSocket server sends a Ping every 30 seconds and sets a read deadline
  of 35 seconds, renewed by each Pong; its write deadline is 2 seconds. hls.js calls playback
  stalled when the position has not advanced for 1250 ms, and then nudges the playhead at most
  three times. These watch the media or the peer, not the arrival of messages (Sources, read on
  2026-12-07).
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
- Frames that arrive late behind a keyframe (§3.18) are a known cost of a keyframe, and a
  player either holds its picture for them or shows them late. These were read on
  2026-11-30 (Sources):
  - A text on video coding says why: intra pictures are "very large compared to
    inter-predicted pictures" and "often require multiple frame-times for transmission". An
    encoder vendor's guide says that periodic keyframes cause a spike that is "not
    recommended for video streaming". Both describe an encoder that refreshes a part of each
    picture in turn, which has no such spike. Whether a camera offers that is a setting of
    the camera.
  - A camera vendor's paper on latency says that the processing time of a camera varies
    with "whether the frame is an I-frame or a P-frame". It says that latency is "most
    affected, even up to several seconds, by the receiving buffer in the client", and of
    that buffer: "reducing the buffer will increase jitter, so you need to find a balance
    between jitter and acceptable latency." It measures latency as §3.18 does, from a time
    that the camera draws into its picture, and gives the method one frame interval of
    accuracy.
  - WebRTC sizes the hold of its video from the sizes of frames. Its filter takes the delay
    of a frame as its difference in size times "the reciprocal of link bandwidth", plus "the
    link queuing delay buildup". The hold is that delay for the largest frame against the
    average one, plus 2.33 standard deviations of the noise that is left. It leaves the
    frames behind a keyframe out of the fit ("removes all frame samples which arrives after
    a key frame").
  - WebRTC also lets a sender ask for a hold. Its guide gives zero for interactive video
    without sound ("we will want to play the frame as soon as possible"), 100, 150, or 200 ms
    as targets with sound, and 400 ms where a freeze costs more than a delay.
  - GStreamer holds 2000 ms in its RTSP source by default ("Amount of ms to buffer") and
    200 ms in its RTP jitter buffer.
  - The browser player of go2rtc stays one to two seconds behind. It plays at 1.1 times the
    rate when it is more than two seconds behind, and at the rate of the stream again under
    one second. In WebKit it seeks instead, when more than five seconds behind: "WebKit may
    stutter if playbackRate changes."
  - Frigate's guide ties the keyframe interval to how fast a view starts and recovers, and
    not to how even it is: "Values higher than the frame rate will cause the stream to take
    longer to begin playback." Its example of a main stream has a keyframe every two
    seconds.

  So a player that shows each frame on arrival is the choice of least latency, which WebRTC
  names for video without sound, and it is uneven behind a keyframe. The players that aim
  for an even picture hold 200 ms or more. A tile of the grid of this app is of the first
  kind, and its focused view holds half a second (§4).
- Firefox for iOS takes Rust components through Swift bindings that UniFFI generates, packaged
  as an XCFramework inside a Swift package (Mozilla application-services, Sources). That
  Element X ships Rust the same way is **unverified**: no source is recorded for it.

## 3. What a real decoder and a real build showed

The test machine is a Mac with Apple silicon, on macOS 27 with Xcode 27, Swift 6.4, and Rust 1.99.1.
For §3.1 to §3.5 the test daemon was a build of this repository's `irisd` whose commit was not
recorded. It recorded H.265 Main at 3840×2160 and 1920×1080 at 30 frames a second, and AAC-LC at
64 kHz in one channel. The probes reached it over plain HTTP on the daemon's network. Every result
of §3.1 to §3.4 is from macOS 27; none is from iOS, and none from an earlier macOS.

The probes of §3.1 to §3.5 were throwaway programs written for these runs. They were not kept, so no
reader can run them again. Those of §3.1 to §3.4 were Swift command-line programs compiled with
`swiftc -O` and run from a terminal. The probe of §3.4 also ran as an app bundle that the system
started. The probe of §3.5 was a Rust crate, a Swift package, and an XcodeGen description, built by
one shell script. Its call costs were taken by a release build of a benchmark program on macOS and
of a harness spawned inside the simulator. Each paragraph says what its probe did and measured. The
probes of §3.1 to §3.5 ran on 2026-11-15, in two sittings some hours apart, on different
streams of the same kinds. A figure given as a range spans every run of both sittings unless it says
otherwise. The figures are dated observations of the test machine, not measurements a reader can
repeat. A decision of §4 that rests on one names a second support or carries the word
**unverified**. §3.6 and each section after it is a separate sitting, with the date in its heading
and its conditions in its text. The scratch program of §3.6 is not in the tree, and its text names
the ffmpeg commands that the program ran.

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
| iOS simulator app, arm64 and x86-64 | yes | On arm64, iOS 26: the same checks pass as a program spawned inside the simulator; `xcodebuild test` never started its test process on this Xcode. On Xcode 27.2 it starts (§3.27) |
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
  it did for iOS 26 in §3.5. No decision of §4 needs it shown again. On Xcode 27.2 it starts
  (§3.27).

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
| Is a picture displayed? | With the layer in a window, `displayedPixelBuffer()` gave a buffer of the size of the stream, 1920×1080 or 3840×2160, after some seconds. With the layer in no window it gave none. Four tiles in the window were looked at, and showed live pictures that moved |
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
| Is a picture seen? | Six tiles on the iPhone were looked at, and showed live pictures that moved |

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

### 3.11 An export downloaded to a file (2026-11-29)

The app was built by `just apple-mac` with a probe that is not in the tree. It ran on the test
Mac against the test daemon, over plain HTTP at a private address. The probe asked for exports
of a test camera through a `URLSession`. They were one minute and ten minutes of a main stream
of 3840×2160 with its AAC sound, and ten minutes of a sub stream of 1920×1080. It opened each
file as an `AVURLAsset`, printed counts and times alone, and removed the file. `curl` read the
head of the same answers on the wire.

| Question | What the Mac showed |
|---|---|
| What is the head of an export on the wire? | `HTTP/1.1 200`, `Content-Type: video/mp4`, `Content-Disposition: attachment` with a file name, `Cache-Control: private, no-store`, and `Transfer-Encoding: chunked`. It declares no length |
| And of an export the daemon refuses? | 404 with a JSON body of 21 bytes for a window with nothing recorded. 400 with a JSON body of 32 bytes for a window over seven days. 401 with no body for a bearer it does not know |
| Can the head be checked before any of the body is kept? | Yes, by a data task. Its delegate received the head 0.01 to 0.15 s after the request. Answering `.cancel` there ended the task with the cancelled code and left no file. Answering `.becomeDownload` turned it into a download task, which wrote the body to a file |
| What does a download task report as it runs? | A callback about every 32 KiB with the bytes written so far. The length it expects is unknown, so there is a count of bytes and no fraction |
| Where does the file land? | In the temporary directory of the process, under a name of the system's that ends in `.tmp`. A move to another name in that directory succeeded |
| Is the file the export? | Each opened as a playable asset. The main stream had a video track and a sound track, and the sub stream a video track alone. The duration was within 20 ms of the window asked |
| How long does it take? | One minute of the main stream, 62 MiB, took 4.8 to 8.2 s in four runs. Ten minutes of the sub stream, 262 MiB, took 20 to 29 s in four runs. Ten minutes of the main stream, 611 MiB, took 47 s, and `curl` took 48 s for the same |
| What does the system do to a download of an app that is not in front? | The same ten minutes took 212 s, and in an earlier run were unfinished after nine minutes, with the file growing 1.3 MB each second. The 47 s above were measured in an app that was not in front either, and held an activity of `ProcessInfo` with the option `userInitiated` |
| How is a download stopped? | By a cancel sent to the download task, or by invalidating its session. Either ended it within 0.1 s with the cancelled code. A cancel sent to the data task it came from did nothing: the download ran to its end |
| What is left of a stopped download? | The partial file was in the temporary directory half a second after the cancel and gone five seconds after it. An app that was killed during a download left its partial file there, in three runs |

The async call `download(for:)` of a session gave the body of a refusal as a file beside its
status, and the delegate of its session received no progress callback.

**A body that ends early.** A program outside the tree served a streamed body on the HTTP
stack of the daemon, axum 0.8.9 over hyper, in the shape of the export route. It sent three
chunks of 64 KiB, and then an error from the stream of the body. `curl` ended with its code
for a transfer closed with data outstanding. A data task that became a download task ended with no
error, and its file held the 196,608 bytes that were sent. The same happened when the program
exited in the middle of the body, and with a fixture on the loopback that closes a chunked
body without its last chunk. So a download task does not tell an export that the daemon cut
short from a whole one. What HTTP says of such a body was not read here.

**What an export says of its length.** The daemon sends an init segment and then whole
fragments (`crates/iris-api/src/export.rs`). Each fragment ends in a trailer with its length
and a CRC-32C. The init segment holds an edit list for each track. The edit of the first
track, the picture, gives where presentation starts in its media and how long it lasts, in
milliseconds rounded up. The daemon computes both from every fragment it will send before it
sends the first byte (`edit_list` there). So the picture of a whole export ends within 89
ticks of 90 kHz before the end that its edit declares, and never after it.

`iris_mp4::reader::scan` read four exports of the test daemon with the CRC of each fragment
checked. They were one minute and 90 seconds of a main stream with its sound, one minute of
it between two instants that are no whole second, and ten minutes of a sub stream. Each
scanned to its last byte, with its picture 7 to 76 ticks before the declared end. A fragment of the
picture was 0.85 to 2.05 s long. Of every cut of these files at a fragment boundary, 519 in
all, each left the picture short of its declared end by 0.85 s or more, but for three. Those
three removed only the sound that follows the last fragment of the picture, in the three
exports with sound. A fifth download, of six hours, was cut inside a fragment by a time limit
of `curl`, and the scan stopped there. ISO/IEC 14496-12 was not read, so whether its text
calls a file incomplete whose media ends before its edit does is **unverified**: the rule
rests on the code of the daemon and on these files.

**Through what the tree builds.** The app was built by `just apple-mac` with a probe that is
not in the tree, and ran on the test Mac against the test daemon, with the app not in front.
The probe opened the recordings of a test camera and drove the models as a person does. It
marked a range, started its export, and read the file the export kept. One minute of the main
stream was kept after 7.2 s: 52 MiB, a video track and a sound track, 60.00 s, playable. Ten
minutes were kept after 46.1 s: 521 MiB, both tracks, 600.00 s. Each was kept only after the
check of its file passed, and under the file name of `iris-client`. A cancel three seconds
into ten minutes showed at once, and six seconds later no file was kept. A window that opened
during an export left it running and cleared the marks. Leaving the recordings left no file.
A mark asked for before the player had a place set nothing: the player had one 0.4 s after
the window was ready. The output of the Mac was muted, and nothing was seen or heard.

On 2026-11-30 the same probe ran in the app on an iPhone, built by `just apple-device`. One
minute of the main stream was kept after 7.1 s: 61 MiB, a video track and a sound track,
60.00 s, playable, after the check of its file passed. Leaving the recordings left no file.
The rows of the table above were measured on a Mac alone, and each is **unverified** on an
iPhone beyond that run.

No run stopped the test daemon or cut the network during a download. No background session
ran: one carries no data task, so the head could not be checked before the body is kept. No
save panel was opened, so what it offers for the file is **unverified**. §3.17 records the
share sheet of an iPhone with an export.

### 3.12 Thumbnails from keyframes (2026-11-29)

The app was built by `just apple-mac` with a probe that is not in the tree. It ran on the test
Mac against the test daemon, over plain HTTP at a private address, with the app not in front.
The probe asked for twelve keyframes along the last hour of a test camera, one at the middle of
each twelfth, as `thumbnail_times` of `iris-client` places them. It asked for the sub stream of
1920×1080 and for the main stream of 3840×2160. It wrote each answer to a file, made one image
from it with `AVAssetImageGenerator`, and removed the file. It kept no image and printed
counts, sizes, and times alone.

| Question | What the Mac showed |
|---|---|
| What is a keyframe answer? | 200 with a body of 163 to 445 KiB. A time of the next day gave 404 with a JSON body of 21 bytes |
| Does each make an image? | All 96 did, in eight runs of twelve. An image asked for at 320 pixels at most was 320×180, and at 160 pixels 160×90 |
| How long does one take? | The request took 19 to 294 ms and the image 10 to 76 ms |
| And twelve? | One at a time, 0.79 to 1.78 s. Two at once, 0.25 to 0.48 s |
| Does the main stream cost more than the sub stream? | No: its twelve took 0.25 and 0.27 s two at once, and those of the sub stream 0.48 s |
| What is left behind? | No file |

**Through what the tree builds.** The app was built again with a probe that is not in the
tree, and ran on the test Mac against the test daemon with the app not in front. The probe
opened the recordings of a test camera and read the strip of the model. For the last hour and
for two windows of a quarter hour, the twelve slots each showed an image of 320×180, 0.7 to
1.2 s after the window was ready. A window of a day showed an image in each slot that was
recorded and nothing in the others. A seek to the time of the first slot left the playhead
11 ms from it. The strip was empty while the next window was fetched and after the recordings
were left, and no file of a keyframe was left behind.

On 2026-11-30 the same probe ran in the app on an iPhone. The twelve slots of the last hour
and of two quarter hours each showed an image of 320×180, 1.7 to 2.1 s after the window was
ready. A seek to the time of the first slot left the playhead 145 ms from it. The strip was
empty while the next window was fetched and after the recordings were left, and no file of a
keyframe was left behind. The table above is of a Mac. No image was looked at.

### 3.13 Keeping an event (2026-11-29)

`curl` sent the request that `ApiOrigin::retain_event` of `iris-client` builds to the test
daemon, over plain HTTP at a private address: `POST /api/events/{id}/retain` with the bearer,
`Content-Type: application/json`, and a body of JSON. The event was one of a test camera
that was not kept, and it was released again at once.

| Question | What the daemon answered |
|---|---|
| What does a keep answer? | With the body `{"until":"<microseconds>"}`, 200 with `Content-Type: application/json` and the event as the event list gives it, 267 bytes, kept until the time sent |
| And a release? | With the body `{"until":null}`, 200 with the event, 255 bytes, kept until nothing. The event list held no kept event after it, as before |
| And an event that is not there? | 404 with a JSON body of 21 bytes |

The tests of the Swift transport read such a request at a fixture on the loopback (§11). A
`URLSession` sent it with the method `POST`, the bearer, `Content-Type: application/json`,
the length of the body, and the body as `iris-client` wrote it.

**Through what the tree builds.** The app was built by `just apple-mac` with a probe that is
not in the tree, and ran on the test Mac against the test daemon. The probe opened the last
hour of a test camera, sought to an event that was not kept, and asked the model to keep it.
The answer came in 6 ms. The event was kept for 30.000 days from the present, and the list of
the window held one kept event. The model then released it, in 6 ms, and the window fetched
again held no kept event, as before the run. In a window of a day the player could reach no
event. On that date a viewer held the oldest 2000 events of a window (§3.20, §4), and in that
window they lay where nothing was recorded.

On 2026-11-30 the same probe ran in the app on an iPhone. The keep was answered in 27 ms and
the release in 7 ms, the event was kept for 30.000 days between them, and the hour fetched
again held no kept event.

### 3.14 Picture in Picture on a Mac (2026-11-29)

The app was built by `just apple-mac` with a probe that is not in the tree. It ran on the test
Mac against the test daemon with the app not in front and the output muted. The probe made an
`AVPictureInPictureController` over the layer of the focused live view, an
`AVSampleBufferDisplayLayer`, with a playback delegate that says the content is live. It made
another over the `AVPlayerLayer` of recorded playback. It started each, stopped it four seconds
later, and printed what the delegate heard.

| Question | The focused live view | Recorded playback |
|---|---|---|
| Is Picture in Picture supported, and possible at once? | Yes, and possible with no wait | The same |
| Does it start with no touch of a person, from an app that is not in front? | It started 0.17 s after it was asked, and was active four seconds later | It started 0.05 s after it was asked, and was active four seconds later |
| What does the system ask of the delegate? | A render size, 707×398, as it starts. It did not set playing | Nothing: a player layer has no playback delegate |
| Does the picture go on? | The view stayed live | The playhead moved four seconds in the four |
| Does it stop when asked? | It had stopped 0.5 s after it was asked | The same |

**Through what the tree builds.** The app was built again with a probe that is not in the
tree, and the probe drove the models as a person does. A tile of the grid offered no Picture
in Picture. The focused view offered it, floated on a toggle while it stayed live, and came
back on the next. The recordings opened while the focus floated, and the focus came back. The
playback floated on a toggle. A window that opened while it floated brought it back, though
the model asked nothing: the system ends Picture in Picture when the player lets go of what it
played. After the recordings were left, Picture in Picture was no longer possible there.

**On an iPhone (2026-11-30).** The same probe ran in the app on an iPhone, built by
`just apple-device`. Nobody looked at the window that the system drew.

| Question | What the iPhone showed |
|---|---|
| Is Picture in Picture possible in the app as the tree builds it? | It is supported, and possible for neither layer |
| What makes it possible? | The background mode `audio` in the property list of the app, with an audio session of the category `playback` that is active. It was possible at once, with and without the option that mixes with the sound of other apps |
| Does a start that code asks for float the picture while the app is in front? | No. Ten seconds after the start was asked, with no touch of a person, the picture did not float |
| What happens when the app leaves the screen? | The picture floated within a second and a half, at 270×152, and stayed active for the half minute in the background |
| Does the picture go on there? | Not as the grid stands: it had closed the feed, as it does in the background (§4). Once the grid was told to run the focused view again, in the background, the view was live within five seconds and stayed live |
| And when the app is in front again? | The picture was still active and the view live. It stopped half a second after it was asked |

**Through what the tree builds, on an iPhone.** The app was then built with the audio
background mode and with a quiet hold of the audio while a view is focused. It was built with
the rule that a focused view whose picture floats runs in the background. A probe that is not in the
tree drove its models. The focused view offered Picture in Picture, and it was possible. A
toggle by code floated the picture within five seconds while the app was in front. The app
then left the screen for half a minute: the picture stayed active and the view stayed live
throughout. In front again, a toggle brought the picture back, and the view was still live.

**By a touch, on an iPhone (2026-11-30).** A user-interface test that is not in the tree
touched the buttons of the app on the test iPhone, against the test daemon, at a test camera
with no sound playing. A touch on the button of the focused view floated the picture, and
the button then offered to bring it back. At the home screen the picture floated with the
controls of the system and its mark of a live picture, and it still floated five seconds
later. In front again, the app said that the picture floats. The floating window lay over
the bar of the app there, where the system first puts it.

A touch on the button of playback floated the picture of a recording that played. Two
pictures of the home screen were taken six seconds apart. The clock that the camera draws
in its picture read six seconds apart in them, so playback plays on while it floats in the
background.

### 3.15 The discovery route as a viewer reads it (2026-11-29)

`curl` sent the request that `ApiOrigin::discover` of `iris-client` builds to the test daemon,
with a wait of two seconds: `GET /api/onvif/devices?wait_ms=2000` with the bearer. The daemon
answered after 2.02 s with 200, `Content-Type: application/json`, and a list of devices in
1415 bytes. A device holds the keys `endpoint`, `hardware`, `host`, `https`, `location`,
`name`, and `port`.

**Through what the tree builds.** The app was built by `just apple-mac` with a probe that is
not in the tree, and ran on the test Mac against the test daemon. The probe asked the model of
the app for one search. Devices were found 3.04 s after it was asked, each with a host and a
name, and each with an endpoint that no other had.

The stream lookup takes the credentials of a camera, and adding or removing a camera changes
what the daemon records. Neither was sent. What each answers to a viewer on the test daemon is
**unverified** here, and so is whether that daemon admits cameras through its API at all.
`05-ingest-events.md` and `07-architecture.md` describe the routes.

### 3.16 Adding and removing a camera (2026-11-30)

The first four paragraphs are read from the tree. The rest records a run on the test daemon.

**The routes.** `docs/design/phase2-interfaces.md` lists them, and
`crates/iris-api/src/provision.rs` holds their handlers. `POST /api/onvif/streams` takes a
host, a port, a scheme, and the credentials of a camera as JSON. It answers 200 with the
stream URL of each media profile of the camera. `POST /api/cameras` takes a camera as JSON and
answers 201 with the camera as the camera list gives it. `DELETE /api/cameras/{camera}`
answers 204 with no body. Each needs the root token and `[provisioning] enabled`, and answers
403 without. The other refusals are 400, 404, 409, 413, 502, and 503, each with a message in
JSON.

**One set of rules.** The Linux viewer is the one client that has used these routes
(`crates/iris-gui/README.md`). It held the rules of its form: what is trimmed and what must
be filled, the checks of the id and of the two stream URLs, and the streams to record. It
also held the event sources, the host that a lookup asks, and the port that follows the
scheme. They are in `iris_client::forms`, and the Linux viewer takes them from there, so the
two viewers hold one set (§5).

**A password in a body.** The bodies of both `POST` requests hold the password of the camera.
The `Debug` output of `HttpRequest` of `iris-client` shows the length of a body and none of
its bytes. A stream URL of an answer may carry a credential in its query, and the `Debug`
output of `ProfileStream` redacts it. UniFFI generates a Swift struct for a record, and such a
struct prints each of its fields. So no record of the binding has a field for a password or
for a stream URL.

**A removal from Swift.** `URLSession` sent the request of a removal to a fixture on the
loopback: `DELETE` at the path of the camera, with the bearer and no body. The fixture
answered 204, and the check of `iris-client` passed (`TransportTests.swift`).

**On a daemon, through what the tree builds.** A probe that is not in the tree ran the model
of the app on the test Mac against the test daemon. It ran the connection, the search, the
form, and the removal, over the transport of the app. The daemon serves plain HTTP, and the bodies
hold the password of a camera. So the probe reached the daemon through a tunnel, at a
loopback origin. The credentials came from a configuration file that git ignores, and
nothing printed them.

The search found the test camera among its devices 3.02 s after it was asked. A lookup of
that device took 0.31 s, and a lookup of the host of its typed stream URL 0.12 s. Each
answered more than one profile and filled both stream URLs. Each URL was an `rtsp` URL at the host
that was asked, with a query and no user, and the form took the first as it was.

An add under the id of a configured camera was refused in 13 ms with the status 409, and
the refusal carried the message of the daemon. The form kept its password, and the camera
list was as before. The add of the main stream alone, with no event source, was answered in
27 ms. The form showed the camera and held no password. The connection listed the camera as
one that the API added, and its grid had a tile for it. A live tile of the main stream of
that camera was live 0.92 s after it started.

The removal was answered in 33 ms with no refusal, and the camera list was as before. The
daemon then answered 404 for the camera. The run added one RTSP session on the test camera
for about a second. The streams of that camera that the daemon records made no reconnect
across it.

**A lookup over HTTPS.** A second run of the probe picked a found device of the kind that
`crates/iris-gui/README.md` describes. Such a device advertises HTTPS, here at port 443, and
answers ONVIF over HTTP alone. The lookup as advertised was refused in 0.13 s with
the status 502 and the message of the daemon. Without the check of the certificate it was
refused the same way in 0.16 s. With HTTPS off, the port of the form moved to 80 by the rule
of `iris-client`, and the lookup filled both stream URLs in 0.17 s. The form kept its
password across the three.

The runs did not cover a lookup that succeeds over HTTPS, or a lookup or an add that a
camera refuses for its credentials. They did not cover the sub stream and the event sources
of an added camera, or a daemon that admits no camera through its API. None of it ran on an
iPhone.

### 3.17 The screens, on a Mac and at the width of a phone (2026-11-30)

A probe that is not in the tree showed one screen of the app in one state at each launch,
against the test daemon. On the test Mac it drew the window into an image from inside the
app. That leaves the picture of a video layer black. On an iOS 27 simulator of an iPhone
390 points wide, `simctl` took the screen. The images held pictures of an installation and
were deleted once they were read.

The screens were the camera list, the focused view of a camera that the API added, and
playback with a marked range. They were also the sheet that adds a camera, and the form
three times: empty, with a picked device, and refused.

- **The playback view did not fit a phone.** It was laid out about 860 points wide on a
  screen of 390. A thumbnail that fills its cell reported the width of its picture. Twelve
  of them widened the strip, and the strip widened the view. The controls, the marks, the
  events, and the export were off the screen. The window of the Mac was wider than the
  strip, which hid the fault there. With the picture laid over its cell, the view fits: the
  picture, the strip of twelve, the timeline with the playhead and the marks, and the four
  rows under it.
- **A large title took the room of the picture on a phone.** The title of the focused view,
  of playback, and of the form stays in the bar.
- **The refusal of the form was out of sight.** It was under the last field, and the button
  that adds is in the bar. What a request says is at the foot of the view, outside the
  fields that scroll.
- **The port of the form had no label on a phone**, where the label of a field is its
  placeholder and the port is never empty.
- **The form said nothing of plain HTTP**, over which its two requests carry the password
  of the camera unencrypted. It says so under the fields of the camera.
- The sheet listed each found device by its label, with its hardware under it, and the row
  that opens the form for a typed stream URL. The focused view of an added camera showed
  the button that removes it beside the others of its bar.

**On an iPhone itself, by touch.** The simulator ran no user-interface test: the tools did
not reach its test service, and the runner never started. On the test iPhone the test of
§3.14 went through the app by touch and kept a picture of each screen. The pictures held an
installation and were deleted once they were read.

- The list of events opened as a sheet, with the kind and the time of each event and a
  button that closes it.
- A touch on the timeline moved the playhead, and two marks about half a minute apart made
  a range. The export of that range ran to its end, and the row offered to share it.
- The share sheet took the file as a video, under the name of the export and with its size.
  It offered to send it, to copy it, and to save it to the files of the phone. Nothing was
  sent or saved.
- The sheet that adds a camera, the form, and the refusal at the foot of the form were as
  on the simulator.
- The question before a removal opened from the button of an added camera. It named the
  camera, said what the daemon does, and had the one button that removes.

Not looked at: the save panel of a Mac, and the window of Picture in Picture there.

### 3.18 From the clock of a camera to the glass of an iPhone (2026-11-30)

`07-architecture.md` measures live latency with a camera pointed at a millisecond clock. No
such clock stood before a test camera. This section measures from the clock that the camera
draws into its picture, which shows whole seconds.

**Method.** A probe that is not in the tree showed one live view on the test iPhone, as the
app shows a view without sound, against the test daemon over the local network. It enlarged
the corner of the picture that holds the clock of the camera three times. Over it the app
drew the clock of the phone in milliseconds at each refresh, and the wall time that the
daemon gave the frame enqueued last. A user-interface test recorded the screen at about 29
frames a second.

For each second of the camera, the first recorded frame that shows it gives the time of
the phone within one recorded frame, about 33 ms. A program found those frames by the change
of the last digit and read the clock of the phone in them. Two of them were read by eye and
agreed.

Two clocks were set against the clock of the daemon. The probe asked the daemon for its
`Date` header every 16 ms or so for four seconds, before and after each run. The second of
the daemon began 1 to 9 ms after the same second of the phone. On the host of the daemon a
script asked the ONVIF device service of the camera for its time about 28 times a second
for ten seconds, four times. Each run put the second of the camera between 17 ms before and
26 ms after that of the daemon. All four agree on 8 ms before to 17 ms after.

**What it showed.** The times are on the clock of the phone, from the start of the second.

| Stream | Seconds read | When the second showed | Age of the stamp of the newest frame then |
|---|---|---|---|
| Sub, 1920×1080 at 30 frames a second | 21 | 93 to 161 ms on eleven seconds, 193 to 231 ms on ten | 19 to 44 ms |
| Main, 3840×2160 at 30 frames a second | 16 | 132 to 201 ms on nine seconds, 332 to 468 ms on seven | 13 to 48 ms |

The two clock readings move a figure by 26 ms down to 7 ms up.

- **The seconds alternate.** In both streams one second showed early and the next late. At a
  late second the stamp of the newest frame was as fresh as at an early one. So the picture
  of a late second was late before the daemon stamped it. The paragraphs after this list
  find why.
- **The early seconds bound the path.** From the clock of the camera to the glass, a sub
  stream took 161 ms at most and a main stream 201 ms at most, on the seconds that the
  camera did not hold back.
- **The share of the viewer is small.** A picture showed while the stamp of the newest
  frame was 48 ms old at most. The picture is that frame or the one before it, so the stamp
  of the daemon reached the glass within about 80 ms.
- **A frame arrives within milliseconds of its stamp.** On the phone a frame was enqueued a
  median of 10 to 11 ms after its stamp, on the clock of the phone. At the 95th percentile
  it was 38 ms (sub) or 71 ms (main). On the test Mac the median was 2 to 4 ms and the 95th
  percentile 69 to 103 ms, over 600 frames of each stream, with the two clocks within 6 ms.

**What it does not show.** The time from the lens to the clock that the camera draws is not
in these figures, so the 150 to 300 ms of the roadmap, from glass to glass, stays
**unverified**. The app draws the clock of the phone a refresh or two before the glass shows
it, which makes each figure that much too small. One test camera was measured, in one sitting.

**Why the seconds alternate.** A recording of fourteen seconds of each stream was exported
and read frame by frame, then deleted. Each stream has a keyframe every 60 frames, which is
two seconds. The clock of the camera changed every 30 frames in both, with no alternation.
So every other second falls a fixed few frames after a keyframe: three frames in the main
stream of that recording, and ten in the sub stream.

The daemon stamps a live frame with the time its first packet arrived (`LiveFrame::wall` of
`iris-ingest`). A probe read 600 frames of each live feed through the live decoder of the
tree. It set each stamp against the even pace of the decode times, from the least-delayed
frame of the feed.

| Stream | Size of a keyframe | How late a frame arrived, by its place after a keyframe (median) |
|---|---|---|
| Main | 645 to 857 kB | 94 ms at the keyframe; 181, 148, 134, 100, 67, and 54 ms at the six frames after it; 27 ms at the eighth; 14 to 27 ms from the tenth on |
| Sub | 402 to 403 kB | 61 ms at the keyframe; 87, 73, 40, and 27 ms at the four frames after it; 14 to 20 ms at the next two. Then 114 ms at the eighth and 67 ms at the tenth, and 14 to 20 ms from the twentieth on |

The camera takes a tenth of a second or more to send a keyframe, and the frames behind it
wait. §2 records what is written of this, and what other players do about it. The second
rise of the sub stream is where the keyframe of the main stream goes out,
about eight frames after its own. A view that shows each frame as it arrives passes this
on: its picture runs late for a few frames after each keyframe and then catches up. A view
that holds half a second (`13-audio.md` §10.4) holds more than any of these delays.

Nothing was measured on the glass of the Mac. The renderer gives the picture it displays
(`displayedPixelBuffer()`, §3.9). In the Mac app it gave the same picture at each of 4,000
polls in 20 s, while 600 frames were enqueued, so it does not time what is shown.

### 3.19 What a hold of the picture has to cover (2026-12-01)

A view that holds its picture shows a frame a fixed time after the least-delayed arrivals
of its feed (`13-audio.md` §10.4). So a hold has to be as long as a frame arrives late
against that least, where the app takes it. A probe that is not in the tree read that at
the sink of a live view in the Mac app, a minute at a time. It set each arrival against
the least of the ten seconds before it, as the clock of `iris-client` does. The Mac reached
the test daemon over a wireless network.

| Stream | Frames | Median | 90th | 95th | 99th | Greatest | Over 250 ms | Over 400 ms | Over 500 ms |
|---|---|---|---|---|---|---|---|---|---|
| Main, 3840×2160, first minute | 1801 | 29 ms | 190 ms | 284 ms | 409 ms | 583 ms | 122 | 22 | 4 |
| Main, second minute | 1800 | 27 ms | 168 ms | 264 ms | 356 ms | 450 ms | 104 | 6 | 0 |
| Sub, 1920×1080 | 1801 | 26 ms | 95 ms | 128 ms | 181 ms | 282 ms | 1 | 0 | 0 |

A keyframe of the main stream reached the sink 336 to 352 ms late at the median. The six
frames behind it were 303 to 319, 274 to 286, 241 to 257, 210 to 224, 181 to 191, and 148 to
162 ms late, and the eighth 83 to 105 ms. That is about twice what the daemon saw of the
same frames (§3.18): the way from the daemon to the app adds as much again for a keyframe.

So a hold of a quarter second leaves about one frame in sixteen of a main stream late, the
first three or four behind every keyframe. A hold of half a second left 4 frames of 3,601
late. A sub stream was late by more than a quarter second once in a minute.

No iPhone was measured this way. §3.18 has its late seconds 200 to 270 ms after
its early ones, three frames behind a keyframe, where the Mac shows 241 to 257 ms.

### 3.20 The cursor of the event list (2026-12-07)

`curl` sent `GET /api/events?camera&from&to&limit` to the test daemon with the bearer, over
plain HTTP at a private address, with and without the two parameters `after_us` and `after_id`.
Only shapes, counts, times, and sizes were kept. The window was the last day of a test camera,
and the script was not kept in the tree. An event of the list carries a number `nvr_time`
(microseconds) and a number `id`; the cursor of a page is those two values of its last event,
`after_us=<nvr_time>&after_id=<id>`.

| Question | What the daemon answered |
|---|---|
| Does the page after a cursor follow on from the page before? | Three events, then three after the cursor of the last, held the same six ids in the same order as one page of six |
| What does a request with a cursor answer? | 200, `Content-Type: application/json` |
| What does one cursor value without the other answer? | 400 with a JSON body, `{"error":"'after_us' and 'after_id' must be supplied together"}` |
| What does `after_id=0` or `after_id=-1`, with `after_us`, answer? | 400 with `{"error":"'after_id' must be a positive event id"}` |
| What does a time that is not a number answer? | 400 with a body of `text/plain` |
| What does a cursor a second before the window, with the id 1, answer? | The same page as with no cursor |
| What does a cursor at the end of the window answer? | 200 with the body `[]` |
| Does the largest page list the day? | `limit=10000` returned 10,000 events, so no single request lists the day |

The day held more than 10,000 events. Read in pages of 2000 by the cursor, it gave full pages,
one short page, and a last page that was empty. Each page that held events was answered in 39
to 135 ms and was 244 to 475 kB; the empty page came in 9 ms. All the answers of the day took
0.9 s together.

Across all the pages every event was after the one before it by (`nvr_time`, `id`), so no
event appeared twice and none out of order. No two events of that day shared one `nvr_time`,
so the run met no page that ended inside a group of events of one time, which the cursor's id
exists for. That case is **unverified** against a daemon. The catalog states the rule in the
doc comment of `events_after` (`crates/iris-catalog/src/handle.rs`). The route is
`GET /api/events?camera&from&to&limit&after_us&after_id`, and cursor values appear together
and are exclusive (`docs/design/phase2-interfaces.md`).

On that date each viewer asked for the events of a window once, with a limit of 2000, and so
held the oldest 2000 events of a window: a part of that day. §4 has the decision that followed.

The catalog states that "a short page does not mean the range is exhausted: continue until a
page comes back empty" (`crates/iris-catalog/src/handle.rs`). The run agrees with that on the
empty last page and tests nothing else of it.

### 3.21 A live session that goes silent (2026-12-07)

A live feed is a WebSocket on which the daemon sends binary messages and the viewer sends
none. A session can stay open while nothing arrives: the camera stalled, or the path between
viewer and daemon died without a reset (a phone that changed networks, an address translator that
forgot the flow). No document recorded what each layer does then. On 2026-12-07 each layer was
read.

The daemon's loop of a live session waits on three things: the shutdown, a message from the
client, and the next frame of the stream. It has no timer. With no frame and nothing from the
client it waits without limit (`crates/iris-api/src/live.rs`). The daemon sends no Ping. It sends
an init segment, fragments, and a close. A Ping from a client is answered by the WebSocket library
with a Pong, and the session goes on. The daemon notices a client that vanished only when it
writes: a send that does not finish in 2 seconds (`SEND_DEADLINE`) ends the session. While no
frame arrives it writes nothing and notices nothing; what that costs is one idle socket. Neither
the listener nor a session sets TCP keepalive.

By the rules of `iris-client` a session ends in one of four ways: closed, oversized, failed,
refused with a status (`crates/iris-client/src/live/reconnect.rs`). After a session that closed,
failed, or was refused, the policy connects again after 2 seconds; a refusal of 404 on a sound
feed stops instead. After an oversized one the pause doubles from 2 to 60 seconds. No rule of
`iris-client` concerns time within a session: no limit on the wait for the handshake, for the
first message, or between messages.

In the Linux viewer's transport a session connects, shakes hands, and reads messages with no
time limit on any of the three (`crates/iris-transport/src/feed.rs`). The WebSocket library's
connect sets no limit. A session that is open and silent, or whose path died without a reset,
therefore waits without limit, and the policy that would connect again is never asked. It sends
no Ping and sets no TCP keepalive. The requests of the API through the same crate have a connect
limit and a read-idle limit; a live session uses neither.

In the Apple viewer a session is a `URLSessionWebSocketTask`
(`apple/IrisKit/Sources/IrisKit/LiveSocket.swift`). The viewer sets no timeout on its request or
its session configuration, and no timer around a receive. So what bounds a silent session is what
the platform does by default. Apple documents the request timeout in general, and the page of
`URLSessionWebSocketTask` says nothing of timeouts, of idle time, or of a ping keeping a task
alive, read on 2026-12-07. Neither text names a WebSocket task, and neither says whether a Pong
counts as data. On 2026-12-07 a probe on a Mac measured what the task does with a silent session:
after how long, with which error, and whether a message resets its timer. `LiveFeed` closes its
socket when its task is cancelled, and tests against a fixture hold that a close ends a receive
that waits.

The probe is the suite `LiveSilenceProbeTests`
(`apple/IrisKit/Tests/IrisKitTests/LiveSilenceProbeTests.swift`). It is off unless `IRIS_PROBE` is
`1`, and it uses `URLSession` directly, with an ephemeral configuration, against fixtures on the
loopback. It prints one line for each case: the seconds to the error, the domain and code, the
close code, the status, and the ending that `ending(of:closeCode:status:)` gives. The command was
`IRIS_PROBE=1 swift test --package-path apple/IrisKit --scratch-path target/apple-swiftpm
--filter LiveSilenceProbe`; a run takes about 138 seconds. Four runs gave the same lines.

| Case | Seconds | Error and close code | Ending |
|---|---|---|---|
| Silent session, default timeouts | none; the case gave up at 130 s | none | none |
| Silent session, request timeout 3 s | none; the case gave up at 20 s | none | none |
| Silent session, session timeout 3 s | none; the case gave up at 20 s | none | none |
| Messages 1 s apart (eight) | none; no error after the last | none | none |
| Messages 2 s apart (five) | none; no error after the last | none | none |
| Messages 4 s apart (three) | none; no error after the last | none | none |
| Twenty Pings 1 s apart | none; the case gave up at 20 s | each Ping answered with a Pong | none |
| Handshake unanswered, request 3 s | 3.00 to 3.01 | `NSURLErrorDomain` -1001; no status | failed |
| Silent wait, then cancel | 0.00 | `NSPOSIXErrorDomain` 57; close 1001 | closed |

So on that Mac the request timeout of the URL loading system bounds the handshake and not a session
that is open and silent. No silent case ended by itself, within 130 seconds with the default
timeouts and within 20 seconds with a request timeout or a session timeout of 3 seconds. Messages
farther apart than the request timeout all arrived, and pings changed nothing. Before the socket
kept the limit itself, then, the Apple viewer waited on a silent session as the Linux one did, for
130 seconds at least. A cancel ends a waiting receive at once, which a limit kept by the viewer
needs. An iPhone was not probed.

The Apple viewer's tile has the phases idle, connecting, live, oversized, refused, failed, and no
feed (`apple/IrisKit/Sources/IrisKit/LiveView.swift`). None says that the picture stopped. A
session that is live and goes silent keeps its last picture with no caption. The Linux viewer's
tile shows the name, an oversized feed, and a restart that failed (`crates/iris-gui/src/tile.rs`).
After a session that closed or failed its feed sends the tile a restart, the tile restarts its
decoder, and the reason goes to the log and not to the tile. No state says that the picture
stopped. Both were read, not run. §3.22 gives the Linux tile the reason of a failed session.

The live route sends one fragment for each frame (`crates/iris-api/README.md`), so while a stream
runs, messages are a frame apart. A session starts from the frames the daemon holds since the last
sync frame, so its first messages come at once (`crates/iris-api/src/live.rs`). A session that fell
behind waits for the next sync frame: one keyframe interval at most. A test camera's keyframes are
2 seconds apart: "GOP is 60 frames = 2.00 s" (`docs/research/01-camera-probe.md`).
`iris-tools viewer-check --live-gaps SECONDS` reads each live feed of the first camera for that
long through the Linux viewer's transport. It prints the messages heard, the largest gap between
two messages of one session, and the sessions begun (`crates/iris-tools/src/viewer_check.rs`).
On 2026-12-07 it read the test daemon for 120 seconds a feed, a test camera with a sub stream of
HEVC 1920x1080, a main stream of HEVC 3840x2160, and AAC sound.

| Feed | From a Mac over plain HTTP | On the daemon's machine |
|---|---|---|
| Sub stream | 3566 messages, largest gap 262 ms | 3591 messages, largest gap 220 ms |
| Main stream | 3544 messages, largest gap 472 ms | 3543 messages, largest gap 343 ms |
| Sound | 7502 messages, largest gap 261 ms | 7499 messages, largest gap 280 ms |

The Mac read the daemon over plain HTTP at a private address (`--allow-insecure-http`), and the
daemon's machine read it over the loopback. Each feed kept one session. The limit of 10 seconds
(§4) is about twenty times the largest gap seen. The Apple viewer's transport was not measured
this way; the gap is a property of the daemon and the path.

The limit counts whole messages: each transport hands a message over once all of it has arrived.
A message that takes longer than the limit to cross the path therefore ends its session though its
bytes were arriving. The largest frames are keyframes: those of a test camera's stream in the
capture of `docs/research/01-camera-probe.md` average 675,565 bytes, which cross in ten seconds at
0.54 Mbit/s. A path that slow cannot carry that stream, whose keyframes alone, 2 seconds apart,
need 2.7 Mbit/s.

Not decided: Pings from the daemon. RFC 6455 allows them, and they would let the daemon free the
socket of a viewer that vanished while its camera is silent, and keep an address translator's flow
alive. They change what both ends send, and the viewer's limit does not need them. §4 has the
decisions that followed.

### 3.22 A camera that stalls behind the daemon (2026-12-07)

Ingest ended a camera's session after 30 seconds without an item
(`IngestOptions::inactivity_timeout`, `crates/iris-ingest/src/source.rs`). Any item counted, a
sender report of RTCP among them (`crates/iris-ingest/src/session.rs`). The end of this section
records the limit that replaced it. Ingest connects again after a pause that starts at 1 second and
doubles to 30, each varied by a fifth; a session that lasted 60 seconds starts the pauses afresh.

The ring of a stream (`LiveRing`) is made when the daemon starts and outlives the camera's sessions
(`crates/irisd/src/run.rs`). A viewer's open session therefore goes on when the camera returns,
from the next sync frame. Through an outage the live route sends no close and no ping
(`crates/iris-api/src/live.rs`): an open session hears nothing.

The ring keeps a fast-start cache, the frames since the last sync frame, which a session is sent as
it opens. A sync frame or an overflow cleared it, and nothing else did. The cache therefore kept
the frames from before a stall for as long as the stall lasted.

A session opened during a stall was sent the frames of the cache at once and showed them as a feed
that is live. With the limit of §3.21, a viewer ended its silent session after 10 seconds and
connected again after 2. It was then sent the frames of the cache, which began its limit afresh,
and so it went round every 12 seconds: its tile said live over a picture from before the stall.
Before §3.21 an open session stayed on its last picture without end.

The run is `a_camera_that_stalls_gives_a_later_live_session_nothing` of
`crates/irisd/tests/viewer.rs`. It starts the daemon binary over the synthetic camera of the replay
server, set to send for 5 seconds after PLAY and then to hold its connection and send nothing
(`stall_after`, `stall_for` of `iris-replay`). A first feed of `iris-transport` counts a sample.
The test waits until that feed has counted nothing for one second, then for `RECENT_AGE` and one
second more, opens a second feed, and requires that it counts no sample in 3 seconds. On
2026-12-07, on Linux, with the rule of age taken out by hand, it failed: "a session opened 7 s into
a stall was given 10 samples", one group of pictures of that camera. With the rule it passed twice,
in 15.2 seconds each, and the four tests of the file passed in 15.3 seconds.

`iris_ingest::RECENT_AGE` is 5 seconds: the ring gives a session its cache only while the newest
frame of the cache is at most that old (`crates/iris-ingest/src/live.rs`). A stale cache is
withheld, not cleared: a frame that follows in the same run makes the run replayable again. A
stream that is well publishes a frame many times a second (§3.21 measured gaps of 472 ms at most),
and a viewer comes back 12 seconds after a stall begins. Five seconds lies between the two. The
value is **unverified** for a camera slower than one frame in 5 seconds, whose sessions would wait
for a sync frame. No part of the protocol changed, and one change in one layer serves both viewers.

The Linux tile says why its feed failed. `iris_client::live::FeedEvent` gained `Failed { reason,
retry_in }`, and lost `Copy`. The feed of `iris-transport` sends it before the restart for a
session that an error ended, a refused handshake among them, and not for a session the daemon
closed. It announces `Live` once when a later session takes a fragment. The tile then shows "NAME
(CAMERA): the feed failed: REASON; retrying in 2 s" until the feed is live
(`crates/iris-gui/src/tile.rs`). Before, the feed sent a restart alone, and the tile kept its last
picture under its usual label. The text of a failure leaves out a source that the text already ends
with, so a refused connection reads its cause once.

A stall with both decisions, as the code reads (not seen on a screen). An open session ends as
failed 10 seconds in. Each session after it is sent nothing and fails 10 seconds later, so the tile
keeps the text of the failure. Ingest connects to the camera again from 30 seconds on. When frames
come, the session that is open is sent them from the next sync frame, and the tile is live.

Not taken: a close or a status from the daemon while a camera is out, which would change the
protocol in the daemon and both viewers. A ping from the daemon (§3.21) was not taken. A state of a
tile that says the picture stopped was not taken.

Ingest's limit of inactivity counted any item, and it was looked at only when a read gave nothing.
A camera that went on sending RTCP, or sound, while its picture had stopped was never torn down:
the recorder wrote no video and never connected again. Nothing else noticed the stall. The daemon's
watchdog counts the beats of a task, and every item is a beat.

Each of these was read from its own source on 2026-12-07. FFmpeg's RTSP demuxer, GStreamer's
`rtspsrc`, MediaMTX, and go2rtc time out on a socket or on any packet, so sound or reports alone
hold a session of theirs. Frigate restarts its reader after 20 seconds without a video frame, and
Shinobi after 60. Moonfire NVR is built on retina, the RTSP library of this recorder. It ends a
session after 30 seconds without a video frame: `fetch_next_frame` of its `server/src/stream.rs`
passes over every item that is not a video frame, under one timeout.

RFC 3550 §6.4 says that a participant that sent no data since its last report issues a receiver
report in place of a sender report. So the reports of a source outlive its data by the standard.

The limit counts from the last video frame, and stays 30 seconds
(`IngestOptions::inactivity_timeout`). Sound, RTCP, and every other item do not postpone it. Before
the first video frame of a session it counts from the start of the read loop. It is looked at on
every pass of the loop, in both read modes (`crates/iris-ingest/src/session.rs`). The text of the
error is "no video frame for 30s". The reason: a stream is its video. A session with no H.265
stream is refused, and sound is cut into fragments only with the video. The cost if the rule is
wrong: a camera that is well and sends no frame for 30 seconds is connected again each time the
limit and the back-off pass.

The replay server gained the fault that shows it: `stall_reports` of its `Options`,
`--stall-reports` of its binary. Through a stall its sender reports go on, and no video and no
sound is sent. Three tests of `crates/iris-ingest/tests/replay_server.rs` hold the rule.
`a_camera_that_reports_while_its_picture_stops_is_torn_down` (reads driven by packets) and
`timer_driven_reads_tear_down_a_camera_that_reports_while_its_picture_stops` failed before the
change: no reconnect in 20 seconds, with reports every 100 ms and a limit of 1 second. They pass
with it. `a_camera_that_sends_its_picture_outlives_its_limit` holds that frames do postpone the
limit. `a_stall_that_keeps_its_reports_sends_them` of `crates/iris-replay/src/server.rs` holds the
fault itself.

Four changes made by hand on 2026-12-07 each failed a test, and each was undone after. Setting the
clock by every item again failed the two tests of a camera that reports, and no other. A clock
that was never set failed a test. A limit that never ended a session failed one. A stall that sent
no report failed one. A fifth change failed none: the limit looked at only when a read gave
nothing. The wait of a read is the time left from the last video frame, so a read gives nothing in
time in both read modes.

The replay server has a second fault of a stall: `stall_sound` of its `Options`, `--stall-sound` of
its binary. Through a stall the sound goes on at its own pace, as from a camera whose picture alone
stops, and no video is sent. It wakes every 20 ms and sends the sound frames that are due by the
camera's clock. Two tests of `crates/iris-ingest/tests/replay_server.rs` hold the rule for sound:
`a_camera_that_sends_sound_while_its_picture_stops_is_torn_down` (reads driven by packets) and
`timer_driven_reads_tear_down_a_camera_that_sends_sound_while_its_picture_stops`. Each plays sound
at 64 kHz through a stall of 30 seconds, with a limit of 1 second, and requires a reconnect within
20 seconds and a fragment of video recorded before it. The rule was in the code before the tests,
so both passed as written. The proof is a change made by hand on 2026-12-08, undone after. With the
clock of the limit set by a sound frame too, both tests failed after 20 seconds: "no reconnect
while the sound goes on". The two tests of a camera that reports and the test of a plain stall
still passed under it. A stall that sends no sound at all leaves both tests passing, so the tests
alone prove nothing without that change.

Three tests of `crates/iris-replay/src/server.rs` hold the fault itself, over a stall of 500 ms
with sound at 64 kHz. `a_stall_that_keeps_its_sound_sends_it`: at least 19 sound packets arrive
before the first packet of video (the frames that start within 300 ms), in at least 8 separate
writes, and the option adds no sender report. `sound_sent_through_a_stall_is_not_sent_again`: the
sequence numbers of the sound rise strictly over a run that goes on past the stall, and sound
arrives after the picture resumes. `a_stall_without_the_option_sends_no_sound`: with neither
option, the first sound packet arrives no sooner than 500 ms. Three changes made by hand on
2026-12-08 each failed a test, and each was undone after. Sound held until the end of the stall
failed the first test ("the sound before the frame came in only 2 writes"). A count of sent frames
set back after the stall failed the second. A stall that ignored the option failed the first and
the second.

Any of this is **unverified** on a real camera. Whether a camera goes on reporting, or sending
sound, with its picture stopped is not known. A camera that is well and sends no frame for 30
seconds is not known either.

### 3.23 An answer in a content coding that was not asked for (2026-12-08)

The standard is RFC 9110, whose text is `docs/standards/ietf/rfc9110.txt`. §12.5.3 says: "If no
Accept-Encoding header field is in the request, any content coding is considered acceptable by
the user agent." The clause calls the `identity` token "a synonym for "no encoding"". Of a
request whose field lists no coding that the server has, it says that "the origin server SHOULD
send a response without any content coding unless the identity coding is indicated as
unacceptable." §8.4 says: "the sender that applied the encodings MUST generate a
Content-Encoding header field", and "the representation is defined in terms of the coded form,
and all other metadata about the representation is about the coded form". So the length that a
coded answer declares is that of the coded bytes. §8.4 says of the coding named `identity` that
it "SHOULD NOT be included" in `Content-Encoding`.

The Swift transport and the export downloader sent `Accept-Encoding: identity`. The Linux
viewer's transport sent no `Accept-Encoding`: a test that read the requests at a fixture saw
none. The HTTP client of the Linux viewer's transport is built with no feature that decodes a
coding.

On a Mac, a fixture on the loopback answered the camera list with status 200,
`Content-Type: application/json`, `Content-Encoding: gzip`, and the 66 bytes of the gzip of a
list of one camera.

| What was asked | What was seen |
|---|---|
| The Linux viewer's transport asked for the camera list | The transport handed the coded bytes to the check unchanged, and the call failed as "decoding the answer to listing the cameras" |
| The Swift transport asked before the change of this section | It held 50 bytes, the decoded list, and the check passed the camera |
| A `URLSession` configured as the transport's asked with `Accept-Encoding: identity` | The response showed `Content-Encoding: gzip` and an `expectedContentLength` of 50, where the head declared 66 |

So the platform decodes a coding that the request did not ask for, and the length it reports is
the decoded one, not the one the answer declared.

The transport counts the bytes it holds against the declared length because the platform can end a
body cut short without an error (§11). Under a coding, that count compares a length the platform
worked out with bytes the platform produced.

A coded answer cut short was not seen. The fixture of the Swift tests declares the length of the
body it sends, so it cannot make one; that case is **unverified**. The export downloader was read
and not probed before its change: it read no `Content-Encoding`, and a download task of the same
session writes its file.

The three calls of the Linux viewer's transport that carry bytes, which no check decodes as JSON,
were asked of a fixture on the loopback on 2026-12-08, before the rule of §4.

| What was asked | What was seen |
|---|---|
| `Client::keyframe` asked for a keyframe, and the fixture answered with status 200, `Content-Type: video/mp4`, `Content-Encoding: gzip`, and the 66 bytes of the gzip of a camera list | The call succeeded and handed the 66 coded bytes on as the keyframe |
| `Client::vod_playlist` asked for a playlist, and the fixture answered likewise, with `Content-Type: application/vnd.apple.mpegurl` | The call failed as "VOD playlist is not UTF-8" |
| `Client::export` asked for an export, and the fixture answered as it answered the keyframe | The download succeeded, wrote the 66 coded bytes to the destination, and gave 66 as the bytes written |

A coded export was kept as a file and reported as written.

§4 has the decisions that followed.

### 3.24 The order, the groups, and the sounds, by touch on a simulator (2026-12-11 to 2026-12-13)

A user-interface test that is not in the tree drove the app on an iOS 27.2 simulator of an
iPhone 402 points wide, against the test daemon. It touched the keys of the keyboard as a
finger does, kept a picture of each step, and read the frame of each control. It ran ten
times, three on 2026-12-11, six on 2026-12-12, and one on 2026-12-13, each on the tree as
the runs before it had left it. The first two went over the order, the groups, the sounds,
and a refresh. The third opened the recordings of a camera, and the fourth went over the
playback screen. The fifth and the sixth read the clock under large text. The seventh
touched the export row, and the eighth and the ninth dragged from the bar of the timeline.
The tenth went over the changes of §3.28. The pictures held an installation and were
deleted once they were read. No one hears a simulator, so the runs say what the buttons of
the sounds showed and nothing of a sound.

What held:

- **The order.** A list that is edited for as long as it is shown needs no Edit button. Each
  row that moves showed its handle, and no row showed a circle that deletes. A dragged row
  moved, and the grid followed. A text field, a switch, and a borderless button of a row each
  took its touch in such a list. The rows of the order of a group move under the identities
  of §3.25. The order and the groups were there after the app was ended and launched again.
- **A group.** It opened in the order of the group, which was not that of the grid. A group
  of two showed each view across the screen, and a group of more than four showed tiles of
  the size of the grid. A group that passed from more than four views to four showed four
  wide views, and small ones again once it held more. The focus opened from a group led back
  to the group.
- **The sheet.** It opened at the editor of the open group:
  `navigationDestination(isPresented:)` pushed its view at once when its binding started
  true. An order dragged there stood behind the sheet once it closed, with the group never
  left. The bars held their buttons upright and on its side, with a group name of thirty
  letters cut in the title.
- **The sounds.** The button of the sound of a tile takes a separate tap. A tap on it turned
  the sound on and did not focus the camera, and a tap on the tile beside it focused. The
  button for all turned every sound on, and off. A sound turned on in a view of a group was
  on at the tile of its camera once the group was left. The run read the sentences of a
  sound that is off and of one that plays.
- **A refresh**, in the app with the rule of §4. A recording of the screen held the grid in
  every frame from the touch to a second after it, and no tile lost its picture for a frame.
  A sound that was on read as playing at each of 27 reads through the refresh, and its
  button never showed it off. A sound turned on in a view of a group was on at its tile and
  in the group after a refresh.
- **A recording**, in the app with the rule of §4 for a recording that the scene paused. The
  recordings played without a touch. The screen appeared 0.7 seconds after the touch on
  "Recordings", and a frame of the recording 1.3 seconds after it. The clock of the playhead
  advanced one second each second. A recording that played as the app left played again as
  it came back. After eight seconds in the background the clock stood where it had been. The
  button offered a pause 0.3 seconds after the return, and the clock advanced 0.6 seconds
  after it. A second leave and return did the same. A recording that a touch had paused
  stayed paused through eight seconds in the background, at its place, and played at a
  touch. Under the app switcher the recording played on, since the app kept the foreground
  there. The live tiles ran again 0.65 seconds after a return from the background.
- **The playback screen**, in the app with the touch areas and the two columns of §4. The
  button never offered to play as a window opened, in about 700 reads over five openings.
  Each button took a touch over 44 points each way. A touch 18 points from the middle of an
  area acted, six times of six. The cells of the thumbnails are 32 to 33 points wide and 40
  high, and stay under that. Upright, the rows ended at the lower safe area, the picture
  kept 402 by 226 points, and nothing scrolled. On its side the picture was 390 by 219
  points. The column stood at the trailing side, 360 points wide, inside the safe area. A
  recording played on through a turn, each way: the clock advanced each second, and no
  caption showed. A list of events that was open stayed open through a turn. A touch and a
  drag on the timeline sought, and so did a touch on a thumbnail. A touch on the middle of
  the timeline moved the playhead to the middle of the window. The menu picked a length.
  Each thumbnail had its name, the time at the middle of its twelfth. The value of the
  timeline was the clock at every read.
- **The export row**, on a recording that was paused, at the default size of text. Two marks
  made a range: a mark in, a touch on the timeline a little later, and a mark out. The row
  named the length of the range, the timeline drew it, and the export button was enabled
  only then. An export of about a minute of a main stream ran in four seconds. The row
  showed the bytes written as they grew, and a button that stops it, 44 points high. A stop
  within a second left the row as before, with its marks, and offered no file. A whole
  export offered the share control of the system and a button that discards it, each at
  least 44 points each way. The share sheet named the file by the identifier of the camera,
  the stream, and the time the range starts, as a video with its size. It was closed, and
  nothing was sent or saved. A discard kept the marks. Clearing the marks removed the range
  and disabled the export button. On its side the row of a whole export fitted the column,
  with both controls at that size. The words of the marks wrapped to two lines there, whole.
- **The bar of the timeline**, with the tap and the drag of §11. A tap seeked to the place
  under it, within a tenth of a percent of the window. A drag along the bar seeked where it
  ended, and the column stayed put. A slanted drag seeked when it moved farther along than
  down, and not when it moved farther down. A touch that moved a few points was a tap, and
  seeked. No gesture seeked twice.

What the runs found, and what the tree does about each:

- **The keyboard came back over the groups.** A touch on the button that adds a group
  pushed the editor while the field kept the focus. On the way back the keyboard rose and
  covered the groups, and the list made no room. The field gives up the focus as the group
  is added.
- **The reason of a refused name was behind the keyboard**, as the footer of its section.
  As a row over the field it showed, and pushed the field under the keyboard. The list
  scrolls the row of the field back, and at each read the reason, the field, and the button
  stood over the keyboard.
- **A borderless button answered on its words alone**, in a row that looked whole. The
  label of such a button fills its row.
- **A frame of 44 points on a button made its row 74 points high**, against the 52 of a
  row without one. The square reaches into the margins of the row instead. The rows are
  then 52 points high, and a touch 15 points from the middle of the button still lands.
- **A bar drew the picture of a label alone.** `labelStyle(.titleAndIcon)` on a button of
  a bar changed nothing. A row of the picture and the word, as the label, is drawn whole.
- **A bar passed on no accessibility value of a button**, though a button over a tile
  gave its value. The label of the button of the bar says how the sound stands.
- **The keyboard corrected a name as the button was touched**, so a group got a name that
  no one typed. The fields of a name take no correction. The keyboard still offers its
  suggestions, and none applies without a touch.
- **A name typed in the editor and not given was dropped.** It is given as the editor is
  left (§11).
- **"Refresh" closed the grid for a camera list that had not changed.** The whole screen
  gave way to a spinner and the word "Connecting" for under a second, and every picture
  started over. The connection left the list while it asked, so it closed its grid, and
  every live session ended. The grid of the answer opened each session again. A refresh
  keeps the list while its request runs, and an answer with the same cameras leaves the
  grid as it is (§4).
- **Small buttons on the playback screen.** The frames of the buttons with a glyph alone
  were 12 to 17 points across. Each takes a touch over 44 points each way (§4).
- **A smaller picture on a phone held on its side.** The thumbnails, the timeline, and the
  rows of controls took the lower 60% of the height, and the picture about 190 by 107
  points. The picture stands beside a column of the controls there (§4).
- **A button that offered to play as a window opened**, for a moment, though the player
  had been played. A window that opens is read at once (§11).
- **Touch targets without names.** The cells of the thumbnails had none, and the timeline
  had no value. Each has one (§11).
- **The clock was cut under large text.** At the largest size of the system it lost its
  minutes, upright and on its side. The clock draws the day and the time smaller where the
  row lacks the room, and the time alone where that lacks it too (§11). The fifth run read
  the clock at four sizes of text, upright and on its side. It was whole in seven of the
  eight. At the largest size for accessibility, on its side, the time alone lost its last
  letters at half its size. The time shrinks further than that, and the sixth run read it
  whole there, within a point of its room.
- **A drag up or down from the bar did not scroll the column.** The bar took a drag from
  its first point, and seeked where the drag ended unless it moved up or down. Such a drag
  did not seek, and did not scroll the column that scrolls on its side under the largest
  text. The same drag beside the bar scrolled it. A tap of the system and a drag taken at
  10 points left the column still. A drag taken at 20 points let it scroll: the bar moved
  with the drag, and the clock stayed. The bar takes a tap, and a drag once it has moved
  20 points (§11).
- **The row of the event was 250 points high under the largest text**, upright, with an
  event at the playhead. Its words and its buttons broke inside a word, and the picture
  was 72 points high. The row stands its parts one under the other where it lacks the room
  (§11). The ninth run read it 187 points high, each part whole on one line, and the
  picture 127 points high. At the default size the row was one line, 44 points high.

What the runs found and the tree leaves:

- **An event named as the daemon names its kind.** That is the label of `iris-client`,
  which the Linux viewer shows too.
- **At the largest size for accessibility the row of the window grows as a window opens.**
  The words of the menu wrap once the clock has a time, and the rows under it move down.
- **On its side at that size the column scrolls, and its rows show over the bar** above
  the picture.
- **A touch on a thumbnail seeked to a second before the time of its name** in two runs,
  and to that time in an earlier one. A seek may land within half a second of its place
  (§3.10), and the clock shows the second that the player is in.

The tenth run, over the changes of §3.28:

- **A sheet over the grid.** The pictures of the tiles stood still while the sheet that
  arranges the cameras was open. Two tiles showed "Connecting" over their last picture as
  the sheet left. Each tile played again within half a second of the touch that closed the
  sheet, and the frames of the tiles were those from before it.
- **A refresh with the same list.** No tile showed "Connecting" in 90 reads over 7 seconds,
  and the pictures changed through it.
- **The two canvases of the bar.** A picture showed the spans, the marks of the events, the
  ticks, and the playhead over them all, and with marks set the range and both marks. The
  value of the timeline went on 4 seconds in 4.03 seconds of a recording that played, and
  the clock read the same.
- **The marks.** With no mark, "Clear marks" and "Export" were disabled. With one mark
  "Clear marks" alone was enabled, and with both marks both were.
- **The event at the playhead.** A touch on an event of the list showed its name and "Keep"
  in the row. A seek to a place with no event within reach showed neither.
- **The words of an export.** An export of a minute of a main stream, 61 MiB, showed each
  count of mebibytes once and in order, and that it was ready 4.96 seconds after the touch.

Not seen:

- **Of the sounds:** a sound that waits, since each read after a tap said that the sound
  played.
- **Of a refresh:** the mark of a refresh under way, since the request was over before the
  menu had closed. The button of the menu disabled, and a refresh whose list differs. A
  refresh with a group open or a camera focused, which no touch reaches.
- **A held window.** The window arrived 0.3 seconds after the touch, and the app reached
  the background 1.1 seconds after it left. In eight rounds the recording was paused as
  the app reached the background, and played again on the return.
- **Of a recording:** the state of the app while in the background. A step along the
  timeline, since the test of the interface adjusts sliders alone and reads no trait. A
  thumbnail without a time, since each window read had twelve. A step of the window and a
  kept event, which the record of no run names. The row of a refused export, since no export
  was refused.
- **Not looked at:** a Mac, VoiceOver, any sound, and a device.

### 3.25 The same views on a Mac, drawn from inside the app (2026-12-11)

A build that is not in the tree set the state of each view from inside the Mac app, against
the test daemon, and drew the windows of the app. It made no click and pressed no key, and
it did not move the pointer. So the run says what each view draws, and nothing of a click, a
hover, or a drag. The app ran behind the other apps, so no window was drawn as the key
window. The window was 900 by 450 points, in the dark appearance. The pictures held an
installation and were deleted once they were read.

What held:

- **The grid drew the buttons of its groups** in a row over the tiles, with a name of
  thirty letters whole. Each tile of a camera with sound drew the button of its sound in a
  corner.
- **A sheet of a Mac draws the back control of the system** in a view that it pushes. The
  editor of a group had a button back to the lists beside it, which the tree drops.
- **The sheet opened from an open group at the editor of that group.**
- **A group of two drew two views across the window**, and a group of more than four drew
  tiles in three columns. The way back of a focus opened from a group drew the name of the group,
  and cut a long name with an ellipsis.
- **The removal of a group is confirmed by an alert** over the sheet. Its button that
  cancels answers Escape, and its button that deletes is red and answers no key.

What the run found, and what the tree does about each:

- **The rows of the order of a group were drawn as ticked checkboxes.** The rows of the
  order and the switches under them took the ids of the same cameras, in one list, and the
  list drew both as switches. A row of the order has an identity that no switch has.
- **A pushed editor had an empty band of 47 points under its first header.** A list that
  the sheet pushed got the band when it was no taller than its room, and a taller list did
  not. The delay of the push, the title, the bar, the style of the list, and the scroll
  reader changed nothing. One point of padding over the list removes the band, at each
  height of the run. Why the system adds it is **unverified**.
- **The sheet was 585 points high** and hung 187 points below the window. A sheet of a Mac
  takes its least height and the height of its bar. A least height of 360 points cut the
  lists of the sheet. At 420 points the lists of the run stood whole, each editor scrolled
  to its end, and the sheet hung 87 points below the window.
- **A bar drew the picture of a button alone, and no button had a tooltip.** Each button
  of a bar that draws no word has one.
- **Nothing marked a row as one that moves.** The footer of each order says on a Mac that
  a row is dragged.
- **The tooltip of the sound of a focus read "Sound On. Off".** How a sound stands is said
  in a whole sentence.
- **The form that signs in drew its example origin in the blue of a link**, as the label of
  the row. The field has a label, and the example is its prompt, drawn grey.

Two things are left as they are. The words of the buttons that add and rename a group are
drawn grey in a window that is not the key window. The button of a sound covers a corner of
its picture, and whatever a camera draws there.

Not seen: a click, a hover, a drag, the key window, VoiceOver, and any sound.

### 3.26 A Mac window that is not seen (2026-12-11)

A build that is not in the tree changed the state of its window from inside the Mac app,
against the test daemon, and logged what it read. It ran fifteen launches on the test Mac.
It made no click and pressed no key. It put the window in four states: minimised, hidden
with its app, wholly covered by a window of another app, and on another Space. In each it
read the session of each tile, the samples that each tile took, and what the signals of the
system said.

What held:

- **The app has one window.** The application listed one window through every launch. The
  scene is a single window (`Window` in `apple/Iris/IrisApp.swift`), and no menu held an
  item that opens a window or a tab.
- **A close of the window ended the app**, 12 to 13 ms later. Ordering the window out ended
  it as well.
- **Every tile was live 0.2 to 0.9 seconds after the grid appeared**, at each launch. That is
  the one measure of the way back from views that are stopped.

What the run found:

- **The live views played on while the window was not seen.** In each of the four states
  every tile kept its session and took about 30 samples a second. The processor cost was
  that of a window that is seen.
- **About 31 seconds after a launch with the window not seen, arrival fell** to between a
  third and two thirds: 10 to 19 samples a second for each tile. In two runs of 52 seconds,
  single tiles took no sample for 10 to 11 seconds, failed, and connected again. Two runs
  held an activity of the system, `userInitiatedAllowingIdleSystemSleep` of `ProcessInfo`,
  and kept 30 samples a second to their end. So the system slows an app whose window is not
  seen. That looks like App Nap. The run read no nap state, so the name is an inference.
  The daemon served sessions that nobody saw, and that then failed.
- **Occlusion was the one signal that changed in all four states.**

  | Signal | Covered by another app | Other Space | Minimised | Hidden |
  |---|---|---|---|---|
  | The `scenePhase` of the root view, of SwiftUI | `active` | `active` | `inactive` | `background` |
  | Whether the `occlusionState` holds `visible`, of the window and of the application | false | false | false | false |

  The application and the window each posted a notification at every change of the run, the
  application first (`NSApplication.didChangeOcclusionStateNotification`). It arrived 3 ms
  after the window was minimised and 12 ms after the app was hidden. On a restore it arrived
  under 1 ms after the scene phase. Apple documents the state as visible while any part of
  a window is on screen.

What the tree does about it: a Mac tells the grid the scene from whether the app is seen, and
the app holds no activity of the system for its live views (§4). An app that is not seen is
in the background, under the rules that an iPhone has there (§11).

Not measured:

- A window that is partly covered, and a window covered by a window of the app.
- Display sleep, the lock of the screen, full screen, and a second display.
- An app that is active, or whose window is the key window.
- How long after a seen window is covered the arrival falls. Each fall of the run followed
  a launch with the window not seen.
- Whether the system slows a floating picture that plays while the app is otherwise not
  seen.

The app with the rule, measured the same way in six launches on the same date:

- **An app that launched not seen ran nothing.** It opened no session and took no sample in
  40 seconds, past the moment at which arrival had fallen.
- **An app that stopped being seen stopped at once.** Each tile was idle as the scene was
  told. Each session was closed 26 ms after the window was minimised, and 35 ms after the
  app was hidden. The views ran through the 0.55 seconds in which a window is minimised,
  since the occlusion changes as that ends.
- **An app that was seen again ran again.** Every tile was live 0.15 to 0.3 seconds after
  the notification, on one fresh session each, and no session failed.
- **At a first appearance the view read the app as not seen**, in two launches of two,
  though the window was on screen. The notification arrived 37 and 76 ms later. Every tile
  was live 0.15 and 0.23 seconds after the grid appeared.
- **The scene was told once for each change**, and once at each launch.
- **An app that was unhidden behind the window of another app stayed stopped**, since it
  was still not seen.

That run did not measure a change of Space or an occlusion that lasts under a second. It
opened no recording and floated no picture, and a click restored no window.

A third measurement, made the same way in 21 launches, opened the recordings of a camera
and asked for the list again, with the player of the recording muted:

- **A recording played by itself**, 0.4 to 0.7 seconds after the recordings opened, and
  advanced one second each second.
- **A recording that played as the window was minimised was paused** 3 to 5 ms after the
  window was minimised, and stood still for ten seconds. It played again 4 to 6 ms after
  the window was restored, from where it stood. Hidden with its app, it was paused 25 to
  28 ms after the call, and played again 16 to 19 ms after the window was in front.
- **A recording that a person had paused stayed paused** through a minimise and a restore.
- **A recording that a person played and paused while the window was minimised stayed
  paused** after the restore. A player of a minimised window does play: its place advanced.
- **Recordings that were left while the window was minimised left no player.** The live
  views ran again as the window was restored.
- **A list asked for again changed nothing**, when it held the same cameras: on the grid,
  with a group open, with a camera focused, behind another app, and while a recording
  played. No session ended or opened, and each object of the grid stayed the one it was.
  The mark of a refresh stood for 4 to 37 ms.

That measurement found one fault. A window of recordings that was still being fetched as
the app stopped being seen was played once it arrived. The pause of the scene had found no
player to pause. The player was paused 0.3 seconds later, as its floating picture became
possible, and its place had not left the start.

The tree holds a window that arrives while the scene is away, until the scene is active (§4,
§11).

A fourth measurement, on 2026-12-12, held such a window in the Mac app. Its first launches
moved the window of the app: they minimised it or hid it as the recordings opened, or
opened the recordings behind another app. Its later launches kept the app hidden from the
start, and told the grid from inside whether the app was seen. In those the app was never
visible and never active. That measures the model and the player of the platform, and not
the signal of occlusion, which the launches above had measured.

- **A window that arrived while the app was not seen was held**, in each launch of either
  kind. Its player was opened and not played. Its place stood at the start for ten seconds.
- **It played once the app was seen**, from its start, 24 to 40 ms after the player was
  played. A window that plays as it arrives took 0.3 to 0.6 seconds.
- **A scene that was back before the window arrived played the window as it arrived**, and
  the player was played once.
- **A held window that a person played went on** once the app was seen, and was not played
  again. One that was left had no player, and the live view ran again.
- **A window asked for while the app was not seen was held**: after a recording that played,
  after one that a person had paused, and after recordings that were left and opened again.
  Each played from its start once the app was seen. The later launches alone ran these.
- **The plain rule held as before**: a recording that played was paused and played again
  from its place, and one that a person had paused stayed paused.

Not measured there: what the window draws, since the app was not seen, and a window that a
daemon refuses.

### 3.27 The tests of the package in an iOS simulator (2026-12-11)

Until this date the tests of the Swift package `apple/IrisKit` ran on macOS alone, under
`swift test`. On the test Mac, with Xcode 27.2, they ran inside an iPhone simulator of iOS
27.2. The command ran in the directory of the package:

`xcodebuild test -scheme IrisKit-Package -destination 'platform=iOS Simulator,id=<udid>'`

The command also named a directory for its build (`-derivedDataPath`). The scheme holds both
test targets of the package, the tests of the viewer and the tests of the binding.

What held:

- **The tests start.** `xcodebuild test` started its test process in the simulator. On the
  systems of §3.5 and §3.7 it did not.
- **The binding passes its tests in an iOS simulator.** The 137 tests of
  `apple/IrisKit/Tests/IrisFFITests/` passed there. Each calls an export of `iris-ffi`
  through the generated Swift, over the library built for the simulator.
- **The viewer passes its tests there too**, once the three faults below were out of the
  tests. None of the three was in the sources of the package.
- **A run in the simulator counts five tests fewer than a run on macOS.** On 2026-12-12 the
  result bundle of a run counted 1,491 tests, of which 1,476 passed and 15 were skipped. The
  15 are of three suites of the viewer that run only when a variable of the environment asks.
  On that date `swift test` counted 1,496 on macOS, the same 15 among them. The five more are
  for macOS alone: they stand inside the two `#if os(macOS)` blocks of the tests, which are
  the only conditions on a platform there. The binding has 137 tests on either platform.
  The whole runs of 2026-12-11 counted 1,471, the 15 among them, on a tree that held twenty
  tests fewer.
- **A run costs under a minute.** It took 44 s with a full build and a simulator that was
  shut down, and 14 to 16 s with an incremental build. Without a build, on a booted
  simulator, it took 4 to 5 s.

What the run found:

- **Two tests of one target had one name, and a run that met them lost tests.** Two
  functions under `@Test`, in two files of the tests of the viewer, had one name. Swift
  accepts the pair as an overload, and one of the two was asynchronous. Both report to
  `xcodebuild` under one identifier. When the second started while the first ran,
  `xcodebuild` dropped its connection to the test process. The test process logged "Exiting
  due to IDE disconnection" and exited with status 74. `xcodebuild` then launched it again
  for the tests that had not ended. `swift test` has no such connection and never showed the
  fault. `xcodebuild test` for the destination `platform=macOS` showed it too.
- **After such a disconnection the exit status of `xcodebuild` says nothing.** Three whole
  runs ended with `** TEST EXECUTE SUCCEEDED **` and status 0 after they recorded 632, 669,
  and 761 tests. A whole run of the same tree recorded 1,471. One of the three printed two
  failed tests in its log, and its result bundle said that the run passed. The log of such a
  run holds "Restarting after unexpected exit, crash, or test timeout". One run printed only
  "*** If you believe this error represents a bug".
- **Three tests of a live session failed on timing, and only in a whole run.** Each holds a
  limit of silence of 300 ms, which runs from the first receive and so covers the handshake.
  A whole run starts every test at once. The handshake of a session then took 0.32 to 0.67 s
  in the simulator, and 0.025 to 0.078 s on macOS.
- **A test of an export failed in some runs on both platforms.** It listed its directory
  before the download that it had cancelled ended, and found a second file there. That
  happened in 14 runs of 300 in the simulator and in 2 of 300 on macOS.
- **The output of `xcodebuild` is no full record of a run.** The log of one whole run of
  2026-12-11 lacked the line that says a test passed for 6 of the tests of the viewer that
  it says were started. The result bundle of that run counted each as passed. The log of a
  run of 2026-12-12 held the line for each of the 1,339 that it started.

What the tree does about each:

- **One of the two tests has another name**, and `just standards` refuses the pair
  (`STANDARDS.md` §1). In one test target of a Swift package, no two functions under `@Test`
  have one name. A test target is a directory directly under a `Tests` directory. The name
  is the identifier alone, so two tests whose names differ only in parameters are refused.
  Two tests of one name inside two types are refused too: the rule reads no type. Two
  targets may each hold a test of one name, as four names of the tree stand in both. The
  rule takes no waiver, since a waiver would let a run lose its tests.
- **Each of the three tests of a live session waits before it starts its session.** It waits
  until a session of the process hears its first message within a third of its limit.
- **The test of the export waits for the end of the download that it cancelled**, a second
  at most, before it lists its directory.
- **`just apple-check` runs the tests in an iPhone simulator**, after `swift test` and
  before the builds of the app (§4, §11). The step picks the simulator from the list that
  `xcrun simctl list devices available --json` prints: an iPhone of the newest iOS runtime
  listed, and a booted one before any other. It boots none, shuts none down, and erases
  none.
- **The step does not pass a run on its exit status alone.** It keeps the output of
  `xcodebuild` in a log and has it write a result bundle. A run fails when `xcodebuild`
  fails, and when the log holds either of the two lines above. It fails unless the summary
  of the bundle says `Passed`, counts no failed test, and counts at least one test. The
  summary is what `xcrun xcresulttool get test-results summary` prints, and the step reads
  its keys `result`, `totalTestCount`, `passedTests`, `failedTests`, and `skippedTests`. A
  run that passed prints how many tests passed and how many were skipped, from the bundle
  and not from the log.
- **The step compares no count with the count of macOS.** A run does not say how many
  tests are for macOS alone, and a number written into the tool would be wrong at the next
  such test.

With the three faults out of the tests, 35 whole runs in the simulator on 2026-12-11 had no
restart and no failed test. On that date the test of one name was given back the name of the
other by hand, and `just standards` named both places; the change was not kept. On
2026-12-12 `just apple-check` passed on the test Mac with the line `apple-check: 1476 tests
of the package passed in an iOS simulator, 15 skipped`.

Not known:

- Why `xcodebuild` drops its connection when two tests report under one identifier. It is
  **unverified** whether two tests of one name inside two types report under one.
- Whether a run that lost its test process always leaves one of the two lines. Three runs
  of three left one. A run that left neither, with a bundle that says `Passed` and counts a
  test, would pass the step.
- Why a burst of loopback connections is slower to set up in the simulator than on macOS.
- Why the log of one run lacked six lines.
- The tests on an iOS device (§10).

### 3.28 What the viewer's code and its gate cost (2026-12-12)

On 2026-12-12 and 2026-12-13 the Swift of the viewer and the tools around it were read for
work done more often than it need be, and each suspicion was measured before a change. The
measuring suites were written for it and are not kept in the tree. Each ran on the test Mac
in a release build of the package's tests, in `apple/IrisKit`, as
`IRIS_AUDIT=1 swift test -c release -Xswiftc -enable-testing --filter` and the name of the
suite. The figures are medians. Other builds ran beside the runs of 2026-12-13.

What held:

- The live path copies no sample: the decode of a fragment took 1.4 µs from a sample of four
  bytes to one of 2 MB. No observed value changes at a sample.
- A paused recording does no work at a reading (the entry of playback in §11).
- No request is made twice, and nothing grows faster than what it reads.

What was found, and what the tree does:

| what | before | after |
|---|---|---|
| a body of 1,000,000 bytes from the fixture on the loopback, read by the transport | 10.9 to 13.2 ms, a byte at a time | 1.0 to 1.5 ms, in the pieces the session hands over |
| a receive of a live socket over buffered messages | 29.6 to 36.4 µs, a race against a clock for each | 15.9 to 17.9 µs, one watchdog for the session |
| the bookkeeping of the limit of silence at a receive | 4.5 to 5.2 µs | 36 to 41 ns |
| the timeline bar of a day of 50,000 events while a recording plays | about 68 ms of the main thread a second | about 0.4 ms (§11) |
| the load of a window with one page of events, at 20 ms a request | 111 ms | 65 ms (§11) |
| `just apple-check` over a tree in which nothing changed | 119.8 s | 15.8 s |
| `iris-tools standards tree`, a debug build, three runs | 5.7 to 6.1 s | 4.3 to 4.7 s |

- **The gate.** `just apple-ffi` emptied `apple/IrisKit/Generated/` and wrote it again at
  each run, so every build after it compiled all the Swift again. The step packages under
  its target directory and replaces the package only when it differs (§4, §11). With Swift
  that had changed, `just apple-check` took 80.3 s.
- **The standards check.** Timed with `/usr/bin/time -p target/debug/iris-tools standards
  tree`. The search for a hardware address allocated at each line, and the lines of the
  signatures of a Rust file were counted from its start each time. A build of the tool at
  `opt-level` 3 ran the check in 0.85 to 1.17 s, and no manifest was changed for it.
- **A sheet over the grid.** On an iPhone the tiles played on under a sheet. The grid is
  told of the sheet (§4). This was read in the code and held by tests, and not measured.
  §3.24 saw the tiles stand still under a sheet and play again after it, by touch on a
  simulator.
- **A camera list that differs.** Every tile was made again and every session opened again.
  The grid takes over the tiles of the cameras that stay (§4).

Two defects were found beside the costs, each by a test that failed first:

- A download cancelled before it started never ended. On 2026-12-13 a data task made in a
  session 0.5 s after `invalidateAndCancel()` raised `NSGenericException`, "Task created in a
  session that has been invalidated". A task made at once after it never ended. A task that
  existed when the session was cancelled ended as cancelled before it was resumed. The
  download refuses a task that is cancelled already, makes its data task before it can be
  cancelled, and keeps an end that arrives before anything waits for it.
- A view stopped and started again could run its feed before the reset of the stop: 9 of
  20,000 rounds reset after the first message of the second run. The view keeps the reset,
  and a run waits for it. The same rounds then failed none.

What the tree leaves:

- A feed that fails asks again every 2 s with no longer wait
  (`crates/iris-client/src/live/reconnect.rs`), as in the Linux viewer.
- Nothing in the viewer bounds what a renderer holds. Whether the platform bounds it is
  **unverified**.
- Each sample crosses to the main actor to be enqueued: 11.8 µs with the crossing against
  1.8 µs without, 480 times a second for sixteen tiles at 30 frames a second.
- The transport's delegate of a task is **unverified** on an iPhone. `just apple-check`
  runs its tests in an iOS simulator.

## 4. Decisions and what settles each

| Decision | Basis | Check |
|---|---|---|
| The interface and all decode and display are Swift, in one SwiftUI target for iOS and macOS | Hardware HEVC is reached through AVFoundation and VideoToolbox; from Rust every such call is `unsafe` | §3.5 built a macOS app, an iOS simulator app, and an unsigned iOS device app from one XcodeGen description, each over a Rust library. The app of §11 is a SwiftUI interface in one target, built and signed for both platforms. §3.9 drew live pictures through it on a Mac and on an iPhone, and §3.10 played recordings through it on both |
| The rules a viewer applies are in the Rust library crate `iris-client`. The Linux viewer uses it, and the Apple viewer takes it under UniFFI | One implementation of answer validation, playlist rewriting, the timeline, and fragment parsing; rule 8's fuzz targets come with it | §3.5 put `iris-core` and `iris-mp4` under a Swift app through UniFFI. The Linux viewer uses every part of `iris-client` but the live decoder and the check of a downloaded export (§5), with its transport in `iris-transport` (`crates/iris-gui/Cargo.toml`). The binding `iris-ffi` exports the parts that the Apple viewer calls, each with a Swift test (the row of the binding below, §11). The app ran them against the test daemon on a Mac and on an iPhone (§3.9 to §3.16) |
| A binding crate `iris-ffi` is the one place generated `unsafe` lives, and holds no hand-written `unsafe` | The code that UniFFI generates contains `unsafe` (§3.5). `STANDARDS.md` §6 says: "`unsafe` is forbidden. If a need appears, it goes in its own crate with a `SAFETY:` comment and a benchmark that justifies it." | §3.5: `forbid` refuses hand-written `unsafe` in such a crate and does not read the generated code, a dated observation. The crate `iris-ffi` builds under that lint with the scaffolding of UniFFI in it (§11). `STANDARDS.md` §6 names the crate beside the one hand-written need for `unsafe`, in the vendored retina |
| `iris-client` does no input or output: it builds requests and checks answers, and Swift's `URLSession` carries them | The media is fetched by AVPlayer whatever the library does; a background `URLSession` finishes a download after the app is suspended; the bearer stays out of Rust; the crate keeps no C dependency | §3.1 read the live feed and §3.2 the playlists through `URLSession`. The transport, the live socket, and the export downloader of `apple/IrisKit` carry them so (§11). `cargo tree` lists no networking, TLS, or C crate under `iris-client` (§11). The app makes no background session, which carries no data task (§3.11), so a background download is **unverified** (§10) |
| The Linux viewer's transport is Rust, in the crate `iris-transport`, which depends on `iris-client` | The Linux viewer has no `URLSession`. The request builders and the answer checks stay in `iris-client`, where a Swift transport would use the same ones, and `iris-client` keeps one concern, the rules (`STANDARDS.md` §4) | The manifests of `iris-gui` and of `iris-tools` name `iris-transport` as a dependency, and that of `irisd` names it for its tests. Its tests run against fixture servers and loopback WebSockets in the same crate. A test of `irisd` runs the transport against the daemon itself (`crates/irisd/tests/viewer.rs`, §11). `iris-tools viewer-check` ran its reads, its live feeds, and its export download against the test daemon (§11); what no run covers is in §10 |
| A plain-HTTP origin is accepted only for a host on the loopback or at an address in a private or shared range. The app says that the bearer and the video travel unencrypted there. An `https` origin is verified by the system's trust | The Linux viewer refuses plain HTTP off the loopback without `--allow-insecure-http`; the Apple viewer is for the daemon's network or a tunnel to it | RFC 1918 §3 and RFC 6598 §7 give the ranges (§1), and `PlainHttp::PrivateAddresses` admits them (`crates/iris-client/src/origin.rs`). That a tunnel or an overlay network numbers its peers from `100.64/10` is **unverified**: no source is recorded for it. RFC 6598 §1 says of that range: "Shared Address Space can only be used in Service Provider networks or on routing equipment that is able to do address translation across router interfaces when the addresses are identical on two different interfaces." By that text an address in the range can be a host in a service provider's network, and the policy would send it the bearer and the video unencrypted. The app's statement and the system's trust are **unverified** |
| A reverse proxy under a private certificate authority is outside the first client | AVPlayer fetches media itself and takes no trust from the app (§2) | **unverified**; it would need the resource loader to carry the media |
| Live picture: WebSocket, `iris_client::live::LiveDecoder` over the daemon's fragment reader, `CMSampleBuffer`, `AVSampleBufferVideoRenderer` | The feed is one sample per fragment; the hardware decoder takes it as it is | §3.1 for decode. §3.6 ran every live feed of the test daemon through `LiveDecoder`, and ffmpeg decoded each sample it placed. The fuzz target `live_sample` runs the decoder on arbitrary bytes. §3.9 drew feeds through the receiver of a display layer's renderer, in a window on a Mac and in the app on an iPhone, and the pictures were seen to move on both |
| A frame is timed by its `tfdt` decode time | Live durations are constant and gaps show only in `tfdt` | §3.1, and §3.6 through `LiveDecoder`, both dated observations |
| The format description comes from the three parameter sets of `hvcC`, which `iris_mp4::decoder_config` reads and checks; a length size other than four bytes is refused | `CMFormatDescription.h`; the daemon writes four (`third_party/retina/src/codec/h265/record.rs`), and `iris_mp4::decoder_config::parse_hvcc` refuses any other | §3.1 |
| The readers of `hvcC` and of `esds` are in `iris-mp4`. `LiveDecoder` uses both, and the replay server uses the `hvcC` reader | Each reads a decoder configuration, and each reader faces the network (rule 8) | `DecoderConfig::parse` read the test daemon's init segments (§11). ffmpeg decoded the daemon's samples by the parameter sets and the AudioSpecificConfig that it gave (§3.6). It also read an `hev1` and an `mp4a` init segment that ffmpeg wrote (§11). The fuzz target `decoder_config` runs both readers |
| A live message crosses into Rust as `&[u8]` without a copy, which UniFFI allows in argument position alone (§3.7). A sample comes back as an offset and a length into the message Swift holds. A value in an `Option` or in a record is copied, as the body of an answer is (the body row below) | No copy in, and nothing but a small record out | The record is `iris_client::live::LiveSample`, whose `offset()` counts from the first byte of the message (`crates/iris-client/src/live/decoder.rs`). That `&[u8]` crosses without a copy, at 1.3 to 3.1 µs a frame, is a dated observation of §3.5, **unverified** beyond it |
| The view shows the frames a session opens with as they arrive, and holds no rule that hides them | A session opens with up to 1.9 s of media since the last sync frame, and all of it arrives in under 0.1 s (§3.9). Shown on arrival, those frames pass in a few refreshes of the display. A rule that hid them until the session is level with the camera would add state to every view for that tenth of a second | §3.9 measured how eight sessions opened: 0.27 to 1.90 s of media in 10 to 80 ms. That a person sees no fast run at the start of a session is **unverified**: no one watched the runs of §3.9 for it |
| A tile of the grid shows each frame as it decodes, until its sound first plays. From then its picture is held half a second, with the sound on or off, for as long as the tile lives. The focused view holds its picture half a second from its first frame, with sound or without, and so does a view of a main stream in an open group | A keyframe of a main stream reaches the app a third of a second late, and the frames behind it wait (§3.18, §3.19). Shown on arrival, the picture of the focused view runs late for them every two seconds. A tile plays a sub stream, which is late by less, in a small picture. `13-audio.md` §10.4 holds the picture of the Linux viewer only once the audio feed delivers, and a tile of the grid follows that rule. The clock of `iris-client` keeps its mapping once a sound has put it in force, so a tile stays held after its sound is turned off: known, and accepted | §3.19 for the size of the hold. A tile whose sound has played, and its picture as the hold begins, are **unverified** (§10). The tests of the clock, of the pairing, and of a session through the sink of a focused view and of a tile (§11). §3.9: frames enqueued for immediate display were all taken and none was dropped, with 16 tiles in a window on a Mac. Frames timed by the synchronizer with no hold lost 4 to 5 % as late. Receipt is uneven (§3.1, §3.9), and one player in §2 added a hold for that reason. Tiles shown on arrival were seen to move on an iPhone and on a Mac (§3.9). No measure of how evenly a picture moves is recorded |
| Live sound: the audio feed goes into `AVSampleBufferAudioRenderer` through a receiver. One `AVSampleBufferRenderSynchronizer` gives that receiver and the video renderer's, each with `sampleBufferReceiver(adding:)`. `iris_client::sound_clock` places sound against picture by the rule of `13-audio.md` §10.4 | The SDK's guidance (§1). For Swift from 27 the synchronizer's `addRenderer:` and the audio renderer's `enqueue` and `flush` are deprecated in favor of the receivers (§1). The Linux viewer and the Apple viewer place sound by one rule | decode in §3.1. The Linux viewer places its feeds through `iris_client::sound_clock` (`crates/iris-gui/src/sound.rs`). §3.9 gave one synchronizer the receivers of both renderers on a Mac, and each took its samples, muted. The sink of the sound takes its receiver from the synchronizer of the sink of the picture. The focused view, a tile of the grid, and a view of an open group each play the sound behind a button, and any number of them sound at once (§11). The sound of a camera is one state: the grid carries it from the tile to a view of a group and to a focus, and back as each is left (§11). A grid made for a list that arrives again shows the sounds that were on and the group that was open, by the tests of the connection and of the grid (§11). In the app that is **unverified** (§10). The sound of a focused view was heard on an iPhone and on a Mac (§11). The sound of a tile, and several sounds at once, are **unverified** (§10). How far the sound is from its picture is **unverified**. So is the route the header names through `addReceiver(_:)`, which neither SDK's interface declares |
| On a lost decoder, which the receiver's `enqueue` result reports (`cancelledDueToFlushRequiredToResume`, §1), the view flushes the receiver and opens a fresh session | A session opens at a sync frame; waiting in the running one may take a whole group of pictures | §3.9: after 35 s in the background on an iPhone every session had failed, the feeds connected again, each fresh session flushed its receiver, and the pictures returned. No enqueue reported a lost decoder in that run, so the report itself is **unverified** |
| The grid plays sub streams, one decoder per visible tile, up to sixteen tiles at once, in the order that the owner of the device gave the cameras. An open group plays its cameras alone, under the same cap: their main streams when it shows four at most, and their sub streams otherwise. A group has a separate order for its cameras, which the owner gives it apart from the order of the grid. A focused camera plays its main stream alone. Nothing plays while the scene of the app is in the background, but for a focused view whose picture floats (the row of that view below). On an iPhone no tile and no view of a group plays while a sheet covers them, and their sounds wait with them | §2; a tile's decoder is released when it leaves the screen. The order and the groups are a preference of the viewer, kept on the device for each origin, and the API of the daemon has no part in them | §3.9 drew 16 streams of 1920×1080 at once in a window on a Mac, each at 30 frames a second with none dropped, and 16 in the app on an iPhone at the same rate. Neither run met a ceiling. The tests of the grid and of the layout (§11). Four main streams at once in a group are **unverified**: no device has shown them (§10) |
| The button of a sound shows how the sound stands, and the button of a tile is never disabled. The reason of a refused name of a group stands over its field. A name typed in the editor of a group is given as the editor is left. An open group is arranged from where it is open | A sound that is on and does not play would look as one that plays. A disabled button over a tile may pass its tap to the tile, which focuses. A keyboard covers what is under a field. A typed name that is dropped is lost without a word | The rule of the standing has its tests (§11). A simulator showed the views by touch (§3.24). On a device they are **unverified** (§10) |
| Recorded playback: the client fetches playlists with the bearer, `iris-client` checks and rewrites them, and an `AVAssetResourceLoaderDelegate` hands them to AVPlayer | The bearer cannot ride on AVPlayer's requests (§1); the media URIs carry capabilities | §3.2, whose probe made the references absolute itself. `iris_client::playback` gives each playlist body the name a player requests (`crates/iris-client/src/playback.rs`). §3.10 played the playlists that `iris_client::vod` rewrites, through the loader of the tree, on a Mac and on an iPhone |
| Playback of a main stream with recorded audio plays its sound, through a multivariant playlist that `iris_client::vod` builds, as the Linux viewer's playback does | `crates/iris-client/src/vod.rs` builds it and names its two media playlists | §3.2 played the daemon's multivariant playlist through a proxy. §3.10 played the playlist that `iris_client::vod` builds, with direct media and both tracks enabled, muted. Sound against picture is **unverified** |
| A client plays one recorded window at a time | §3.2: four to five connections for one playlist with audio, against the daemon's bound on streaming media answers shared by every client | **unverified** against that bound |
| A viewer reads the events of a window in pages of 2000 by the daemon's cursor, one request after another, until a page comes back empty, to at most 100,000 events. `iris_client::api::EventPages` holds the rule, and it refuses a page that is out of order, that does not follow its cursor, or that repeats an id. | One page does not list a window (§3.20: a day held more events than the 10,000 of the largest page); the catalog says a short page does not end the range (`crates/iris-catalog/src/handle.rs`). | §3.20 for the cursor against a daemon, and the 0.9 s that the pages of that day took together. The tests of `pages.rs` and of `crates/iris-transport/src/client.rs` read pages from fixtures. The transport of the Linux viewer and the loader of the Apple viewer each read the events of a day from the test daemon through the pages (§11). A window past 100,000 events is **unverified**, and so is a page that ends inside a group of events of one time. |
| The unsupported header option is not used | Apple's statement (§1) | the statement; §3.2 shows the supported way suffices |
| Position maps to wall time through `#IRIS-FRAGMENT`, read by `iris_client::vod` and mapped by `iris_client::timeline_model` | RFC 8216 §4.1; a recorded playlist carries no `EXT-X-PROGRAM-DATE-TIME` | The Linux viewer seeks and draws its playhead through the model (`crates/iris-gui/src/timeline.rs`, `crates/iris-gui/src/playback.rs`). §3.10: the duration of an item was within 1 ms of the sum of the fragments' ticks, and a position after a seek with no tolerance was its target |
| A keyframe or an export is downloaded to a file before it is opened | Those routes read no `Range` | §3.2, a dated observation. In the daemon only the route of a recording file reads the `Range` header (`crates/iris-api/src/segments.rs`) |
| An export is downloaded by a data task, which becomes a download task once `iris-client` has passed its head | The head is checked before any of the body is kept, and the message of a refusal is read under the rule of the request | §3.11. The tests of the downloader at a fixture on the loopback (§11) |
| An export is kept once `iris-client` finds its file whole | A download task ends without an error on a body that the daemon cut short | §3.11: the HTTP stack of the daemon, and real exports cut at every fragment boundary. The tests of `iris_client::export_file` (§11). One cut passes (§10) |
| The binding reads the file of an export, and the rule of the check is in `iris-client` | `iris-client` does no input or output, and the scan of a file seeks through it | `crates/iris-ffi/src/export.rs` is the one file of the binding that opens a file, and §3.11 kept an export only after the check of its file passed. The file bounds what it reads: 1,048,576 fragments of a scan, and 9 MiB of init segment |
| A download holds a user-initiated activity of the process | A Mac slows the network of an app that is not in front | §3.11: 47 s with the activity, 212 s without |
| A cancel of a download ends its session | A cancel sent to the data task that became a download task does nothing | §3.11 |
| The progress of an export is a count of bytes | The answer declares no length | §3.11 |
| The event at the playhead is kept for thirty days, or released when it is kept, and the window then holds it as the daemon answers it | The Linux viewer does so. The answer is the event as the list gives it (§3.13) | §3.13. The tests of the model and of the loader (§11) |
| The transport sends the body of a request as JSON | A body of `iris-client` is JSON | The tests of the transport at a fixture (§11), and the run of §3.16 added a camera through it |
| The focused live view and recorded playback each offer Picture in Picture, and a view that stops brings its picture back | Both platforms float both layers (§3.14) | §3.14. The tests of the model, of the grid, and of playback over a stand-in for the controller (§11) |
| The app has the audio background mode, and a focused view holds the audio of the device quietly, mixed with the sound of other apps, while it is focused | An iPhone floats no picture without the mode and an active audio session, and the option that mixes leaves the sound of other apps alone | §3.14, on an iPhone. The tests of who holds the audio (§11) |
| A focused view whose picture floats runs while the scene is in the background, and playback whose picture floats is not paused there. Playback whose picture comes back there is paused | The picture is still seen. A feed that the grid runs in the background stays live | §3.14, on an iPhone, for the focused view and for playback. A test alone holds the pause of playback whose picture comes back (§10) |
| Playback that the scene paused while it played plays again once the scene is active, on an iPhone and on a Mac. A window that arrives while the scene is away is held, with its player opened and not played, and plays once the scene is active. Playback that a person played or paused since the pause of the scene is left as it is, and so is playback that was paused before it. A pause of playback whose picture comes back in the background is a pause of the scene, and is played again too | The live views run again and the sounds play again once the scene is active, and a recording that stays paused is the one thing that does not come back. A Mac window is covered and seen again in ordinary use (§3.26). The playback alone is told when a person plays or pauses, so the grid cannot keep the pause. A pause that kept nothing while a window was fetched left that window to play unseen in the Mac app (§3.26) | The tests of the grid and of the playback (§11). §3.24 saw a recording play again by touch on a simulator. §3.26 measured that, and a held window, in the Mac app. Both rules are **unverified** on a device (§10) |
| On an iPhone whose height is compact, the playback screen shows the picture at the leading side and its controls beside it, in a column 360 points wide that scrolls. One layout holds the two and changes its direction with the height. A Mac and an iPhone held upright keep the controls under the picture | Under the picture, the thumbnails, the timeline, and the rows of controls took the lower 60% of the height of a phone held on its side. The picture was smaller there than on a phone held upright (§3.24). A column as wide as the content of a phone held upright fits each row as that phone does. A layout that changes its direction keeps the identity of its views, so a turn opens no window again and stops no player | No test draws the view. §3.24 measured the two columns and the picture by touch on a simulator, and a recording that played on through a turn. On a device they are **unverified** (§10) |
| On an iPhone each button of the playback screen takes a touch over 44 points each way at least. `touchArea()` sets the area on the label of a control, and `touchAreaForButtons()` on each button of a row (`apple/Iris/TouchArea.swift`). A row keeps no margin over or under its touch areas. On a Mac nothing changes | A control takes a touch over its label. The label of a button that draws a picture alone is its glyph, which was 12 to 17 points wide on the playback screen (§3.24). 44 points each way is the least area that the guidelines of the platform give a control | No test draws the view. §3.24 measured the areas and the rows by touch on a simulator, and a touch near the edge of an area acted. On a device they are **unverified** (§10) |
| A Mac tells the grid the scene from whether the app is seen: active while the occlusion state of the application holds `visible`, and the background while it does not. The root view reads the state as it appears and at each notification of a change. It passes no scene phase to the grid there, and the app holds no activity of the system for its live views | The scene phase of a Mac reads active for a window that another app covers, and inactive for a minimised one. Occlusion alone changed in every state. Views that play on unseen cost the daemon sessions, and the system slows them until they fail. The application is seen while any window of the app is, a sheet among them | §3.26 measured the signals and the fall. Two tests hold the mapping, and the tests of the grid hold what the background stops (§11). §3.26 also measured the app with the rule: its stop, its start again, and a first appearance of the window. None of it was seen on a screen (§10) |
| A search for cameras is one probe of three seconds that the daemon sends, and a later search takes the place of an earlier one | The Linux viewer probes for three seconds. The devices are on the network of the daemon, which the viewer may not be on | §3.15. The tests of the model (§11) |
| The rules of the form that adds a camera are those of `iris-client`, which the Linux viewer takes too | Two viewers with a copy each would drift (§5) | The tests of `iris_client::forms`, and the display tests of the Linux viewer, which run its form, and the run of §3.16 added a camera through it |
| The password of a camera and its stream URLs cross the binding as arguments, and the profiles of a lookup as an object | A generated Swift struct prints each of its fields (§3.16) | The tests of the binding and of the model search each printed text for a sentinel password (§11) |
| The form holds the password until the daemon has added the camera, keeps it nowhere else, and a dump of the form shows no field | The daemon holds the credentials of its cameras, and the viewer needs them for the two requests alone | The tests of the model (§11), and §3.16 held the password until the add and none after it |
| The connection lists its cameras again after an add or a removal. The list that differs makes the grid again. That grid takes over the views of the cameras that both lists hold, whose sessions run on, and the views of a camera that left close with the grid before it | The grid is made of one camera list, so a removed camera has no tile in the next | The tests of the connection (§11), and §3.16 listed the added camera and none after the removal |
| A list that is asked for again while the list of that origin is shown, with its bearer, is a refresh. The list stays while the request runs. An answer with the same cameras leaves the grid and every session as they are. An answer with other cameras makes the grid again, which shows again the sounds that were on and the open group, and keeps the session of each camera that stays | A grid that is closed ends every session, leaves the focus, and starts each picture over. A list that did not change calls for none of it | The tests of the connection (§11). §3.24 records the grid closed and made again for a list that had not changed, and the grid that stayed under the rule, by touch on a simulator. §3.26 measured a list asked for again in the Mac app. On a device, and for a list that differs, the rule is **unverified** (§10) |
| A camera is removed after a question, and only one that the API added shows the button. `Camera.isRemovable` holds the rule, and `Connection.remove` sends nothing for any other camera | The daemon refuses the removal of a configured camera with 409 (the test of provisioning in §11), and the Linux viewer asks first | §3.17 shows the button of an added camera and the question on a screen |
| A thumbnail is laid over its cell and cut to it | As the content of its cell, a picture that fills the cell widens the strip and the view past a narrow screen | §3.17, at the width of a phone |
| What a request of the form says is at the foot of the view, outside the fields that scroll | The button that adds is in the bar, and a refusal under the last field is out of sight | §3.17 |
| The form says when its origin is plain HTTP | The bodies of its two requests hold the password of the camera | The tests of the model (§11). §3.17 shows the words on a screen |
| A strip of twelve thumbnails comes from the keyframes of the stream that plays, two fetched at once | The Linux viewer shows twelve and fetches two at once. The main stream cost no more than the sub stream, and its recorded spans are those the timeline holds | §3.12 |
| A thumbnail is made by `AVAssetImageGenerator` from a file of the keyframe answer, at 320 pixels at most | A keyframe answer opens once it is a file (§3.2) | §3.12. A test makes an image from a synthetic movie of one frame (§11) |
| Each export keeps its file in a separate place in a directory of the temporary directory, which an export that starts empties | A download that ends late cannot touch the file of the one that followed it, and a file does not outlast the playback it was made in | The tests of the export model (§11). **unverified** on a device |
| The app does not play the low-latency playlist, which is outside this design (§6) | §3.3: 4 to 12 s behind over HTTP/1.1, a stall at each change of minute, and no sound | draft-22 Appendix B.1, whose low-latency delivery is over HTTP/2 or HTTP/3 where the daemon serves HTTP/1.1 (§1), and RFC 8216 §6.2.1, which the renaming at each minute breaks (§9.1); §3.3's figures are dated observations |
| The app declares `NSAllowsLocalNetworking`, the address ranges of RFC 1918 §3 and RFC 6598 §7 as exceptions, and `NSLocalNetworkUsageDescription`. A tunnel that numbers its peers outside those ranges needs an `https` origin or a change of the policy of `iris-client`: `PlainHttp::PrivateAddresses` refuses plain HTTP to such an address whatever the exceptions name | §1 | The plist of the built app holds the keys (§11). On 2026-11-22 the app loaded the camera list from a plain-HTTP origin at an address of RFC 1918, on an iPhone and on a Mac (§11). A load at an address of the shared range is **unverified** in an app. That tunnels and overlay networks number their peers from those ranges is **unverified** too: no source is recorded for it. RFC 6598 §1 keeps the shared range to service provider networks and to equipment that translates addresses (the plain-HTTP row above) |
| The bearer is kept in the Keychain, passed as an argument, and never placed in a UniFFI record | §3.5: a generated Swift struct prints its fields | §3.5 for the hazard. The store makes its queries over a fake layer in its tests (§11). In the signed app, on an iPhone and on a Mac, a bearer that was handed over was saved. The app remembers an origin only once the save succeeds, and it then listed the cameras (§11). A bearer read back at a later launch is **unverified** |
| The deployment targets are iOS 27 and macOS 27 | The receiver that replaces the renderer's `enqueue` and `flush` for Swift starts there. It reports a lost decoder and a failed decode in its results (§1). So one code path serves both platforms, and nothing that path calls is deprecated there. The renderer's `requiresFlushToResumeDecoding`, its notification, and `AVSampleBufferVideoRendererDidFailToDecodeNotification`, which the SDKs deprecate for Swift from 27, are not used. A build is for the builder's devices (§6) | The SDKs' declarations (§1). §3 ran on macOS 27, in an iOS 27.2 simulator (§3.24, §3.27), and on an iPhone, whose system no record names (§3.9) |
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
| No name the binding exports collides with a type of Foundation, SwiftUI, AVFoundation, or the Objective-C runtime. A name that would collide is changed in the binding. The method of a request crosses as a string (the row above), so the binding exports no type named `Method` | §3.7: an exported `Method` is ambiguous beside Foundation | §3.7 for `Method`. A Swift test names every exported type in a file that imports Foundation (§11). The app's views import SwiftUI beside the binding and compile (§11). Three files of the package import AVFoundation beside the binding and compile: `PictureSink.swift`, `SoundSink.swift`, and `PlaylistLoader.swift` |
| The binding parses an origin under `PlainHttp::PrivateAddresses` and exports no policy | The plain-HTTP row above is the policy of the app | The tests of `crates/iris-ffi/src/origin.rs` (§11) |
| The bearer stays in Swift: the transport sets `Authorization`, and no function of the binding takes the bearer | The bearer row above; `iris-client` does no input or output (§5) | No function of `iris-ffi` takes a bearer (`crates/iris-ffi/src/origin.rs`). A test of the Swift transport reads `Authorization: Bearer` with the token at a fixture (§11) |
| The bearer is a generic password in the data protection keychain (`kSecUseDataProtectionKeychain`), on macOS as on iOS. Its service is `irisd API bearer` and its account is the URL of the origin, so a bearer belongs to its origin. Its data is readable only while the device is unlocked, and it moves to no other device (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly`, not synchronizable). The app declares the keychain access group `$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)` in its entitlements, so that its signed macOS build carries the application identifier that keychain asks for. The logic of the store is tested over an injected layer of the four `SecItem` calls | `SecItem.h` of the macOS 27.0 SDK: `kSecUseDataProtectionKeychain` lets `kSecAttrAccessGroup` and `kSecAttrAccessible` apply on macOS. By the same header, the access groups of an application come from its `application-identifier` and `keychain-access-groups` entitlements. Every build is signed with a team (the signing row below). An ad hoc signed program and a `swift test` binary are refused (§3.7) | §3.7 for the refusals, which a test of the store repeats in the test binary. The tests of `KeychainTests.swift` read each query over a fake layer (§11). A save in the signed app ran on an iPhone and on a Mac (§11). The read at a later launch is **unverified** there |
| The app tells refusals apart by these signals. `NSURLErrorAppTransportSecurityRequiresSecureConnection` (-1022) is a block by transport security. The codes -1001, -1003, -1004, -1005, and -1006 are a daemon that does not answer. The code -1200 is a secure connection that failed, and the codes -1201 to -1204 are a certificate the system does not trust. A 401 is a refused bearer. Another refused status shows the message of the daemon, and any other refusal shows the text of `iris-client` | `NSURLError.h` of the macOS 27.0 SDK gives each code its name | The header for the codes. The tests of `RefusalTests.swift` map each code to its refusal and read the message and the advice of each (§11). What a person sees in the app is **unverified** |
| On `NSURLErrorNotConnectedToInternet` (-1009) an `NWConnection` probes the host and port of the origin. It waits through its `waiting` states, while the app says it is waiting to reach the local network. When the probe is ready, the request runs once more. When the probe fails, the app is offline. The probe ends with the wait that `iris-client` gives the call for its answer, 30 s for the camera list (`READ_IDLE`). Its last unsatisfied reason then decides: `localNetworkDenied` is a Local Network denial, and any other is offline. The wait leaves a person time to answer the alert. A person who turned access off earlier is told where to turn it on, and the probe goes on by itself once they do | §3.4: a denial carries the code of any offline failure. `path.h` of the Network framework has `nw_path_unsatisfied_reason_local_network_denied`: "The user has disabled local network access". `connection.h` says of the waiting state: "The connection is waiting for a usable network before re-attempting". TN3179 says the system "may deny the operation immediately, before the user has responded to the alert". It says that, once access is granted, "the system automatically retries the connection" | The headers and TN3179 for the signals. The tests of `ProbeTests.swift` run the decision of the probe over scripted events (§11). The tests of the probe over a connection run on the loopback (§11). A denial on a device is **unverified**, and a simulator cannot show one: "The simulator doesn’t support local network privacy" (TN3179). The path while the alert is on screen, and the move to ready when the person allows access, are **unverified** |
| Requests do not wait for connectivity: `waitsForConnectivity` stays off, and the probe on -1009 stands in for it | A request that waits would hold a denial until its resource timeout, so no refusal would show | **unverified** on a device |
| The transport-security exceptions also name `127.0.0.0/8` and `::1`, the loopback that the policy of `iris-client` admits | The plain-HTTP row above admits the loopback. Apple's `NSExceptionDomains` reference says that from iOS 17, iPadOS 17, and macOS 14 a domain can be "an IPv4 address", "an IPv6 address", or "a classless inter-domain routing (CIDR) range" | The plist of the built app holds both keys (§11). A load under them is **unverified** in an app. With the exceptions naming every host the policy admits, a block by transport security has no host left to arise for |
| The Swift tree is `apple/`. It holds the XcodeGen description `project.yml` and its settings file `Iris.xcconfig`. `Iris/` holds the sources of the app, `Info.plist`, and `Iris.entitlements`. The package `IrisKit/` holds the binary target and the generated Swift under `Generated/`, the hand-written Swift, and their tests. Git ignores `Generated/`, the Xcode project, the build directories and user data of SwiftPM and Xcode, and the signing file | The Swift tree sits outside `crates/`, by the row above that places it; §6; rule 9 | The tree holds each of these, and `just apple-check` builds the app from them (§11). After that step, `git status` lists none of the files this row says git ignores |
| Every build of the app is signed, by automatic signing with the team of the builder's Apple Development identity, for macOS as for iOS. The team and the bundle identifier live in `apple/Signing.local.xcconfig`, which git ignores and the tracked settings file includes with `#include?`. A subcommand of `iris-tools` writes that file when it is absent. It reads the team from the certificate of the identity, the organizational unit of its subject, and never prints it. The bundle identifier is a fixed prefix with a random suffix. It names no one, though free provisioning registers it with Apple. The subcommand stops when the identities name more than one team, and the build steps stop when the file is absent | Rule 9. An app built without the file has no bundle identifier (§3.7). The data protection keychain (the keychain row above) and Local Network privacy both follow the signature: TN3179 says "sign it with an Apple-issued code-signing identity". On 2026-11-22 each Apple Development certificate on the test machine had an organizational unit in its subject | §3.7 and the certificates read on 2026-11-22. `iris-tools apple signing` is the subcommand: its tests give it the subjects of certificates and read what it writes and prints, and §11 records a run. §11 records the signed builds |
| One build step builds the binding alone for the five targets, at the deployment targets, in a target directory keyed by them. It stops when `cargo tree`, asked for each of the five targets in one call, shows a networking, TLS, or C crate. It generates the Swift with the generator of UniFFI built from `iris-ffi`, and so at the UniFFI release of the library, from the macOS arm64 archive of the same build. It packages the XCFramework and the Swift under its target directory. It puts that package under `apple/IrisKit/Generated/`, which git ignores, only when it differs from the one there. So a binding that did not change keeps its files and their modification times, and the builds after it compile no Swift again. A stale pair stops at its first call with "UniFFI API checksum mismatch", and every Swift check makes a call | §3.5: the stale build, and the finding on deployment targets. The step is a subcommand of `iris-tools`, by the row above that places the Swift tree | §3.5 and §3.7 for the findings. The step is `iris-tools apple ffi`. Its tests run it as a process with a script in place of cargo, `lipo`, and `xcodebuild`, and §11 records a run of it on a Mac. The Swift package compiles against what it writes and its tests call it (§11) |
| Swift is checked on a Mac by `swift test` of the package, and by the same tests in an iPhone simulator under `xcodebuild test`. Its tests cover the round trip through the binding and the logic of the app, with the Keychain behind its fake layer. The run in the simulator passes on its result bundle and its log, never on the exit status of `xcodebuild` alone. The app is checked as built and signed: one step builds it for macOS, the iOS simulator, and an iOS device. Another installs it with `xcrun devicectl` on the one paired physical iPhone and launches it, where the builder tests it. `devicectl` lists simulators too, so the physical one is chosen by `hardwareProperties.reality`. No test is hosted in the app, and no step runs the app in a simulator | §3.27: on Xcode 27.2 `xcodebuild test` starts the tests of the package in a simulator, where it did not on the systems of §3.7. A run that lost its test process ended with success after a part of its tests. §3.7: a test binary is refused the data protection keychain. A build is for the builder's devices (§6). On 2026-11-22 the JSON that `xcrun devicectl list devices` wrote on the test machine gave each device a `hardwareProperties.reality` of `physical` or `simulated` | §3.7, §3.27, and the listing of 2026-11-22. `iris-tools apple check` runs the tests on macOS and in a simulator, and the three builds (§11). `iris-tools apple device` built the app for a paired iPhone and installed it there, and launched it once the phone was unlocked (§11). The checks on a device are **unverified** until the builder runs them |
| The live check is a macOS suite of the package. It reads `IRISD_API` and `IRISD_TOKEN` from the environment of the shell that runs it, as the Linux viewer takes `IRISD_TOKEN`. `IRIS_LIVE=1` enables it, and nothing prints either value | Rule 2 | The suite is `LiveDaemon` of the package, and `iris-tools apple live` runs it. §11 records its tests and a run against the test daemon |
| The build tool hands the origin of a daemon and its bearer to the app as a file of JSON, `handoff.json`, in the Application Support of the app. The app takes the file at launch, removes it, saves the bearer in the Keychain for the origin, and connects as with typed values. A phone app takes one when it comes to the front too. The Mac app watches the directory and takes a file when it arrives. On iOS the file is in the container of the app, where `devicectl` copies it. On macOS the app has no container, so the file is in the directory of Application Support named by the bundle identifier. Without a handoff, coming to the front connects nothing | No one types an origin or a bearer after a build. A file in the container is read by the app alone, and the bearer is no argument of a command. An alert of the system sends the app to the back and to the front while an attempt waits behind it, so a connection made on each return would end that attempt | On 2026-11-22 `xcrun devicectl device copy to` with `--domain-type appDataContainer` wrote a file under `Library/Application Support/` of the app on an iPhone, and `devicectl device info files` listed it there. On the same date a signed Mac app that was open did not take a file left for it. It took none when it was opened again, and none when it came back to the front from behind another app. SwiftUI's scene phase reported neither, so the Mac app watches the directory. The tests of the package cover the file, the watch, and what the connection does with a handoff (§11). `iris-tools apple device` and `iris-tools apple mac` write the file, and §11 records a run of each: the app on an iPhone and the app on a Mac each took its file and listed the cameras |
| A live session in Swift is a `URLSessionWebSocketTask` with the bearer in `Authorization` on its request. Its limit of a message is set to `LIVE_MESSAGE_BYTES`. A delegate answers each redirect with no request. A session ends as oversized on `NSPOSIXErrorDomain` 40 and on a close of 1009, and as refused with the status on `NSURLErrorDomain` -1011 with an HTTP response. It ends as closed on another close and on a connection that drops, and as failed on a text message and on any other error | §5 names the two parts of the policy that a transport applies to a live session. The task admits 1 MiB unless told otherwise, and it follows a redirect unless a delegate refuses it (§3.8). `iris_client::live::Reconnect` decides from these endings when a feed connects again | §3.8 for each signal, on macOS. `LiveSockets` of `apple/IrisKit` is that transport for one session, and its tests read each ending from a WebSocket fixture on the loopback (§11). The probe of §3.9 ran it against the test daemon, in the signed app on a Mac and on an iPhone. Of the endings, that run met one alone: a session that failed with a connection abort once the app had been in the background. The others are **unverified** against a daemon |
| A live session in which nothing arrives for `LIVE_SILENCE`, 10 seconds, has failed. The limit covers the answer to the handshake, the first message, and every wait for the next message. It is one constant of `iris_client::live`, which both viewers apply | No layer bounds a silent session, and the two viewers differ (§3.21). A session that is well is silent for a frame, or for one keyframe interval, 2 seconds on a test camera (§3.21). The limits of comparable software lie between 10 and 35 seconds, and the platform's default is 60 (§1, §2) | §3.21 measured the largest gap of a feed that is well, 472 ms, against a limit of 10 seconds, and records that the limit counts whole messages. A test starts the daemon over a camera whose keyframes are 12 seconds apart, and no session of it fails (§11). A camera whose run between two keyframes passes 600 frames is **unverified** (§10). |
| A silent session ends as failed, with a text that says how long nothing arrived. No end is added to `SessionEnd` | The policy connects again 2 seconds after a failed session. The Apple viewer shows a failed session with its text and says that it is trying again. The Linux viewer shows the text on the tile and writes it to its log (§3.22) | The tests of §11 hold that a silent session is a failed one to the policy in each transport, with its text. **unverified** on a screen |
| The Linux viewer's transport bounds the connection with its handshake, and each wait for a message, by the limit | No layer bounds a silent session, and the transport sets no timeout (§3.21) | Five tests of `crates/iris-transport/src/feed.rs` against loopback servers with a limit of 300 ms, and a mutation run with none missed (§11). A run against a daemon cannot show it, since a daemon that is well is never silent. **unverified** on a daemon that goes silent |
| The Apple viewer keeps the limit itself: one watchdog of a session sleeps until the wait of the receive that is open has lasted `LIVE_SILENCE`. It then ends the session as failed and cancels its task. It does not lean on the platform's request timeout | The platform's request timeout is documented in general and not for a WebSocket task, and a cancel ends a waiting receive (§3.21) | §3.21 measured that the platform's request timeout does not end a silent session and that a cancel ends a waiting receive at once. Fifteen tests of `LiveSocketTests.swift` against the fixtures hold the limit (§11). `just apple-live` passed against the test daemon with the limit in force. **unverified** on an iPhone |
| The ring gives a session its fast-start cache only while the newest frame of the cache is at most `RECENT_AGE`, 5 seconds, old. A stale cache is withheld, not cleared, and the rule changes no part of the protocol | A stream that is well publishes a frame many times a second (§3.21 measured gaps of 472 ms at most), and a viewer comes back 12 seconds after a stall begins. Five seconds lies between them. A camera slower than one frame in 5 seconds waits for a sync frame | §3.22 records the run that failed without the rule and passed with it, and the tests of `crates/iris-ingest/src/live.rs` (§11) hand the ring its instants. **unverified** for a camera slower than one frame in 5 seconds |
| The Linux tile says why its feed failed: `FeedEvent` has `Failed { reason, retry_in }` and is not `Copy`, and the feed sends it before the restart for a session that an error ended, a refused handshake among them. It sends nothing for a session the daemon closed. A later session's first fragment announces `Live`, and the tile shows the reason until then | A feed that sends a restart alone leaves the tile with its last picture under its usual label. The text of a failure leaves out a source that its text already ends with, so a refused connection reads its cause once | The tests of `crates/iris-transport/src/feed.rs` hold the event and its text, and a test of `crates/iris-gui/src/tile.rs` holds the label (§11). **unverified** on a screen |
| Every request of a viewer asks for no content coding, with `Accept-Encoding: identity`: both transports and the export downloader | RFC 9110 §12.5.3 holds that with no field any coding is acceptable, and with this one a server SHOULD send none. Neither viewer means to decode one, and the length an answer declares is then that of its body (§3.23) | A test of each transport and of the downloader reads the header on a request, and the Linux one on a request with a body too (§11). Whether a proxy before a daemon honours the header is **unverified** |
| The Apple viewer refuses an answer that carries a content coding other than `identity`. A value fails its call with `URLError(.cannotDecodeContentData)`. The message of a refusal is dropped, and the refusal stands with its status. An export fails its download, after the check of its head. The Linux viewer's transport has the same rule. A value fails its call with `ClientError::Coded`, the message of a refusal is dropped, and an export fails after the check of its head, before its temporary file is created | The platform decodes a coding that was not asked for and reports the decoded length (§3.23), so the count that guards a body cut short does not compare what the answer declared | Tests of the transport and of the downloader run over the fixture, and each rule was broken by hand (§11). The tests of the Linux viewer's transport hold the same over its fixture, and its check against the test daemon passed under the rule (§11) |

## 5. The library crate `iris-client`

The Linux viewer is a binary crate, so nothing can depend on its code. The rules a viewer applies
are therefore in the library crate `iris-client` (`crates/iris-client`). The Linux viewer's
transport is the crate `iris-transport` (`crates/iris-transport`), which depends on `iris-client`.
The Linux viewer uses every part below but three: the check of a downloaded export, the decoder
configuration, and the live decoder. The last two serve a viewer that decodes the feed itself,
which is the design of §4 for the Apple viewer. A rule kept in one crate cannot come to differ
between the Linux viewer and the Apple viewer.

| Part | Where | What it gives a viewer | In the Linux viewer |
|---|---|---|---|
| Answer types, limits, and validators | `iris_client::api`: `types.rs`, `limits.rs`, and `validate.rs` under `crates/iris-client/src/api/` | A viewer decodes the daemon's answers into these types and checks them against the bounds of `limits.rs`. A bound has the daemon's value where the daemon has a limit. Each refusal is an `ApiError` whose text a viewer shows | used as they are |
| Request builders and answer checks | `iris_client::api`: `request.rs`, `answer.rs`, `pages.rs`, and `error.rs` | One table of each call's route, statuses, byte limit, and read idle timeout, without a transport, so `URLSession` and reqwest carry the same requests (§4). The pages of a window's events are a state that a transport drives. | sent and checked by its transport, `iris-transport` |
| The API origin | `iris_client::origin` | The plain-HTTP policy of §4, in the type that every request and live URL is built from. The type refuses a URL with a path prefix | built from the `--api` and `--allow-insecure-http` options; the viewer adds advice to two refusals |
| Playlist validation and rewriting | `iris_client::vod` | A player fetches only the references that the rewrite resolves onto the API origin, and the timeline reads the `#IRIS-FRAGMENT` timing of the same body | used as it is |
| The media time of a live fragment | `iris_client::live::media_time` | The sound placement takes a feed's media time from the `prft` box, in 90 kHz ticks | read from each payload on its way into the demuxer (`crates/iris-gui/src/sound.rs`) |
| The timeline model | `iris_client::timeline_model` | One mapping between wall time and a player's position, and the geometry of a bar. A position is a `PlaylistOffset`, not a toolkit's clock time | drawn by the timeline widget, which keeps its drawing and its labels |
| The playback selection | `iris_client::playback` | The playlist bodies of one fetch, each under the name a player requests, with the thumbnail times, the range of an export from its two marks, and the export name. A resource loader can answer from them | served by the viewer's loopback endpoint |
| The forms that add a camera | `iris_client::forms` (`crates/iris-client/src/forms.rs`) | What a form trims and what must be filled, the checks of the id and of the two stream URLs, the streams to record, and the event sources. The host that a lookup asks, the port that follows the scheme, and the label of a found device (§3.16) | used as they are (`crates/iris-gui/src/main.rs`) |
| The check of a downloaded export | `iris_client::export_file` | Whether a file is the whole export of a picture, from its init segment and the scan of `iris-mp4` | not used. Its transport reports a chunked body that ends before its last chunk as a failed read. It keeps the destination as it was and leaves no temporary file (the tests of `crates/iris-transport/src/export.rs`, over a fixture on the loopback). On 2026-12-07 `crates/irisd/tests/viewer.rs` downloaded an export of two seconds through `Client::export` and passed it through `iris_client::export_file::check` against the daemon's own answers (§11). A body that the HTTP stack of the daemon cuts short, for this transport (§10 lists an export that the daemon itself cuts short), and an export over TLS stay **unverified** (§10) |
| Sound placement | `iris_client::sound_clock` | The rule of `13-audio.md` §10.4, as the offsets a viewer sets | set on the GStreamer pads after the demuxers |
| The live protocol, reconnect policy, and byte budget | `iris_client::live`: `protocol.rs`, `reconnect.rs`, and `budget.rs` under `crates/iris-client/src/live/` | The framing of a message, when a feed connects again, the limit of silence (`LIVE_SILENCE` in `reconnect.rs`), the bound on live bytes, and the `LiveSink` trait that a feed pushes into | its source element implements `LiveSink` |
| Decoder configuration | `iris_mp4::decoder_config` (`crates/iris-mp4/src/decoder_config.rs`) | `LiveDecoder` reads `hvcC` and `esds` with it, and the replay server reads `hvcC`. Each reader faces the network (rule 8) | not used |
| A live decoder | `iris_client::live`: `decoder.rs` | A viewer that decodes the feed itself takes an init segment's configuration and a fragment's one sample, as an offset and a length into the message | not used: the viewer pushes its messages into GStreamer's demuxer |

The transport is outside `iris-client` (§4). `iris-transport` sends the requests of `iris-client`
over reqwest and tungstenite, downloads an export, and runs the live feed loop. Each of its
failures is a `thiserror` variant. The Linux viewer shows the text of a failed call or export, and
the feed logs the text of a failed session and hands it to its tile. A failure that another error
caused keeps that error as its source, or, with `#[error(transparent)]`, has that error's text and
source. The binding crate of §4, `iris-ffi` (`crates/iris-ffi`), wraps `iris-client` and nothing
else (§11). `iris-client` has no C dependency (`cargo tree`, §11). `just cross-test` runs its tests
as 64-bit ARM code with those of the other crates without C dependencies (§11).

Each parser among these parts faces the network and has a fuzz target (rule 8). Six targets depend
on `iris-client`: `vod_playlist` (the playlist rules), `live_fragment` (the media time of a
fragment), `live_message` (the framing), `live_sample` (the live decoder), `client_answers` (the
answer checks), and `export_file` (the check of a downloaded export). The target `decoder_config`
runs the readers of `iris-mp4`. The tests of
`iris-client` and of `iris-transport` need no toolkit, and they pass on Linux and on a Mac (§11).
The Linux viewer's tests need the GTK 4 and GStreamer development libraries, and its display checks
need a display (`just display-test`). The checks of the Swift tree need a Mac with Xcode
(`just apple-check`).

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

- A tile of the grid shows the camera within the 150 to 300 ms that `08-roadmap.md` sets
  for the daemon's network. The focused view holds its picture half a second, with sound or
  without (§3.19, `13-audio.md` §10.4). It is that much later, its picture is even behind a
  keyframe, and its sound is with its picture.
- A grid of six tiles decodes on an iPhone.
- A view recovers its picture after the app returns from the background.
- A seek in playback shows a frame within a second, and the timeline's wall time agrees
  with the recording's.
- Each item of §10 the client depends on is measured, or carries the word **unverified**.

The three views are built, the focus with sound behind a button (§11). §11 records the grid of six
tiles or more on an iPhone and the return from the background. §3.10 and §11 record a seek in
playback that showed its place within 0.7 s, when it may land half a second from the touch.
They record a position of the player that maps to the wall time of the recording. The time
from the clock of a camera to the glass of an iPhone is measured (§3.18), and from the lens it
is **unverified** (§10). The live pictures were seen and the live sound was heard on an iPhone
and on a Mac (§11). A recording was seen in still pictures of its screen (§3.14, §3.17, §3.24),
and its sound was not heard (§10).

A refusal says what to do. A Local Network denial, a block by transport security, and a
daemon that does not answer must be told apart. §3.4 shows that the first carries the code
of any offline failure. §4 gives the signals that tell the three apart, and each is
**unverified** on a device.

The export of a marked range, the strip of thumbnails, keeping an event, and the event list
are built (§3.11 to §3.13, §11), and Picture in Picture (§3.14). The search for cameras on
the network is built (§3.15). The form that adds a camera and the removal of one are built
and ran on the test daemon (§3.16). Outside this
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
views of §6 come first. Export sharing, thumbnails, an event list, and Picture in Picture on a Mac
and on an iPhone are built (§11), and the search for cameras. Adding and removing a camera are built
and were run against the test daemon (§3.16). The phase has three exit criteria, each a criterion of
§6:

- live latency of 150 to 300 ms on the LAN for a tile of the grid;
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

### 9.6 A preference domain for each test exhausts the preferences daemon (2026-12-11)

The tests of the connection and of the store of layouts gave each test the defaults of a
suite named `irisd-test-` and a UUID. Each such suite is a preference domain. On 2026-12-11,
on the test Mac, that cost this:

- One run of `swift test` left 146 preference files, named after the suites, in the
  preferences folder of the account that ran it. Each held the origin that a test
  remembered. Each test removed its domain as it ended, and the file stayed. Earlier runs
  had left 1,447.
- While a run lasted, the preferences daemon of that account, `cfprefsd`, held one open
  directory descriptor for each domain. It held 147 during one run, and 2 some seconds after
  it.
- Several runs at one time took the daemon to 509 descriptors. There it logged "Couldn't
  open … due to Too many open files" and "rejecting write … because Path not accessible".
  From then it created no preference file for a domain that had none, for every app of that
  account. It did not recover in eight hours, and it did once it was restarted. In that
  state the Mac app of this tree could not remember its origin.

So a test makes no preference domain and leaves no file outside the temporary directory,
with the one exception below. `Connection` and `DefaultsLayoutStore` reach what they keep
through the protocol `KeptValues` (`apple/IrisKit/Sources/IrisKit/KeptValues.swift`), which
`UserDefaults` satisfies. The app hands them its standard defaults, and nothing of the app
changes. The tests hand them `MemoryValues`, a store over a dictionary
(`apple/IrisKit/Tests/IrisKitTests/MemoryValues.swift`).

The exception reads and writes `UserDefaults`, since the app keeps its values there:
`theDefaultsKeepTheRulesOfKeptValues` of `KeptValuesTests.swift`. It uses the fixed suite
name `irisd-test`, writes under a key that holds a UUID, and removes its key. So every run
uses one domain, for which the daemon holds one descriptor and the folder one file. The
test holds `UserDefaults` to the rules that a second test holds `MemoryValues` to. A text
reads back as that text, and data as that data. A value that is no data gives no data, and
a value set to nil is not kept.

`just standards` holds the tree to this (`STANDARDS.md` §1). It refuses Swift code that names a
preference suite by anything but that one literal. Other ways to make a preference domain,
such as a persistent domain set by name, are left to review.

On the same date and Mac, a run before the change left 146 files, and the daemon held up
to 148 directory descriptors during it. Three runs after the change, one after another,
each left the one file of the fixed suite, which held no value. The daemon held 5, 5, and 6
directory descriptors at most during them, and 3 with no run. With the store in memory
made to give a text as data, by hand, the test of its rules failed.

## 10. Unverified

- On an iOS device: whether decode is in hardware, and the Local Network prompt. One decoder
  for each visible tile, and the number of streams at which a device fails, beyond the
  sixteen that §3.9 drew at once on a Mac and on an iPhone (§4). Of playback there, §3.10
  has the counts of a player, and nothing seen or heard.
- Display on either platform, beyond the records of §3.9, §3.14, §3.17, §3.24, and §3.25,
  and two records of §11 for an iPhone and a Mac. One is the frame counts of the grid and
  the focus. The other is that the pictures were seen to play. No test draws a view. No
  record says that a caption of a live view, a refusal of the connection, or the wait on the
  local network was shown.
- That no playback, add form, or search of the app outlives a sign-out. Each keeps the bearer
  it was made with. The grid owns the playback and closes it when the connection leaves the
  camera list (`LiveGrid`). The form and the search live in sheets of the camera view, which
  was read and not run. No test holds the lifetime of those views.
- The time from the lens of a camera to the screen in a live view (§6). §3.18 measures it
  from the clock that a camera draws to the glass of an iPhone. It does not measure the
  camera before that clock, or the glass of a Mac. No program of the tree measures any of
  it.
- What a person sees of the lateness after each keyframe in a tile of the grid (§3.18). A
  tile shows frames as they arrive, and nobody has looked for a stutter every two seconds.
- A tile past the cap of sixteen in the app. The runs of §11 held fewer tiles.
- The sound of a tile of the grid, and of a view of a group (§11). None was heard on a
  device. So nothing is recorded of several sounds at once, or of how far the sound of a
  tile is from its picture. Nothing is recorded of the picture as its hold begins, where it
  stands still half a second, once. A tile whose sound has played stays half a second
  behind for as long as it lives, with the sound on or off. That is known and accepted, and
  nobody has looked at it.
- Four main streams at once in the view of a group (§4, §11). No device has shown them, so
  nothing says that an iPhone or a Mac decodes four streams of 3840×2160 together, or what
  it drops.
- The order of the tiles, the groups, the sheet that arranges them, the view of a group, and
  the button of a sound, on a device (§11). A simulator showed them by touch (§3.24), and a
  Mac drew them without a click (§3.25). That leaves a device, a click, a hover, and a drag
  on a Mac, and VoiceOver. It leaves a tile that keeps its picture through a move, which no
  run read. A sound that waits or fails as its button shows it is **unverified**: the runs
  saw sounds off and playing. No test draws these views.
- A refresh on a device (§4, §11). The rules have their tests over scripted sessions. §3.24
  saw the grid stay through a refresh by touch on a simulator, and §3.26 measured in the Mac
  app that no session ended or opened. That leaves unseen the mark of a refresh under way.
  It leaves a refresh whose list differs, which makes the grid again: that the tiles of
  that grid play, and that it shows the sounds that were on and the open group. It leaves
  the sheet that adds a camera, which closes once the camera is added.
- How far the sound of a view is from its picture, live and recorded (§4). The sound of a
  camera was heard in the app on an iPhone and on a Mac (§11). Nothing measured it against
  the picture.
- The audio session of an iPhone (`DeviceAudio`, §11), beyond a sound that was heard there.
  No test takes it or gives it back, and no record says what the ring switch does to the
  sound, or that the sound of another app goes on once it is given back.
- What the system does to the player of a recording when a person closes its floating
  picture while the app is in the background. The grid pauses such playback (§11), and no
  run on a device closed one.
- The single window of the app on a Mac under a click or a key. §3.26 held one window
  through each launch, no menu item that opens a window or a tab, and an app that ends as
  its window closes. That run made no click and pressed no key.
- A Mac app that is not seen, beyond the runs of §3.26 (§4, §11). They measured the stop and
  the start of the live views and a first appearance of the window, and none of it was seen
  on a screen. They leave a change of Space under the rule, an occlusion that lasts under a
  second, and a window that a click restores. They leave a window that is partly covered,
  and one covered by a window of the app. They leave display sleep, the lock of the screen,
  full screen, and a second display. They leave an app that is active, or whose window is
  the key window, and how long after a seen window is covered the arrival falls. Whether
  the system slows a floating picture that plays while the app is otherwise not seen is not
  known, nor whether that picture is a window of the app. That the fall is App Nap is an
  inference.
- The playback screen at the size of a phone, beyond the runs of §3.24 (§4, §11). They were
  on a simulator, and no finger touched an area of 44 points on a device. They adjusted
  no timeline: a step by VoiceOver, what VoiceOver says of a thumbnail, and a thumbnail
  without a time are not seen. At the largest size of text for accessibility the row of the
  window grows as a window opens, and the rows of a column that scrolls show over the bar.
  No run read an event whose words are more than one word in the row of the event.
- A recording that the scene paused and plays again, and a window of recordings that is
  held, on a device (§4, §11). The rules have their tests over a player that records what it
  is told. §3.24 saw a recording play again by touch on a simulator. No touch there produced
  a held window, since the window arrived before the app reached the background. §3.26
  measured both in the Mac app, where nothing showed what the window drew as it played.
  Three things of a device are not known. One is whether the player of an iPhone still
  plays at the moment the grid is told of the background: a player that the system paused
  first is found paused, and stays paused. Another is a play or a pause given by the
  controls of a floating picture, which reaches the player and not the model. The last is
  where a player that played again stands, and whether its sound comes back with its
  picture.
- What a Mac counts as dropped in a held picture of a main stream (§11). It counted four to
  five frames in a hundred, at a hold of half a second and at holds of 0.8 and 1.1 s. Each
  frame was enqueued before its time, 33 ms after the one before. An iPhone dropped none of
  a timed main stream in 25 s (§3.9).
- The held picture of the focused view on a device: how even it is on the glass, how late
  it is, and whether its delay is the same after an hour. No run on a Mac measured it past
  three minutes, and none measured it on an iPhone.
- That the picture of a tile with sound is the input that its pairing places (§11). The
  tests show the pairing of two inputs made together, and the sound of a tile under the
  clock of its picture. No test decodes a picture through a tile.
- The report of a lost decoder in the `enqueue` results of a receiver (§1), and the recovery
  from one by a flush of the receiver and a fresh session (§4). The run of §3.9 that put the
  app in the background met none. A program cannot make that answer by hand on the test Mac
  (§3.9), so no test of the tree holds it.
- That no fast run is seen when a session opens (§4).
- A view that decodes and hides the frames a session opens with, and shows the picture from the
  first frame that arrives no faster than it was recorded (§4).
- What a renderer does with the bytes of a sample once it is enqueued. §3.9 made each sample
  buffer over a block buffer that points into the message, by one route of §1. The other routes
  of §1 were not run.
- That `&[u8]` crosses from Swift into Rust without a copy, beyond the dated observation of §3.5
  (§4).
- The route that the header of the synchronizer names for a renderer: its
  `sampleBufferReceiver()` and the synchronizer's `addReceiver(_:)`, which neither SDK's Swift
  interface declares (§1). §3.9 used `sampleBufferReceiver(adding:)` for both renderers.
- A measure of how evenly a tile of the grid moves, which shows frames on arrival (§4). §3.9
  records such tiles seen to move, and no measure.
- Whether AVPlayer presents every sample of a recording on an iPhone, and through the loader
  of the tree on either platform (§3.2 counted them on a Mac; §3.10 did not).
- What a player item reports when the daemon stops or refuses during playback (§3.10).
- The daemon's own multivariant playlist with its media fetched from the daemon directly. The
  viewer plays the one that `iris_client::vod` builds (§3.10).
- One recorded window at a time for each client, against the daemon's bound on streaming media
  answers shared by every client (§3.2, §4).
- The one live session that ran at half rate (§3.1).
- Whether Photos accepts an export, and what a save panel offers for one (§3.11). §3.17
  records the share sheet of an iPhone with an export. Nothing was sent or saved from it.
- The rows of §3.11 and §3.12 on an iPhone, beyond the one run of each through the app there.
- An export that the test daemon itself cuts short. §3.11 cut the body on the HTTP stack of
  the daemon in a program outside the tree, and cut the files of real exports.
- A cut that removes only the sound after the last fragment of the picture of an export, two
  seconds at most. The check of §3.11 passes such a file.
- `mediastreamvalidator` on any playlist; the tool was not on the test machine.
- The tests of the package on an iOS device. They run on macOS and in an iPhone simulator
  (§3.27).
- Why `xcodebuild` drops its connection to a test process when two tests report under one
  identifier, and whether a run that lost its process always says so in its output (§3.27).
- What the app does on an iOS device beyond the runs of §3.9 to §3.14, §3.17, §3.18, and
  §11. No run there typed an origin and a bearer, met a refusal of the connection, or read
  the bearer back from the Keychain at a later launch.
- What an iPhone asks of the person before a first launch of the app, beyond being unlocked.
  The install of §11 ran on a phone that was paired and had Developer Mode on.
- The two hazards behind the separate package target of the generated Swift, beyond the dated
  observations of §3.5 (§4). One is that it fails to compile under a default of main-actor
  isolation. The other is that a second copy of it in one process aborts.
- The endings of a live session against a daemon stay unverified in three ways. The same endings
  through the Swift transport: its tests read them from a fixture on the loopback (§11). The probe
  of §3.9 ran sessions that were well against the test daemon, on a Mac and on an iPhone. A
  viewer's session that lags against a daemon, and what a tile shows for each ending on a screen,
  stay unverified. §11 records the endings that a test requires of a daemon.
- The Swift transport in the app, beyond what the runs of §3.9 to §3.16 and of §11 sent
  through it on a Mac and on an iPhone. Its tests send to a fixture on the loopback, and the
  live check of §11 runs it against a daemon from a test process on macOS. A stream lookup,
  an add, and a removal ran from a Mac alone (§3.16), and none from an iPhone.
- A proxy before a daemon that sends a content coding against the request (§3.23). Both
  viewers refuse such an answer, and none was met.
- A background `URLSession` that finishes a download after the app is suspended (§4). It
  carries no data task, so the head of an export could not be checked before its body is kept
  (§3.11).
- A stream lookup that succeeds over HTTPS, a lookup or an add that a camera refuses for its
  credentials, and the sub stream and the event sources of a camera that the form added
  (§3.16).
- What either viewer shows at a daemon that admits no camera through its API, on a screen, and
  the same refusal through the Swift transport against a daemon. §11 records the test that
  requires the refusal, with the status 403, of a daemon through `iris-transport`.
- The save panel and the window of Picture in Picture on a Mac, on a screen (§3.17). No
  test of the tree draws a view.
- The events of a window past the oldest 100,000, which a viewer does not ask for (§4).
- How a timeline and a list of events draw a window of tens of thousands of events on a screen,
  in either viewer. §11 measures the rectangles of the Apple viewer's bar and their filling off
  screen on a Mac. Nothing is recorded of the glass, of an iPhone, of the list of events of such
  a window, or of the Linux viewer.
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
- `DecoderConfig::parse` on the init segments of the test daemon: what it read from them. The
  live check of the Apple viewer and the check of the Linux viewer's transport both repeat
  the sizes, the number of parameter sets, the sample rate, and the channels (§11). What stays
  unverified is the contents of the parameter sets and of the `AudioSpecificConfig` beyond the
  dated run of 2026-11-15, whose command was not kept (§11).
- A recording as seen in motion and as heard. §3.10 played muted, and the runs by touch read
  still pictures of the playback screen (§3.14, §3.17, §3.24).
- `iris-transport` against a daemon beyond its check and its tests (§11): its lookup of a camera's
  streams, and its discovery, beyond the refusal of each by a daemon that admits no camera. The
  keeping of an event stays unverified for an event that the daemon itself received from a camera
  and kept through the transport; the test's event is written into the catalog. The keeping from
  the Linux viewer on a screen stays unverified. The Linux viewer itself against a daemon, in any
  record of this document.
- That tunnels and overlay networks number their peers from the ranges of RFC 1918 and RFC 6598
  (§4). For `100.64/10` that is the reason §4 gives for admitting the range to plain HTTP.
- `iris-client` at work in the app, beyond the parts that the runs of §3.9 to §3.16 and of
  §11 ran there on a Mac and on an iPhone. Of the refusals of the library, those runs showed
  a refused status alone (§3.16).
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
- What `URLSessionWebSocketTask` does with a session in which nothing arrives, on an iPhone
  (§3.21 measured it on a Mac). Whether a silent session on a Mac ever ends by itself after more
  than 130 seconds.
- A live session cut for silence, on a screen: what a tile of either viewer shows and how long the
  picture stands (§3.21, §4).
- A camera whose run between two keyframes passes 600 frames, which the ring of a stream
  drops (`MAX_RECENT_FRAMES`). A session that opens after the drop waits for the next
  keyframe. The wait passes the limit of silence when more than 10 seconds of frames
  remain. §11 records a test of a camera whose keyframes are 12 seconds apart.
- A real camera that stalls, and what each viewer shows through the stall, on a screen (§3.22).
- Whether a real camera reports or sends sound while its picture has stopped, and whether one that
  sends no frame for 30 seconds is connected again (§3.22).
- A stream slower than one frame in 5 seconds, whose sessions get no fast start (§3.22).
- The Linux tile's text of a failed feed on a screen (§3.22).

## 11. What is built

The Rust parts of §5 are built in `iris-mp4`, `iris-client`, and `iris-transport`. The Linux viewer
uses all of them but the check of a downloaded export, the decoder configuration, and the live
decoder. The `README.md` of each crate states what the crate provides, its invariants, and how its
tests run. The rustdoc of each item states its contract. This section records what that code was
checked against beyond fixtures written with it: a daemon, a file that another program wrote, a
tool, a clause, another crate's document, or a platform. A record gives its date, and its command
where one was kept.

The Apple viewer is built in `iris-ffi`, in the Swift tree `apple/`, and in the `apple` subcommand
of `iris-tools`. Its entries follow those of the Rust parts. `apple/README.md` states what the
Swift tree holds and how it is built and checked. An entry names the file of the tests that hold
its rules, and the date on which those rules were last broken by hand. On that date each rule was
broken in turn, a test was seen to fail under the break, and the break was undone.

- **Decoder configuration** (§4, §5), in `iris_mp4::decoder_config`
  (`crates/iris-mp4/src/decoder_config.rs`). No clause of ISO/IEC 14496 was read for its readers
  (§1). The fuzz target `decoder_config` runs them on arbitrary bytes. They were checked against a
  daemon and against ffmpeg:
  - On 2026-11-15 `DecoderConfig::parse` read the init segments of the test daemon. The main and
    sub streams gave HEVC at the sizes the daemon's API reports for them, 3840×2160 and
    1920×1080, each with a VPS, an SPS, and a PPS. The audio stream gave AAC-LC at 64,000 Hz in
    one channel, the configuration that §3.1 decoded. The tree records no command for this run.
    The daemon writes `hvc1` alone (`third_party/retina/src/codec/mod.rs`).
    `iris-tools viewer-check` repeats the parse, and prints the sizes, the number of parameter
    sets, the sample rate, and the channels (the check of the Linux viewer's transport against a
    daemon, §11). The live check of the Apple viewer repeats the sizes, the sample rate, and the
    channel that the run of 2026-11-15 gave (§11).
    Its note holds the size of a picture and the number of its parameter sets, or the sample rate
    and the channels of a sound. It holds nothing of the contents of a parameter set or of the
    `AudioSpecificConfig`, so the AAC-LC of that run is not repeated. Those contents stay
    **unverified** beyond the dated run of 2026-11-15.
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
  The fuzz targets `vod_playlist` and `live_fragment` run them on arbitrary bytes. §3.10 played the
  playlists that `iris_client::vod` rewrites, and the multivariant playlist that it builds, through
  AVPlayer on a Mac and on an iPhone. On 2026-11-22, on Linux, `just mutants` tested 35 mutants
  of `crates/iris-client/src/vod.rs`: 33 caught, 2 unviable, none missed.
- **The API origin** (§4, §5), in `iris_client::origin` (`crates/iris-client/src/origin.rs`). The
  tests of `PlainHttp::PrivateAddresses` take the first and the last address of each range from RFC
  1918 §3 and RFC 6598 §7 (§1), with the address on either side of each range.
- **The requests and answers of the API** (§4, §5), in `iris_client::api`
  (`crates/iris-client/src/api.rs` and the files under `crates/iris-client/src/api/`). Its tests
  check each request builder against the route table of `crates/iris-api/README.md`. The fuzz target
  `client_answers` runs `HttpRequest::body_to_read` and every answer check over any status, content
  type, and body. Three entries below run the builders and the checks against a daemon: the check
  of the Linux viewer's transport, the tests of `crates/irisd/tests/viewer.rs`, and the live check
  of the Apple viewer. §10 lists the calls that no run sent to a daemon.
- **The Linux viewer's transport** (§4, §5), the crate `iris-transport` (`crates/iris-transport`).
  Its tests run against fixture servers and loopback WebSockets in the same crate
  (`crates/iris-transport/src/fixture.rs`). The check of the transport against a daemon has its own
  bullet in this section, and §10 lists what it leaves out. A test of `irisd` runs it against the
  daemon binary (`crates/irisd/tests/viewer.rs`); the check's bullet records what it reads. Three
  checks reach outside the crate:
  - The platform's certificate verifier. The test
    `a_wss_session_refuses_a_server_the_platform_does_not_trust` connects to a `wss` server with a
    self-signed certificate. On Linux the verifier refuses it with `UnknownIssuer`, which the test
    asserts on Linux alone. macOS refuses it with another reason. On 2026-11-21 the tests of the
    crate passed on a Mac and on a Linux host.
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
  - The content coding (§3.23, §4). `Client::send` of `crates/iris-transport/src/client.rs` adds
    `Accept-Encoding: identity` to every request. `every_request_asks_for_no_content_coding`
    reads it at a fixture on a request without a body and on one with a body.
  - The refusal of a coded answer (§4). `coded` in `crates/iris-transport/src/client.rs` is true of
    a head in which any `Content-Encoding` field's value, trimmed and in ASCII lower case, is
    not `identity`. A value that is not visible ASCII counts as a coding. `Client::fetch`, the
    one path of every call, fails a call whose body holds its value with `ClientError::Coded`,
    before a byte of the body is read. Its text is "the answer to {call} is in a content coding".
    `Client::export` in `crates/iris-transport/src/export.rs` fails with the same error after the
    check of its head, so a coded head that the check refuses fails with the refusal of the check.
    The tests of `src/client.rs` cover a value, a keyframe, a playlist, and a refusal in a
    coding, and the header `Identity` with a capital. They cover `coded` on a header map with no
    field, `identity`, `gzip`, an empty value, `identity` then `gzip` in two fields, and a byte
    outside visible ASCII. The tests of `src/export.rs` cover a coded export, whose destination
    keeps what it held and whose temporary file does not stay. The rules of both bullets were
    last broken by hand on 2026-12-08. Under them, from a Mac,
    `just viewer-live --allow-insecure-http` passed against the test daemon. It read the camera
    list, the segments, the events, the playlist, a keyframe, the live feeds, and an export of a
    minute, whose file was whole. The daemon answered none of those in a content coding.
- **The timeline model** (§4, §5, §6), in `iris_client::timeline_model`
  (`crates/iris-client/src/timeline_model.rs`). The Linux viewer draws its timeline and seeks
  through the model. §3.10 found the duration of an item of AVPlayer within 1 ms of the sum of the
  fragments' ticks, and its position after a seek at the target, on a Mac and on an iPhone.
- **The playback selection** (§4, §5, §6), in `iris_client::playback`
  (`crates/iris-client/src/playback.rs`). The Linux viewer serves each body of a `PlaybackSnapshot`
  at its name on a loopback endpoint, and GStreamer fetches it there. The resource loader of the
  Apple viewer hands the same bodies to AVPlayer, which played them (§3.10). On 2026-11-22, on
  Linux, `just mutants` tested 40 mutants of the file: 37 caught, 3 unviable, none missed.
- **The sound placement rule** (§4, §5, §6), in `iris_client::sound_clock`
  (`crates/iris-client/src/sound_clock.rs`). `13-audio.md` §10.4 has the rule and its dated
  measurements in the Linux viewer. Sound against picture through Apple's renderers is
  **unverified** (§10).
- **The live protocol, the reconnect policy, and the byte budget** (§4, §5), in `iris_client::live`
  (`crates/iris-client/src/live.rs` and the files under `crates/iris-client/src/live/`).
  `LIVE_MESSAGE_BYTES` has the value of the daemon's `MAX_LIVE_MESSAGE_BYTES`
  (`crates/iris-api/src/live.rs`). `LiveDecoder` reads each message through `live_message`, so the
  run of §3.6 read every message of the daemon's feeds through the framing. The fuzz target
  `live_message` runs the framing on arbitrary bytes. The tests of `crates/irisd/tests/viewer.rs`
  below run the reconnect policy against the daemon binary. No record checks the byte budget
  against a daemon.

  `iris_client::live::LIVE_SILENCE` (`crates/iris-client/src/live/reconnect.rs`) is the limit of
  silence of §4, 10 seconds, and the binding exports it as `live_silence()`
  (`crates/iris-ffi/src/live.rs`). The Linux viewer's transport bounds the connection with its
  handshake, and each wait for a message, by the limit (`crates/iris-transport/src/feed.rs`). A
  wait that elapses fails the session as `SessionError::Silent`, whose text is
  `nothing arrived for 10s`, and the feed hands the policy a failed session. Whatever arrives ends
  a wait, a Ping or a Pong included. Five tests of `feed.rs` run sessions with a limit of 300 ms
  against loopback servers. They cover a session silent after its handshake, a handshake never
  answered, and a session silent after a fragment. They cover fragments a third of the limit apart
  for longer than twice the limit, which keep a session, and a silent session handed to the feed
  as a failed one. The rules were last broken by hand on 2026-12-07. On that date, on Linux,
  `just mutants` went over `crates/iris-transport/src/feed.rs`,
  `crates/iris-client/src/live/reconnect.rs`, and `crates/iris-ffi/src/live.rs`: 45 mutants, 34
  caught, 11 unviable, none missed, none timed out.

  The tests of `crates/iris-ingest/src/live.rs` hold the rule of age of §3.22 by handing the ring
  its instants (`publish_at`, `recent_from_sync_at`). They cover a run older than the limit, a run
  as old as the limit, and a frame after a pause, which makes its run replayable. They cover a
  stale run that is withheld and kept, a sync frame after a stale run, the limit of five seconds,
  and a reader before the clock of a frame. The rule was last broken by hand on 2026-12-07. One
  change failed no test: `duration_since` in place of `saturating_duration_since`, which saturates
  in the standard library all the same.

  The tests of `crates/iris-transport/src/feed.rs` hold the event of a failed feed and its text
  (§4). They cover the reason sent before the restart, the status of a refused handshake without
  the bearer or an address, and how long a silent session heard nothing. They cover a closed
  session, which tells of no failure, and `Live` announced once after a failure. They cover a
  source that the text of a failure ends with, which is left out. The rules were last broken by
  hand on 2026-12-07. `the_failed_state_names_the_reason_with_the_retry` of
  `crates/iris-gui/src/tile.rs` holds the label of the tile.

  On 2026-12-07, on Linux, `just check` passed over the whole tree with both rules, and
  `just display-test` passed. Two tests of `crates/iris-ingest/tests/adversarial_rtsp.rs` fail on
  a Mac at a socket option of their fixture (`TCP_MAXSEG`), and pass on Linux.

  The test `the_viewers_transport_meets_each_ending_of_a_daemons_live_session` of
  `crates/irisd/tests/viewer.rs` starts the daemon binary over the synthetic camera of the replay
  server and runs feeds of `iris-transport` against it. Every wait in it has a limit of ten
  seconds. A session that is well counts a sample and sends its view no event. A bearer the daemon
  does not know: the feed's first event is `Failed`, whose reason holds the status 401 and neither
  the bearer nor the daemon's address; the second is `Restart`. No bearer: the same, with 401. The
  main stream of a camera the daemon does not have: `Failed` with 404, then `Restart`, since a
  picture's feed keeps trying. The sound of a camera that records none: the feed ends by itself
  and sends no event. The daemon admits 16 live sessions of one stream
  (`MAX_LIVE_SOCKETS_PER_STREAM`, `crates/iris-api/src/state.rs`). With 16 open, each having
  counted a sample, the seventeenth is told `Failed` with 503. The daemon is stopped with SIGTERM
  under an open session. The feed tells `Failed`, then `Restart`, and its next attempt, 2 seconds
  later, tells `Failed` with a refused connection that names no address. What the seventh step
  shows: a daemon that stops sends no close frame. Its session loop leaves at shutdown and drops
  the socket (`session` of `crates/iris-api/src/live.rs`), and its sends are refused once shutdown
  began. So a viewer shows a daemon that stops as a failed feed with the transport's text, and
  then as a refused connection until the daemon is back. On 2026-12-07, on Linux, the test passed
  three times in 2.2 seconds each. On that date three changes made by hand to the daemon each
  failed it at its step: a seventeenth session admitted, a close frame sent at shutdown, and an
  unknown stream answered with 503.

  The test `a_sync_frame_past_the_message_limit_ends_a_live_session_as_oversized` of
  `crates/irisd/tests/viewer.rs` starts the daemon binary over a synthetic camera whose sync frames
  hold 16 MiB and 4,096 bytes, one frame every four seconds. The daemon records the camera's main
  stream, since a stream that is not recorded has no live ring. Its limit of a live message is 16
  MiB and one byte (`MAX_LIVE_MESSAGE_BYTES`, `crates/iris-api/src/live.rs`). For a sync frame that
  cannot fit one message it closes the session with the code 1009. A feed of `iris-transport` for
  the main stream is told `Oversized`, with a pause that is not zero, and then `Restart`, and its
  sink has counted no sample. Its next attempt is told the same two events. The camera list still
  answers with the one camera, and the daemon stops on SIGTERM with success. On 2026-12-08, on
  Linux, the test passed three times in a row, in 3.56 to 3.73 s. On that date two changes made by
  hand to the daemon each failed its second step: no close sent for such a frame, and a close with
  the code 1000 in place of 1009. With the daemon's limit raised to 32 MiB the test still passed.
  The daemon then had no cause to close, so the transport's own limit of a message
  (`LIVE_MESSAGE_BYTES` of `iris-client`, set in `websocket_config` of
  `crates/iris-transport/src/feed.rs`) ended the session as oversized. That is read from the code
  and from the pass; no run told the two limits apart by what the feed was told. The test does not
  hold a sync frame exactly at the limit, the Swift transport at such a camera, or what a tile
  shows.

  The test `the_daemon_admits_sixty_four_live_sessions_in_all` of `crates/irisd/tests/viewer.rs`
  starts the daemon binary with a configuration of five entries, each a camera that records the
  main stream of the one synthetic camera of the replay server. The daemon admits 64 live sessions
  in all (`MAX_LIVE_SOCKETS`, `crates/iris-api/src/state.rs`) and 16 of one stream. The test runs
  sixteen feeds of `iris-transport` for four of the cameras, 64 in all, and each counts a sample. A
  feed of the fifth camera is told `Failed` with 503 and then `Restart`, and counts no sample. One
  feed of the first camera is stopped. The feed of the fifth camera, which tries again every two
  seconds, then counts a sample within ten seconds. The camera list holds all five, and the daemon
  stops on SIGTERM with success. On 2026-12-08, on Linux, the test passed three times in a row, in
  2.38 to 2.40 s. On that date three changes made by hand to the daemon each failed it at its step.
  With a limit of 65 the feed of the fifth camera was admitted. With a limit of 63 one feed of the
  64 counted no sample. With a session that never gives its slots back, the feed of the fifth
  camera counted no sample within ten seconds. What the test does not hold: the limit under
  sessions of a sub stream or of sound, the Swift transport at a daemon that is full, and what a
  tile shows.

  The test `a_camera_whose_keyframes_are_twelve_seconds_apart_plays_without_a_failed_session`
  of `crates/irisd/tests/viewer.rs` starts the daemon binary over the one synthetic camera of the
  replay server. Its plan is four groups of 120 frames at ten frames a second: a keyframe every
  12 seconds, longer than `LIVE_SILENCE`, 10 seconds. A feed of `iris-transport` of the main
  stream counts a sample within ten seconds. Over the 14 seconds after that, looked at every
  500 ms, the feed is sent no event and counts at least 100 more samples. A feed whose session is
  well sends no event; it sends `Live` only after a failure. A second feed of the same stream,
  opened between two keyframes, counts a sample within 2 seconds. A session of the daemon first
  sends the run of frames since the last keyframe (`recent_from_sync` of the stream's ring,
  `crates/iris-api/src/live.rs`). So a session that opens between two keyframes does not wait for
  the next one. On 2026-12-08, on Linux, the test passed three times in a row, in 14.25 to 14.27 s,
  and the nine tests of the file passed together in 15.35 s. Two changes made by hand each failed
  it. With a session given no run since the last keyframe, the second step failed. With a ring
  that keeps a run of 15 frames at most, in place of 600 (`MAX_RECENT_FRAMES`,
  `crates/iris-ingest/src/live.rs`), the fourth step failed. What the test does not hold: a
  camera whose run between two keyframes passes 600 frames; the Swift transport at such a camera;
  what a tile shows; a real camera with such keyframes.

  The test `a_live_client_that_lags_gets_the_init_segment_again_then_the_next_sync_frame` of
  `crates/iris-api/tests/websocket_limits.rs` holds what the daemon's library sends to a live
  client that lags. It reads a live WebSocket of the library on the loopback, over a ring whose
  subscribers may lag by sixteen frames. The client reads the init segment and a sync frame. The
  test then publishes twenty frames that are not sync frames and one sync frame, before the session
  takes any of them. The session is told that it missed frames. The client then reads the init
  segment again and then the sync frame, and none of the frames between. A frame published after
  the sync frame follows it. On 2026-12-08, on Linux, the test passed three times in a row, and
  the eleven tests of the file passed together in 0.21 s. On that date changes were made by hand,
  one at a time. A session that keeps its sample entry after a lag sent no init segment again, and
  the fourth step failed. A session that ends at a lag failed the test at its fourth read. Three
  places make a session wait for a sync frame after a lag: the subscriber of the ring, the session
  at the lag, and the session after it sends an init segment. With the first removed, with the
  second removed, and with both removed, the test still passed. With all three removed the fifth
  step failed: the client read the frame at decode time 18,000 and not the sync frame at 63,000.
  What a viewer makes of these messages rests on other tests. The feed of `iris-transport` hands
  every live message to its sink (`crates/iris-transport/src/feed.rs`). Three tests of the live
  decoder (`crates/iris-client/src/live/decoder.rs`) hold a second init segment, which gives the
  configuration of its stream. They hold that a frame that is not a sync frame right after it is
  refused, and that a sync frame after it is taken. What the test does not hold: a viewer's
  transport that lags against a daemon binary, and what a tile shows.

  The tests of `crates/iris-ingest/src/live.rs` hold the bounds of the ring at their edges. A run
  of 600 frames is replayed whole, and one frame more is not. A run of 64 MiB is replayed whole,
  and one byte more is not. A frame of 64 MiB reaches a subscriber, and one byte more empties the
  fan-out. The fan-out holds 64 MiB for a subscriber that waits, evicts its oldest frame at one
  byte more, and counts what an eviction freed. A subscriber that lags is told the exact number of
  frames it missed. The three `Debug` texts print their fields and no payload. On 2026-12-08, on
  Linux, `just mutants` ran over `live.rs`: 76 mutants in 40 minutes, 52 caught, none missed, 6
  unviable, and 18 timed out. Each timeout is a hang, not a pass: a `publish` that does nothing, a
  broken `next_action`, or the ring's `Drop` leaves a test waiting for a subscriber, and the
  tool's limit ends it. A run of 2026-12-07 went over `live.rs`,
  `crates/iris-transport/src/feed.rs`, and `crates/iris-client/src/live/reconnect.rs`, at the
  commit of the rule of age (§3.22). It tested 116 mutants in 47 minutes: 71 caught, 15 missed, 15
  unviable, and 15 timed out. Every miss and every timeout was in `live.rs`, in the lines of those
  bounds and of the three `Debug` texts. Each of the fifteen, made by hand, fails one of the
  tests above. No mutant of the rule of age, of the feed, or of the policy was missed.

  On 2026-12-07, with the limit that counts video frames (§3.22), the tests of `iris-replay` and
  of `iris-ingest` passed on a Mac in 41 seconds, and `just check` passed on Linux. On 2026-12-08,
  with the fault of sound (§3.22), those tests passed in 41 seconds on the Mac and in 43 seconds
  on Linux.

  On 2026-12-08, on Linux, `just mutants` ran four times over
  `crates/iris-ingest/src/session.rs`, each time after tests were added:

  | Tests in the file | Mutants | Minutes | Caught | Missed | Unviable | Timed out |
  |---|---|---|---|---|---|---|
  | as the rule that ends a session whose picture stops left it (§3.22) | 205 | 51 | 140 | 43 | 19 | 3 |
  | with eight tests of rules that no test read | 205 | 40 | 154 | 30 | 19 | 2 |
  | with the choice of a session's streams in a separate function, `chosen_streams`, and seven tests of it | 211 | 41 | 161 | 28 | 19 | 3 |
  | with `ran_healthy` and four tests of it, and a test of six delays of `jittered` | 213 | 34 | 177 | 15 | 19 | 2 |

  Eight tests of `session.rs` hold that a ticker whose last clone is dropped stops its task, and
  that its tick is the next multiple of the interval. An audio frame and a gap between sessions
  are each counted once. A fragment adds only the snaps made since the last. The rule of sound
  counts its windows an hour by the window's length. A frame that lost packets counts one loss
  event, and a clean frame none. A step of the wall clock at the limit is not a step. Seven tests
  of `chosen_streams` hold the first H.265 video in any case of letters. They hold no video for an
  H.265 stream of another media or for an empty offer. They hold the first AAC audio in any case.
  They hold no audio for a video stream named `mpeg4-generic`, for an offer without AAC, or when
  none is asked for. Four tests of `ran_healthy` hold that a session that ran `HEALTHY_SESSION`, 60
  seconds, starts the back-off afresh, and that one that ran a nanosecond less does not. The test
  of `jittered` holds six delays, of two streams at three attempts and two bases, each worked out
  a second time from the steps written out apart from the function. Before it, eleven mutants of
  the mixing stayed in range and still spread, and no test failed.

  The fifteen mutants that the last of those runs missed are of two kinds.
  Thirteen change only whether a log line is written or what it says, in `start_session`,
  `log_verdict`, `SessionState::on_audio`, `SessionState::place_audio`, `log_reconnect_gap`,
  `note_closed_fragment`, and `deliver_fragment`. Two change no result. `>` became `>=` where a
  fragment adds the snaps since the last, and an equal count adds none. `||` became `&&` in
  `nominal_from_rate`, where a rate with one part zero gives no plausible frame rate either way.
  The two timeouts are hangs in `aligned_tick`. No mutant of `chosen_streams`, `ran_healthy`, or
  `jittered` was missed.

  On 2026-12-08, on Linux, `just mutants` ran twice over the Linux viewer's transport. Over
  `crates/iris-transport/src/client.rs`, with the request for no content coding (§3.23), it tested
  50 mutants in 3 minutes: 34 caught, 16 unviable, none missed. Over `client.rs` and
  `crates/iris-transport/src/export.rs`, with the refusal of a coded answer, it tested 86 mutants
  in 5 minutes: 62 caught, 24 unviable, none missed, none timed out.
- **The dependencies of `iris-client`** (§4, §5), in `crates/iris-client/Cargo.toml`, which names no
  feature and no optional dependency. Its one dev-dependency is `bytes`, which `iris-mp4` depends
  on too. The transport that needs networking and TLS is `iris-transport`. On 2026-11-16, and again
  on 2026-11-18, on a Mac,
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
  On 2026-12-08, on Linux, `just mutants` ran again over ten of those files, as the transports'
  rules of that month left them: `api/answer.rs`, `api/error.rs`, `api/limits.rs`, `vod.rs`,
  `timeline_model.rs`, `origin.rs`, `live/protocol.rs`, `live/decoder.rs`, `live/budget.rs`, and
  `live/media_time.rs`. It tested 286 mutants in 4 minutes: 261 caught, 25 unviable, none missed.
  On the same date `just mutants` ran four more times on Linux, over the files that the
  runs of that date had left out. Over the other nine files of the crate (`forms.rs`,
  `sound_clock.rs`, `playback.rs`, `export_file.rs`, `api/pages.rs`, `api/types.rs`,
  `api/validate.rs`, `api/request.rs`, and `live/reconnect.rs`) it tested 336 mutants in 5
  minutes: 291 caught, 45 unviable, none missed. Over the seventeen files of
  `crates/iris-ffi/src/` it tested 139 mutants in 2 minutes: 97 caught, 42 unviable, none
  missed. Over `feed.rs` and `lib.rs` of `crates/iris-transport/src/` it tested 32 mutants
  in 3 minutes: 24 caught, 8 unviable, none missed. Over
  `crates/iris-tools/src/viewer_check.rs` and over `decoder_config.rs` and `boxes.rs` of
  `crates/iris-mp4/src/` it tested 264 mutants in 9 minutes: 240 caught, 16 unviable, 8
  missed. Five of the eight are in `viewer_check.rs`, in the steps that the runs against
  a daemon hold: `live_feeds` and `live_gaps_check` replaced by success, a negation and
  a comparison in them, and a comparison in `checks`. Three are in `iris-mp4`, and no
  input tells them from the code: `^` for `|` between operands that share no bit, twice,
  and a `BoxWriter` built without its initial capacity. With the two runs above, every
  source file of `iris-client`, of `iris-ffi`, and of `iris-transport` had a run on that
  date with no mutant missed.
- **The tests of `iris-client` on three targets** (§5). On 2026-11-22 the tests of the crate
  passed on a Mac and on a Linux host. The `cross-test` recipe of the `justfile` runs them as
  64-bit ARM code, with the tests of the other crates without C dependencies. They run as
  `aarch64-unknown-linux-musl` code, on CI's 64-bit ARM runner, and elsewhere under user-mode
  emulation. On 2026-11-17
  `cargo tree --locked --target aarch64-unknown-linux-musl -e normal,dev,build -p iris-client`
  listed no `cc` crate and no `-sys` crate, so nothing in the crate's tests compiles C there. On the
  same date `just cross-test` passed on an x86-64 Linux host, under `qemu-aarch64-static`. On
  2026-11-18 it passed on a Linux host whose architecture the log of the run does not record.
- **The binding crate** (§4), `iris-ffi` (`crates/iris-ffi`). It exports through UniFFI 0.32.2 the
  part of `iris-client` that the Swift of the viewer calls, and the refusal `ClientError`. That
  part is the API origin, parsed under `PlainHttp::PrivateAddresses`, and each request with its
  method, its URL, its body, its wait for an answer, and its rule for what to read of an answer.
  It is the check of each answer, which takes the head as a record and the body as bytes. It is
  the live URL, the limits of a live session, the live decoder, the reconnect policy, and the
  sound clock. It is the time window, the pages of events, the playback selection, and the
  timeline. It is the forms that add a camera, the slots of a strip of thumbnails, and the check
  of a downloaded export. The rustdoc of `crates/iris-ffi/src/lib.rs` names each export. The tests
  of the crate call the exports from Rust, and the tests of the Swift package call them through
  the Swift that UniFFI generates (the entry of the package below). On 2026-11-22, on a Mac, the
  crate passed clippy with warnings as errors under `unsafe_code = "forbid"`, with its feature
  `bindgen` and without it. On the same date
  `cargo tree --locked -p iris-ffi -e normal,build --target aarch64-apple-ios --prefix none`
  listed no `reqwest`, `tokio`, or `rustls`, no `aws-lc` crate, no `cc`, and no `-sys` crate.
- **The packaging of the binding** (§4), `iris-tools apple ffi`
  (`crates/iris-tools/src/apple/ffi.rs`), which `just apple-ffi` runs. Its unit tests cover
  the crates it refuses in a graph, the five targets it lists and builds, and the name of
  its target directory. Those of `crates/iris-tools/src/apple/files.rs` cover the
  comparison of two packages. The step writes the libraries of the property list of the
  framework in the order of their text. `xcodebuild` writes them in an order that varies
  from one run to the next, and a package is compared byte by byte. On 2026-12-13, on a
  Mac, a second and a third run of `just apple-ffi` over an unchanged binding each ended
  with "the binding is the same as the one packaged, which stays as it is", in 2.2 s and
  2.1 s. Before the order was fixed, each run of the real tools replaced the package, which
  the tests over the script had not shown. `tests/apple.rs` of the crate runs it as a
  process with a script in place of cargo, `lipo`, and `xcodebuild`, and reads the
  commands, their environment, and the files it leaves. On 2026-11-22, on a Mac with Xcode
  27.0, the step built `iris-ffi` for the five targets and wrote the generated Swift and an
  XCFramework with the slices `ios-arm64`, `ios-arm64_x86_64-simulator`, and
  `macos-arm64_x86_64`. On that date `xcrun vtool -show-build`, on one object taken from
  each static library with `ar -x`, named a minimum of 27.0 for each. The platform was iOS
  for `aarch64-apple-ios`, the iOS simulator for `aarch64-apple-ios-sim` and
  `x86_64-apple-ios`, and macOS for the two macOS targets. The fields of the records in the
  generated Swift are `let`.
- **The Swift package and the round trip through the binding** (§4), `apple/IrisKit`, which
  `iris-tools apple check` (`just apple-check`) lints and tests. The seven files of
  `apple/IrisKit/Tests/IrisFFITests/` call each export of `iris-ffi` through the generated
  Swift, on macOS and in an iPhone simulator (§3.27). No run of them was on an iOS device, where
  the app calls the binding (§3.9). `KeepBindingTests.swift`, `ThumbnailBindingTests.swift`, and
  `ProvisioningBindingTests.swift` are told in the entries of what they hold, below. The exports
  of each paragraph here were last broken by hand on the date it gives, and a Rust test or a
  Swift test failed under each break.

  `BindingTests.swift` covers the origin under the plain-HTTP policy, the request of the camera
  list, what is read of an answer, and the check of the camera list with its refusals. The
  texts are those the tests of the crate assert in Rust. One test names every exported type in
  a file that imports Foundation, so a name that collided would not compile. On 2026-11-22
  each export was broken with the binding packaged again, and every test that calls an export
  failed.

  `LiveBindingTests.swift` calls the exports of a live view: the live URL of a stream, the
  limit of a message, the live decoder, and the reconnect policy. Its messages are the five
  literals of `apple/IrisKit/Tests/LiveBytes/LiveBytes.swift`, a target that both test targets
  read: three init messages and two fragments. A test of `iris-ffi` builds the same messages
  with the encoder of `iris-mp4` and reads that file, so the Swift tests read what the
  encoder of the daemon writes. These exports were broken by hand on 2026-11-29, in two builds
  of the binding. On the same date, on Linux, `just mutants` went over the five files of the
  crate that hold them. It tested 27 mutants: 18 caught, 9 unviable, none missed. One arm of
  the live decoder has no test: a decoder configuration of a kind the crate does not know, of
  which `iris-mp4` has none.

  The same file calls the export of the sound of a view: the clock that places the picture
  and the sound of a camera (`SoundClock` of `crates/iris-ffi/src/sound.rs`). The clock
  takes the media time in ticks and the running time in nanoseconds, as integers: a time
  that Swift can build and the clock refuses gives nothing, and no lift fails. The Rust
  tests hold the example of `iris_client::sound_clock`, value for value. The clock was broken
  by hand on 2026-11-29, and the binding was packaged again under two of the four breaks. The
  pairing of a view with sound calls the clock (the entry of the pairing below).

  An object of the binding that holds a lock (`LiveDecoder`, `Reconnect`, `SoundClock`,
  `EventPages`) takes it with `.lock().expect(..)` and panics on a poisoned lock, as
  `STANDARDS.md` asks. A Rust test of each of the eleven methods holds that.

  `RecordingBindingTests.swift` calls the exports of a recording, each broken by hand on
  2026-11-29. The first are the time window (`TimeWindow` of `crates/iris-ffi/src/window.rs`)
  and the request and the check of the spans a stream recorded
  (`crates/iris-ffi/src/segments.rs`). A window is an object that only its check makes, so
  Swift holds none that the API refuses, and no lift of one can fail. A wall-clock time
  crosses as its microseconds. The loader of a recording calls them (the entry of the
  recording below).

  The same file calls the pages of the events of a window (`crates/iris-ffi/src/events.rs`),
  and the label of the kind of an event. An event crosses as the record of `iris-client`. Its
  id crosses as its number, and a number that is no id fails its lift with a `ClientError`,
  which UniFFI returns as the error of a call that returns one.

  The same file calls the request and the check of a VOD playlist and the playback selection
  (`crates/iris-ffi/src/playback.rs`). The checked playlist is an object that only its check
  makes. The selection holds the bodies a player asks for, each under its name, and hands
  each out as bytes, copied. The tests cover a selection without sound and with it, a name
  it does not hold, a reference on another origin, and a playlist without fragment timing,
  which `iris-client` refuses. The daemon answers 404 for a window in which nothing was
  recorded (`crates/iris-api/src/hls.rs`), so a viewer reads that from the segments, as the
  Linux viewer does.

  On 2026-11-29 a Swift test that is not in the tree timed these exports on the test Mac,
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
  returns one, as §4 says of such a type.

  The same file calls the range of an export (`export_window` of `crates/iris-ffi/src/export.rs`)
  and the extent of a range on the bar (`Timeline::extent`). The rule of the range is
  `export_window` of `iris_client::playback`, which the Linux viewer takes from there. Two marks in
  order give the window between them. One mark alone gives none, and neither do marks the other way
  round. Marks over seven days apart throw "time range exceeds seven days". An extent is kept
  inside the window.

  `ExportBindingTests.swift` calls the export of a window (`crates/iris-ffi/src/export.rs`). It
  calls its request for a main and for a sub stream, and what the request reads of an answer. It
  calls the check of its head and the name of its file. It calls `check_export_file` on a path
  with no file and on a file that is no MP4. The Rust tests of the crate write files that
  `iris-mp4` encodes: a whole export passes, one cut at a fragment ends early, and one cut inside
  a fragment, or with one bit changed, is damaged. The check reads an init segment of 9 MiB at
  most (`MAX_EXPORT_INIT_BYTES`). A file whose init segment is longer is refused as damaged at
  byte 0, with that segment unread. Two tests hold the bound: an export padded to it passes,
  and one a byte longer is refused. A refusal of a file crosses as the variant
  `File` of `ClientError`. The rule is `check` of `iris_client::export_file`, whose tests build
  exports with a picture and its sound from the same encoder. They cover a picture that ends 89
  ticks before its declared end, which passes, and 90 ticks before it, which ends early. They
  cover sound past the end of a short picture, a scan that stopped at its limit, an init segment
  with no edit, and an edit whose end passes what 64 bits count. They cover a picture whose
  end passes that count. `first_edit` of `iris_mp4::export` reads the edit, and the fuzz
  target `export_rebase` runs it. The fuzz target `export_file` hands the scan of arbitrary bytes,
  with the checksums verified and without, to `check`. On 2026-12-06 it ran on the Linux host
  for ten minutes from an empty corpus, 1.08 × 10⁸ runs, without a finding
  (`cargo fuzz run export_file -- -max_total_time=600`). On 2026-11-29 the check of the binding
  read four exports of the test daemon and copies of them that were cut and changed (§3.11). The
  reader of the edit, the rule, and the binding were broken by hand on that date. One break of
  the reader changed no answer and failed no test.
- **The hand-written Swift of the viewer** (§4), the target `IrisKit` of the package. `Bearer`
  (`apple/IrisKit/Sources/IrisKit/Bearer.swift`) makes a bearer as the Linux viewer makes its own.
  It trims the text, takes an empty result as no bearer, and refuses a character outside visible
  ASCII. Its description, its debug description, and its mirror show `Bearer(<redacted>)`. The tests
  of `BearerTests.swift` probe the first and the last visible character and one past each, and read
  each way of printing a bearer. `Transport.swift` makes the `URLRequest` for a request of
  `iris-client`: its method, its URL, its timeout of 30 s, and `Authorization: Bearer` with the
  token. A request that the binding gives a body carries it with `Content-Type: application/json`,
  and one without a body names no content type. The tests of `RequestTests.swift` read a request
  without a body. Those of `TransportTests.swift` read at a fixture a keep, a `POST` with its body,
  and a removal, a `DELETE` with none. The rules of `BearerTests.swift` and of `RequestTests.swift`
  were last broken by hand on 2026-11-22.
- **The Swift transport** (§4, §5), `Transport` of
  `apple/IrisKit/Sources/IrisKit/Transport.swift`, over `URLSession`. Its tests
  (`TransportTests.swift`) send requests to `FixtureServer`, an HTTP server on the loopback
  written for them, so they show the transport against that fixture and not against a
  daemon. They cover these rules. A redirect is not followed, it is the answer, and the
  check refuses it as "listing the cameras failed with 302 Found". A body is held whole at
  its limit, a mebibyte for the list and 16 KiB for the message of a refusal, and not at
  one byte past it, declared or streamed in chunks. A body past a declared limit is not
  read. A value cut short fails the call, and a message cut short leaves the refusal
  without it. The bearer travels in `Authorization`. No cookie is sent back, and no answer
  comes from a cache. An answer whose body is not to be read, as that of a removal is, is
  held without one. Each rule but that one was last broken by hand on 2026-11-22. Two
  observations of `URLSession` on macOS 27, of that date, shaped the transport.
  `bytes(for:)` handed over the head of an answer only once the first byte of its body had
  arrived. It ended the bytes of a 403 answer without an error when the connection closed
  after 10 of 100 declared bytes. So the transport counts the bytes it holds against the
  declared length. The transport reads a body as a data task with a delegate of that task,
  which holds the pieces the session hands over, and §3.28 measured it against a read byte
  by byte. The transport sets the wait of the request as the timeout of the `URLRequest`,
  and a test reads it as 30 s. No test waits for it to pass. On that date a request with a
  timeout of 5 s, whose answer never sent a byte of its body, failed after 5.0 s with
  `NSURLErrorTimedOut`: a dated observation.

  The content coding (§3.23, §4). Every request asks for no content coding
  (`Accept-Encoding: identity`), so that the declared length is that of the body.
  `carriesCoding(_:)` of `Transport.swift` is true of a head whose `Content-Encoding` is present
  and, trimmed and in lower case, is not `identity`. `send` refuses such an answer when its body is
  to be read, before a byte of it is read. Three tests hold it:
  `aValueInACodingNotAskedForFailsTheCall` holds the failure of a call in a coding,
  `aRefusalInACodingNotAskedForKeepsItsStatusWithoutItsMessage` holds the refusal with status 403
  and no body, and `anAnswerThatNamesTheIdentityCodingIsHeld` holds the header `Identity` with a
  capital. Without the refusal the transport held 50 decoded bytes of a coded answer (§3.23). The
  rule was last broken by hand on 2026-12-08. On that date, from a Mac, `just apple-live` passed
  against the test daemon under it. It read the camera list, a recording, the events of a day, a
  live feed of each kind, and an export of a minute. The daemon answered none of those in a content
  coding.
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
  The probe keeps its first answer for a caller that waits later (`Deciding` of the same
  file). The timer of the probe starts before its caller waits. So an answer that is dropped
  while no caller waits would lose the end of a timer that ended first, as after a process was
  suspended between the two. A connection that then only waited would leave the probe without
  an answer for ever. Five tests of `ProbeTests.swift` hand events to `Deciding` before and
  after a caller waits, each under a bound of two seconds. The rule was last broken by hand on
  2026-12-08. No run suspended a process to make the timer end first.
- **The connection of the app** (§4, §6), `Connection` of
  `apple/IrisKit/Sources/IrisKit/Connection.swift`, the model that the views show. Its tests
  (`ConnectionTests.swift`) give it a fetcher that answers from a queue, a store in memory, and
  a probe that runs the real decision over a script. What the connection remembers is kept in
  memory too (`MemoryValues`, §9.6). So they show the model and not a network, a Keychain, a
  preference domain, or a device. They cover these rules. A refused origin sends nothing, saves
  nothing, and is not remembered. A typed bearer is saved for its origin before the request.
  An empty bearer field uses the bearer saved for the origin typed, and never that of another
  origin. A refusal of the Keychain sends nothing. A launch whose Keychain refuses the saved
  bearer shows that refusal, as `connect` shows a refused save. A request that fails as not
  connected shows a wait and is probed, for the host and the port of the origin and for as long
  as the request waits. When the probe reaches the daemon, the request runs once more and a
  second failure is shown as it is. A denial is told from no network. An attempt that a sign-out
  follows sets no phase and sends no further request. On 2026-11-22 each rule was broken by hand
  in turn and a test failed under each.
- **The handoff of a connection** (§4), `Handoff` of
  `apple/IrisKit/Sources/IrisKit/Handoff.swift` and the two entries of `Connection` that take
  one. `HandoffTests.swift` writes files in a scratch directory. It covers a handoff that is
  taken and removed, a file that is no handoff and is removed, and the limit of 4096 bytes on
  each side. It covers a file that cannot be removed, and the directory for an app with a
  container and for one without. `ConnectionTests.swift` covers a launch with a handoff and
  without one, a handoff with an origin that is refused, and an app that comes to the front
  with a handoff and without one. On 2026-11-22 each rule was broken by hand in turn and a
  test failed under each. A test with blanks past the limit holds that a longer file is not
  cut at the limit.

  `HandoffWatch` of `apple/IrisKit/Sources/IrisKit/HandoffWatch.swift` watches the directory
  for the Mac app. `HandoffWatchTests.swift` covers a watch that makes its directory, a file
  moved into it that is reported, a directory where nothing arrives, a watch that is dropped,
  and a directory that cannot be made. Each rule was broken by hand on 2026-11-22. One break
  left every test passing: a watch that is dropped without being cancelled reports nothing
  either. The cancel is what closes the descriptor of the directory, and no test shows that
  it does.
- **The handoff by the build steps** (§4), `crates/iris-tools/src/apple/handoff.rs`, with
  `iris-tools apple device` and `iris-tools apple mac`, which `just apple-device` and `just
  apple-mac` run. The environment names the daemon, as for the Linux viewer: `IRISD_API`
  and `IRISD_TOKEN`. A step hands over both or neither, and stops before any command when
  one is set alone. It writes the file for its owner alone under another name and moves it
  into place. The device step has `devicectl` copy it into the container of the app between
  the install and the launch, and removes its copy on the Mac whether the copy was made or
  not. The Mac step leaves it in the directory of Application Support named by the bundle
  identifier, and opens the app. When the app cannot be opened, the step removes the file.
  The unit tests cover the two variables, the text of the file, its mode, and a part that
  cannot be moved. `tests/apple.rs` of the tool covers the commands of both steps, and
  shows that no argument and no message holds either value. On 2026-11-22 each rule was
  broken by hand in turn, and a test failed under each.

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
  test failed under each. A test of the function holds a close code beside an error other
  than a lost connection. No test shows that the session does not wait for connectivity.

  A `receive()` after a `close()` gives `.ended(.closed, nil)` in milliseconds: before the
  session connects, after a message, and after a wait. A cancelled `send` ends without its
  answer, before its head and during its body. Five tests hold both:
  `aSessionClosedBeforeItConnectsGivesClosed`,
  `aSessionClosedAfterAMessageGivesClosedAtEveryCall`, `aSessionClosedWhileItWaitsGivesClosedAgain`
  (`LiveSocketTests.swift`), `aCancelledRequestEndsWithoutItsAnswer`, and
  `aRequestCancelledDuringItsBodyEndsWithoutItsAnswer` (`TransportTests.swift`). Each test of a
  close during a wait has a bound of five seconds. With a `close()` changed by hand to cancel
  nothing, five tests failed and the run ended by itself in 5.2 seconds.

  The socket keeps the limit of silence itself (§3.21, §4). `LiveSockets(silence:)` takes
  `liveSilence()` of the binding by default, and one watchdog of a session, started by its
  first `receive()`, sleeps until the wait of the receive that is open has lasted the
  limit. It then keeps a failed end with the text `nothing arrived for 10 seconds` and
  cancels the task, which ends the receive that waits. The wait of a cancelled task is not
  timed, so a feed whose task is cancelled still ends by its close. The time a reader
  spends between two receives is no wait. The limit covers the handshake, since the first
  receive connects. A session once raced each receive against a clock in a task group, and
  §3.28 measured both. Fifteen tests of `LiveSocketTests.swift` run sessions with a short
  limit against the fixtures. Three of them cover a reader that spends longer than the
  limit on a message, a session whose reader is away, and the wait of a cancelled task past
  the limit. They cover a session silent after its handshake, a handshake never answered,
  and a session silent after a message. They cover messages closer than the limit that keep
  a session for longer than twice the limit, a silent end given again, and a silent session
  closed to the daemon. They cover a close before the limit, a cancelled task that does not
  end a session as silent, the default limit equal to that of the binding, and three of the
  text. The rule was last broken by hand on 2026-12-07. One change failed no test: keeping
  the silent end although the view had closed the session, which no test reaches.
  `LiveSilenceProbeTests` is the probe of §3.21. On that date `just apple-live` passed
  against the test daemon with the limit in force. It configured the three feeds of a test
  camera, read the events of a day page after page, and downloaded an export of 55,078,212
  bytes.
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
  nothing more. Both feeds tell their view why a session failed, and the Linux one logs it as well
  (§3.22). On 2026-11-29 each rule was broken by hand in turn. A test failed under each, and under
  one the tests never ended, which a time limit on the run showed. The probe of §3.9 ran the feed,
  the sockets, and the live decoder of the binding against the test daemon on a Mac.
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
- **The hold of the focused view** (§3.19, §4). `SoundClock::holding_picture` of `iris-client` makes
  a clock that puts its mapping in force at the first fragment of either feed, where
  `SoundClock::new` waits for the sound. The binding exports it. In the app,
  `Pairing(holdsPicture:)` takes one, and `pairedInputs` holds the picture of a view with sound from
  its first frame. `pictureInput(of:into:)` holds the picture of a main stream and shows that of a
  sub stream on arrival (`apple/IrisKit/Sources/IrisKit/LiveSound.swift`). The connection makes the
  view of a main stream with one of the two. The tests of `sound_clock.rs`, of the binding, of
  `PairingTests.swift`, and of `LiveSoundTests.swift` cover the rule. Three of
  `ConnectionTests.swift` play a session through the sink of a view that the connection made, and
  read whether its clock runs. It runs for a main stream with sound and without, and not for a
  tile of the grid whose sound is off. They need an init message whose parameter sets a platform
  decoder takes, which `LiveBytes` holds, and which a test of `iris-ffi` builds too. The rule was
  last broken by hand on 2026-12-01, in the clock and in the Swift. On that date, on Linux,
  `just mutants` ran over `sound_clock.rs` of `iris-client` and `sound.rs` of `iris-ffi`. It tested
  46 mutants: 43 caught, 3 unviable, none missed.

  On that date a probe that is not in the tree read what the held picture of a main stream
  of 3840×2160 was given, in the Mac app, with the app not in front. Of about 30,800
  frames, 35 were enqueued after their time. The others were enqueued 16 to 524 ms before
  it, 472 to 487 ms at the median. In the two minutes where the probe read it, each
  showing time was 33 ms after the one before. The platform still counted 64 to 96 frames
  in a minute as dropped, four to five in a hundred. With the hold lengthened to 0.8 s and
  to 1.1 s by the probe, no frame was within 288 ms of its time, and the platform counted
  63 to 76 in a minute. With a system activity held it counted 89 and 90. So the count does
  not follow how early a frame is enqueued, and what it counts is **unverified** (§10).
  Nothing of this was run on an iPhone, and the held picture was not looked at.
- **The pairing of picture and sound** (§4), `Pairing` of
  `apple/IrisKit/Sources/IrisKit/Pairing.swift`, over the sound clock that the binding
  exports. It says how each sample of the two feeds of a camera is shown. A pairing that
  holds the picture places the picture from its first fragment. Any other shows a sample of
  the picture on arrival until the first fragment of the sound. From then a sample
  plays at a running time: its media time, less that of the first fragment of its feed since
  the feed started, plus the offset of its feed. A sample buffer shown at a running time
  carries that time in nanoseconds. `PairingTests.swift` holds the example of
  `iris_client::sound_clock` as play times. It covers a sample after the first of each feed,
  an early arrival that moves the sound, and a restart of each feed. It covers the times
  that the clock refuses, at the edge of its range, which leave the pairing as it was. On
  2026-11-29 each rule was broken by hand in turn and a test failed under each.
- **The picture's sink** (§4), `LayerSink` of `apple/IrisKit/Sources/IrisKit/PictureSink.swift`,
  behind the protocol `PictureSink` that the model of a view is tested through. It holds an
  `AVSampleBufferDisplayLayer` and the receiver of its renderer, and enqueues each sample to
  show on arrival or at a running time. A function names what an answer of the receiver means
  for a view. `PictureSinkTests.swift` hands that function each answer but one: the lost
  decoder, which a program cannot make (§3.9). The other tests use a layer in no window. They
  cover a sample taken by a configured sink, a sample before any configuration, and a sample
  outside its message. They cover a configuration of sound, a configuration that the platform
  refuses after one it took, and a sample after a flush. On 2026-11-29 each rule was broken by
  hand in turn and a test failed under each. No test shows what a flush does to the renderer,
  or that a frame is shown on arrival: the runs of §3.9 enqueued the same way in a window. The
  sink lives on the main actor, where the platform keeps a display layer. A sink that does not
  makes the builds of the app warn while they end with success. So `iris-tools apple check`
  stops on a warning of the tests or of a build, and a clean tree prints none.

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
- **The sound of the focused view** (§4, §6). A tile of a camera with sound has a switch of
  that sound, on either stream (`Connection.tile(for:kind:)`, `LiveTile.sound`). In a focused
  view the audio feed plays through a sink under the synchronizer of the picture, and one
  pairing places both inputs (`pairedInputs` of `LiveSound.swift`). That pairing holds the
  picture from its first frame, with the sound on or off (the entry of the hold above). The
  focused view has a button that turns the sound on and off (`apple/Iris/PictureView.swift`).
  On iOS the app takes the audio session for playback while a sound plays (`DeviceAudio`).
  The grid suspends the sound of a focus while the scene is in the background. What a focus
  takes from the view under it, and gives back as it is left, is in the entry of the order of
  the tiles, the groups, and the sound of a tile, below.

  `ConnectionTests.swift` covers which tile has a sound, the URL and the bearer of its
  audio feed, and the audio it takes. It reads the timebase of the layer of a tile: stopped
  before its first frame, and running once a sample of the sound arrived. `LiveGridTests.swift`
  and `GridSoundTests.swift` cover the sound of a focus that is left, of another camera
  focused, of the background, and of a closed grid. `LiveSoundTests.swift` covers two inputs
  made together: the picture is held before their sound. Each rule of this entry as it stood
  on 2026-11-29 was broken by hand on that date.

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

  On 2026-11-29 the app that `just apple-device` and `just apple-mac` built from this tree
  ran on an iPhone and on the Mac, against the test daemon. The picture of a camera was seen
  and its sound was heard on both. That is the one record of a picture seen and a sound
  heard in the app. It says nothing of how far the sound is from its picture, or of the
  frames that the platform dropped.
- **The switch of a sound** (§4, §6), `SoundSwitch` of
  `apple/IrisKit/Sources/IrisKit/SoundSwitch.swift`. The sound of a view is off at first.
  While it is on and not suspended, its feed runs and the app holds the audio of the device,
  through the protocol `AudioSession`. A suspension stops the feed and gives the audio back,
  and the sound stays on, so it plays again once it is resumed. `SoundSwitchTests.swift`
  covers each of these over a scripted session and a session of audio that counts. It
  covers a sound that the daemon does not have. On 2026-11-29 each rule was broken by hand
  in turn and a test failed under each.
- **The model of a live view** (§4, §6), `LiveView` of
  `apple/IrisKit/Sources/IrisKit/LiveView.swift`. `LiveViewTests.swift` runs it over
  scripted sessions. It covers what each event of the feed shows: a fragment taken, an
  oversized end with its pause, and a refusal with its status. It covers a failure with its
  text and without one, a closed session, and a stream without a feed. It covers a start, a
  second start, a stop, which closes the session and resets what took the messages, and a
  start after a stop. That start waits for the reset of the stop before its feed runs
  (§3.28). An event of a run that was stopped changes nothing. On 2026-11-29 each rule was
  broken by hand in turn and a test failed under each. Whether a stop releases the decoder
  of the platform is **unverified**: the stop flushes the receiver, and no run measured
  what the system then holds.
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
  whose id is none. On 2026-11-29 each rule was broken by hand in turn and a test failed
  under each. A test holds that a sign-out forgets the origin and the bearer.
- **The grid of a connection** (§4), `Connection.grid` and `LiveGrid.close()`. A connection
  that shows a camera list holds the grid of it. When it leaves the list it closes the grid:
  every view stops, the focus is left, and the grid starts nothing again. So no feed outlives
  a sign-out or a refusal, and a connection that lists other cameras makes its grid
  afresh. `ConnectionTests.swift` and `LiveGridTests.swift` cover each of these over scripted
  sessions. On 2026-11-29 each rule was broken by hand in turn and a test failed under each.
  A refresh that lists the same cameras keeps the grid. A grid that is made afresh shows the
  sounds that were on and the group that was open in the grid before it. The entry of the
  order of the tiles, the groups, and the sound of a tile, below, says both.
- **Which live views run** (§4, §6), `LiveGrid` of
  `apple/IrisKit/Sources/IrisKit/LiveGrid.swift`. The grid has a tile for each camera, on its
  sub stream. A tile runs while it is on screen, up to sixteen in the order of the tiles,
  which is that of the owner (the entry of the order of the tiles, below). A
  focused camera runs alone, on its main stream. Nothing runs from the moment the scene of
  the app is in the background until it is active again. On an iPhone no tile and no view of a
  group runs while a sheet covers them (`LiveGrid.sheet(covers:)`), and their sounds wait with
  them. A scene that is inactive changes
  nothing: it is passed on the way to the background and on the way back.
  `LiveGridTests.swift` covers each rule over tiles whose sessions are scripted, with the cap
  at two and a tile past it. On 2026-11-29 each rule was broken by hand in turn and a test
  failed under each. The cap is sixteen on an iPhone as on a Mac: §3.9 drew sixteen streams
  on each.

  The connection keeps where the scene stands and tells each grid that it makes
  (`Connection.moved(to:)`). A camera list that arrives while the scene is in the
  background makes a grid that runs nothing until the scene is active again. A scene told
  to the grid of the moment alone would leave such a grid running its tiles. Six tests of
  `ConnectionTests.swift` hold the rule, one of them for a scene that is inactive. The rule
  was last broken by hand on 2026-12-08.

  On a Mac the scene of the app is a single window (`Window` in
  `apple/Iris/IrisApp.swift`), and on an iPhone a window group. The documentation of SwiftUI
  says that people can open more than one window from a group on macOS. It says that an app
  whose primary scene is a single window quits when the window closes. A second window
  would run the connection of the app again, which closes the grid that the first one
  shows, and one set of tiles on screen would serve both. A window of a group that is
  closed would leave a focused view or a playback running. §3.26 records the app with the
  single window: one window through each launch, and an app that ended as its window
  closed. That run made no click and pressed no key, so a second window under either is
  **unverified** (§10).

  On a Mac the scene is told from whether the app is seen (§4, §3.26). `LiveGrid.Scene`
  has an initializer for it: an app that is seen has an active scene, and one that is not
  seen has a scene in the background. `GridSceneTests.swift` holds the mapping in two
  tests, last broken by hand on 2026-12-11. The tests of the background in
  `LiveGridTests.swift`, `GridSoundTests.swift`, `GridGroupTests.swift`, and
  `ConnectionTests.swift` hold the rest, since a Mac reaches the same scene.
- **The live views in the app** (§4, §6), `apple/Iris/CamerasView.swift`, `PictureView.swift`,
  and `PictureLayer.swift`. The grid draws a tile for each camera, and each tile hosts the
  layer of its view under the caption of its state. A tile tells the grid when it comes on
  screen and when it leaves. A tap focuses its camera, and the focused view has the way back.
  On an iPhone the root view hands each phase of the scene to the grid. On a Mac it hands
  whether the app is seen (`apple/Iris/RootView.swift`). It reads the occlusion state of
  the application as it appears, and again each time the application posts that the state
  changed. Those two are its only inputs (§4). §3.26 measured the app in that state and the
  first appearance of its window, and neither was seen on a screen (§10).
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

  The screen was not looked at in these runs, and nothing was heard.
- **The recording of a window** (§4, §6), `RecordingLoader` and `Recording` of
  `apple/IrisKit/Sources/IrisKit/Recording.swift`. The loader asks the daemon for the
  segments of a stream in a window, and the playlists. It asks for the events of the camera
  page after page through the pages of the binding until the daemon has no more (§4). The
  events are asked for beside the segments and the playlists, and joined before the
  timeline is made. It passes each answer through its check of the binding. It gives the
  selection a player is handed and the timeline of the window, or the refusal of the window
  as a `Refusal`. That refusal is the first in the order of the segments, the events, and
  the playlists, whichever arrived first. A window in which nothing was recorded is asked
  for no playlist and has no selection. The sound is asked for with the main stream of a
  camera with sound, and a sound that does not arrive leaves the picture to play alone, as
  in the Linux viewer (`crates/iris-gui/src/playback.rs`). `RecordingTests.swift` covers
  each of these over a fetcher that answers by path and, for a page after a cursor, by its
  query. They cover the order of the segments and the playlists, that a playlist is asked
  for while the events are fetched, and which refusal comes first. They cover the bearer,
  the pages joined, a refusal of a later page, a page that repeats, each refusal, and what
  the timeline maps through. On 2026-11-29 each rule was broken by hand in turn and a test
  failed under each. On 2026-12-12 the load of a window was timed in a release build of the
  package's tests, as the median of five loads. The fetcher was scripted to take 20 ms a
  request, and the camera had sound. With the events asked for after the segments it took
  111 ms for two requests for events and 318 ms for eleven. With the events beside the
  segments it took 65 ms and 244 ms. The test that timed it was written for the measurement
  and is not kept in the tree. The model of playback holds the recording of its window.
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
  seek to the very frame took up to 2.2 s (§3.10), and the playhead then shows where
  the player is. The tests cover each of these with a player whose place a test sets. On
  2026-11-29 each of these rules was broken by hand in turn and a test failed under each.

  The model holds the two marks of an export. A mark is set at the place of the player,
  read afresh, and sets nothing before the player has a place or outside a ready window. A
  second mark of one kind takes the place of the first. What the marks make is the rule of
  `iris-client`: no range, the range between them, or a refusal with its text. The marks
  belong to the recording that is shown, so a window that opens has none, and neither has
  playback that was left. The model gives the words a view shows about them: which mark is
  missing, that the out mark must be after the in mark, the length of the range, or the text
  of its refusal. A refused range cannot come from the marks of one window, which is a day
  long at most, so its test sets the marks itself. On 2026-11-29 each of these rules was
  broken by hand in turn and a test failed under each.

  The player of the platform is `AVRecordedPlayer` of `RecordedPlayer.swift`: an `AVPlayer`
  and the `AVPlayerLayer` its picture is drawn in. It sets the loader as the delegate of its
  asset, reads its place once its item is ready, and gives the description of the error of
  an item that failed. It holds the audio of the device while it plays.
  `RecordedPlayerTests.swift` runs a player in the test process with no media. It covers a
  player that opened nothing, the audio taken once and given back, and a player whose loader
  holds no playlist, which fails. One test hands a player the playlist of a recording whose
  media is at a host that does not exist. It requires another failure than that of a player
  handed none, so the player asked its loader. On 2026-11-29 each rule was broken by
  hand in turn and a test failed under each. No test plays media: §3.10 records a player
  that did.

  The grid holds the playback of the recordings of a camera while they are open
  (`LiveGrid.openRecordings(of:)`, `leaveRecordings()`). No live view runs meanwhile: the
  tiles and the focused view stop, and the sound of the focus is suspended. Leaving the
  recordings closes their playback and starts the live views that were shown. The
  background pauses the playback, and the model then says that it does not play. A closed
  grid closes the playback, so a sign-out leaves no player and no playlist.
  `LiveGridTests.swift` covers each of these over playbacks with a player that records. On
  2026-11-29 each rule was broken by hand in turn and a test failed under each.

  Playback that the scene paused plays again, and a window that arrives while the scene is
  away is held (§4). The playback keeps two things (`Playback.pause()`, `Playback.resume()`,
  `Playback.open()`). One is that the scene is away, from a pause of the scene in any phase
  to the next `resume()`. The other is that a return plays: the scene paused a player that
  played, or a window was held. A person who plays or pauses forgets that a return plays,
  and playback that is left forgets both. A window that arrives while the scene is away is
  ready, with its player opened and not played, and the model says that it does not play.
  That is so whatever was shown before it: a window that played, one that a person paused,
  one that was refused, failed, or recorded nothing, or none. A scene that is active while
  the window is fetched is not away, and the window plays as it arrives. The grid tells the
  playback of the scene (`LiveGrid.moved(to:)`), and pauses recordings as they are opened in
  the background, so their first window is held (`LiveGrid.openRecordings(of:)`). Playback
  whose picture floats through the background plays on and is told nothing. Playback whose
  picture comes back there is paused by the scene, and plays again with it. A picture that
  floated until recordings were opened was that of the playback or the focus that the
  opening closes, and keeps nothing playing. A scene that is inactive plays nothing and
  forgets nothing, and a return plays no player that plays already. `PlaybackTests.swift`
  and `LiveGridTests.swift` hold these rules, which were last broken by hand on 2026-12-12.
  §3.24 records a recording that played again by touch on a simulator, and §3.26 both rules
  in the Mac app. §10 lists what a device leaves unknown.

  The connection makes the playback of a camera of its grid (`Connection.playback(of:)`):
  the loader of recordings at its origin with its bearer, and the player of the platform.
  It opens on the hour before the present. `ConnectionTests.swift` covers the request of a
  window with its URL and its bearer, the hour it opens on, a sign-out, which closes the
  playback, and a connection without a camera list, which makes none. On 2026-11-29 each
  rule was broken by hand in turn and a test failed under each. The playback view of the
  app shows it (the entry of playback in the app below).
- **The download of an export** (§4), `Downloader` of
  `apple/IrisKit/Sources/IrisKit/ExportDownload.swift`. It sends the request as the
  transport does, with the bearer, no content coding, no cookie, no cache, and no redirect
  followed. The request runs as a data task. At the head, a body that the rule of the
  request reads, the message of a refusal, is read up to its limit and handed to the check.
  A head the check refuses ends the task with none of its body read. A head it passes
  becomes a download task. The file is handed to a check of the caller before it is moved
  into place, so a file that is not whole is not kept and a file that was there stays. A
  cancel of the task that awaits the download ends its session. An activity of the process
  is held from before the request to the end. `ExportDownloadTests.swift` runs the
  downloader against a fixture on the loopback, which sends a body in chunks and ends it
  whole, cut, open, or by a reset. The tests found three things the system does. It cancels
  a data task that is told to become a download unless its delegate takes the download
  task. It ends a chunked body that closes without its last chunk with no error, for a
  message and for a file alike, and it ends one that is reset as a lost connection. So two
  tests hand the downloader the check of `iris-client` and an export that `iris-mp4`
  encoded: a body cut at a fragment ends early, and one cut inside a fragment is damaged.
  On 2026-11-29 each rule was broken by hand in turn and a test failed under each. The
  downloader follows the rule of the transport for a content coding (§4). A head whose body is
  read for the check and that carries a coding gives the check no message. A head that the
  check passes and that carries a coding fails the download with
  `URLError(.cannotDecodeContentData)`, and no file is kept. The check of the head runs first,
  so a coded head that the check refuses fails with the check's refusal. Four tests hold it:
  `anExportInACodingNotAskedForFailsTheDownload` holds the failure of a download in a coding, and
  `aRefusedExportInACodingNotAskedForKeepsItsStatusWithoutItsMessage` holds the refusal with its
  status and no message. `anExportThatNamesTheIdentityCodingIsKeptInTheFile` holds the file kept
  for `identity`, and `aCodedHeadThatTheCheckRefusesFailsWithTheRefusalOfTheCheck` holds the
  refusal of the check. The rule was last broken by hand on 2026-12-08.
- **The export of a range** (§4, §6), `Export` of
  `apple/IrisKit/Sources/IrisKit/Export.swift`. It asks for the main stream of its camera
  over a window, under the request, the check, and the file name of `iris-client`, and
  keeps the file once `check_export_file` passes it. It shows the bytes written, the file,
  or the refusal. A count of bytes that leaves the words of the progress as they are is not
  set, so a view of the export is told once for each change of its words. One export runs
  at a time. A cancel shows at once and stops the transfer, and a transfer that ends after
  it sets nothing and keeps no file. An export that starts removes the file of the one
  before, and clearing removes the file that is kept. `ExportTests.swift` runs the model
  over a downloader that a test scripts, which runs the two checks it is handed. The model
  of playback owns the export of its camera and starts it over the marked range. A window
  that opens leaves it running, and leaving playback clears it, so a sign-out keeps no file
  (`PlaybackTests.swift`, `ConnectionTests.swift`). On 2026-11-29 each rule was broken by
  hand in turn, and each break failed a test or stopped the tests from ending. §3.11
  records an export downloaded through this code from the test daemon, on a Mac.

  On 2026-11-29 `just mutants` ran on the Linux host over the six Rust files of the export:
  `export_file.rs` and `playback.rs` of `iris-client`, `export.rs`, `timeline.rs`, and
  `error.rs` of `iris-ffi`, and `export.rs` of `iris-mp4`. Of 241 mutants it caught 205,
  nine timed out in loops that no longer end, and 19 did not build. It missed eight, each in
  a function of `iris-mp4` that the export of the daemon uses and this work did not write.
  Two refused a box with no body, and a test of `first_edit` over such a box fails under
  each. Five change a bound that no fragment or box that parses can reach. One removes the
  rewrite of a version-0 `tfdt`, which the encoder never writes and no test of the crate
  builds.
- **The strip of thumbnails** (§4, §6), `Thumbnails` of
  `apple/IrisKit/Sources/IrisKit/Thumbnails.swift`. A strip has twelve slots. A load asks
  `iris-client` which slots of a window show a recording, through `thumbnail_times` of the
  binding (`crates/iris-ffi/src/thumbnails.rs`). Each of those is loading until the keyframe
  of the main stream at its time arrives, and every other slot shows nothing. The request
  and its check are `keyframe` and `check_keyframe` of the binding. Two keyframes are
  fetched at once. A slot shows nothing when its keyframe is not there, its request fails,
  its answer is no keyframe, or no image can be made of it. A load takes the place of the
  one before it, and clearing empties the strip: either cancels the requests that fly, sends
  no more, and lets a keyframe that arrives late set nothing. `ThumbnailsTests.swift` runs
  the model over a daemon and an image maker that a test scripts. The image maker of the
  platform is `KeyframeImages`: it writes the keyframe to a file, reads it with
  `AVAssetImageGenerator` at 320 pixels at most, and removes the file.
  `KeyframeImagesTests.swift` hands it a synthetic movie of one grey frame that `ffmpeg`
  made, and bytes that are no movie. The model of playback loads the strip when a window is
  ready and clears it when the window goes (`PlaybackTests.swift`), and the connection
  hands the strip its origin and its bearer (`ConnectionTests.swift`). The view draws the
  strip over the timeline, and a touch on a picture seeks to its time.
  `ThumbnailBindingTests.swift` calls the three exports of the binding. On 2026-11-29 the
  binding, the model, the image maker, and the model of playback were broken by hand in
  turn, and each break failed a test or stopped the tests from ending. §3.12 records the
  strip through this code from the test daemon, on a Mac. No test draws the strip. §3.17
  records it on a screen, and the fault of its width on a phone.
- **Keeping an event, and the event list** (§4, §6). The binding exports the request that
  keeps an event until a time or releases it, with its body, and the check of its answer
  (`crates/iris-ffi/src/events.rs`, `request.rs`). It exports the events of a timeline and
  the timeline with one event replaced (`timeline.rs`), by `replace_event` of `iris-client`.
  `KeepBindingTests.swift` calls each. An event id that is none throws from the request, so
  that lift reaches Swift as an error here too. The Swift transport sends a body with
  `Content-Type: application/json`, and a request with no body names no content type
  (`TransportTests.swift`, whose fixture keeps the body of each request). The loader of a
  recording keeps an event and gives the recording with the event as the daemon answers it,
  its timeline rebuilt and the rest as it was (`RecordingTests.swift`). The model of
  playback names the event at the playhead, the nearest within five seconds. It holds that
  event as a value that a reading of the player sets when it changes. It keeps that
  event for thirty days from the present, or releases it when it is kept, and the player
  goes on as it was. A refusal is shown and changes nothing, and goes with its window. An
  answer that arrives after its window went sets nothing (`PlaybackTests.swift`). The view
  names the event at the playhead with a button that keeps or releases it, and lists the
  events of the window: a touch on one seeks to it. An event shows the label of its kind,
  and that it is kept (`EventRecord.words`, with a test). On 2026-11-29 the binding, the
  transport, the loader, and the model were broken by hand in turn, and a test failed under
  each break. §3.13 records a keep and a release through this code. No test draws the row or
  the list. §3.17 records the row and the list on a screen. The row stands its parts side by
  side where it has the room, and one under the other where it lacks it, as under large text
  (`ViewThatFits`). §3.24 records both by touch on a simulator.
- **The events of a window, page by page** (§3.20, §4). The rule is held by `EventCursor`,
  the order rule of a page (`Rule::EventsOutOfOrder`), and `EventPages`, in `types.rs`,
  `validate.rs`, and `pages.rs` of `crates/iris-client/src/api/`. The fuzz target
  `client_answers` hands each body to the check of a page with and without a cursor, and to
  the pages. `Client::events` of `iris-transport` drives it for the Linux viewer, whose
  playback view holds no limit. The binding exports `ApiOrigin::event_pages` and
  `EventPages` and no request or check of a single page (`crates/iris-ffi/src/events.rs`).
  `RecordingLoader` asks page after page (`Recording.swift`).
  The request and the check of a page share one computation of the limit of a page, and a test
  hands two events to the request of one. Another test answers full pages until the pages hold
  the most events of a window, for the number of pages that the limit holds. The rules were
  last broken by hand on 2026-12-07, in the order rule, the pages, the transport, the binding,
  and the loader. On that date, on Linux, `just mutants` ran over these files, and its last
  runs missed no mutant. Over `types.rs`, `request.rs`, `validate.rs`, `error.rs`, and
  `answer.rs` of `crates/iris-client/src/api/` it tested 183 mutants: 154 caught, 29 unviable.
  Over `pages.rs` it tested 20 mutants: 14 caught, 6 unviable. Over
  `crates/iris-transport/src/client.rs` and `crates/iris-ffi/src/events.rs` it tested 60
  mutants: 39 caught, 21 unviable, and none timed out.
  On that date, on Linux, `just check` and `just display-test` passed on the tree with the
  Linux viewer's change. On that date `just apple-live` passed against the test daemon, from a
  test process on a Mac. Its check of a recording loads a window of ten minutes through
  `RecordingLoader`, so the loader read the events of that window through the pages from a
  daemon. The fourth check of the live check read a day of more than 10,000 events of a test
  camera through `RecordingLoader`, over the pages of the binding and the Swift transport. Its
  pages were full but for the last two: one short, and one that held no event. The bullet of
  the live check (§11) records the rest.
- **The check of the Linux viewer's transport against a daemon** (§5). `iris-tools viewer-check`
  (`crates/iris-tools/src/viewer_check.rs`), which `just viewer-live` runs, sends five reads
  through `iris_transport::Client`, so each answer passes the check of `iris-client`. The reads are
  the camera list, the segments of the main stream of the first camera in the last ten minutes, and
  the events of that camera in the last day, page after page. The other two reads are the playlist
  of those ten minutes and a keyframe at the start of the last segment. It asks for the playlist
  and the keyframe only when the ten minutes recorded something. After the keyframe it reads a live
  feed of the sub stream, of the main stream, and, when the first camera has sound, of the sound.
  Each feed gives thirty samples or thirty seconds, one session at a time. The command keeps, for
  each feed, the configuration of the last init segment and counts the samples since it. It
  requires that the configuration suits the feed: it refuses a picture where sound was asked for,
  sound where a picture was asked for, a picture of no size, and a configuration of unknown kind.
  It fails when the picture of the main stream is smaller than that of the sub stream, and the
  feed line ends with what the init segment configured. `DecoderConfig::parse` already refuses
  fewer than three parameter sets, an empty parameter set, a short `AudioSpecificConfig`, no
  sample rate, and no channel, so the command does not test those again. Then it downloads an
  export of the minute that ends a minute before the present, through `Client::export`. It asks
  for that export only when the last segment begins at or before the minute's start and ends at or
  after its end. The export goes into a private directory that is removed at the end of a run, on
  a failure, and on SIGINT or SIGTERM. A signal that cannot be caught, and a panic in a build that
  aborts on a panic, leave it. `iris_mp4::reader` scans it, and `iris_client::export_file::check`
  passes it. The environment names the daemon as it does for the live check of the Apple viewer
  (`crates/iris-tools/src/daemon.rs`), and the command prints counts, times, and what each init
  segment configured. Its tests hold the windows and the lines it prints.
  `tests/viewer_check.rs` runs the command as a process against no daemon or a fake on the
  loopback; no test of the command holds a daemon with a recording.
  On 2026-12-07 it ran against the test daemon five times, and every check passed each time.
  Three runs were from a Mac, over plain HTTP at a private address with `--allow-insecure-http`,
  and two were on the Linux host of the daemon, over the loopback with no option. A run from the
  Mac without the option ended before any request, with the refusal of the origin as plain HTTP
  that is not the loopback (the policy of §4).
  What the runs read. The last day of a test camera held more than 10,000 events. Reading them
  page after page took 538 to 557 ms from the Mac and 336 to 372 ms on the Linux host. The command
  does not count its requests. The camera list took 0 to 12 ms and the segments 0 to 4 ms. The
  playlist
  of the ten minutes held 302 or 303 fragments and took 2 to 75 ms. The keyframe was 935,072 or
  1,054,811 bytes and took 3 to 153 ms. Each time is one run of a debug build, and none is a
  benchmark.
  The runs with the feeds and the export. On 2026-12-07, after those five runs, the command ran
  eight more times against the test daemon. Four of them ran from a Mac over plain HTTP at a private
  address with `--allow-insecure-http`, four on the Linux host of the daemon over the loopback.
  Every check passed each time, each export was found whole, and no directory of an export was left
  behind on either host. The first four of the eight (two on each host) read the sub stream alone;
  the last four read the sub stream, the main stream, and the sound of a test camera that has it.
  - Thirty samples of the sub stream took 1 to 887 ms over the eight runs; of the main stream 3
    to 581 ms and of the sound 461 to 497 ms over the four.
  - A session begins with the frames that the daemon holds since the last sync frame
    (`crates/iris-api/src/live.rs`), so such a time says nothing of a frame rate.
  - The export of a minute of the main stream was 64,784,783 to 65,650,972 bytes. It took 2953
    to 3241 ms from the Mac and 288 to 487 ms on the Linux host, with its scan and its check.
  - The events of the last day, more than 10,000, took 301 to 577 ms.
  - Each time is one run of a debug build, and none is a benchmark.
  - The sink of the feed counts a sample only after the live decoder took the init segment of
    that feed (`LiveDecoder::decode` calls `DecoderConfig::parse`, and refuses a fragment before
    a configuration). So the runs show that the parse accepts the init segments of the sub
    stream, the main stream, and the sound of a test camera. In those runs the command printed
    nothing of what the parse read (sizes, parameter sets, sample rate).
  - Tests: the unit tests of `crates/iris-tools/src/viewer_check.rs` hold the windows, the
    lines, the kinds of feed asked for, the sink over a fixture init segment and fragment, and
    the guard of the export's directory. The tests of `iris_client::export_file` hold a whole
    export, early ends, damage, edit lists, fragment limits, tick ranges, and fault texts.
    `crates/iris-tools/tests/viewer_check.rs` runs the command as a process: with no daemon, at an
    origin that is refused or that nothing answers, and against a fake on the loopback. The fake
    lists one camera with nothing recorded, lists no camera, refuses the bearer, or answers nothing.
    No test of the command holds a daemon with a recording: the playlist, the keyframe, the feeds,
    and the export are held by the runs alone. The process tests fail under `run` or `checks`
    returning at once, and under the test of an empty variable inverted.
  - On 2026-12-07, on Linux, `just mutants` went four times over
    `crates/iris-tools/src/viewer_check.rs` and the files beside it, as the command gained its
    parts:

    | Files beside `viewer_check.rs` | The command | Mutants | Caught | Unviable | Missed |
    |---|---|---|---|---|---|
    | `crates/iris-tools/src/daemon.rs`, `crates/iris-tools/src/apple/live.rs` | with the feeds and the export | 72 | 62 | 5 | 5 |
    | `crates/iris-tools/src/daemon.rs`, `crates/iris-tools/src/apple/live.rs` | with its lines of what each init segment configured | 103 | 91 | 8 | 4 |
    | `crates/iris-tools/src/daemon.rs`, `crates/iris-tools/src/apple/live.rs`, `crates/iris-tools/src/secret.rs` | with the sink, the export, and the signals as they are told below | 120 | 106 | 10 | 4 |
    | `crates/iris-tools/src/secret.rs`, `crates/iris-transport/src/client.rs`, `crates/iris-transport/src/export.rs` | with no origin in a failure | 182 | 141 | 36 | 5 |

    None of the last three runs timed out. Three mutants of `viewer_check.rs` stay missed, in the
    part that a daemon with a recording reaches: `live_feeds` replaced by success, the negation in
    `live_feeds`, and the comparison in `checks`. The runs against a daemon hold them. Each other
    miss has a test. Two tests call `check_export` on a file that is no export and on a path that
    holds no file. The comparison of the sample count is in `LiveFeedSink::configured_after`, which
    a unit test holds. `live_feed_check` replaced by success does not build, since the function
    returns a configuration. `password_from_env` reads through `password_checked`, and
    `an_empty_password_is_refused` holds its guard. The last run missed two mutants of `client.rs`:
    the `Debug` of `ClientError`, and the `Debug` of the text of its sources, each replaced by one
    that writes nothing. Four tests hold what each variant shows: its name, its call, and the text
    of its source, as in `Transport { call: Cameras, source: error sending request }`. They fail
    under each of the two, made by hand. `secret.rs` and `export.rs` had no mutant missed, and
    neither had the rules of the configuration.

  On 2026-12-07 the command with these lines ran against the test daemon three times. Once it
  ran from a Mac over plain HTTP at a private address with `--allow-insecure-http`, and twice it
  ran on the Linux host of the daemon over the loopback. Every check passed each time. Each run
  printed `HEVC 1920x1080, 3 parameter sets` for the sub stream, `HEVC 3840x2160, 3 parameter
  sets` for the main stream, and `AAC 64000 Hz, 1 channels` for the sound. Those are the sizes,
  the sample rate, and the channel that the run of 2026-11-15 gave and that the live check of
  the Apple viewer printed. In those three runs thirty samples of the sub stream took 55 to 707
  ms, of the main stream 3 to 58 ms, and of the sound 358 to 475 ms. The export was 65,193,948
  to 65,478,772 bytes; it took 3257 ms from the Mac, and 243 and 308 ms on the Linux host. The
  rules of the configuration were last broken by hand on that date. The unit
  tests of the file hold the three faults that a parsed configuration can have: a picture of no
  size, and the two of a kind that does not match. They hold the words of a picture and of a
  sound, the comparison of the two pictures, and that the sink gives the configuration of its
  init segment and none after a reset. No test reaches the arm for a configuration of an unknown
  kind: the enum is non-exhaustive, and no public function makes such a value.

  The command prints no value of the environment. It reads both variables through
  `secret::from_env` (`crates/iris-tools/src/secret.rs`), whose failures name the variable and
  never its value. The standard error of a variable that is not Unicode displays the value. On
  2026-12-07, with `IRISD_TOKEN` set to a sentinel text and one byte that is not UTF-8, a failure
  read by the standard call held the sentinel. The same run through `secret::from_env` printed
  `environment variable IRISD_TOKEN is not valid UTF-8`. The soak sampler reads the token that
  `--token-env` names through `secret::from_env` as well (`crates/iris-tools/src/sample.rs`), and
  no test of the tree reaches that place.

  The sink of the live feed check holds the configuration of the last init segment and counts the
  samples since it, under one lock. An init segment sets the configuration and sets the count to
  zero, a reset clears both, and the check takes the configuration together with the count
  (`LiveFeedSink::configured_after`). So a feed whose session starts again cannot reach thirty
  samples with no configuration, and no sample after a second init segment counts under the
  first.

  The export is asked for only when the last segment begins at or before the start of the minute
  and ends at or after its end. A last segment that ends inside the minute would give an export
  of less than a minute under a line that says a minute. A run that asks for no export says `the
  last segment does not hold the minute of the export: no export was asked for`. The command does
  not know whether the minute was recorded whole: two segments can hold it between them.

  The command waits for SIGINT and SIGTERM beside its checks and ends with
  `viewer-check: interrupted` and a failure status. Ending the checks drops the guard of the
  private directory, which removes it. On 2026-12-07 a command without that wait, interrupted by
  SIGINT during the export against the test daemon, left a directory of mode 700 with a
  temporary file of 9,884 KiB. With the wait, SIGINT with 9,320 KiB written and SIGTERM with
  10,292 KiB written each ended the run so, and no directory was left. A signal that cannot be
  caught, and a panic in a build that aborts on a panic (the release profile of the workspace),
  still leave the directory.

  Tests: the unit tests of `secret.rs` and of the command hold the text of a variable that is not
  UTF-8 without its value. They hold the sink's count and configuration across a second init
  segment and a reset, the two ends of the last segment against the window, and the line of a
  skipped export. They hold the mode 0700 of the directory. Four process tests hold a bearer and
  an origin that are not UTF-8 (neither is printed) and a run that SIGINT or SIGTERM ends. It
  exits with a failure status and not by the signal, and prints `viewer-check: interrupted`. Their
  fake daemon answers nothing, so they do not reach the directory, whose removal at a signal is
  held by the runs against the test daemon alone. These rules were last broken by hand on
  2026-12-07. On that date, with them, the command ran against the test daemon three times. Once
  it ran from a Mac over plain HTTP at a private address with `--allow-insecure-http`, and twice
  it ran on the Linux host of the daemon over the loopback. Every check passed each time and
  nothing was left behind. Thirty samples of the sub stream took 2 to 365 ms, of the main stream
  270 to 818 ms, and of the sound 441 to 460 ms. The export was 54,915,928 to 56,561,402 bytes; it
  took 2775 ms from the Mac, and 266 and 310 ms on the Linux host.

  A failure of the command holds no origin, no host, and no bearer. Two things put an origin in
  the text of a failure. The text of `reqwest::Error` holds the URL of its request (`error sending
  request for url (...)`), as the `userInfo` of a `URLError` does in Swift. The client library's
  refusal of plain HTTP, `OriginError::PlainHttp` (`crates/iris-client/src/origin.rs`), names the
  host on purpose, for a viewer, and its text is unchanged. On 2026-12-07 both were seen in
  tools that kept such a text. With `IRISD_API` naming a port of the loopback where nothing
  listened and a sentinel bearer, `iris-tools viewer-check` printed the origin once, and
  `just apple-live` printed it five times, once per check. With `IRISD_API` set to
  `http://192.0.2.1:8080`, `viewer-check` printed `refusing plain HTTP to 192.0.2.1: ...` and
  `just apple-live` printed that text five times. The bearer was in neither output.

  In `crates/iris-transport`, every `reqwest::Error` kept as a source passes through
  `without_url()` first: in `Client::send` (`ClientError::Transport`), in `read_body_limited`
  (`ClientError::Read`), and in the read of an export's body (`ExportError::Read`). `ClientError`
  has a `Debug` written by hand that shows each source by its text, because the `Debug` of the
  connect error under a `reqwest::Error` names the socket address. In the version of reqwest that
  the lockfile holds, an error of a body read carries no URL. So the tests
  `an_answer_that_ends_early_names_no_url` and `an_export_cut_short_names_no_url` pass without
  either of those two `without_url()` calls; the calls keep the rule against a later version. An
  error of the live feed's connection names no URL either
  (`a_feed_that_cannot_connect_names_no_url`). The Linux viewer prints the same chain of a failure
  (`failure_text` of `crates/iris-gui`), so its messages hold no URL of a request either.

  The command gives the refusal of plain HTTP as a fixed text through `origin_of` in
  `crates/iris-tools/src/viewer_check.rs`. The text is `refusing plain HTTP to the host that
  IRISD_API names: the bearer token and video would cross the network unencrypted`. Every other
  refusal of an origin stays as the library gives it, with its sources. A test goes over six
  refused values that hold a sentinel host name, one for each way the library refuses, and finds
  the name in no text. A limit was measured on 2026-12-07 with a TLS server on the loopback whose
  certificate the platform did not trust. The failure kept the words of the platform's verifier,
  which named the subject of the certificate (`"other.example" certificate is not trusted`).
  A daemon's certificate usually names its host, so a failure of a TLS handshake can name the host.
  The transport removes the URL alone. What the failure names for a certificate that is trusted and
  made for another name is unverified. On 2026-12-07 the built command printed no origin, host, or
  bearer in four runs. The runs were a port of the loopback where nothing listened, the host of
  the test daemon at a port where nothing listened, a name that does not resolve, and
  `http://192.0.2.1:8080`. The first printed `listing the cameras`, `error sending request`,
  `client error (Connect)`, `tcp connect error`, and `Connection refused`. The second held neither
  the host nor the bearer in any line, and the fourth printed the fixed text of the plain-HTTP
  refusal. Tests: `a_request_that_does_not_travel_names_no_url` of the transport, the unit tests
  of `origin_of`, and the process tests `a_daemon_that_cannot_be_reached_names_no_origin` and
  `a_refused_plain_http_origin_names_no_host`. The rules were last broken by hand on that date.
  The command then ran against the test daemon from a Mac and every check passed. Thirty samples
  of the sub stream took 77 ms, of the main stream 67 ms, of the sound 476 ms, and an export of
  60,520,691 bytes took 3297 ms. `password_from_env` of `crates/iris-tools/src/secret.rs` reads
  through the pure function `password_checked`, as `from_env` reads through `checked`. Four tests
  hold its four outcomes, among them that an empty password is refused.

  `viewer-check` takes `--live-gaps SECONDS` (the runs of §3.21): `Gaps` notes each message of a
  sink, the first message of a session has no gap, and a gap across two sessions is not counted.
  Unit tests and one process test hold it (zero seconds is refused before any request). Its rules
  were last broken by hand on 2026-12-07. The runs
  of §3.21 are its runs against a daemon; each passed the whole check, with exports of 58,179,486
  bytes from a Mac and 59,287,883 bytes on the daemon's machine. On 2026-12-07, on Linux, `just
  mutants` went over `crates/iris-tools/src/viewer_check.rs` after the option: 100 mutants, 85
  caught, 10 unviable, 5 missed, none timed out. Three of the missed are those the runs against a
  daemon hold, as in the runs before: `live_feeds` replaced by success, the negation in
  `live_feeds`, and the comparison in `checks`. Two are of the option, in `live_gaps_check`, which
  needs a daemon. The function replaced by success prints no line of gaps, and its comparison of the
  count of messages with zero fails a run against a feed that is well. `Gaps`, `GapSink`, and
  `gaps_line` left no mutant missed.

  The command still leaves out a call that changes a daemon, the lookup of a camera's streams,
  and discovery (§10).

  On 2026-12-07, on Linux, `crates/irisd/tests/viewer.rs` passed five times in a row, in 4.16 to
  4.51 s each. It starts the daemon binary over a synthetic camera served by the replay server on
  the loopback. It reads the camera list, the segments of the main stream until the last holds
  three seconds, the events (none), the playlist, and a keyframe at the start of the last segment.
  It reads thirty samples of a live feed of the main stream through the live decoder, and an
  export of two seconds through `iris-transport`. `iris_mp4::reader` scans that export with CRC
  verification, and `iris_client::export_file::check` passes it. It stops the daemon by SIGTERM
  and requires success. On that date three changes were made by hand. They were a feed of the sub
  stream, which that daemon does not record; an export an hour after the start of the segment; and
  a camera list required to hold two entries. The test failed under each at the step in question:
  the feed gave no sample in thirty seconds, the export was refused with 404, and the list held
  one camera. What it does not hold: a camera of a maker (the camera is synthetic), the sub stream
  and the sound, a segment that is sealed, and events. It does not hold a call that changes a
  daemon; the paragraph after it records the test that does. It does not hold a stream lookup,
  discovery, TLS (the origin is plain HTTP on the loopback), or anything of the viewers above the
  transport. `irisd` does not build on macOS (its sandbox uses Linux system calls), so the test
  runs on Linux alone.

  `the_viewers_transport_provisions_a_camera_of_a_daemon` of `crates/irisd/tests/viewer.rs`
  starts the daemon binary over the synthetic camera of the replay server, with one camera in
  its configuration and with provisioning enabled for one added camera. Through `iris-transport`
  it adds a camera (`Client::add_camera`) and finds it in the camera list marked as provisioned.
  It reads the segments of its main stream until the last holds one second, which shows that the
  daemon records it. It removes the camera (`Client::remove_camera`) and finds the list as it was.
  It requires four refusals of the daemon as errors of the transport, each with its status and
  the daemon's message. Adding the same camera again is refused with 409 and `conflict: camera
  added already exists`; adding one more than the limit is refused with 400 and `the limit of 1
  provisioned cameras is reached`. Removing the camera of the configuration file is refused with
  409 and `conflict: camera test is in the configuration file; remove it there and restart`.
  Removing a camera that was never added is refused with 404 and `not found`, and removing the
  added camera a second time is the same. On 2026-12-07, on Linux, the two tests of the file passed
  five times in a row, in 4.20 to 4.58 s; the provisioning test alone took 1.32 s. On that date
  three changes were made by hand, and the test failed under each. With the limit raised to two,
  the add of one more succeeded where a refusal was required. With the removal left out the list
  held the configured camera and the added camera. With another message expected of the duplicate,
  the comparison of that refusal failed. After each failing run no daemon was left running. The
  test showed that the ports that provisioning allows (`provisioning.connect_ports`) must hold
  the port of an added camera's RTSP URL. They must also hold the HTTP port of that camera, 80
  when the camera names none, even for a camera with no event source. With the RTSP port alone the
  daemon refused the add with 400 and `camera uses TCP port 80, which provisioning.connect_ports
  does not allow`. What the test does not hold: a refusal for a port that is not allowed, a
  camera with a sub stream or with events, and a camera that refuses its user. It does not
  hold the store of added cameras across a restart of the daemon. It does not hold a stream
  lookup (`Client::stream_urls`) or discovery (`Client::discover`): the synthetic camera has no
  ONVIF service.

  `the_viewers_transport_meets_the_refusal_of_a_daemon_that_admits_no_camera` of
  `crates/irisd/tests/viewer.rs` starts the daemon binary over the synthetic camera of the replay
  server, with one camera in its configuration and no `[provisioning]` table. Provisioning is
  disabled unless the configuration enables it. Through `iris-transport` it requires one refusal of
  five calls, as an error of the transport: the status 403 and the daemon's message `forbidden:
  camera provisioning is disabled in the configuration`. The five calls are an add
  (`Client::add_camera`), a removal (`Client::remove_camera`) of the configured camera, and a
  removal of a camera that does not exist. They also include a discovery (`Client::discover`) with
  a wait of one second and a stream lookup (`Client::stream_urls`) that names an address of
  RFC 5737. A daemon with provisioning enabled refuses the removal of the configured camera with
  409, and the removal of a camera that does not exist with 404. The daemon refuses the stream
  lookup before it contacts anything. Before the five calls and after them the camera list holds
  the one configured camera, not marked as provisioned. On 2026-12-08, on Linux, the test passed
  three times in a row, in 0.24 to 0.27 s. The six tests of
  the file passed together in 15.28 s. On that date four changes were made by hand to the daemon,
  one at a time, each undone after, and the test failed under each at the step of its call. With
  404 in place of the 403, the add failed as `(404, Some("not found"))`. With a removal that
  answers 409 where provisioning is disabled, the removal of the configured camera failed. With a
  stream lookup that answers 400 there, the lookup failed. With a discovery that answers 503 there,
  the discovery failed. What the test does not hold: what a viewer shows for the refusal; the Swift
  transport at such a daemon; a call whose path, query, or body is malformed at such a daemon. The
  four handlers ask for the control first, but the HTTP framework reads a path and a query before a
  handler runs.

  `the_viewers_transport_keeps_an_event_of_a_daemon` of `crates/irisd/tests/viewer.rs` writes an
  event into the catalog the daemon opens. It inserts one motion event of the configured camera,
  five minutes before the present, in the file `irisd.db` of the daemon's state directory, and
  closes the catalog. It starts the daemon binary over the synthetic camera of the replay server
  and lists the events of the last hour (`Client::events`). It finds that one event, not kept.
  It keeps it until a year ahead (`Client::retain_event` with `Retention::Until`); the record
  the daemon answers holds the event's id and that time, to the microsecond. It lists again and
  finds the event kept until that time. It releases it (`Retention::Release`), and the answer
  and the list after show it not kept. It keeps an event that does not exist and requires the
  daemon's refusal as an error of the transport: 404 and `not found`. It stops the daemon on
  SIGTERM. So the request that `iris-client` builds, the check of its answer, the transport, and
  the daemon's route agree, and the daemon starts on a catalog that held an event before its
  first start. On 2026-12-07, on Linux, the three tests of
  the file passed three times in a row, in 4.55 to 4.57 s. On that date changes were made by hand
  in `iris-client`, and the test failed under two. With the retain request sent to another path,
  the keeping failed with the daemon's 404. With the time of the body under another member name,
  the keeping failed with 400 and the daemon's words, `bad retain body: unknown field`. A third
  change failed no step: the check of the answer accepting a record with another id. The daemon
  answers the id it was asked, so the test cannot tell; the unit test
  `a_retained_event_must_be_the_one_marked` of `crates/iris-client/src/api/answer.rs` holds that
  check.

- **Picture in Picture** (§4), `PictureInPicture` of
  `apple/IrisKit/Sources/IrisKit/PictureInPicture.swift`. The model says whether a view
  offers Picture in Picture, whether the system can float its picture, and whether it
  floats. A toggle floats the picture when the system can, and brings back one that floats.
  The model follows the platform: a picture is active once the platform says so, and no
  longer when a person brings it back from its window. The controller of the platform is
  behind the protocol `Floating`. `LayerFloating` of `LayerFloating.swift` is that
  controller, over the layer of a player or of a live view, whose playback delegate says
  that the content has no start and no end.
  `PictureInPictureTests.swift` runs the model over a stand-in, and on a Mac makes the
  controller of each kind of layer. The player gives what floats its layer, and the model
  of playback brings its picture back when playback is left (`PlaybackTests.swift`). A tile
  of the main stream, which is a focused one, offers Picture in Picture, and a tile of the
  grid offers none (`ConnectionTests.swift`). The grid brings the picture of the focus back
  when the focus is left, when the recordings open, and when it closes
  (`LiveGridTests.swift`). A button of the focused view and of the playback view floats the picture
  or brings it back. On 2026-11-29 each rule was broken by hand in turn and a test failed under
  each. §3.14 records the flow through this code on a Mac, and on an iPhone by code and by touch. No
  test of the tree starts Picture in Picture of the system.

  For an iPhone the app has the audio background mode (`apple/Iris/Info.plist`). The audio
  of the device has two kinds of holder. One is a sound that plays. The other is a view that
  keeps it quietly for a picture that may float (`AudioHolds` of `SoundSwitch.swift`, with a
  test of each change). The session is active while either holds it, and mixes with the sound of
  other apps while nothing plays (`DeviceAudio.swift`). The model of a view keeps the audio
  while the view is open and lets it go when the view closes, and tells the owner of the
  view when its picture floats or comes back. The grid opens the picture of a view that it
  focuses and closes it when the focus is left. A focused view whose picture floats runs
  while the scene is in the background, a picture that comes back there stops it, and
  playback whose picture floats is not paused there. On 2026-11-30 each of these rules was broken by
  hand in turn and a test failed under each. The test of the last rule runs over a playback that
  plays. §3.14 records the flow of the focused view through this code on an iPhone.

  Playback whose picture comes back while the scene is in the background is paused
  (`LiveGrid.swift`), as a focused view in the same place is stopped. The grid hears of the change
  from the picture of the playback that it holds, until it leaves, replaces, or closes that
  playback. Three tests of `LiveGridTests.swift` hold the rule, which was last broken by hand on
  2026-12-08. What the system does to the player when a person closes its floating picture there is
  **unverified** (§10).
- **The search for cameras** (§4), `Discovery` of
  `apple/IrisKit/Sources/IrisKit/Discovery.swift`. The binding exports the request of a
  discovery probe and the check of its answer (`crates/iris-ffi/src/provisioning.rs`), and
  `ProvisioningBindingTests.swift` calls both. The model asks the daemon for a probe of
  three seconds. It shows that it searches, then the devices that answered in the order of
  the daemon, or the refusal. A search that another followed sets nothing.
  `DiscoveryTests.swift` runs it over a daemon that a test scripts, and the connection
  hands it its origin and its bearer (`ConnectionTests.swift`). A button of the camera
  list opens a sheet that searches and lists each device by the label of `iris-client`. A
  touch on a device opens the form that adds it. On 2026-11-29 and 2026-11-30 the binding and the
  model were broken by hand in turn, and a test failed under each break. §3.15 records a search
  through this code. No test draws the sheet, and §3.17 records it on a screen.
- **Adding and removing a camera** (§3.16, §4). The rules of the form are `iris_client::forms`
  (`crates/iris-client/src/forms.rs`), and the Linux viewer takes them from there. Its tests cover
  each required field, the id, the two stream URLs, the streams to record, and the event sources.
  They cover the host of a lookup, the port of a scheme, the URLs that profiles fill, and the label
  of a device. The binding exports the lookup, the add, and the removal with their checks, the two
  forms as records without a secret, and the profiles of an answer as an object
  (`crates/iris-ffi/src/provisioning.rs`).
  `ProvisioningBindingTests.swift` calls each from Swift. It shows that no record has a
  field for a password or a stream URL.
  `AddCamera` of `apple/IrisKit/Sources/IrisKit/AddCamera.swift` is the form. A picked
  device fills the scheme and the port of its service, and its name. A lookup fills the two
  stream URLs and turns the event source to ONVIF. An add shows the camera, forgets the
  password, and tells the connection, which lists its cameras again. A refusal keeps what
  was typed. A form that is busy starts no other request. `AddCameraTests.swift` runs the
  form over a daemon that a test scripts, and searches each printed text of the form for a
  sentinel password. The connection hands out the form and removes a camera
  (`ConnectionTests.swift`). A removal lists the cameras again, as a refresh (the entry of the order
  of the tiles, below). The list stays until the daemon answers, and the views of the list before
  close with their grid. A refused removal leaves the list as it is. The list after a removal, like
  the one after a camera is added, counts as an attempt, so a list that began before it sets no
  phase. A test holds the count, which was taken out by hand on 2026-12-06. A removal lists the
  cameras again only when no attempt and no sign-out followed its request. So a sign-out that the
  Keychain refused while the removal waited stays shown, and no third request is sent
  (`aSignOutThatTheKeychainRefusesStaysShownAfterARemoval`).

  `resume()` reads the saved bearer at a launch. It shows the refusal of a Keychain that refuses the
  read, as `connect` shows a refused save, counts an attempt, and sends nothing
  (`aKeychainThatRefusesAReadAtLaunchIsShown`). It does nothing when no origin is remembered, when
  the remembered text is no origin, and when no bearer is saved. Three more rules of the connection
  have a test each. A typed bearer is saved and its origin remembered before the daemon answers, so
  both stay after a 401 and after a request that times out. A typed bearer replaces the one saved
  for its origin even when the daemon refuses it, which is the rule of §4. Two spellings of one
  origin, `HTTPS://NVR.example:443` and `https://nvr.example`, share a bearer in the store. The
  rules of these two paragraphs were last broken by hand on 2026-12-07.

  `TransportTests.swift` sends the removal to a fixture as `DELETE` (§3.16).
  `apple/Iris/DiscoveryView.swift` opens `AddCameraView.swift` for a found device or for a typed
  stream URL. The focused view of a camera that the API added has a button that removes it after a
  question. The rules of the form, the binding, and the Swift were last broken by hand on
  2026-11-30. Each break failed a test, or hung the suite where a busy form went on, but for one of
  the binding that could alter no outcome. A test tells the origin that was asked from the text of
  the origin field. No test draws the form or the question.

  §3.16 records a search, two lookups, a refused add, an add, and a removal through this code on the
  test daemon, and §3.17 the form on a screen. The form says when its origin is plain HTTP, since
  the password then crosses the network unencrypted (`AddCamera.sendsPasswordUnencrypted`, with a
  test of each scheme). What a request says is at the foot of the form, and the port has a label.
  §3.16 also records a lookup over HTTPS that the daemon refused and the lookup over HTTP that
  followed it, and §3.17 the question before a removal on an iPhone.

  On 2026-11-30, on Linux, `just mutants` ran over `forms.rs` of `iris-client` and over
  `provisioning.rs` and `error.rs` of `iris-ffi`. Its last run tested 50 mutants: 36 caught, 14
  unviable, none missed. A test holds the host that a lookup reads from a typed URL. Both forms name
  a typed stream URL whose host the daemon's host rule refuses (`iris_core::config::is_valid_host`),
  and no request is made for it. Such a host has letters outside ASCII, which the URL parser keeps
  percent-encoded, or is typed percent-encoded. The daemon answers 400 for such a URL. The rule was
  last broken by hand on 2026-12-06. On that date, on Linux, `just mutants` over `forms.rs` and
  `api/validate.rs` of `iris-client` tested 116 mutants: 110 caught, 6 unviable, none missed.
- **The window a person picks** (§6), `WindowChoice` of
  `apple/IrisKit/Sources/IrisKit/WindowChoice.swift`. A choice opens on the last hour before
  the present. A person picks 15 minutes, an hour, six hours, or 24 hours, and steps the
  window one length earlier or later. A later step never ends past the present and never
  moves the window back. The present is handed in, so the choice reads no clock.
  `WindowChoiceTests.swift` covers each length and its label, each step, the present as a
  bound, and the edges of the range of time, where a step stays and a window is cut. On
  2026-11-29 each rule was broken by hand in turn and a test failed under each. The model
  of playback holds the choice.
- **Playback in the app** (§4, §6), `apple/Iris/PlaybackView.swift`. A button of the
  focused view opens the recordings of its camera. The view hosts the layer of the player
  under the caption of its phase (`Playback.Phase.caption`, with a test of each). It draws
  the timeline in two canvases, one over the other, as the Linux viewer draws its own. That
  is the spans, the events, a tick every five minutes or every hour, and the playhead, each
  where the timeline of the binding places it.
  `apple/IrisKit/Sources/IrisKit/TimelineFills.swift` holds what the bar fills as values of
  the package: a `TimelineFill` is a part of the bar and its rectangle in the bar's
  coordinates. `TimelineFills.ground` gives the spans, then the events, then the ticks, and
  `TimelineFills.overlay` gives the range between the two marks when both are set, then
  each mark, then the playhead. `TimelineBar` of the app fills the ground in one `Canvas`
  and the overlay in another over it, each rectangle in the colour of its part, in the same
  order. A reading of the player that plays draws the overlay alone. A tap seeks to the
  time under it. A drag seeks to the time under where it ends when it moved at least as far
  along the bar as up or down (`TimelineTouch.seeks(movedBy:)` of the package). A drag that
  moved farther up or down does not seek. The bar takes a drag once it has moved 20 points
  (`TimelineTouch.dragStart`), beside the gesture of the column. A column that scrolls then
  takes a drag up or down from the bar: §3.24 saw it scroll with a drag taken at 20
  points, and stay still with one taken at 10. `TimelineTouchTests.swift` holds both, and
  both were last broken by hand on 2026-12-12. A menu picks the length of the window, two
  buttons step it, and one pauses and plays. The view opens the window and reads the player
  while it is shown. Under these, two buttons set the marks of an export and one clears
  them, beside the words of the model about them. The bar draws each mark as a white line,
  and the range between two marks as a lighter band, as the Linux viewer does. A last row
  holds the export. A button starts it once the marks make a range. While it runs the row
  shows the bytes written, with a button that stops it. Once the file is whole an iPhone
  offers it to the share sheet (`ShareLink`), and a Mac moves it to where a person says
  (`fileMover`), after which the export is cleared. A refusal shows with what to do about
  it. The words of each state are those of the model (`Export.Phase.caption`, with a test
  of each). No test draws these views. The tests of `TimelineFillsTests.swift` hold the
  rectangles of the bar, and neither its colours nor its canvases. §3.17 records the marks
  and the export row on a screen, and the share sheet of an iPhone with an export. §3.24
  records the row by touch on a simulator, with its touch areas. No save panel was opened.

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

  The tests of `TimelineFillsTests.swift` hold whole rectangles of a small window. A
  sealed span fills its band and an open span is marked open; a span narrower than a point is
  one point wide. An event is a thin mark and a kept event a taller one; a tick is filled at
  the foot of the bar. The ground is the spans, then the events, then the ticks; a window with
  nothing recorded has only ticks. The range needs both marks and is filled before them; the
  playhead is filled last. The rules were last broken by hand on 2026-12-07.

  On 2026-12-07, on a Mac, the suite `TimelineDrawCostTests` measured the bar in a release
  build of the package's tests. The suite is off unless `IRIS_MEASURE` is `1`. The command was
  `IRIS_MEASURE=1 swift test -c release -Xswiftc -enable-testing --package-path apple/IrisKit
  --scratch-path target/apple-swiftpm-release --filter TimelineDrawCost`. It makes the
  timeline of a day with 144 sealed spans of ten minutes and a number of events spread evenly,
  every fiftieth kept, for a bar of 390 by 48 points. It takes the median of 20 runs of three
  things. The first is one call of `TimelineFills.ground`, which asks the binding for every
  position. The second is filling those rectangles into a CoreGraphics bitmap of 1170 by 144
  pixels. The third is an `ImageRenderer` at scale 3 of a `Canvas` that fills them as the app
  does. Three runs of the command gave:

  | events | rectangles | ground | bitmap | canvas |
  |---|---|---|---|---|
  | 1,000 | 1,167 | 0.20 ms | 0.14 to 0.19 ms | 0.17 ms |
  | 20,000 | 20,167 | 3.1 to 3.5 ms | 2.0 ms | 2.5 to 2.9 ms |
  | 100,000 | 100,167 | 14.9 to 15.4 ms | 9.7 to 9.9 ms | 11.7 to 12.9 ms |

  One run of a debug build gave 8.6 ms for the first figure at 20,000 events.

  The ground is drawn when a window opens or goes, when an event is kept or released, and
  when the bar changes size. A reading of a player that plays, every 250 ms
  (`Playback.readingPeriod`), draws the overlay alone, four rectangles at most. By these
  figures the ground of a window of 20,000 events costs about 6 ms of the main thread once on
  that Mac, and that of 100,000, the most a viewer reads, about 28 ms. The longest window is
  a day, and a day of a test camera has held more than 10,000 events (§3.20). One change
  would lower the cost of the ground: merging the marks that fall in one pixel column.

  The bar once filled the ground and the overlay in one `Canvas`, at each reading. On
  2026-12-12 a suite measured that bar and the bar of two canvases on the same Mac, in a
  release build of the package's tests, over a day of 2,000 spans and 50,000 events. The
  suite was written for the measurement and is not kept in the tree. The command was
  `IRIS_AUDIT=1 swift test -c release -Xswiftc -enable-testing --filter AuditCostTests`, run
  in `apple/IrisKit`. As medians:

  | what a reading of a player that plays costs | one canvas | two canvases |
  |---|---|---|
  | the ground computed, 52,023 rectangles | 9.4 ms | not run |
  | the ground filled in a canvas | 7.6 ms | not run |
  | the overlay computed | 1 µs | 1 µs |
  | the overlay filled in a canvas | with the ground | 25 µs |
  | the reading of the model (`tick()`) | 52 µs | 84 µs |
  | the event at the playhead, read by the view | 31 µs, twice | a stored value |

  Four readings a second cost about 68 ms of the main thread in each second with one canvas,
  and about 0.4 ms with two. The reading of the model costs more because it finds the event at
  the playhead, which the view found twice before. A paused player costs nothing either way:
  a reading that sets each value to itself tells no view. The fills were counted in a copy of
  the two views in a hosting view, where the closure of the ground canvas did not run again
  under a changed overlay. Whether the system rasterises the ground again on a screen is
  **unverified**.

- **The signing settings** (§4), `iris-tools apple signing`
  (`crates/iris-tools/src/apple/signing.rs`), which `just apple-signing` runs. Its unit tests
  give it the subjects of certificates. They cover the team as a unit of ten capital letters
  and digits, with nine and eleven refused, and the count in the refusal for no team and for
  two. They cover the mode of the file, a file that is there, and that no message holds the
  team. `tests/apple.rs` of the crate runs it with a script in place of `security` and
  `openssl`. On 2026-11-22, on a Mac, the step wrote the file from the certificates of that
  Mac and printed its path alone. The file had the mode `-rw-------` and the three settings,
  and a second run left it as it was. The entry below records the builds signed with it.
- **The tests of the package in an iPhone simulator** (§3.27, §4),
  `crates/iris-tools/src/apple/simulator.rs`, a part of `iris-tools apple check`. After
  `swift test` the step lists the simulators and takes an iPhone of the newest iOS runtime, a
  booted one before any other. It runs `xcodebuild test` over the scheme `IrisKit-Package`
  there, with its build under `target/apple-xcode-package`. It keeps the output in
  `target/apple-simulator/xcodebuild.log` and the result bundle in
  `target/apple-simulator/tests.xcresult`. A run passes when `xcodebuild` ends with success,
  the log holds neither line of a lost test process, and the summary of the bundle says
  `Passed` with no failed test and at least one test. The step fails too on a warning of the
  compiler at a place in a source file. Other lines of that output hold the word whatever the
  tree holds: a tool of the build wrote "warning: Metadata extraction skipped" in each run.
  The choice of the simulator and the faults of a run are functions with a test for each
  behaviour. `tests/apple.rs` of the tool pins the three commands and each fault, with a
  script in place of `xcrun` and `xcodebuild`. On 2026-12-11, run against the tool without
  the step, each of those tests failed. §3.27 has a run of the step.
- **The app** (§4, §6), `apple/Iris/` with `apple/project.yml` and `apple/Iris.xcconfig`. Four
  views draw the phases of `Connection`. One is the form for an origin and a bearer, with the
  refusal of the last attempt under it. The others are a progress view, the wait on the local
  network, and the live views of the cameras, which say so when the origin is plain HTTP. No
  test draws a view. `iris-tools apple check` stops before any other step when the signing
  file is absent.
  After the tests of the package, on macOS and in a simulator, it writes the Xcode project and
  builds the app for macOS, the iOS simulator, and iOS. `tests/apple.rs` of the tool pins the
  arguments of each command, with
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

  In those runs the app was shown no daemon, and no screen of it was looked at. The entry of
  the handoff by the build steps, above, records the camera list in the app on an iPhone and
  on a Mac.
- **The app on an iPhone** (§4), `iris-tools apple device`
  (`crates/iris-tools/src/apple/device.rs`), which `just apple-device` runs. Its unit tests
  give it lists of devices as `devicectl` writes them. They cover the three conditions of a
  paired physical iPhone, a device with a property missing, and the choice among none, one,
  and two. They cover a named device chosen without a list, and the form of an identifier.
  `tests/apple.rs` of the tool runs the step with a script in place of each command. It pins
  the arguments and the order of the commands, the order of the three sources of a device,
  and the error of each command that fails. It shows that the list is removed once read and
  that no message holds a device. On 2026-11-22 each rule of the step was broken by hand in
  turn and a test failed under each. A test holds that a signing file that cannot be read is
  not called absent.

  On 2026-11-22, on a Mac with one paired iPhone, `just apple-device` chose that phone from
  the list of `devicectl`. In that list the simulators carry the pairing state `paired` as the
  physical devices do, and `hardwareProperties.reality` tells them apart. The step built the
  signed app for the phone and installed it: `devicectl` printed `App installed:`. With the
  phone locked, `devicectl` ended the launch with "the device was not, or could not be,
  unlocked". With the phone unlocked, on the same date, the step installed the app again.
  `devicectl` printed `Launched application with`, the bundle identifier, and `bundle
  identifier.`, and the step ended with `apple-device: the app installed and launched`. That
  run does not record what the app showed. The entry of the handoff by the build steps, above,
  records the camera list in the app on an iPhone.
- **The live check** (§4), the suite `LiveDaemon` of
  `apple/IrisKit/Tests/IrisKitTests/LiveDaemonTests.swift` and `iris-tools apple live`
  (`crates/iris-tools/src/apple/live.rs`), which `just apple-live` runs. The suite sends the
  request for the camera list to the daemon that `IRISD_API` names, with the bearer of
  `IRISD_TOKEN`, through `Transport`. It passes the answer through `checkCameras` and requires
  one camera or more. It is off unless `IRIS_LIVE` is `1`. The step stops before any command
  when a variable is missing or empty. It runs that suite alone and puts neither value in an
  argument or a message.

  A second check of the suite opens the live feed of the sub stream, of the main stream, and,
  when the first camera has sound, of the sound. It opens one session at a time, through
  `LiveSockets`. It hands each message to the live decoder and requires thirty samples within
  thirty seconds of each session. The decoder refuses a fragment before its configuration, so
  the samples came after one. It requires that the configuration of each feed suits its kind
  by `configurationFault`, and that the main picture holds at least as many pixels as the sub
  picture. It notes what each init segment configured by `feedNote`, and leaves the note of
  each kind, and, for a camera without sound, the note that it has none. No message of the
  suite names a camera. `LiveFeedConfigurationTests.swift` holds `configurationFault` and
  `feedNote` in tests that always run.

  A third check fetches the last ten minutes of the sub stream of that camera through
  `RecordingLoader`, so each answer passes its check of the binding. When the window
  recorded something, it requires that the entry of the selection lists media on the
  origin. A window in which nothing was recorded passes too, so the check does not show
  which window the daemon was asked for. No message holds a URL of the entry, whose
  references carry capabilities.

  A fourth check reads the events of the last day of the first camera through
  `RecordingLoader.events(of:in:)`, over a fetcher that counts its requests. It requires at
  least one request more than the full pages of the events it read. It leaves its line and a
  note of the two counts. `iris-tools apple live` asks for five lines and prints each note.

  A fifth check fetches the segments of the main stream of the first camera in the last ten minutes
  through the Swift transport. It picks the minute with `exportMinute(in:before:)`: the last sixty
  seconds that lie inside one segment and end at least a minute before the present. With no such
  minute it records an issue and leaves no line. `Export` downloads the minute over `Downloader`,
  into a separate directory that the check removes. It requires `.done`, a file that holds bytes,
  and nothing left after `clear()`. It leaves its line and a note of the bytes.
  `LiveExportMinuteTests.swift` holds the rule of the minute in tests that always run.

  `swift test --filter` with a name that matches no test printed "No matching test cases were
  run" and exited with 0, on 2026-11-22. A suite that was renamed would pass that way. So
  each check leaves its line in the file that `IRIS_LIVE_PASSED` names once it has passed,
  and the step fails without the line of each. `tests/apple.rs` of the tool covers each of
  these rules with a script in place of `swift`. On 2026-11-22 each rule of the step was
  broken by hand in turn, and a test failed under each. On 2026-11-29 the rules of the lines
  were broken the same way.

  On 2026-11-22, on a Mac, with the suite on and no variable set, the suite failed with the issue
  that names `IRISD_API`. With the suite off it was skipped. Then `just apple-live` ran with the
  origin and the bearer of the test daemon in its environment. The origin was plain HTTP at a
  private address. The suite passed. That run shows the transport, the bearer, and the check of the
  camera list against a daemon from a test process on macOS. It shows nothing of the app, of
  transport security in an app, or of iOS. The entry of the handoff by the build steps, above,
  records a list loaded over plain HTTP in the app on an iPhone and on a Mac.

  On 2026-11-29, on a Mac, `just apple-live` ran against the test daemon with the second check, and
  again with the third. Those runs show a live session of the Swift transport and the live decoder
  of the binding against a daemon, from a test process on macOS. They show the three requests of a
  recording and their checks. The second and the third check were last broken by hand on that date.
  With a window a week ahead the third check passed, by the rule for a window in which nothing was
  recorded.

  On 2026-12-07, on a Mac, `just apple-live` ran against the test daemon from a test process with
  the fourth check, with the fifth, and with a feed of each kind, in three runs. In the last its
  five tests passed. The step printed `apple-live: feed: sub HEVC 1920x1080, 3 parameter sets`,
  `apple-live: feed: main HEVC 3840x2160, 3 parameter sets`, and
  `apple-live: feed: sound AAC 64000 Hz, 1 channels`. It printed a line of the events of a day and
  their requests, and `apple-live: export: 65161308 bytes of one minute`. It ended with `apple-live:
  the camera list, the live feeds, a recording, the events of a day, and an export of the daemon
  passed the check`. The export of the run before it was 65,607,298 bytes.

  - The loader read a day of more than 10,000 events of a test camera through the pages of the
    binding and the Swift transport. Its pages were full but for the last two: one short, and one
    that held no event.
  - The export model of the app (`Export`) over its downloader (`Downloader`) downloaded a minute of
    the main stream of a test camera from a daemon. The answer passed `checkExport`, the file passed
    `checkExportFile` of the binding, the model reached `.done`, and after `clear()` nothing was
    left at the directory of the export.
  - The sizes, the sample rate, and the channel are those that the run of 2026-11-15 gave. The note
    of a feed holds the size of a picture and the number of its parameter sets, or the sample rate
    and the channels of a sound. It holds nothing of the contents of a parameter set or of the
    `AudioSpecificConfig`, so the object type of the sound (the run of 2026-11-15 gave AAC-LC) is
    not repeated.

  The rules of these three were last broken by hand on that date. What the runs do not show: the app
  itself, a view, the share sheet or a save of the export, iOS, or a download that is cut short by a
  daemon. Those stay where §10 lists them.

  A failure of the suite holds no origin. The two things that put one in the text of a failure are
  in the entry of `iris-tools viewer-check`, above, with the runs that showed them. The suite
  (`apple/IrisKit/Tests/IrisKitTests/LiveDaemonTests.swift`) passes what each of its five tests
  throws through `withoutPlace`. `withoutPlace` turns a `URLError` into `LiveCheckError.transport`
  with its code, a `CocoaError` into `.file` with its code, and any other error that carries a
  `userInfo` into `.other` with its domain and code. An error of the check and an error with no
  `userInfo` stay as they are. A failure of the platform shows as its code: with nothing listening,
  each of the five tests showed `Caught error: .transport(-1004)` and no origin. An origin that the
  client refuses shows as `LiveCheckError.origin`, without the client's words (`origin(of:)`); with
  `http://192.0.2.1:8080` each of the five tests showed `Caught error: .origin` and no host.
  `FeedReading` holds the configuration of the last `.config` item and counts the samples since it,
  as the sink of the Rust command does, so a second configuration of a feed replaces the first.
  `LiveCheckFailureTests.swift` and `LiveFeedReadingTests.swift` run without a daemon. The first
  holds that an error of the platform names no URL and keeps its code, and that a file error names
  no path. It holds that another error keeps its domain and code alone, an error of the check is
  kept, and a refused origin names no host. The rules of both files were last broken by hand on
  2026-12-07. No test without a daemon fails when `daemon()` parses the origin directly; the run
  with `http://192.0.2.1:8080` holds that. On that date `just apple-live` ran against the test
  daemon and its five tests passed. The step printed its line of events, the three feed lines as
  before, and `apple-live: export: 62155274 bytes of one minute`. A refusal of the daemon
  (`ClientError.Refused`) carries the daemon's own message, which the suite does not change; no
  handler of the daemon that the suite calls puts the origin in one.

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

- **The order of the tiles, the groups, and the sound of a tile** (§4, §6), in `LiveGrid`,
  `CameraLayout` of `apple/IrisKit/Sources/IrisKit/Layout.swift`, and `LayoutStore.swift`
  beside it. Three things are built on the grid.

  - The owner of a device orders the tiles. The cameras that the order does not name follow
    the named ones as the daemon lists them, and the cap of sixteen counts in that order.
  - The owner makes groups: a name and a list of camera ids, where a camera may be in
    several. A group has a separate order for its cameras, which the owner gives it apart
    from the order of the grid. A group that is open shows its cameras alone, in the order
    of the group, under the same cap. It plays the main stream of each when it shows four at
    most (`CameraLayout.mostMainStreams`), and the sub stream of each otherwise. A focus
    that is left returns to the open group.
  - A tile of a camera with sound has a button for that sound, and so has a view of a
    group. The sound is off at first, plays while its picture runs, and any number play at
    once. The sound of a camera is one state. A view of a group starts with the sound of
    the tile of its camera, as the group opens and as an open group gains the view. The
    tile takes the state of the view as the group loses the view or is left. A button of
    the bar turns the sounds that are shown on or off together: those of the open group, or
    those of the tiles. A tile that an open group does not show keeps its state.
    A view of a group that is made again takes the sound of the view before it, whatever
    the tile of its camera can take. That is so for the other stream, and for another group
    that opens in its place. The button of the bar counts the sounds that can play. It
    leaves out a sound whose stream has no feed, and the bar has the button only while a
    sound is left. A sound that is on is waiting until its feed is live and while its
    picture is stopped, playing while the feed is live, and failing while a feed that failed
    tries again.

  A list that is asked for again while the list of that origin is shown, with its bearer,
  is a refresh. "Refresh" of the menu of the grid asks for one, and so does a camera that
  is added or removed. The phase stays at the list while the request runs, so the grid
  stays and its feeds run on. `Connection.isRefreshing` says that the request runs. An
  answer with the same cameras sets no phase. The grid is then the same object, with every
  session, the focus, the open group, each sound, and the open recordings as they were. An
  answer with other cameras makes the grid again. A refresh that fails shows its refusal,
  and one that fails as not connected shows the wait for the local network. Each closes the
  grid. A list from any other phase, of another origin, or with another bearer is no
  refresh. The app shows that it connects while such a list is asked for, and the grid of
  its answer is a fresh one. An attempt, a sign-out, or a
  refusal that follows a refresh ends it, so `isRefreshing` is true only while the request
  of a refresh waits. `apple/Iris/CamerasView.swift` draws a small spinner in a capsule
  over the top of the grid while a refresh is under way, and disables "Refresh" meanwhile.
  It closes the sheet that adds a camera as a refresh starts, which an added camera
  starts. The phase stays at the list from one grid to the next when a refresh lists other
  cameras. The grid that is made again takes over the tiles of the cameras that stay, the views
  of the open group, and what was on screen (`LiveGrid`, made in place of the grid before
  it). So `apple/Iris/RootView.swift` keeps the view of the cameras through it, and no tile
  tells that grid again that it is on screen. A camera stays when the list names it with the
  same fields, and one whose name changed has its tile made again. The focus and the
  recordings of the grid before it are not kept. No test draws these views (§10).

  The view of a camera that is being removed stays until the list after the removal
  arrives. Its button asks for no second removal meanwhile (`apple/Iris/PictureView.swift`).

  A list made again keeps the sounds that were on and the group that was open. The
  connection reads what its grid shows before it closes the grid (`LiveGrid.Showing`), and
  the grid of the next list of that origin shows it again. The sound of a camera is read
  from the switch that a person sees: that of the focus, else that of its view in the open
  group, else that of its tile. A camera that the list lacks is left out, a group that then
  shows no camera stays closed, and no camera is focused. A refusal between two lists loses
  nothing, and a sign-out or a connection to another origin forgets what was kept.

  The order and the groups are a preference of the viewer. `DefaultsLayoutStore` keeps them
  in the defaults of the app under a key for each origin, and the daemon knows nothing of
  them. It reaches the defaults through `KeptValues`, and its tests hand it values that are
  kept in memory (§9.6). An id that the daemon does not list is kept and ignored. A sign-out
  keeps the layout.
  The stored form is version 2, in which a group lists its cameras in the order of the
  group. Version 1 is read: the cameras of a group that the stored order names come first,
  in that order, as the group showed them. Its other cameras follow as the group stored them.
  The grid holds the layout, keeps each change, and moves its tiles and the views of an open
  group without making one again, so a view that stays on screen keeps its session. One
  sheet edits both (`apple/Iris/ArrangeView.swift`), and `apple/Iris/GroupView.swift` shows
  an open group.

  The sheet opens from the grid at its lists, and from an open group at the editor of that
  group. `apple/Iris/CamerasView.swift` owns the sheet, over the grid and the group alike.
  So an edit that empties or removes the open group closes the group and leaves the sheet
  open. A name that the grid refuses stays in its field, under the reason, and the reason
  goes as the name is changed. A name typed in the editor of a group is given as the editor
  is left, and a name that the grid refuses then is dropped. The editor closes the whole
  sheet from its bar, and the back control of the system leads to the lists of the sheet, on
  a Mac as on an iPhone (§3.25). On a Mac each button of a bar that draws a picture alone
  has a tooltip, and the footer of each order says that a row is dragged.

  The button of a sound shows how the sound stands (`SoundSwitch.Standing`): off, on and
  waiting, playing, failing, or without a feed. One mapping of `apple/Iris/PictureView.swift`
  gives the button of a tile and that of the focused view its picture and its words, which
  VoiceOver reads. The button of a tile is never disabled, so a tap on it does not reach
  the tile under it.
  A way back in a bar is a chevron beside the name of where it leads, drawn as one view,
  and the fields of a name take no correction of the keyboard (§3.24).

  One pairing places the picture and the sound of a tile (`tileInputs` of `LiveSound.swift`).
  It holds no picture until the sound first plays, so a tile whose sound was never on is
  shown on arrival and holds no audio renderer. From the first fragment of the sound the
  rule of `13-audio.md` §10.4 holds both feeds half a second. The picture then stays held for
  as long as the tile lives, with the sound on or off: known, and accepted. A view of a
  main stream in a group is made as the focused view is, and holds its picture from its
  first frame. It offers no Picture in Picture and keeps no audio of the device for one.

  A focus starts with the sound of the view under it and gives that view and the tile its
  state as it is left, and a switch without a feed turns itself off.

  The tests are `LayoutTests.swift`, `LayoutStoreTests.swift`, `GridLayoutTests.swift`,
  `GridGroupTests.swift`, `GridScreenTests.swift`, `GridSoundTests.swift`,
  `ConnectionTests.swift`, and `SoundSwitchTests.swift`, over scripted sessions.
  `KeptValuesTests.swift` holds the tests of what `DefaultsLayoutStore` asks of its
  defaults (§9.6).

  §3.24 records the order, the groups, the sheet, the view of a group, and the button of a
  sound by touch on a simulator, and §3.25 what the Mac app draws of them. On 2026-12-11
  `just apple-check` built the signed app with them for an iPhone and for a Mac, and
  `just apple-device` put it on an iPhone. No record says what was seen or heard there. So
  these are **unverified** on a device, and nothing of them was heard (§10). That is the
  sound of a tile, several sounds at once, and four main streams in a group. It is the
  sheet and the view of a group.
  What a list made again keeps has its tests in `ConnectionTests.swift` and
  `GridSoundTests.swift`. In the app it is **unverified** (§10).
  The refresh has its tests in `ConnectionTests.swift`, over scripted sessions and a
  fetcher that holds its answers. Its rules were last broken by hand on 2026-12-11. §3.24
  records the grid that a refresh closed for a list that had not changed, and the grid that
  stayed through a refresh on a simulator. §3.26 measured a list asked for again in the Mac
  app. On a device a refresh that keeps its grid is **unverified** (§10).

- **The playback screen at the size of a phone** (§4), `apple/Iris/PlaybackView.swift` and
  `apple/Iris/TouchArea.swift`, over `apple/IrisKit/Sources/IrisKit/Playback.swift`. On an
  iPhone each button of the screen takes a touch over 44 points each way at least.
  `touchArea()` sets that least area on the label of a control, where a control takes its
  touch. The picture or the words of the label keep their size, in the middle of the area.
  `touchAreaForButtons()` gives the area to each button of a row. Its button style makes the
  button again around the wider label, in the borderless style of the system. The menu of
  the window and the share link keep the style of the system, and take the area on their
  labels. A row is as high as its touch areas and keeps no margin over or under them, so the
  four rows of controls are 176 points high together. On a Mac neither modifier changes a
  view, and the rows keep their margins.

  Where the height is compact, on an iPhone held on its side, the picture and the controls
  stand side by side. The picture is at the leading side. The controls are a column 360
  points wide, which scrolls when its rows are taller than the screen. One layout holds the
  two and changes its direction (`AnyLayout`), and no branch chooses between two views. A
  turn moves the same views, so the tasks that open the window and read the player run on.
  The rows keep their state too, so an open list of events stays open.

  The clock of the playhead stands on one line. It shows the day and the time. Where the
  row lacks the room for both it draws them smaller, and where that lacks the room too it
  draws the time alone, which shrinks before it is cut. The row is narrow beside the
  picture, and under large text.

  To accessibility each thumbnail that has a time is a button named "Picture at" and that
  time, and a thumbnail without one is hidden. The timeline is one element whose value is
  the time at the playhead. It is adjusted through `Playback.step(_:)`, which seeks one
  step later or earlier from the playhead. A step is the span of one thumbnail: the window
  cut in `Thumbnails.count` parts. The place it asks for stays inside the window and goes
  through `seek(toWall:)`. So a step lands on an event within reach, and past a gap, as a
  touch on the timeline does. A place in a gap plays from the next recorded instant, which
  after a long gap is where the player stands. So does a place within five seconds of an
  event in the gap, since the seek goes to the event. A step judges each place by where
  `seek(toWall:)` lands for it. A step earlier that would play from no
  earlier place goes on a step at a time, to the start of the window at most. A player may
  stand outside the window, and its place is then taken at the nearer end of the window.
  `Playback.open()` reads the player once its window is ready, so `isPlaying` is true from
  then for a player that plays, with no wait for a reading of `follow()`. The button then
  offers a pause from the first drawing of a ready window.

  `PlaybackTests.swift` holds a step each way, each bound of the window, a step before the
  player has a place, a step outside a ready window, and the reading of a window that
  opens. It holds a step earlier from the first instant after a gap longer than a step,
  which goes on and does not stay. It holds the same step with an event in the gap within
  reach of the place it picks. It holds a step from a place far outside the window,
  where a difference of two times would leave the range of a time and end the process. A
  daemon that times a fragment so reaches it, since the check of a playlist asks only for
  one fragment inside the window. The rules were last broken by hand on 2026-12-12. A step
  outside a ready window is refused by `seek(toWall:)` too, so its test fails with the
  function absent alone. No test draws these views. §3.24 records the touch areas, the two
  columns, a turn under a recording that plays, the clock, and the names, by touch on a
  simulator. A step along the timeline by VoiceOver is **unverified** (§10).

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
- Moonfire NVR, `server/src/stream.rs`:
  <https://github.com/scottlamb/moonfire-nvr/blob/master/server/src/stream.rs>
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
- A camera vendor's paper, "Latency in live network video surveillance", read on 2026-11-30:
  <https://whitepapers.axis.com/en/latency-in-live-network-video-surveillance>
- WebRTC, `video/timing/jitter_estimator.cc` and the header of its Kalman filter of frame
  delay, read on 2026-11-30:
  <https://webrtc.googlesource.com/src/+/main/video/timing/jitter_estimator.cc>,
  <https://android.googlesource.com/platform/external/webrtc/+/ae4a832730/modules/video_coding/timing/frame_delay_delta_kalman_filter.h>
- WebRTC, "Playout Delay" header extension, read on 2026-11-30:
  <https://webrtc.googlesource.com/src/+/main/docs/native-code/rtp-hdrext/playout-delay/README.md>
- GStreamer, `rtspsrc` and `rtpjitterbuffer`, read on 2026-11-30:
  <https://gstreamer.freedesktop.org/documentation/rtsp/rtspsrc.html>,
  <https://gstreamer.freedesktop.org/documentation/rtpmanager/rtpjitterbuffer.html>
- go2rtc, `www/video-rtc.js`, read on 2026-11-30:
  <https://raw.githubusercontent.com/AlexxIT/go2rtc/master/www/video-rtc.js>
- Frigate, "Live View" and "Camera setup", read on 2026-11-30:
  <https://docs.frigate.video/configuration/live>,
  <https://docs.frigate.video/frigate/camera_setup>
- AMD, "GDR Intra Refresh" of the H.264/H.265 video codec unit guide (PG252), read on
  2026-11-30: <https://docs.amd.com/r/2020.2-English/pg252-vcu/GDR-Intra-Refresh>
- United States patent 11,323,729 B2, "Low latency video codec and transmission with
  parallel processing", whose first 100,000 characters were read on 2026-11-30:
  <https://patents.google.com/patent/US11323729B2/en>
- Apple, "URLSessionConfiguration.timeoutIntervalForRequest", "URLRequest.timeoutInterval",
  and "URLSessionWebSocketTask", read on 2026-12-07:
  <https://developer.apple.com/documentation/foundation/urlsessionconfiguration/timeoutintervalforrequest>,
  <https://developer.apple.com/documentation/foundation/urlrequest/timeoutinterval>,
  <https://developer.apple.com/documentation/foundation/urlsessionwebsockettask>
- Frigate, `MsePlayer.tsx`, read on 2026-12-07:
  <https://github.com/blakeblackshear/frigate/blob/dev/web/src/components/player/MsePlayer.tsx>
- MediaMTX, `serverconn.go`, read on 2026-12-07:
  <https://github.com/bluenviron/mediamtx/blob/main/internal/protocols/websocket/serverconn.go>
- hls.js, `config.ts`, read on 2026-12-07:
  <https://github.com/video-dev/hls.js/blob/master/src/config.ts>
- RFC 9110, "HTTP Semantics", §8.4 and §12.5.3, whose text is
  `docs/standards/ietf/rfc9110.txt`: <https://www.rfc-editor.org/rfc/rfc9110.txt>
- SwiftUI documentation, `Window` and `WindowGroup`, read on 2026-12-08:
  <https://developer.apple.com/documentation/swiftui/window>,
  <https://developer.apple.com/documentation/swiftui/windowgroup>
