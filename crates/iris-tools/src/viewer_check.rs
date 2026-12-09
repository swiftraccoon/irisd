//! `viewer-check`: the reads of the Linux viewer's transport against a
//! running daemon: its calls, its live feeds, and an export. Each answer passes
//! the check of `iris-client`, and each read prints a line of counts and
//! milliseconds. The environment names the daemon (`daemon.rs`), and neither
//! the origin nor the bearer is printed.

use std::env;
use std::fs::{self, DirBuilder, File};
use std::io::{self, Read as _, Seek as _, SeekFrom};
use std::os::unix::fs::DirBuilderExt as _;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use anyhow::Context as _;
use clap::Args as ClapArgs;
use iris_client::api::{ApiError, Camera, Rule, Window};
use iris_client::export_file;
use iris_client::live::{
    LiveDecoder, LiveItem, LiveMessage, LiveSink, MSG_FRAGMENT, MSG_INIT, SinkError,
};
use iris_client::origin::{ApiOrigin, OriginError, PlainHttp};
use iris_core::id::StreamKind;
use iris_core::time::WallUs;
use iris_mp4::decoder_config::DecoderConfig;
use iris_mp4::reader::{self, ScanOptions};
use iris_tls::ClientConfig;
use iris_transport::{Bearer, Client, Feed};
use tokio::runtime::Builder;
use tokio::signal::unix::SignalKind;
use tokio::sync::Notify;
use tokio_util::sync::CancellationToken;

use crate::{daemon, secret};

/// The window of the segments check: the ten minutes before the present.
const TEN_MINUTES: Duration = Duration::from_mins(10);
/// The window of the events check: the day before the present.
const ONE_DAY: Duration = Duration::from_hours(24);
/// The samples the live feed check waits for.
const LIVE_SAMPLES: usize = 30;
/// The seconds the live feed check waits for its samples.
const LIVE_SECONDS: Duration = Duration::from_secs(30);
/// The step's name in its messages.
const STEP: &str = "viewer-check";

/// Arguments of `viewer-check`.
#[derive(Debug, ClapArgs)]
pub struct Args {
    /// Allow a plain-HTTP origin that is not the loopback, as the viewer's
    /// option of the same name does.
    #[arg(long)]
    allow_insecure_http: bool,
    /// A CA file to trust besides the platform's roots, as the viewer's
    /// option of the same name.
    #[arg(long)]
    ca_file: Option<PathBuf>,
    /// After the checks, read each live feed of the camera for this many
    /// seconds and print the largest gap between two messages.
    #[arg(
        long = "live-gaps",
        value_name = "SECONDS",
        value_parser = clap::value_parser!(u64).range(1..)
    )]
    live_gaps_secs: Option<u64>,
}

/// The window of `length` before `now`: `[now - length, now)`.
///
/// # Errors
///
/// [`ApiError::Invalid`] with [`Rule::TimeRange`] when `length` does not fit
/// in microseconds or the subtraction overflows, and each refusal of
/// [`Window::try_new`].
fn before(now: WallUs, length: Duration) -> Result<Window, ApiError> {
    let micros =
        i64::try_from(length.as_micros()).map_err(|_| ApiError::Invalid(Rule::TimeRange))?;
    let from = now
        .get()
        .checked_sub(micros)
        .map(WallUs::new)
        .ok_or(ApiError::Invalid(Rule::TimeRange))?;
    Window::try_new(from, now)
}

/// The camera-list line: `count` cameras in `millis` milliseconds.
fn cameras_line(count: usize, millis: u128) -> String {
    format!("cameras: {count} in {millis} ms")
}

/// The segments line: `count` segments in the last ten minutes, in `millis`
/// milliseconds.
fn segments_line(count: usize, millis: u128) -> String {
    format!("segments: {count} in the last ten minutes, in {millis} ms")
}

/// The events line: `count` events in the last day, in `millis` milliseconds.
fn events_line(count: usize, millis: u128) -> String {
    format!("events: {count} in the last day, in {millis} ms")
}

/// The playlist line: `count` fragments in `millis` milliseconds.
fn playlist_line(count: usize, millis: u128) -> String {
    format!("playlist: {count} fragments in {millis} ms")
}

/// The keyframe line: `bytes` bytes in `millis` milliseconds.
fn keyframe_line(bytes: usize, millis: u128) -> String {
    format!("keyframe: {bytes} bytes in {millis} ms")
}

/// The words of a live feed of `kind`.
fn feed_name(kind: StreamKind) -> &'static str {
    match kind {
        StreamKind::Sub => "sub stream",
        StreamKind::Main => "main stream",
        StreamKind::Audio => "sound",
    }
}

/// What is wrong with `config` as the configuration of a feed of `kind`, or
/// nothing when it suits the kind. `DecoderConfig::parse` of `iris-mp4`
/// already refuses fewer than three parameter sets, an empty parameter set,
/// a short `AudioSpecificConfig`, no sample rate, and no channel.
fn configuration_fault(config: &DecoderConfig, kind: StreamKind) -> Option<&'static str> {
    match config {
        DecoderConfig::Hevc(hevc) => {
            if kind == StreamKind::Audio {
                Some("a picture where sound was asked for")
            } else if hevc.width() == 0 || hevc.height() == 0 {
                Some("a picture of no size")
            } else {
                None
            }
        }
        DecoderConfig::Aac(_) => {
            if kind == StreamKind::Audio {
                None
            } else {
                Some("sound where a picture was asked for")
            }
        }
        _ => Some("a configuration of an unknown kind"),
    }
}

/// What `config` holds, as the feed line says it.
fn configuration_words(config: &DecoderConfig) -> String {
    match config {
        DecoderConfig::Hevc(hevc) => format!(
            "HEVC {}x{}, {} parameter sets",
            hevc.width(),
            hevc.height(),
            hevc.parameter_sets().len()
        ),
        DecoderConfig::Aac(aac) => {
            format!("AAC {} Hz, {} channels", aac.sample_rate(), aac.channels())
        }
        _ => "an unknown configuration".to_string(),
    }
}

/// The pixels of the picture that `config` configures, or nothing for a sound.
/// Two `u16` fields multiply without overflow in `u32`.
fn pixels(config: &DecoderConfig) -> Option<u32> {
    if let DecoderConfig::Hevc(hevc) = config {
        Some(u32::from(hevc.width()) * u32::from(hevc.height()))
    } else {
        None
    }
}

/// Whether the picture of `main` is smaller than that of `sub`.
fn main_is_smaller(main: &DecoderConfig, sub: &DecoderConfig) -> bool {
    match (pixels(main), pixels(sub)) {
        (Some(main), Some(sub)) => main < sub,
        _ => false,
    }
}

/// The feed line of `kind`: `samples` samples in `millis` milliseconds, and
/// `words` of the configuration.
fn feed_line(kind: StreamKind, samples: usize, millis: u128, words: &str) -> String {
    format!(
        "feed: {samples} samples of the {} in {millis} ms, {words}",
        feed_name(kind)
    )
}

/// The gaps line: `messages` messages of `kind` in `seconds` seconds, the
/// largest gap in whole milliseconds, and the sessions counted.
fn gaps_line(
    kind: StreamKind,
    messages: u64,
    seconds: u64,
    largest: Duration,
    sessions: u64,
) -> String {
    let session = if sessions == 1 { "session" } else { "sessions" };
    let millis = largest.as_millis();
    format!(
        "gaps: {messages} messages of the {} in {seconds} s, the largest gap \
         {millis} ms, {sessions} {session}",
        feed_name(kind)
    )
}

/// The line of a camera without sound.
fn no_sound_line() -> &'static str {
    "the camera has no sound: no feed of it was asked for"
}

/// The kinds of live feeds the check reads: the sub stream, the main stream,
/// and the sound when `has_audio`.
fn feed_kinds(has_audio: bool) -> &'static [StreamKind] {
    if has_audio {
        &[StreamKind::Sub, StreamKind::Main, StreamKind::Audio]
    } else {
        &[StreamKind::Sub, StreamKind::Main]
    }
}

/// The export line: `bytes` bytes of one minute in `millis` milliseconds,
/// and the file whole.
fn export_line(bytes: u64, millis: u128) -> String {
    format!("export: {bytes} bytes of one minute in {millis} ms, and the file is whole")
}

/// The line of a run whose last segment does not hold the minute of the export.
fn export_skipped_line() -> &'static str {
    "the last segment does not hold the minute of the export: no export was asked for"
}

/// The line of a run that recorded nothing in the last ten minutes.
fn nothing_recorded_line() -> &'static str {
    concat!(
        "nothing was recorded in the last ten minutes: ",
        "no playlist and no keyframe were asked for"
    )
}

/// Which reads the final line names: no recording, a recording without an
/// export, and a recording with an export.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Outcome {
    /// The ten minutes recorded nothing.
    NothingRecorded,
    /// The ten minutes recorded something, and the export was skipped.
    RecordedNoExport,
    /// The ten minutes recorded something, and the export passed.
    RecordedWithExport,
}

/// The final line, naming the reads that passed, for `outcome`.
fn final_line(outcome: Outcome) -> &'static str {
    match outcome {
        Outcome::NothingRecorded => concat!(
            "viewer-check: the camera list, the segments, and the events ",
            "of the daemon passed the check"
        ),
        Outcome::RecordedNoExport => concat!(
            "viewer-check: the camera list, the segments, the events, the playlist, ",
            "a keyframe, and its live feeds of the daemon passed the check"
        ),
        Outcome::RecordedWithExport => concat!(
            "viewer-check: the camera list, the segments, the events, the playlist, ",
            "a keyframe, its live feeds, and an export of the daemon passed the check"
        ),
    }
}

/// The window of the export check: the minute that ends one minute before
/// `present`: `[present - 120 s, present - 60 s)`.
///
/// # Errors
///
/// [`ApiError::Invalid`] with [`Rule::TimeRange`] when a subtraction
/// overflows, and each refusal of [`Window::try_new`].
fn export_window(present: WallUs) -> Result<Window, ApiError> {
    let start = before(present, Duration::from_mins(2))?.from();
    let end = before(present, Duration::from_mins(1))?.from();
    Window::try_new(start, end)
}

/// Whether the export window is asked for: only when the last segment starts
/// at or before the window's start and ends at or after its end, so the
/// minute is recorded whole.
fn export_asked(start: WallUs, end: WallUs, window: Window) -> bool {
    start <= window.from() && end >= window.to()
}

/// The gaps between the messages of a live feed, as a sink notes them.
#[derive(Default)]
struct Gaps {
    /// The messages noted.
    messages: u64,
    /// The sessions begun.
    sessions: u64,
    /// The instant of the last message.
    last: Option<Instant>,
    /// The largest gap between two messages of one session.
    largest: Duration,
}

impl Gaps {
    /// A session began: the gap to the message before it is not counted.
    fn began(&mut self) {
        self.sessions += 1;
        self.last = None;
    }

    /// A message arrived at `at`.
    fn arrived(&mut self, at: Instant) {
        self.messages += 1;
        if let Some(last) = self.last {
            self.largest = self.largest.max(at.saturating_duration_since(last));
        }
        self.last = Some(at);
    }
}

/// The sink that notes the gaps between the messages of a live feed.
#[derive(Default)]
struct GapSink(Mutex<Gaps>);

impl LiveSink for GapSink {
    fn reset(&self) {
        self.0.lock().expect("the gaps").began();
    }

    fn push(&self, _message: LiveMessage<'_>) -> Result<(), SinkError> {
        self.0.lock().expect("the gaps").arrived(Instant::now());
        Ok(())
    }
}

/// What the sink holds under its lock: the decoder, the configuration of the
/// last init segment, and the samples counted since it.
#[derive(Default)]
struct Reading {
    decoder: LiveDecoder,
    configuration: Option<DecoderConfig>,
    samples: usize,
}

/// The sink of the live feed check: what it holds and the signal of each count.
#[derive(Default)]
struct LiveFeedSink {
    reading: Mutex<Reading>,
    signal: Notify,
}

impl LiveFeedSink {
    /// The samples counted since the last init segment.
    fn samples(&self) -> usize {
        self.reading.lock().expect("the reading").samples
    }

    /// The configuration of the last init segment.
    fn configuration(&self) -> Option<DecoderConfig> {
        self.reading
            .lock()
            .expect("the reading")
            .configuration
            .clone()
    }

    /// The configuration, once `count` samples have followed its init segment.
    fn configured_after(&self, count: usize) -> Option<DecoderConfig> {
        let reading = self.reading.lock().expect("the reading");
        if reading.samples >= count {
            reading.configuration.clone()
        } else {
            None
        }
    }
}

impl LiveSink for LiveFeedSink {
    fn reset(&self) {
        let mut reading = self.reading.lock().expect("the reading");
        reading.decoder.reset();
        reading.configuration = None;
        reading.samples = 0;
    }

    fn push(&self, message: LiveMessage<'_>) -> Result<(), SinkError> {
        let (kind, payload) = match message {
            LiveMessage::Init(payload) => (MSG_INIT, payload),
            LiveMessage::Fragment(payload) => (MSG_FRAGMENT, payload),
            _ => return Ok(()),
        };
        let mut bytes = Vec::with_capacity(payload.len() + 1);
        bytes.push(kind);
        bytes.extend_from_slice(payload);
        let mut reading = self.reading.lock().expect("the reading");
        // The Apple check counts only a sample, and drops a message refused as
        // `Dropped`. Here every refusal returns `Ok`, since the sink never
        // fails a push: the check alone ends the feed.
        match reading.decoder.decode(&bytes) {
            Ok(LiveItem::Config(config)) => {
                reading.configuration = Some(config);
                reading.samples = 0;
            }
            Ok(LiveItem::Sample(_)) => {
                reading.samples += 1;
                self.signal.notify_one();
            }
            _ => {}
        }
        Ok(())
    }
}

/// The directory of one run's export: removed at the end of a run, on a
/// failure, and on SIGINT or SIGTERM. A signal that cannot be caught, and a
/// panic in a build that aborts on a panic (the release profile of this
/// workspace), leave it.
struct ExportDirectory(PathBuf);

impl ExportDirectory {
    /// Creates a directory of random name under the system's temporary
    /// directory, private to its user.
    fn create() -> io::Result<Self> {
        let mut bytes = [0u8; 8];
        getrandom::fill(&mut bytes).map_err(io::Error::other)?;
        let name = format!("iris-viewer-check-{}", hex::encode(bytes));
        let path = env::temp_dir().join(name);
        DirBuilder::new().mode(0o700).create(&path)?;
        Ok(Self(path))
    }

    /// The directory's path.
    fn path(&self) -> &Path {
        &self.0
    }
}

impl Drop for ExportDirectory {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.0);
    }
}

/// Scans the export at `path` with CRC verification and no samples, and hands
/// its init segment and scan to the check of `iris_client::export_file`.
fn check_export(path: &Path) -> anyhow::Result<()> {
    let mut file = File::open(path)?;
    let options = ScanOptions {
        verify_crc: true,
        collect_samples: false,
    };
    let report = reader::scan(&file, options)?;
    let mut init = Vec::new();
    file.seek(SeekFrom::Start(0))?;
    file.take(u64::from(report.init_len))
        .read_to_end(&mut init)?;
    export_file::check(&init, &report)?;
    Ok(())
}

/// Runs a live feed of `feed.kind` into the sink until thirty samples arrive
/// or thirty seconds pass, prints its line with the configuration it read,
/// and ends the feed. The sink counts a sample only after the decoder has
/// decoded a configuration, so the check reads the stream's init segment.
async fn live_feed_check(feed: Feed) -> anyhow::Result<DecoderConfig> {
    let kind = feed.kind;
    let started = Instant::now();
    let sink = Arc::new(LiveFeedSink::default());
    let (events, _received) = async_channel::unbounded();
    let cancel = CancellationToken::new();
    // The tool installs no log subscriber, so nothing writes the handshake
    // that `is_sensitive_log_target` in `feed.rs` names.
    let running = tokio::spawn(feed.run(Arc::clone(&sink), events, cancel.clone()));
    let outcome = tokio::time::timeout(LIVE_SECONDS, async {
        loop {
            if let Some(configuration) = sink.configured_after(LIVE_SAMPLES) {
                return (started.elapsed().as_millis(), configuration);
            }
            sink.signal.notified().await;
        }
    })
    .await
    .ok();
    cancel.cancel();
    running
        .await
        .with_context(|| format!("{STEP}: the live feed"))?;
    let Some((millis, configuration)) = outcome else {
        if sink.configuration().is_none() {
            anyhow::bail!(
                "{STEP}: the live feed of the {} gave no configuration",
                feed_name(kind)
            );
        }
        anyhow::bail!(
            "{STEP}: the live feed of the {} gave {} samples in thirty seconds",
            feed_name(kind),
            sink.samples()
        );
    };
    if let Some(fault) = configuration_fault(&configuration, kind) {
        anyhow::bail!(
            "{STEP}: the live feed of the {} is wrong: {fault}",
            feed_name(kind)
        );
    }
    println!(
        "{}",
        feed_line(
            kind,
            LIVE_SAMPLES,
            millis,
            &configuration_words(&configuration)
        )
    );
    Ok(configuration)
}

/// Runs the live feed of `feed.kind` into a `GapSink` for `length`, prints the
/// gaps line, and ends the feed. The feed's own limit of silence stays in
/// force: a session that hears nothing for ten seconds fails, and the feed
/// connects again, which the line shows as a second session.
///
/// # Errors
///
/// When the feed fails, and when no message arrives in `length`.
async fn live_gaps_check(feed: Feed, length: Duration) -> anyhow::Result<()> {
    let kind = feed.kind;
    let sink = Arc::new(GapSink::default());
    let (events, _received) = async_channel::unbounded();
    let cancel = CancellationToken::new();
    // The tool installs no log subscriber, so nothing writes the handshake
    // that `is_sensitive_log_target` in `feed.rs` names.
    let running = tokio::spawn(feed.run(Arc::clone(&sink), events, cancel.clone()));
    tokio::time::sleep(length).await;
    cancel.cancel();
    running
        .await
        .with_context(|| format!("{STEP}: the live feed"))?;
    let gaps = sink.0.lock().expect("the gaps");
    if gaps.messages == 0 {
        anyhow::bail!(
            "{STEP}: the live feed of the {} gave no message in {} seconds",
            feed_name(kind),
            length.as_secs()
        );
    }
    println!(
        "{}",
        gaps_line(
            kind,
            gaps.messages,
            length.as_secs(),
            gaps.largest,
            gaps.sessions
        )
    );
    Ok(())
}

/// Runs the live feed of each kind `camera` has and keeps the configurations
/// of the sub stream and the main stream. It requires that the main picture
/// is not smaller, and names its sound when it has none.
async fn live_feeds(
    camera: &Camera,
    origin: ApiOrigin,
    token: Bearer,
    tls: Arc<ClientConfig>,
    live_gaps_secs: Option<u64>,
) -> anyhow::Result<()> {
    let mut sub = None;
    let mut main = None;
    for feed_kind in feed_kinds(camera.has_audio) {
        let feed = Feed {
            origin: origin.clone(),
            token: Some(token.clone()),
            camera: camera.id.clone(),
            kind: *feed_kind,
            tls: Arc::clone(&tls),
        };
        let configuration = live_feed_check(feed).await?;
        match *feed_kind {
            StreamKind::Sub => sub = Some(configuration),
            StreamKind::Main => main = Some(configuration),
            StreamKind::Audio => {}
        }
    }
    if let (Some(main), Some(sub)) = (&main, &sub)
        && main_is_smaller(main, sub)
    {
        anyhow::bail!(
            "{STEP}: the picture of the main stream is smaller than that of the sub stream"
        );
    }
    if !camera.has_audio {
        println!("{}", no_sound_line());
    }
    if let Some(seconds) = live_gaps_secs {
        let length = Duration::from_secs(seconds);
        for feed_kind in feed_kinds(camera.has_audio) {
            let feed = Feed {
                origin: origin.clone(),
                token: Some(token.clone()),
                camera: camera.id.clone(),
                kind: *feed_kind,
                tls: Arc::clone(&tls),
            };
            live_gaps_check(feed, length).await?;
        }
    }
    Ok(())
}

/// Runs the calls of the viewer on `client` at `present`, printing each line
/// and the final line; the first failure ends the run.
async fn checks(
    client: &Client,
    present: WallUs,
    origin: ApiOrigin,
    token: Bearer,
    tls: Arc<ClientConfig>,
    live_gaps_secs: Option<u64>,
) -> anyhow::Result<()> {
    let started = Instant::now();
    let cameras = client
        .cameras()
        .await
        .with_context(|| format!("{STEP}: the camera list"))?;
    let millis = started.elapsed().as_millis();
    let Some(first) = cameras.first() else {
        anyhow::bail!("{STEP}: the daemon lists no camera");
    };
    println!("{}", cameras_line(cameras.len(), millis));
    let camera = first.id.clone();
    let kind = StreamKind::Main;

    let started = Instant::now();
    let ten = before(present, TEN_MINUTES).with_context(|| format!("{STEP}: the segments"))?;
    let segments = client
        .segments(&camera, kind, ten)
        .await
        .with_context(|| format!("{STEP}: the segments"))?;
    println!(
        "{}",
        segments_line(segments.len(), started.elapsed().as_millis())
    );

    let started = Instant::now();
    let day = before(present, ONE_DAY).with_context(|| format!("{STEP}: the events"))?;
    let events = client
        .events(&camera, day)
        .await
        .with_context(|| format!("{STEP}: the events"))?;
    println!(
        "{}",
        events_line(events.len(), started.elapsed().as_millis())
    );

    let Some(last) = segments.last() else {
        println!("{}", nothing_recorded_line());
        println!("{}", final_line(Outcome::NothingRecorded));
        return Ok(());
    };
    let started = Instant::now();
    let playlist = client
        .vod_playlist(&camera, kind, ten)
        .await
        .with_context(|| format!("{STEP}: the playlist"))?;
    println!(
        "{}",
        playlist_line(playlist.fragments().len(), started.elapsed().as_millis())
    );

    let started = Instant::now();
    let at = last.start;
    let keyframe = client
        .keyframe(&camera, kind, at)
        .await
        .with_context(|| format!("{STEP}: the keyframe"))?;
    let Some(bytes) = keyframe else {
        anyhow::bail!("{STEP}: the daemon holds no keyframe at the start of a segment it lists");
    };
    if bytes.is_empty() {
        anyhow::bail!("{STEP}: the daemon holds no keyframe at the start of a segment it lists");
    }
    println!(
        "{}",
        keyframe_line(bytes.len(), started.elapsed().as_millis())
    );

    live_feeds(first, origin, token, tls, live_gaps_secs).await?;

    let window = export_window(present).with_context(|| format!("{STEP}: the export"))?;
    let outcome = if export_asked(last.start, last.end, window) {
        let started = Instant::now();
        let directory = ExportDirectory::create().with_context(|| format!("{STEP}: the export"))?;
        let path = directory.path().join("export.mp4");
        let bytes = client
            .export(&camera, StreamKind::Main, window, &path, |_| {})
            .await
            .with_context(|| format!("{STEP}: the export"))?;
        let length = fs::metadata(&path)
            .with_context(|| format!("{STEP}: the export"))?
            .len();
        if bytes != length {
            anyhow::bail!("{STEP}: the export reported {bytes} bytes and its file holds {length}");
        }
        check_export(&path).with_context(|| format!("{STEP}: the export"))?;
        println!("{}", export_line(bytes, started.elapsed().as_millis()));
        Outcome::RecordedWithExport
    } else {
        println!("{}", export_skipped_line());
        Outcome::RecordedNoExport
    };
    println!("{}", final_line(outcome));
    Ok(())
}

/// Waits for SIGINT or SIGTERM.
async fn interrupted() -> io::Result<()> {
    let mut interrupt = tokio::signal::unix::signal(SignalKind::interrupt())?;
    let mut terminate = tokio::signal::unix::signal(SignalKind::terminate())?;
    tokio::select! {
        _ = interrupt.recv() => Ok(()),
        _ = terminate.recv() => Ok(()),
    }
}

/// The origin that `api` names under `plain_http`, or why it is refused, in
/// words that hold no part of `api`.
fn origin_of(api: &str, plain_http: PlainHttp) -> anyhow::Result<ApiOrigin> {
    match ApiOrigin::parse(api, plain_http) {
        Ok(origin) => Ok(origin),
        Err(OriginError::PlainHttp { .. }) => Err(anyhow::anyhow!(concat!(
            "refusing plain HTTP to the host that IRISD_API names: ",
            "the bearer token and video would cross the network unencrypted"
        ))),
        Err(other) => Err(other.into()),
    }
}

/// Runs the checks of the Linux viewer's transport against the daemon that
/// `IRISD_API` and `IRISD_TOKEN` name: the calls, the live feeds, and the
/// export, printing a line of counts, bytes, and milliseconds for each.
///
/// # Errors
///
/// When `IRISD_API` or `IRISD_TOKEN` is missing or unusable, when the TLS
/// trust configuration fails, when the runtime cannot start, when a signal
/// fails or interrupts the run, or when a check fails.
pub fn run(args: &Args) -> anyhow::Result<()> {
    let set = |name: &str| env::var_os(name).is_some_and(|value| !value.is_empty());
    if let Some(advice) = daemon::missing(set) {
        anyhow::bail!("{STEP}: {advice}");
    }
    let api = secret::from_env("IRISD_API")
        .map_err(anyhow::Error::msg)
        .with_context(|| format!("{STEP}: the origin"))?;
    let token = secret::from_env("IRISD_TOKEN")
        .map_err(anyhow::Error::msg)
        .with_context(|| format!("{STEP}: the bearer"))?;
    let plain_http = if args.allow_insecure_http {
        PlainHttp::Anywhere
    } else {
        PlainHttp::LoopbackOnly
    };
    let origin = origin_of(&api, plain_http).with_context(|| format!("{STEP}: the origin"))?;
    let bearer = Bearer::try_new(token.trim()).with_context(|| format!("{STEP}: the bearer"))?;
    let tls = iris_tls::client_config(args.ca_file.as_deref())
        .with_context(|| format!("{STEP}: the TLS trust configuration"))?;
    let client = Client::new(
        origin.clone(),
        Some(bearer.clone()),
        Arc::unwrap_or_clone(tls.clone()),
    );
    Builder::new_current_thread()
        .enable_all()
        .build()?
        .block_on(async {
            tokio::select! {
                biased;
                signal = interrupted() => {
                    signal.with_context(|| format!("{STEP}: the signals"))?;
                    anyhow::bail!("{STEP}: interrupted")
                }
                result = checks(
                    &client,
                    WallUs::now(),
                    origin,
                    bearer,
                    tls,
                    args.live_gaps_secs,
                ) => result,
            }
        })
}

#[cfg(test)]
mod tests {
    use std::slice;

    use clap::Parser;
    use iris_client::live::live_message;
    use iris_mp4::boxes::BoxWriter;
    use iris_mp4::decoder_config::DecoderConfig;
    use iris_mp4::fragment::{FragmentHeader, Sample, encode_fragment};
    use iris_mp4::init::{SampleEntry, build_init_segment};

    use super::*;

    /// The init message of an AAC-LC stream at 64 kHz in one channel.
    fn init_message() -> Vec<u8> {
        let mut w = BoxWriter::default();
        let mp4a = w.begin(b"mp4a");
        w.zeros(6);
        w.u16(1); // data_reference_index
        w.zeros(8);
        w.u16(1); // channelcount
        w.u16(16); // samplesize
        w.zeros(4);
        w.u32(64_000 << 16); // samplerate
        let esds = w.begin_full(b"esds", 0, 0);
        w.bytes(&[0x03, 22, 0, 1, 0]); // ES_Descriptor: ES_ID 1, no flags
        w.bytes(&[0x04, 17, 0x40, 0x15]); // DecoderConfigDescriptor: MPEG-4 audio
        w.zeros(11); // bufferSizeDB, maxBitrate, avgBitrate
        w.bytes(&[0x05, 2, 0x11, 0x08]); // DecoderSpecificInfo
        w.end(esds);
        w.end(mp4a);
        let entry = SampleEntry::audio(w.into_bytes(), "mp4a.40.2".into());
        let mut message = vec![MSG_INIT];
        message.extend_from_slice(&build_init_segment(&entry));
        message
    }

    /// The message of one audio frame, as the daemon builds it.
    fn fragment_message() -> Vec<u8> {
        let frame = Sample {
            data: vec![0x21; 300].into(),
            duration: 1440,
            is_sync: true,
        };
        let header = FragmentHeader {
            sequence: 1,
            decode_time: 90_000,
            wall: WallUs::new(0),
        };
        let encoded =
            encode_fragment(&header, slice::from_ref(&frame)).expect("the fixture encodes");
        let mut message = vec![MSG_FRAGMENT];
        message.extend_from_slice(&encoded.prefix);
        message.extend_from_slice(&frame.data);
        message.extend_from_slice(&encoded.trailer);
        message
    }

    /// The init message of an HEVC stream of `width` by `height` with a VPS, an
    /// SPS, and a PPS, each a two-byte NAL unit header and a byte.
    fn hevc_init_message(width: u16, height: u16) -> Vec<u8> {
        let mut w = BoxWriter::default();
        let entry = w.begin(b"hvc1");
        w.zeros(6);
        w.u16(1); // data_reference_index
        w.zeros(16);
        w.u16(width);
        w.u16(height);
        w.zeros(50);
        let hvcc = w.begin(b"hvcC");
        w.u8(1); // configurationVersion
        w.zeros(20);
        w.u8(0x0f); // lengthSizeMinusOne: four-byte NAL lengths
        w.u8(3); // numOfArrays
        for nal_type in [32, 33, 34] {
            w.bytes(&[0x80 | nal_type, 0, 1, 0, 3, nal_type << 1, 1, 0]);
        }
        w.end(hvcc);
        w.end(entry);
        let entry = SampleEntry::new(w.into_bytes(), "hvc1.1.6.L120.90".into(), width, height);
        let mut message = vec![MSG_INIT];
        message.extend_from_slice(&build_init_segment(&entry));
        message
    }

    /// The configuration of the HEVC init message of `width` by `height`.
    fn hevc_configuration(width: u16, height: u16) -> DecoderConfig {
        let message = hevc_init_message(width, height);
        DecoderConfig::parse(&message[1..]).expect("the HEVC fixture parses")
    }

    /// The configuration of the AAC init message at 64 kHz in one channel.
    fn aac_configuration() -> DecoderConfig {
        let message = init_message();
        DecoderConfig::parse(&message[1..]).expect("the AAC fixture parses")
    }

    /// The export window of the present used by the tests.
    fn a_window() -> Window {
        export_window(WallUs::new(1_700_000_000_000)).expect("the export window")
    }

    /// Pushes `message` into `sink` as the feed pushes one.
    fn push<S: LiveSink>(sink: &S, message: &[u8]) -> Result<(), SinkError> {
        sink.push(live_message(message).expect("a live message"))
    }

    #[test]
    fn a_window_before_a_time_ends_at_that_time() {
        let present = WallUs::new(1_700_000_000_000);
        let window = before(present, Duration::from_secs(600)).expect("a ten-minute window");
        assert_eq!(window.to(), present);
    }

    #[test]
    fn a_window_before_a_time_is_as_long_as_asked() {
        let window = before(WallUs::new(1_700_000_000_000), Duration::from_secs(600))
            .expect("a ten-minute window");
        assert_eq!(window.to().micros_since(window.from()), 600_000_000);
    }

    #[test]
    fn a_window_that_begins_before_the_epoch_is_refused() {
        let refused = before(WallUs::new(0), Duration::from_hours(192));
        assert!(
            matches!(refused, Err(ApiError::Invalid(Rule::TimeRangeTooLong))),
            "{refused:?}"
        );
    }

    #[test]
    fn the_export_window_ends_a_minute_before_the_present() {
        let present = WallUs::new(1_700_000_000_000);
        let window = export_window(present).expect("the export window");
        assert_eq!(window.to(), WallUs::new(present.get() - 60_000_000));
    }

    #[test]
    fn the_export_window_is_a_minute_long() {
        let window = a_window();
        assert_eq!(window.to().micros_since(window.from()), 60_000_000);
    }

    #[test]
    fn the_export_is_asked_for_at_the_start_of_the_window() {
        let window = a_window();
        assert!(
            export_asked(window.from(), window.to(), window),
            "a segment at the window's start asks for the export"
        );
    }

    #[test]
    fn the_export_is_asked_for_before_the_start_of_the_window() {
        let window = a_window();
        assert!(
            export_asked(WallUs::new(window.from().get() - 1), window.to(), window),
            "a segment before the window's start asks for the export"
        );
    }

    #[test]
    fn the_export_is_not_asked_for_after_the_start_of_the_window() {
        let window = a_window();
        assert!(
            !export_asked(WallUs::new(window.from().get() + 1), window.to(), window),
            "a segment after the window's start skips the export"
        );
    }

    #[test]
    fn the_export_is_not_asked_for_when_the_last_segment_ends_inside_the_window() {
        let window = a_window();
        assert!(
            !export_asked(window.from(), WallUs::new(window.to().get() - 1), window),
            "a segment that ends inside the window skips the export"
        );
    }

    #[test]
    fn the_export_is_asked_for_when_the_last_segment_ends_at_the_end_of_the_window() {
        let window = a_window();
        assert!(
            export_asked(window.from(), window.to(), window),
            "a segment that ends at the window's end asks for the export"
        );
    }

    #[test]
    fn the_cameras_line_holds_its_count_in_milliseconds() {
        assert_eq!(cameras_line(3, 12), "cameras: 3 in 12 ms");
    }

    #[test]
    fn the_segments_line_holds_its_count_in_milliseconds() {
        assert_eq!(
            segments_line(2, 7),
            "segments: 2 in the last ten minutes, in 7 ms"
        );
    }

    #[test]
    fn the_events_line_holds_its_count_in_milliseconds() {
        assert_eq!(events_line(4, 9), "events: 4 in the last day, in 9 ms");
    }

    #[test]
    fn the_playlist_line_holds_its_count_in_milliseconds() {
        assert_eq!(playlist_line(5, 3), "playlist: 5 fragments in 3 ms");
    }

    #[test]
    fn the_keyframe_line_holds_its_bytes_in_milliseconds() {
        assert_eq!(keyframe_line(42, 1), "keyframe: 42 bytes in 1 ms");
    }

    #[test]
    fn the_feed_line_of_the_sub_stream_holds_its_samples_in_milliseconds() {
        assert_eq!(
            feed_line(StreamKind::Sub, 30, 12, "HEVC 1920x1080, 3 parameter sets"),
            "feed: 30 samples of the sub stream in 12 ms, HEVC 1920x1080, 3 parameter sets"
        );
    }

    #[test]
    fn the_name_of_the_sub_stream_is_the_sub_stream() {
        assert_eq!(feed_name(StreamKind::Sub), "sub stream");
    }

    #[test]
    fn the_name_of_the_main_stream_is_the_main_stream() {
        assert_eq!(feed_name(StreamKind::Main), "main stream");
    }

    #[test]
    fn the_name_of_the_sound_is_the_sound() {
        assert_eq!(feed_name(StreamKind::Audio), "sound");
    }

    #[test]
    fn the_line_of_a_camera_without_sound_names_no_feed() {
        assert_eq!(
            no_sound_line(),
            "the camera has no sound: no feed of it was asked for"
        );
    }

    #[test]
    fn a_camera_with_sound_asks_for_three_feeds() {
        assert_eq!(
            feed_kinds(true),
            &[StreamKind::Sub, StreamKind::Main, StreamKind::Audio][..]
        );
    }

    #[test]
    fn a_camera_without_sound_asks_for_two_feeds() {
        assert_eq!(feed_kinds(false), &[StreamKind::Sub, StreamKind::Main][..]);
    }

    #[test]
    fn the_export_line_holds_its_bytes_in_milliseconds() {
        assert_eq!(
            export_line(1_234, 7),
            "export: 1234 bytes of one minute in 7 ms, and the file is whole"
        );
    }

    #[test]
    fn the_line_of_a_skipped_export_names_the_minute() {
        assert_eq!(
            export_skipped_line(),
            "the last segment does not hold the minute of the export: no export was asked for"
        );
    }

    #[test]
    fn the_line_of_a_run_without_a_recording_names_no_playlist() {
        assert_eq!(
            nothing_recorded_line(),
            "nothing was recorded in the last ten minutes: \
             no playlist and no keyframe were asked for"
        );
    }

    #[test]
    fn the_final_line_with_a_recording_without_an_export_names_six_things() {
        assert_eq!(
            final_line(Outcome::RecordedNoExport),
            "viewer-check: the camera list, the segments, the events, the playlist, \
             a keyframe, and its live feeds of the daemon passed the check"
        );
    }

    #[test]
    fn the_final_line_with_a_recording_with_an_export_names_seven_things() {
        assert_eq!(
            final_line(Outcome::RecordedWithExport),
            "viewer-check: the camera list, the segments, the events, the playlist, \
             a keyframe, its live feeds, and an export of the daemon passed the check"
        );
    }

    #[test]
    fn the_final_line_without_a_recording_names_three_things() {
        assert_eq!(
            final_line(Outcome::NothingRecorded),
            "viewer-check: the camera list, the segments, and the events \
             of the daemon passed the check"
        );
    }

    #[test]
    fn a_sample_after_its_configuration_is_counted() {
        let sink = LiveFeedSink::default();
        push(&sink, &init_message()).expect("the sink takes the init segment");
        push(&sink, &fragment_message()).expect("the sink takes the fragment");
        assert_eq!(sink.samples(), 1);
    }

    #[test]
    fn a_message_before_a_configuration_is_not_counted() {
        let sink = LiveFeedSink::default();
        push(&sink, &fragment_message())
            .expect("the sink takes the fragment without a configuration");
        assert_eq!(sink.samples(), 0);
    }

    #[test]
    fn reset_makes_the_sink_await_a_configuration_again() {
        let sink = LiveFeedSink::default();
        push(&sink, &init_message()).expect("the sink takes the init segment");
        push(&sink, &fragment_message()).expect("the sink takes the fragment");
        assert_eq!(sink.samples(), 1);
        sink.reset();
        push(&sink, &init_message()).expect("the sink takes the init segment after the reset");
        push(&sink, &fragment_message()).expect("the sink takes the fragment after the reset");
        assert_eq!(sink.samples(), 1);
    }

    #[test]
    fn a_second_init_segment_restarts_the_count() {
        let sink = LiveFeedSink::default();
        push(&sink, &init_message()).expect("the sink takes the init segment");
        push(&sink, &fragment_message()).expect("the sink takes the fragment");
        assert_eq!(sink.samples(), 1);
        push(&sink, &hevc_init_message(1920, 1080))
            .expect("the sink takes the second init segment");
        assert_eq!(sink.samples(), 0);
    }

    #[test]
    fn a_second_init_segment_gives_its_configuration() {
        let sink = LiveFeedSink::default();
        push(&sink, &init_message()).expect("the sink takes the init segment");
        push(&sink, &fragment_message()).expect("the sink takes the fragment");
        push(&sink, &hevc_init_message(1920, 1080))
            .expect("the sink takes the second init segment");
        assert_eq!(sink.configuration(), Some(hevc_configuration(1920, 1080)));
    }

    #[test]
    fn a_reset_restarts_the_count() {
        let sink = LiveFeedSink::default();
        push(&sink, &init_message()).expect("the sink takes the init segment");
        push(&sink, &fragment_message()).expect("the sink takes the fragment");
        assert_eq!(sink.samples(), 1);
        sink.reset();
        assert_eq!(sink.samples(), 0);
    }

    #[test]
    fn the_configuration_waits_for_its_samples() {
        let sink = LiveFeedSink::default();
        push(&sink, &init_message()).expect("the sink takes the init segment");
        push(&sink, &fragment_message()).expect("the sink takes the fragment");
        assert_eq!(sink.configured_after(2), None);
        push(&sink, &fragment_message()).expect("the sink takes the second fragment");
        assert_eq!(sink.configured_after(2), Some(aac_configuration()));
    }

    #[test]
    fn samples_before_a_second_init_segment_do_not_count_for_it() {
        let sink = LiveFeedSink::default();
        push(&sink, &init_message()).expect("the sink takes the init segment");
        push(&sink, &fragment_message()).expect("the sink takes the fragment");
        push(&sink, &fragment_message()).expect("the sink takes the second fragment");
        push(&sink, &hevc_init_message(1920, 1080))
            .expect("the sink takes the second init segment");
        push(&sink, &fragment_message()).expect("the sink takes the fragment after it");
        assert_eq!(sink.configured_after(2), None);
    }

    #[test]
    fn a_directory_made_by_the_guard_is_removed_when_it_drops() {
        let directory = ExportDirectory::create().expect("a run directory");
        let file = directory.path().join("export.mp4");
        fs::write(&file, b"bytes").expect("a file in the directory");
        let path = directory.path().to_path_buf();
        drop(directory);
        assert!(!path.exists());
        assert!(!file.exists());
    }

    #[test]
    fn a_directory_made_by_the_guard_is_private_to_its_user() {
        use std::os::unix::fs::PermissionsExt as _;

        let directory = ExportDirectory::create().expect("a run directory");
        let mode = fs::metadata(directory.path())
            .expect("the directory's metadata")
            .permissions()
            .mode();
        assert_eq!(mode & 0o777, 0o700, "{mode:o}");
        drop(directory);
    }

    #[test]
    fn a_file_that_is_no_export_is_refused() {
        let directory = ExportDirectory::create().expect("a run directory");
        let file = directory.path().join("export.mp4");
        fs::write(&file, b"hello").expect("a file in the directory");
        assert!(check_export(&file).is_err());
    }

    #[test]
    fn a_file_that_is_absent_is_refused() {
        let directory = ExportDirectory::create().expect("a run directory");
        let file = directory.path().join("export.mp4");
        assert!(check_export(&file).is_err());
    }

    #[test]
    fn a_picture_configuration_suits_the_main_stream() {
        let config = hevc_configuration(1920, 1080);
        assert_eq!(configuration_fault(&config, StreamKind::Main), None);
    }

    #[test]
    fn a_picture_configuration_suits_the_sub_stream() {
        let config = hevc_configuration(1920, 1080);
        assert_eq!(configuration_fault(&config, StreamKind::Sub), None);
    }

    #[test]
    fn a_sound_configuration_suits_the_sound() {
        let config = aac_configuration();
        assert_eq!(configuration_fault(&config, StreamKind::Audio), None);
    }

    #[test]
    fn a_picture_of_no_size_is_a_fault() {
        let config = hevc_configuration(0, 1080);
        assert_eq!(
            configuration_fault(&config, StreamKind::Main),
            Some("a picture of no size")
        );
    }

    #[test]
    fn a_sound_configuration_is_a_fault_for_a_picture() {
        let config = aac_configuration();
        assert_eq!(
            configuration_fault(&config, StreamKind::Main),
            Some("sound where a picture was asked for")
        );
    }

    #[test]
    fn a_picture_configuration_is_a_fault_for_sound() {
        let config = hevc_configuration(1920, 1080);
        assert_eq!(
            configuration_fault(&config, StreamKind::Audio),
            Some("a picture where sound was asked for")
        );
    }

    #[test]
    fn the_words_of_a_picture_configuration_are_exact() {
        let config = hevc_configuration(1920, 1080);
        assert_eq!(
            configuration_words(&config),
            "HEVC 1920x1080, 3 parameter sets"
        );
    }

    #[test]
    fn the_words_of_a_sound_configuration_are_exact() {
        let config = aac_configuration();
        assert_eq!(configuration_words(&config), "AAC 64000 Hz, 1 channels");
    }

    #[test]
    fn the_pixels_of_a_picture_are_its_width_times_its_height() {
        let config = hevc_configuration(1920, 1080);
        assert_eq!(pixels(&config), Some(2_073_600));
    }

    #[test]
    fn a_sound_has_no_pixels() {
        let config = aac_configuration();
        assert_eq!(pixels(&config), None);
    }

    #[test]
    fn a_main_picture_smaller_than_the_sub_picture_is_smaller() {
        let main = hevc_configuration(1280, 720);
        let sub = hevc_configuration(1920, 1080);
        assert!(main_is_smaller(&main, &sub));
    }

    #[test]
    fn a_main_picture_equal_to_the_sub_picture_is_not_smaller() {
        let main = hevc_configuration(1920, 1080);
        let sub = hevc_configuration(1920, 1080);
        assert!(!main_is_smaller(&main, &sub));
    }

    #[test]
    fn the_sink_gives_the_configuration_of_its_init_segment() {
        let sink = LiveFeedSink::default();
        push(&sink, &init_message()).expect("the sink takes the init segment");
        let expected = DecoderConfig::parse(&init_message()[1..]).expect("the AAC fixture parses");
        assert_eq!(sink.configuration(), Some(expected));
    }

    #[test]
    fn the_sink_gives_no_configuration_before_an_init_segment() {
        let sink = LiveFeedSink::default();
        push(&sink, &fragment_message()).expect("the sink takes the fragment");
        assert_eq!(sink.configuration(), None);
    }

    #[test]
    fn a_reset_clears_the_configuration() {
        let sink = LiveFeedSink::default();
        push(&sink, &init_message()).expect("the sink takes the init segment");
        assert!(sink.configuration().is_some());
        sink.reset();
        assert_eq!(sink.configuration(), None);
    }

    #[test]
    fn the_feed_line_holds_the_words_of_the_configuration() {
        assert_eq!(
            feed_line(StreamKind::Audio, 30, 5, "AAC 64000 Hz, 1 channels"),
            "feed: 30 samples of the sound in 5 ms, AAC 64000 Hz, 1 channels"
        );
    }

    #[test]
    fn the_first_message_of_a_session_has_no_gap() {
        let start = Instant::now();
        let mut gaps = Gaps::default();
        gaps.arrived(start);
        assert_eq!(gaps.messages, 1);
        assert_eq!(gaps.largest, Duration::ZERO);
    }

    #[test]
    fn the_largest_gap_is_kept() {
        let start = Instant::now();
        let mut gaps = Gaps::default();
        for millis in [0, 40, 500, 540] {
            gaps.arrived(start + Duration::from_millis(millis));
        }
        assert_eq!(gaps.messages, 4);
        assert_eq!(gaps.largest, Duration::from_millis(460));
    }

    #[test]
    fn a_gap_across_two_sessions_is_not_counted() {
        let start = Instant::now();
        let mut gaps = Gaps::default();
        gaps.arrived(start);
        gaps.began();
        gaps.arrived(start + Duration::from_millis(9000));
        assert_eq!(gaps.sessions, 1, "every began is counted, the first too");
        assert_eq!(gaps.messages, 2);
        assert_eq!(gaps.largest, Duration::ZERO);
    }

    #[test]
    fn a_message_noted_before_the_last_one_makes_no_gap() {
        let start = Instant::now();
        let mut gaps = Gaps::default();
        gaps.arrived(start);
        gaps.arrived(start + Duration::from_millis(500));
        gaps.arrived(start + Duration::from_millis(100));
        assert_eq!(gaps.messages, 3);
        assert_eq!(gaps.largest, Duration::from_millis(500));
    }

    #[test]
    fn the_gap_sink_counts_an_init_segment_as_a_message() {
        let sink = GapSink::default();
        sink.reset();
        push(&sink, &init_message()).expect("the sink takes the init segment");
        let gaps = sink.0.lock().expect("the gaps");
        assert_eq!(gaps.messages, 1);
        assert_eq!(gaps.sessions, 1);
    }

    #[test]
    fn the_gap_sink_counts_a_fragment_as_a_message() {
        let sink = GapSink::default();
        sink.reset();
        push(&sink, &fragment_message()).expect("the sink takes the fragment");
        let gaps = sink.0.lock().expect("the gaps");
        assert_eq!(gaps.messages, 1);
        assert_eq!(gaps.sessions, 1);
    }

    #[test]
    fn the_gaps_line_holds_its_messages_with_its_largest_gap() {
        assert_eq!(
            gaps_line(StreamKind::Sub, 1500, 60, Duration::from_millis(68), 1),
            "gaps: 1500 messages of the sub stream in 60 s, the largest gap 68 ms, 1 session"
        );
    }

    #[test]
    fn the_gaps_line_names_two_sessions_in_the_plural() {
        assert_eq!(
            gaps_line(StreamKind::Main, 900, 60, Duration::from_millis(120), 2),
            "gaps: 900 messages of the main stream in 60 s, the largest gap 120 ms, 2 sessions"
        );
    }

    #[derive(Parser)]
    struct Probe {
        #[command(flatten)]
        args: Args,
    }

    #[test]
    fn the_option_of_gaps_takes_seconds() {
        let probe = Probe::try_parse_from(["viewer-check", "--live-gaps", "60"])
            .expect("the option parses");
        assert_eq!(probe.args.live_gaps_secs, Some(60));
    }

    #[test]
    fn the_option_of_gaps_refuses_zero() {
        let Err(error) = Probe::try_parse_from(["viewer-check", "--live-gaps", "0"]) else {
            panic!("zero is parsed");
        };
        assert!(error.to_string().contains("live-gaps"), "{error}");
    }

    /// The whole text of `error`: the chain of `anyhow`, then its `Debug`.
    fn whole_text(error: &anyhow::Error) -> String {
        format!("{error:#} {error:?}")
    }

    #[test]
    fn a_refused_plain_http_origin_is_not_named() {
        let error = origin_of("http://192.0.2.1:8080", PlainHttp::LoopbackOnly).unwrap_err();
        let text = whole_text(&error);
        assert!(
            text.contains("refusing plain HTTP to the host that IRISD_API names"),
            "{text}"
        );
        assert!(!text.contains("192.0.2.1"), "{text}");
        assert!(!text.contains("8080"), "{text}");
    }

    #[test]
    fn no_refusal_of_an_origin_holds_a_part_of_it() {
        for api in [
            "ftp://sentinel-host.example",
            "https://user@sentinel-host.example",
            "https://sentinel-host.example/path",
            "http://sentinel-host.example:8080",
            "http://sentinel host.example",
            "sentinel-host.example:8443",
        ] {
            let error = origin_of(api, PlainHttp::LoopbackOnly).unwrap_err();
            let text = whole_text(&error);
            assert!(!text.contains("sentinel"), "{api}: {text}");
        }
    }

    #[test]
    fn an_origin_that_does_not_parse_keeps_its_reason() {
        let error = origin_of("http://sentinel host.example", PlainHttp::LoopbackOnly).unwrap_err();
        let text = whole_text(&error);
        assert!(text.contains("the API URL does not parse"), "{text}");
        assert!(error.source().is_some(), "{text}");
    }

    #[test]
    fn an_origin_that_parses_is_given() {
        let origin = origin_of("https://nvr.example:8443", PlainHttp::LoopbackOnly)
            .expect("the origin parses");
        assert_eq!(origin.url().as_str(), "https://nvr.example:8443/");
    }

    #[test]
    fn a_plain_http_origin_is_given_where_it_is_allowed() {
        let origin =
            origin_of("http://192.0.2.1:8080", PlainHttp::Anywhere).expect("plain HTTP is allowed");
        assert_eq!(origin.url().as_str(), "http://192.0.2.1:8080/");
    }
}
