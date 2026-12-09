//! The Linux viewer's transport against the daemon end to end: it lists the
//! camera and polls the segments of its main stream until they hold three
//! seconds. It reads the events, the playlist, and a keyframe, runs a live
//! feed into the live decoder, and downloads an export that scans and checks
//! whole. It stops the daemon on SIGTERM with success. Every answer of the
//! daemon's own serving code passes the checks of `iris-client`, on every run
//! of the tests, with no camera and no daemon that someone started.

#![expect(
    clippy::unwrap_used,
    reason = "a helper of a test fails as the test does, by panicking"
)]

use std::fs::{self, File};
use std::io::{Read as _, Seek as _, SeekFrom};
use std::net::{SocketAddr, TcpListener};
use std::os::unix::net::UnixDatagram;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::thread;
use std::time::{Duration, Instant};

use iris_catalog::CatalogHandle;
use iris_client::api::{ApiError, Call, EventId, NewCamera, Retention, StreamUrlsRequest, Window};
use iris_client::export_file;
use iris_client::live::{
    FeedEvent, LiveDecoder, LiveItem, LiveMessage, LiveSink, MSG_FRAGMENT, MSG_INIT, SinkError,
};
use iris_client::origin::{ApiOrigin, PlainHttp};
use iris_core::event::{Event, EventKind, EventSource, EventState};
use iris_core::id::{CameraId, StreamKind};
use iris_core::time::WallUs;
use iris_ingest::live::RECENT_AGE;
use iris_mp4::reader::{self, ScanOptions};
use iris_replay::media::{Media, Ticks};
use iris_replay::rtsp::MountName;
use iris_replay::server::{Mounts, Options, Server};
use iris_replay::synth::{self, Plan};
use iris_transport::{Bearer, Client, ClientError, Feed};
use rustix::process::{Pid, Signal};
use tokio::runtime::Runtime;
use tokio::sync::Notify;
use tokio::task::JoinHandle;
use tokio_util::sync::CancellationToken;

const TOKEN: &str = "recording-test-token-0123456789abcdef";
const DEADLINE: Duration = Duration::from_secs(30);
const TEN_MINUTES: Duration = Duration::from_mins(10);
const LIVE_SAMPLES: usize = 30;
const LIVE_SECONDS: Duration = Duration::from_secs(30);
/// Live WebSocket sessions the daemon admits for one stream
/// (`crates/iris-api/src/state.rs`, `MAX_LIVE_SOCKETS_PER_STREAM`).
const LIVE_SOCKETS_PER_STREAM: usize = 16;

/// Live WebSocket sessions the daemon admits process-wide
/// (`crates/iris-api/src/state.rs`, `MAX_LIVE_SOCKETS`).
const LIVE_SOCKETS: usize = 64;

/// The window of `length` before `now`: `[now - length, now)`.
fn window_before(now: WallUs, length: Duration) -> Window {
    let micros = i64::try_from(length.as_micros()).expect("the length fits in microseconds");
    Window::try_new(WallUs::new(now.get() - micros), now).expect("a window before the present")
}

/// The refusal of `call` in `error`: its status and the daemon's message.
fn refusal(call: Call, error: ClientError) -> (u16, Option<String>) {
    let ClientError::Api(ApiError::Refused {
        call: named,
        status,
        detail,
    }) = error
    else {
        panic!("the {call} refusal is {error:?}");
    };
    assert_eq!(named, call, "the refusal names {named}");
    (status, detail)
}

/// A synthetic camera on loopback: 30 fps in GOPs of ten frames, repeated
/// for as long as a client plays it.
fn start_camera(runtime: &Runtime) -> SocketAddr {
    start_camera_with(runtime, "127.0.0.1:0".parse().unwrap(), &Options::default())
        .expect("step 1: a free loopback port")
}

/// The synthetic camera replaying `plan` on a free loopback port, without end.
fn start_camera_of(runtime: &Runtime, plan: Plan) -> SocketAddr {
    start_camera_on(
        runtime,
        "127.0.0.1:0".parse().unwrap(),
        &Options::default(),
        plan,
    )
    .expect("step 1: a free loopback port")
}

/// The camera on `listen` with `options`, replaying `plan` without end.
fn start_camera_on(
    runtime: &Runtime,
    listen: SocketAddr,
    options: &Options,
    plan: Plan,
) -> Option<SocketAddr> {
    let media = Arc::new(Media::from_bytes(synth::recording(plan).unwrap()).unwrap());
    let mounts = Mounts::from([(MountName::try_new("cam").unwrap(), media)]);
    let options = Options {
        repeat: true,
        ..options.clone()
    };
    runtime.block_on(async {
        let server = Server::bind(listen, mounts, options).await.ok()?;
        let address = server.local_addr().unwrap();
        tokio::spawn(server.run());
        Some(address)
    })
}

/// The synthetic camera on `listen` with `options`, replayed without end.
fn start_camera_with(
    runtime: &Runtime,
    listen: SocketAddr,
    options: &Options,
) -> Option<SocketAddr> {
    let plan = Plan {
        gops: 30,
        frames_per_gop: 10,
        idr_len: 4_000,
        trail_len: 400,
        ..Plan::default()
    };
    start_camera_on(runtime, listen, options, plan)
}

fn write_config(dir: &Path, listen: SocketAddr, camera: SocketAddr) -> PathBuf {
    write_config_recording(dir, listen, camera, "\"main\"")
}

/// A configuration that records the kinds in `record` (a TOML list body).
fn write_config_recording(
    dir: &Path,
    listen: SocketAddr,
    camera: SocketAddr,
    record: &str,
) -> PathBuf {
    write_config_with(dir, listen, camera, record, "")
}

/// A configuration that records the main stream and accepts cameras added
/// through the API, on the synthetic camera's port and the HTTP port an added
/// camera defaults to.
fn write_config_provisioned(dir: &Path, listen: SocketAddr, camera: SocketAddr) -> PathBuf {
    let provisioning = format!(
        "[provisioning]\nenabled=true\nmax_cameras=1\nconnect_ports=[{},80]\n",
        camera.port()
    );
    write_config_with(dir, listen, camera, "\"main\"", &provisioning)
}

/// A configuration that records the kinds in `record` and appends `extra`.
fn write_config_with(
    dir: &Path,
    listen: SocketAddr,
    camera: SocketAddr,
    record: &str,
    extra: &str,
) -> PathBuf {
    let config = format!(
        "[storage]\nvideo_roots=[\"{root}\"]\nstate_dir=\"{state}\"\nsync_interval_ms=200\n\
         [api]\nlisten=\"{listen}\"\ntokens=[\"{TOKEN}\"]\n\
         [[camera]]\nid=\"test\"\nname=\"test\"\nrtsp_url=\"rtsp://{camera}/cam\"\n\
         username=\"\"\npassword=\"\"\nrecord=[{record}]\n{extra}",
        root = dir.join("video").display(),
        state = dir.join("state").display(),
    );
    let path = dir.join("config.toml");
    fs::write(&path, config).unwrap();
    path
}

/// A configuration that records the main stream of five cameras on one
/// synthetic camera's URL: `test`, `two`, `three`, `four`, and `five`.
fn write_config_of_five(dir: &Path, listen: SocketAddr, camera: SocketAddr) -> PathBuf {
    let extra = format!(
        "[[camera]]\nid=\"two\"\nname=\"two\"\nrtsp_url=\"rtsp://{camera}/cam\"\n\
         username=\"\"\npassword=\"\"\nrecord=[\"main\"]\n\
         [[camera]]\nid=\"three\"\nname=\"three\"\nrtsp_url=\"rtsp://{camera}/cam\"\n\
         username=\"\"\npassword=\"\"\nrecord=[\"main\"]\n\
         [[camera]]\nid=\"four\"\nname=\"four\"\nrtsp_url=\"rtsp://{camera}/cam\"\n\
         username=\"\"\npassword=\"\"\nrecord=[\"main\"]\n\
         [[camera]]\nid=\"five\"\nname=\"five\"\nrtsp_url=\"rtsp://{camera}/cam\"\n\
         username=\"\"\npassword=\"\"\nrecord=[\"main\"]\n"
    );
    write_config_with(dir, listen, camera, "\"main\"", &extra)
}

fn spawn_daemon(config: &Path, notify_socket: &Path, log: &Path) -> Child {
    Command::new(env!("CARGO_BIN_EXE_irisd"))
        .args(["run", "--no-sandbox", "--config"])
        .arg(config)
        .env("NOTIFY_SOCKET", notify_socket)
        .stdout(File::create(log).unwrap())
        .stderr(Stdio::from(
            fs::OpenOptions::new().append(true).open(log).unwrap(),
        ))
        .spawn()
        .unwrap()
}

/// Waits for the daemon's `READY=1`, failing if it exits first.
fn wait_until_ready(socket: &UnixDatagram, child: &mut Child, log: &Path) {
    let deadline = Instant::now() + DEADLINE;
    let mut buffer = [0_u8; 512];
    loop {
        if let Ok(len) = socket.recv(&mut buffer)
            && String::from_utf8_lossy(&buffer[..len])
                .lines()
                .any(|line| line == "READY=1")
        {
            return;
        }
        if let Some(status) = child.try_wait().unwrap() {
            panic!(
                "step 1: the daemon exited before readiness with {status}:\n{}",
                fs::read_to_string(log).unwrap_or_default()
            );
        }
        assert!(
            Instant::now() < deadline,
            "step 1: no readiness within the deadline"
        );
    }
}

/// SIGTERM stops the daemon in order, with success.
fn stop_with_sigterm(child: &mut Child, log: &Path) {
    let pid = Pid::from_raw(i32::try_from(child.id()).unwrap()).unwrap();
    rustix::process::kill_process(pid, Signal::TERM).unwrap();
    let deadline = Instant::now() + DEADLINE;
    let status = loop {
        if let Some(status) = child.try_wait().unwrap() {
            break status;
        }
        if Instant::now() >= deadline {
            child.kill().unwrap();
            child.wait().unwrap();
            panic!("step 10: the daemon did not stop on SIGTERM");
        }
        thread::sleep(Duration::from_millis(20));
    };
    assert!(
        status.success(),
        "step 10: the daemon ended with {status}:\n{}",
        fs::read_to_string(log).unwrap_or_default()
    );
}

/// The daemon child of this test: its `Drop` kills and waits for a child that
/// has not exited, so a panic at any step leaves no daemon behind.
struct Daemon {
    child: Child,
}

impl Daemon {
    /// Spawns the daemon binary on `config`, with `notify_socket` and `log`.
    fn spawn(config: &Path, notify_socket: &Path, log: &Path) -> Self {
        Self {
            child: spawn_daemon(config, notify_socket, log),
        }
    }

    /// Waits for the daemon's `READY=1`, failing if it exits first.
    fn wait_until_ready(&mut self, socket: &UnixDatagram, log: &Path) {
        wait_until_ready(socket, &mut self.child, log);
    }

    /// SIGTERM stops the daemon in order, with success.
    fn stop_with_sigterm(&mut self, log: &Path) {
        stop_with_sigterm(&mut self.child, log);
    }
}

impl Drop for Daemon {
    fn drop(&mut self) {
        if self.child.try_wait().unwrap_or(None).is_none() {
            let _ = self.child.kill();
            let _ = self.child.wait();
        }
    }
}

/// The sink of the live feed check: the decoder, the samples it counted, and
/// the signal of each count.
#[derive(Default)]
struct LiveFeedSink {
    decoder: Mutex<LiveDecoder>,
    samples: AtomicUsize,
    signal: Notify,
}

impl LiveFeedSink {
    /// The samples counted since the feed started.
    fn samples(&self) -> usize {
        self.samples.load(Ordering::Relaxed)
    }
}

impl LiveSink for LiveFeedSink {
    fn reset(&self) {
        self.decoder
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .reset();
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
        let mut decoder = self.decoder.lock().unwrap_or_else(PoisonError::into_inner);
        // A sample counts only when the decoder took the init segment and
        // gives a sample; a fragment refused before a sync sample is dropped.
        if matches!(decoder.decode(&bytes), Ok(LiveItem::Sample(_))) {
            self.samples.fetch_add(1, Ordering::Relaxed);
            self.signal.notify_one();
        }
        Ok(())
    }
}

/// The viewer's transport reads the daemon's recording. Every answer passes
/// the check of `iris-client`; the live feed gives thirty samples through the
/// live decoder; the export scans and checks whole; and SIGTERM stops the
/// daemon with success.
#[expect(
    clippy::too_many_lines,
    reason = "the one test walks ten steps in order"
)]
#[test]
fn the_viewers_transport_reads_a_daemon_that_records() {
    let runtime = Runtime::new().unwrap();
    let camera = start_camera(&runtime);
    let dir = tempfile::tempdir().unwrap();
    let reserved = TcpListener::bind("127.0.0.1:0").unwrap();
    let listen = reserved.local_addr().unwrap();
    drop(reserved);
    let config = write_config(dir.path(), listen, camera);
    let notify_path = dir.path().join("notify.sock");
    let notify = UnixDatagram::bind(&notify_path).unwrap();
    notify
        .set_read_timeout(Some(Duration::from_millis(50)))
        .unwrap();
    let log = dir.path().join("daemon.log");
    let mut daemon = Daemon::spawn(&config, &notify_path, &log);
    daemon.wait_until_ready(&notify, &log);

    runtime.block_on(async {
        let origin = ApiOrigin::parse(&format!("http://{listen}"), PlainHttp::LoopbackOnly)
            .expect("step 2: the origin");
        let bearer = Bearer::try_new(TOKEN).expect("step 2: the bearer");
        let tls = iris_tls::client_config(None).expect("step 2: the TLS trust configuration");
        let client = Client::new(
            origin.clone(),
            Some(bearer.clone()),
            Arc::unwrap_or_clone(tls.clone()),
        );

        let cameras = client
            .cameras()
            .await
            .unwrap_or_else(|error| panic!("step 3: the camera list: {error}"));
        assert_eq!(
            cameras.len(),
            1,
            "step 3: the camera list holds {} cameras",
            cameras.len()
        );
        assert_eq!(
            cameras[0].id.as_str(),
            "test",
            "step 3: the camera id is {}",
            cameras[0].id.as_str()
        );
        let camera = cameras[0].id.clone();

        let deadline = Instant::now() + DEADLINE;
        let (window, last) = loop {
            // The first segment opens after readiness, so each poll asks for
            // the ten minutes before its own present.
            let window = window_before(WallUs::now(), TEN_MINUTES);
            let segments = client
                .segments(&camera, StreamKind::Main, window)
                .await
                .unwrap_or_else(|error| panic!("step 4: the segments: {error}"));
            let Some(last) = segments.last() else {
                assert!(
                    Instant::now() < deadline,
                    "step 4: no segment in the last ten minutes within the deadline"
                );
                tokio::time::sleep(Duration::from_millis(100)).await;
                continue;
            };
            let held = last.end.get() - last.start.get();
            if held >= 3_000_000 {
                break (window, *last);
            }
            assert!(
                Instant::now() < deadline,
                "step 4: the last segment holds {held} microseconds within the deadline"
            );
            tokio::time::sleep(Duration::from_millis(100)).await;
        };

        let events = client
            .events(&camera, window)
            .await
            .unwrap_or_else(|error| panic!("step 5: the events: {error}"));
        assert_eq!(
            events.len(),
            0,
            "step 5: the events of the camera in the window: {}",
            events.len()
        );

        let playlist = client
            .vod_playlist(&camera, StreamKind::Main, window)
            .await
            .unwrap_or_else(|error| panic!("step 6: the playlist: {error}"));
        assert!(
            !playlist.fragments().is_empty(),
            "step 6: the playlist of the window holds {} fragments",
            playlist.fragments().len()
        );

        let keyframe = client
            .keyframe(&camera, StreamKind::Main, last.start)
            .await
            .unwrap_or_else(|error| panic!("step 7: the keyframe: {error}"));
        let bytes = keyframe
            .unwrap_or_else(|| panic!("step 7: no keyframe at the start of the last segment"));
        assert!(
            !bytes.is_empty(),
            "step 7: the keyframe at the start of the last segment holds {} bytes",
            bytes.len()
        );

        let sink = Arc::new(LiveFeedSink::default());
        let (events, _received) = async_channel::unbounded();
        let cancel = CancellationToken::new();
        let feed = Feed {
            origin: origin.clone(),
            token: Some(bearer.clone()),
            camera: camera.clone(),
            kind: StreamKind::Main,
            tls: Arc::clone(&tls),
        };
        let running = tokio::spawn(feed.run(Arc::clone(&sink), events, cancel.clone()));
        let samples = tokio::time::timeout(LIVE_SECONDS, async {
            loop {
                if sink.samples() >= LIVE_SAMPLES {
                    return sink.samples();
                }
                sink.signal.notified().await;
            }
        })
        .await;
        cancel.cancel();
        running
            .await
            .unwrap_or_else(|error| panic!("step 8: the live feed task: {error}"));
        let samples = samples.unwrap_or_else(|_| {
            panic!(
                "step 8: the live feed gave {} samples in thirty seconds",
                sink.samples()
            )
        });
        assert!(
            samples >= LIVE_SAMPLES,
            "step 8: the live feed gave {samples} samples"
        );

        let export_window = Window::try_new(last.start, WallUs::new(last.start.get() + 2_000_000))
            .expect("step 9: the export window");
        let path = dir.path().join("export.mp4");
        let bytes = client
            .export(&camera, StreamKind::Main, export_window, &path, |_| {})
            .await
            .unwrap_or_else(|error| panic!("step 9: the export: {error}"));
        let length = fs::metadata(&path).unwrap().len();
        assert_eq!(
            bytes, length,
            "step 9: the export reported {bytes} bytes and its file holds {length}"
        );
        assert!(bytes > 0, "step 9: the export holds no bytes");
        let mut file = File::open(&path).unwrap();
        let report = reader::scan(
            &file,
            ScanOptions {
                verify_crc: true,
                collect_samples: false,
            },
        )
        .unwrap();
        file.seek(SeekFrom::Start(0)).unwrap();
        let mut init = Vec::new();
        file.take(u64::from(report.init_len))
            .read_to_end(&mut init)
            .unwrap();
        export_file::check(&init, &report)
            .unwrap_or_else(|fault| panic!("step 9: the export file check: {fault}"));
    });

    daemon.stop_with_sigterm(&log);
}

/// A camera that stalls holds its last frames in the fast-start cache, and a
/// live session opened after `RECENT_AGE` waits for the next frame instead of
/// replaying them. The test counts no sample in the second session's first
/// three seconds, holds the camera's stall for two minutes, and takes about
/// twenty seconds.
#[expect(clippy::too_many_lines, reason = "the test walks seven steps in order")]
#[test]
fn a_camera_that_stalls_gives_a_later_live_session_nothing() {
    let runtime = Runtime::new().unwrap();
    let camera = start_camera_with(
        &runtime,
        "127.0.0.1:0".parse().unwrap(),
        &Options {
            stall_after: Some(Duration::from_secs(5)),
            stall_for: Duration::from_mins(2),
            ..Options::default()
        },
    )
    .expect("step 1: a free loopback port");
    let dir = tempfile::tempdir().unwrap();
    let reserved = TcpListener::bind("127.0.0.1:0").unwrap();
    let listen = reserved.local_addr().unwrap();
    drop(reserved);
    let config = write_config(dir.path(), listen, camera);
    let notify_path = dir.path().join("notify.sock");
    let notify = UnixDatagram::bind(&notify_path).unwrap();
    notify
        .set_read_timeout(Some(Duration::from_millis(50)))
        .unwrap();
    let log = dir.path().join("daemon.log");
    let mut daemon = Daemon::spawn(&config, &notify_path, &log);
    daemon.wait_until_ready(&notify, &log);

    runtime.block_on(async {
        let origin = ApiOrigin::parse(&format!("http://{listen}"), PlainHttp::LoopbackOnly)
            .expect("step 2: the origin");
        let bearer = Bearer::try_new(TOKEN).expect("step 2: the bearer");
        let tls = iris_tls::client_config(None).expect("step 2: the TLS trust configuration");
        let camera_id = CameraId::try_new("test").expect("step 2: the camera id");
        let feed = Feed {
            origin,
            token: Some(bearer),
            camera: camera_id,
            kind: StreamKind::Main,
            tls,
        };

        let sink = Arc::new(LiveFeedSink::default());
        let (events, _received) = async_channel::unbounded();
        let cancel = CancellationToken::new();
        let running = tokio::spawn(feed.clone().run(Arc::clone(&sink), events, cancel.clone()));
        let samples = tokio::time::timeout(LIVE_SECONDS, async {
            loop {
                if sink.samples() >= 1 {
                    return sink.samples();
                }
                sink.signal.notified().await;
            }
        })
        .await
        .unwrap_or_else(|_| {
            panic!(
                "step 3: the live feed gave {} samples in thirty seconds",
                sink.samples()
            )
        });
        assert!(samples >= 1, "step 3: the live feed gave {samples} samples");

        let mut last = sink.samples();
        let mut unchanged_since = Instant::now();
        let stall_deadline = Instant::now() + Duration::from_secs(30);
        loop {
            tokio::time::sleep(Duration::from_millis(250)).await;
            let samples = sink.samples();
            if samples == last {
                if unchanged_since.elapsed() >= Duration::from_secs(1) {
                    break;
                }
            } else {
                last = samples;
                unchanged_since = Instant::now();
            }
            assert!(
                Instant::now() < stall_deadline,
                "step 4: the camera never stalled"
            );
        }
        cancel.cancel();
        running
            .await
            .unwrap_or_else(|error| panic!("step 4: the first live feed task: {error}"));

        tokio::time::sleep(RECENT_AGE + Duration::from_secs(1)).await;
        let stall_seconds = unchanged_since.elapsed().as_secs();

        let second_sink = Arc::new(LiveFeedSink::default());
        let (second_events, _second_received) = async_channel::unbounded();
        let second_cancel = CancellationToken::new();
        let second_running = tokio::spawn(feed.run(
            Arc::clone(&second_sink),
            second_events,
            second_cancel.clone(),
        ));
        tokio::time::sleep(Duration::from_secs(3)).await;
        let second_samples = second_sink.samples();
        assert_eq!(
            second_samples, 0,
            "step 6: a session opened {stall_seconds} s into a stall was given \
             {second_samples} samples"
        );
        second_cancel.cancel();
        second_running
            .await
            .unwrap_or_else(|error| panic!("step 6: the second live feed task: {error}"));
    });

    daemon.stop_with_sigterm(&log);
}

/// The viewer's transport adds a camera through the daemon's API, sees the
/// daemon record it, meets each of the daemon's refusals as an error, and
/// removes it. The configured camera stays and the removal's own camera goes.
#[expect(
    clippy::too_many_lines,
    reason = "the one test walks ten steps in order"
)]
#[test]
fn the_viewers_transport_provisions_a_camera_of_a_daemon() {
    let runtime = Runtime::new().unwrap();
    let camera = start_camera(&runtime);
    let dir = tempfile::tempdir().unwrap();
    let reserved = TcpListener::bind("127.0.0.1:0").unwrap();
    let listen = reserved.local_addr().unwrap();
    drop(reserved);
    let config = write_config_provisioned(dir.path(), listen, camera);
    let notify_path = dir.path().join("notify.sock");
    let notify = UnixDatagram::bind(&notify_path).unwrap();
    notify
        .set_read_timeout(Some(Duration::from_millis(50)))
        .unwrap();
    let log = dir.path().join("daemon.log");
    let mut daemon = Daemon::spawn(&config, &notify_path, &log);
    daemon.wait_until_ready(&notify, &log);

    runtime.block_on(async {
        let origin = ApiOrigin::parse(&format!("http://{listen}"), PlainHttp::LoopbackOnly)
            .expect("step 1: the origin");
        let bearer = Bearer::try_new(TOKEN).expect("step 1: the bearer");
        let tls = iris_tls::client_config(None).expect("step 1: the TLS trust configuration");
        let client = Client::new(
            origin.clone(),
            Some(bearer.clone()),
            Arc::unwrap_or_clone(tls.clone()),
        );

        let cameras = client
            .cameras()
            .await
            .unwrap_or_else(|error| panic!("step 2: the camera list: {error}"));
        assert_eq!(
            cameras.len(),
            1,
            "step 2: the camera list holds {} cameras",
            cameras.len()
        );
        assert_eq!(
            cameras[0].id.as_str(),
            "test",
            "step 2: the camera id is {}",
            cameras[0].id.as_str()
        );
        assert!(
            !cameras[0].provisioned,
            "step 2: the configured camera is provisioned"
        );

        let added_camera = NewCamera {
            id: CameraId::try_new("added").unwrap(),
            name: "added".into(),
            rtsp_url: format!("rtsp://{camera}/cam"),
            sub_url: None,
            username: String::new(),
            password: String::new(),
            record: vec![StreamKind::Main],
            events: Vec::new(),
        };
        let added = client
            .add_camera(&added_camera)
            .await
            .unwrap_or_else(|error| panic!("step 3: the add: {error}"));
        assert_eq!(
            added.id.as_str(),
            "added",
            "step 3: the added camera id is {}",
            added.id.as_str()
        );
        assert!(
            added.provisioned,
            "step 3: the added camera is not provisioned"
        );

        let cameras = client
            .cameras()
            .await
            .unwrap_or_else(|error| panic!("step 4: the camera list: {error}"));
        assert_eq!(
            cameras.len(),
            2,
            "step 4: the camera list holds {} cameras",
            cameras.len()
        );
        let found = cameras
            .iter()
            .find(|camera| camera.id.as_str() == "added")
            .unwrap_or_else(|| panic!("step 4: no camera added in the list"));
        assert!(
            found.provisioned,
            "step 4: the added camera is not provisioned"
        );

        let deadline = Instant::now() + DEADLINE;
        let held = loop {
            // The added camera opens its first segment after the add, so each
            // poll asks for the ten minutes before its own present.
            let window = window_before(WallUs::now(), TEN_MINUTES);
            let segments = client
                .segments(&added.id, StreamKind::Main, window)
                .await
                .unwrap_or_else(|error| panic!("step 5: the segments: {error}"));
            let Some(last) = segments.last() else {
                assert!(
                    Instant::now() < deadline,
                    "step 5: no segment in the last ten minutes within the deadline"
                );
                tokio::time::sleep(Duration::from_millis(100)).await;
                continue;
            };
            let held = last.end.get() - last.start.get();
            if held >= 1_000_000 {
                break held;
            }
            assert!(
                Instant::now() < deadline,
                "step 5: the last segment holds {held} microseconds within the deadline"
            );
            tokio::time::sleep(Duration::from_millis(100)).await;
        };
        assert!(
            held >= 1_000_000,
            "step 5: the last segment holds {held} microseconds"
        );

        let duplicate = refusal(
            Call::AddCamera,
            client
                .add_camera(&added_camera)
                .await
                .expect_err("step 6a: adding the camera again succeeded"),
        );
        assert_eq!(
            duplicate,
            (409, Some("conflict: camera added already exists".into())),
            "step 6a: adding the camera again failed as {duplicate:?}"
        );

        let more = NewCamera {
            id: CameraId::try_new("more").unwrap(),
            name: "more".into(),
            rtsp_url: added_camera.rtsp_url.clone(),
            sub_url: None,
            username: String::new(),
            password: String::new(),
            record: vec![StreamKind::Main],
            events: Vec::new(),
        };
        let limit = refusal(
            Call::AddCamera,
            client
                .add_camera(&more)
                .await
                .expect_err("step 6b: adding beyond the limit succeeded"),
        );
        assert_eq!(
            limit,
            (
                400,
                Some("the limit of 1 provisioned cameras is reached".into())
            ),
            "step 6b: adding beyond the limit failed as {limit:?}"
        );

        let configured = refusal(
            Call::RemoveCamera,
            client
                .remove_camera(&CameraId::try_new("test").unwrap())
                .await
                .expect_err("step 6c: removing the configured camera succeeded"),
        );
        assert_eq!(
            configured,
            (
                409,
                Some(
                    "conflict: camera test is in the configuration file; \
                     remove it there and restart"
                        .into()
                )
            ),
            "step 6c: removing the configured camera failed as {configured:?}"
        );

        let nothing = refusal(
            Call::RemoveCamera,
            client
                .remove_camera(&CameraId::try_new("nothing").unwrap())
                .await
                .expect_err("step 6d: removing a camera that was never added succeeded"),
        );
        assert_eq!(
            nothing,
            (404, Some("not found".into())),
            "step 6d: removing a camera that was never added failed as {nothing:?}"
        );

        let cameras = client
            .cameras()
            .await
            .unwrap_or_else(|error| panic!("step 7: the camera list: {error}"));
        let ids: Vec<&str> = cameras.iter().map(|camera| camera.id.as_str()).collect();
        assert_eq!(ids, ["added", "test"], "step 7: the camera list is {ids:?}");

        client
            .remove_camera(&added.id)
            .await
            .unwrap_or_else(|error| panic!("step 8: the removal: {error}"));
        let cameras = client
            .cameras()
            .await
            .unwrap_or_else(|error| panic!("step 8: the camera list: {error}"));
        assert_eq!(
            cameras.len(),
            1,
            "step 8: the camera list holds {} cameras",
            cameras.len()
        );
        assert_eq!(
            cameras[0].id.as_str(),
            "test",
            "step 8: the camera id is {}",
            cameras[0].id.as_str()
        );

        let gone = refusal(
            Call::RemoveCamera,
            client
                .remove_camera(&added.id)
                .await
                .expect_err("step 9: removing the camera again succeeded"),
        );
        assert_eq!(
            gone, nothing,
            "step 9: removing the camera again failed as {gone:?}"
        );
    });

    daemon.stop_with_sigterm(&log);
}

/// A daemon whose configuration enables no provisioning admits no camera
/// through its API. Each call that needs provisioning meets the daemon's 403
/// with its reason as an error of the transport, whichever camera the call
/// names, and the camera list stays as configured.
#[expect(
    clippy::too_many_lines,
    reason = "the one test walks five steps in order"
)]
#[test]
fn the_viewers_transport_meets_the_refusal_of_a_daemon_that_admits_no_camera() {
    let runtime = Runtime::new().unwrap();
    let camera = start_camera(&runtime);
    let dir = tempfile::tempdir().unwrap();
    let reserved = TcpListener::bind("127.0.0.1:0").unwrap();
    let listen = reserved.local_addr().unwrap();
    drop(reserved);
    let config = write_config(dir.path(), listen, camera);
    let notify_path = dir.path().join("notify.sock");
    let notify = UnixDatagram::bind(&notify_path).unwrap();
    notify
        .set_read_timeout(Some(Duration::from_millis(50)))
        .unwrap();
    let log = dir.path().join("daemon.log");
    let mut daemon = Daemon::spawn(&config, &notify_path, &log);
    daemon.wait_until_ready(&notify, &log);

    runtime.block_on(async {
        let origin = ApiOrigin::parse(&format!("http://{listen}"), PlainHttp::LoopbackOnly)
            .expect("step 1: the origin");
        let bearer = Bearer::try_new(TOKEN).expect("step 1: the bearer");
        let tls = iris_tls::client_config(None).expect("step 1: the TLS trust configuration");
        let client = Client::new(
            origin.clone(),
            Some(bearer.clone()),
            Arc::unwrap_or_clone(tls.clone()),
        );

        let cameras = client
            .cameras()
            .await
            .unwrap_or_else(|error| panic!("step 2: the camera list: {error}"));
        assert_eq!(
            cameras.len(),
            1,
            "step 2: the camera list holds {} cameras",
            cameras.len()
        );
        assert_eq!(
            cameras[0].id.as_str(),
            "test",
            "step 2: the camera id is {}",
            cameras[0].id.as_str()
        );
        assert!(
            !cameras[0].provisioned,
            "step 2: the configured camera is provisioned"
        );

        let disabled: (u16, Option<String>) = (
            403,
            Some("forbidden: camera provisioning is disabled in the configuration".into()),
        );

        let added_camera = NewCamera {
            id: CameraId::try_new("added").unwrap(),
            name: "added".into(),
            rtsp_url: format!("rtsp://{camera}/cam"),
            sub_url: None,
            username: String::new(),
            password: String::new(),
            record: vec![StreamKind::Main],
            events: Vec::new(),
        };
        let added = refusal(
            Call::AddCamera,
            client
                .add_camera(&added_camera)
                .await
                .expect_err("step 3a: adding a camera succeeded"),
        );
        assert_eq!(added, disabled, "step 3a: the add failed as {added:?}");

        let configured = refusal(
            Call::RemoveCamera,
            client
                .remove_camera(&CameraId::try_new("test").unwrap())
                .await
                .expect_err("step 3b: removing the configured camera succeeded"),
        );
        assert_eq!(
            configured, disabled,
            "step 3b: removing the configured camera failed as {configured:?}"
        );

        let nothing = refusal(
            Call::RemoveCamera,
            client
                .remove_camera(&CameraId::try_new("nothing").unwrap())
                .await
                .expect_err("step 3c: removing a camera that does not exist succeeded"),
        );
        assert_eq!(
            nothing, disabled,
            "step 3c: removing a camera that does not exist failed as {nothing:?}"
        );

        let discovered = refusal(
            Call::Discover,
            client
                .discover(Duration::from_secs(1))
                .await
                .expect_err("step 3d: discovering cameras succeeded"),
        );
        assert_eq!(
            discovered, disabled,
            "step 3d: discovering cameras failed as {discovered:?}"
        );

        let lookup = StreamUrlsRequest {
            host: "192.0.2.7".into(),
            http_port: 80,
            https: false,
            tls_verify: true,
            username: "user".into(),
            password: "sentinel-password".into(),
        };
        let streams = refusal(
            Call::StreamUrls,
            client
                .stream_urls(&lookup)
                .await
                .expect_err("step 3e: asking the camera for its streams succeeded"),
        );
        assert_eq!(
            streams, disabled,
            "step 3e: asking the camera for its streams failed as {streams:?}"
        );

        let cameras = client
            .cameras()
            .await
            .unwrap_or_else(|error| panic!("step 4: the camera list: {error}"));
        let ids: Vec<&str> = cameras.iter().map(|camera| camera.id.as_str()).collect();
        assert_eq!(ids, ["test"], "step 4: the camera list is {ids:?}");
    });

    daemon.stop_with_sigterm(&log);
}

/// The viewer's transport reads an event the catalog holds before the daemon
/// starts, retains it until a year ahead, releases it, and meets the daemon's
/// 404 for an event that does not exist.
#[expect(
    clippy::too_many_lines,
    reason = "the one test walks nine steps in order"
)]
#[test]
fn the_viewers_transport_keeps_an_event_of_a_daemon() {
    let runtime = Runtime::new().unwrap();
    let camera = start_camera(&runtime);
    let dir = tempfile::tempdir().unwrap();
    let reserved = TcpListener::bind("127.0.0.1:0").unwrap();
    let listen = reserved.local_addr().unwrap();
    drop(reserved);
    let config = write_config(dir.path(), listen, camera);
    let catalog_path = dir.path().join("state").join("irisd.db");
    let event_time = window_before(WallUs::now(), Duration::from_mins(5)).from();
    let seeded = runtime.block_on(async {
        let catalog = CatalogHandle::open(&catalog_path).expect("step 1: the catalog");
        let id = catalog
            .insert_event(&Event {
                camera: CameraId::try_new("test").unwrap(),
                source: EventSource::DahuaCgi,
                kind: EventKind::Motion,
                state: EventState::Pulse,
                nvr_time: event_time,
                camera_time: None,
                data: None,
            })
            .await
            .expect("step 1: inserting the event");
        catalog.shutdown();
        id
    });
    assert!(seeded.0 > 0, "step 1: the seeded event id is {}", seeded.0);
    let id = EventId::try_new(seeded.0).expect("step 1: the seeded event id");
    let notify_path = dir.path().join("notify.sock");
    let notify = UnixDatagram::bind(&notify_path).unwrap();
    notify
        .set_read_timeout(Some(Duration::from_millis(50)))
        .unwrap();
    let log = dir.path().join("daemon.log");
    let mut daemon = Daemon::spawn(&config, &notify_path, &log);
    daemon.wait_until_ready(&notify, &log);

    runtime.block_on(async {
        let origin = ApiOrigin::parse(&format!("http://{listen}"), PlainHttp::LoopbackOnly)
            .expect("step 2: the origin");
        let bearer = Bearer::try_new(TOKEN).expect("step 2: the bearer");
        let tls = iris_tls::client_config(None).expect("step 2: the TLS trust configuration");
        let client = Client::new(
            origin.clone(),
            Some(bearer.clone()),
            Arc::unwrap_or_clone(tls.clone()),
        );
        let camera = CameraId::try_new("test").expect("step 2: the configured camera");

        let window = window_before(WallUs::now(), Duration::from_secs(3600));
        let events = client
            .events(&camera, window)
            .await
            .unwrap_or_else(|error| panic!("step 3: the events: {error}"));
        assert_eq!(
            events.len(),
            1,
            "step 3: the events of the camera in the window: {}",
            events.len()
        );
        assert_eq!(events[0].id, id, "step 3: the event id is {}", events[0].id);
        assert_eq!(
            events[0].retain_until, None,
            "step 3: the event is kept until {:?}",
            events[0].retain_until
        );

        let year = i64::try_from(Duration::from_hours(8760).as_micros())
            .expect("step 4: a year fits in microseconds");
        let until = WallUs::new(WallUs::now().get() + year);
        let retained = client
            .retain_event(id, Retention::Until(until))
            .await
            .unwrap_or_else(|error| panic!("step 4: retaining the event: {error}"));
        assert_eq!(
            retained.id, id,
            "step 4: the retained event id is {}",
            retained.id
        );
        assert_eq!(
            retained.retain_until,
            Some(until),
            "step 4: the event is kept until {:?}",
            retained.retain_until
        );

        let window = window_before(WallUs::now(), Duration::from_secs(3600));
        let kept = client
            .events(&camera, window)
            .await
            .unwrap_or_else(|error| panic!("step 5: the events: {error}"));
        assert_eq!(
            kept.len(),
            1,
            "step 5: the events of the camera in the window: {}",
            kept.len()
        );
        assert_eq!(kept[0].id, id, "step 5: the event id is {}", kept[0].id);
        assert_eq!(
            kept[0].retain_until,
            Some(until),
            "step 5: the event is kept until {:?}",
            kept[0].retain_until
        );

        let released = client
            .retain_event(id, Retention::Release)
            .await
            .unwrap_or_else(|error| panic!("step 6: releasing the event: {error}"));
        assert_eq!(
            released.id, id,
            "step 6: the released event id is {}",
            released.id
        );
        assert_eq!(
            released.retain_until, None,
            "step 6: the event is kept until {:?}",
            released.retain_until
        );

        let window = window_before(WallUs::now(), Duration::from_secs(3600));
        let cleared = client
            .events(&camera, window)
            .await
            .unwrap_or_else(|error| panic!("step 7: the events: {error}"));
        assert_eq!(
            cleared.len(),
            1,
            "step 7: the events of the camera in the window: {}",
            cleared.len()
        );
        assert_eq!(
            cleared[0].id, id,
            "step 7: the event id is {}",
            cleared[0].id
        );
        assert_eq!(
            cleared[0].retain_until, None,
            "step 7: the event is kept until {:?}",
            cleared[0].retain_until
        );

        let missing = EventId::try_new(id.get() + 1000).expect("step 8: the missing event id");
        let refused = refusal(
            Call::RetainEvent,
            client
                .retain_event(missing, Retention::Until(until))
                .await
                .expect_err("step 8: retaining an event that does not exist succeeded"),
        );
        assert_eq!(
            refused,
            (404, Some("not found".into())),
            "step 8: retaining an event that does not exist failed as {refused:?}"
        );
    });

    daemon.stop_with_sigterm(&log);
}

/// A feed running into a sink, with its events, cancellation token, and task.
struct RunningFeed {
    sink: Arc<LiveFeedSink>,
    events: async_channel::Receiver<FeedEvent>,
    cancel: CancellationToken,
    task: JoinHandle<()>,
}

/// Runs `feed` into a fresh sink and an unbounded event channel.
fn run_feed(feed: Feed) -> RunningFeed {
    let sink = Arc::new(LiveFeedSink::default());
    let (events, received) = async_channel::unbounded();
    let cancel = CancellationToken::new();
    let task = tokio::spawn(feed.run(Arc::clone(&sink), events, cancel.clone()));
    RunningFeed {
        sink,
        events: received,
        cancel,
        task,
    }
}

impl RunningFeed {
    /// The first `count` events of the feed within ten seconds.
    async fn events_within(&self, count: usize, step: &str) -> Vec<FeedEvent> {
        let collected = tokio::time::timeout(Duration::from_secs(10), async {
            let mut events = Vec::with_capacity(count);
            while events.len() < count {
                let event = self
                    .events
                    .recv()
                    .await
                    .unwrap_or_else(|_| panic!("{step}: the feed closed its event channel"));
                events.push(event);
            }
            events
        })
        .await;
        let Ok(events) = collected else {
            panic!("{step}: fewer than {count} events within ten seconds");
        };
        events
    }

    /// The samples the feed counted within ten seconds, waiting for one.
    async fn sample_within(&self, step: &str) -> usize {
        self.sample_within_limit(Duration::from_secs(10), step)
            .await
    }

    /// The samples the feed counted within `limit`, waiting for one.
    async fn sample_within_limit(&self, limit: Duration, step: &str) -> usize {
        let counted = tokio::time::timeout(limit, async {
            loop {
                let samples = self.sink.samples();
                if samples >= 1 {
                    return samples;
                }
                self.sink.signal.notified().await;
            }
        })
        .await;
        let Ok(samples) = counted else {
            panic!(
                "{step}: the feed gave {} samples within {limit:?}",
                self.sink.samples()
            );
        };
        samples
    }

    /// Cancels the feed and awaits its task within ten seconds.
    async fn stop(self, step: &str) {
        self.cancel.cancel();
        finished_within(self.task, step).await;
    }
}

/// Waits until each feed counted a sample within ten seconds.
async fn samples_within(feeds: &[RunningFeed], step: &str) {
    let waited = tokio::time::timeout(Duration::from_secs(10), async {
        for feed in feeds {
            while feed.sink.samples() == 0 {
                feed.sink.signal.notified().await;
            }
        }
    })
    .await;
    if waited.is_err() {
        let counts: Vec<usize> = feeds.iter().map(|feed| feed.sink.samples()).collect();
        panic!("{step}: the feeds gave {counts:?} samples within ten seconds");
    }
}

/// Looks every 500 ms for 14 seconds, collecting the feed's events without
/// waiting and counting the samples over the 14 seconds, and gives both.
async fn look_for_fourteen_seconds(feed: &RunningFeed) -> (Vec<FeedEvent>, usize) {
    let start = feed.sink.samples();
    let mut events = Vec::new();
    let deadline = Instant::now() + Duration::from_secs(14);
    while Instant::now() < deadline {
        tokio::time::sleep(Duration::from_millis(500)).await;
        while let Ok(event) = feed.events.try_recv() {
            events.push(event);
        }
    }
    (events, feed.sink.samples() - start)
}

/// Awaits `task` within ten seconds.
async fn finished_within(task: JoinHandle<()>, step: &str) {
    let finished = tokio::time::timeout(Duration::from_secs(10), task).await;
    let Ok(joined) = finished else {
        panic!("{step}: the feed did not end within ten seconds");
    };
    joined.unwrap_or_else(|error| panic!("{step}: the feed task: {error}"));
}

/// The viewer's transport meets every ending of a live session against the
/// daemon:
/// 1. a well session counts a sample and sends no event;
/// 2. a wrong bearer fails with 401 before a restart;
/// 3. no bearer fails with 401 before a restart;
/// 4. an absent camera's main stream fails with 404 before a restart;
/// 5. the sound of a camera that records none ends with no event;
/// 6. the seventeenth viewer of a stream fails with 503;
/// 7. SIGTERM drops the session with a failed session's text and a restart,
///    then the next attempt fails on a refused connection;
///
/// The daemon's session loop (`session` in `crates/iris-api/src/live.rs`)
/// breaks on shutdown without sending a close frame, so the socket drops;
/// `Feed::run` (`crates/iris-transport/src/feed.rs`) sends
/// `FeedEvent::Failed` and then `FeedEvent::Restart` for the session it finds
/// failed.
#[expect(
    clippy::too_many_lines,
    reason = "the one test walks seven steps in order"
)]
#[test]
fn the_viewers_transport_meets_each_ending_of_a_daemons_live_session() {
    let runtime = Runtime::new().unwrap();
    let camera = start_camera(&runtime);
    let dir = tempfile::tempdir().unwrap();
    let reserved = TcpListener::bind("127.0.0.1:0").unwrap();
    let listen = reserved.local_addr().unwrap();
    drop(reserved);
    let config = write_config(dir.path(), listen, camera);
    let notify_path = dir.path().join("notify.sock");
    let notify = UnixDatagram::bind(&notify_path).unwrap();
    notify
        .set_read_timeout(Some(Duration::from_millis(50)))
        .unwrap();
    let log = dir.path().join("daemon.log");
    let mut daemon = Daemon::spawn(&config, &notify_path, &log);
    daemon.wait_until_ready(&notify, &log);

    runtime.block_on(async {
        let origin = ApiOrigin::parse(&format!("http://{listen}"), PlainHttp::LoopbackOnly)
            .expect("step 1: the origin");
        let bearer = Bearer::try_new(TOKEN).expect("step 1: the bearer");
        let tls = iris_tls::client_config(None).expect("step 1: the TLS trust configuration");
        let camera_id = CameraId::try_new("test").expect("step 1: the camera id");
        let feed = Feed {
            origin,
            token: Some(bearer),
            camera: camera_id,
            kind: StreamKind::Main,
            tls,
        };
        let address = listen.to_string();

        let first = run_feed(feed.clone());
        let samples = first.sample_within("step 1").await;
        assert!(samples >= 1, "step 1: the feed gave {samples} samples");
        assert!(
            first.events.is_empty(),
            "step 1: the well session sent {} events",
            first.events.len()
        );
        first.stop("step 1").await;

        let wrong = run_feed(Feed {
            token: Some(Bearer::try_new("sentinel-wrong").expect("step 2: the wrong bearer")),
            ..feed.clone()
        });
        let events = wrong.events_within(2, "step 2").await;
        let FeedEvent::Failed { reason, .. } = &events[0] else {
            panic!("step 2: the first event is {:?}", events[0]);
        };
        assert!(reason.contains("401"), "step 2: the failure is {reason}");
        assert!(
            !reason.contains("sentinel-wrong"),
            "step 2: the failure holds the wrong bearer"
        );
        assert!(
            !reason.contains(address.as_str()),
            "step 2: the failure holds the daemon's address"
        );
        assert_eq!(
            events[1],
            FeedEvent::Restart,
            "step 2: the second event is {:?}",
            events[1]
        );
        wrong.stop("step 2").await;

        let anonymous = run_feed(Feed {
            token: None,
            ..feed.clone()
        });
        let events = anonymous.events_within(2, "step 3").await;
        let FeedEvent::Failed { reason, .. } = &events[0] else {
            panic!("step 3: the first event is {:?}", events[0]);
        };
        assert!(reason.contains("401"), "step 3: the failure is {reason}");
        assert!(
            !reason.contains(address.as_str()),
            "step 3: the failure holds the daemon's address"
        );
        assert_eq!(
            events[1],
            FeedEvent::Restart,
            "step 3: the second event is {:?}",
            events[1]
        );
        anonymous.stop("step 3").await;

        let absent = run_feed(Feed {
            camera: CameraId::try_new("absent").expect("step 4: the absent camera"),
            ..feed.clone()
        });
        let events = absent.events_within(2, "step 4").await;
        let FeedEvent::Failed { reason, .. } = &events[0] else {
            panic!("step 4: the first event is {:?}", events[0]);
        };
        assert!(reason.contains("404"), "step 4: the failure is {reason}");
        assert_eq!(
            events[1],
            FeedEvent::Restart,
            "step 4: the second event is {:?}",
            events[1]
        );
        absent.stop("step 4").await;

        let sound = run_feed(Feed {
            kind: StreamKind::Audio,
            ..feed.clone()
        });
        finished_within(sound.task, "step 5").await;
        assert!(
            sound.events.is_empty(),
            "step 5: the sound feed sent {} events",
            sound.events.len()
        );

        let mut viewers = Vec::with_capacity(LIVE_SOCKETS_PER_STREAM);
        for _ in 0..LIVE_SOCKETS_PER_STREAM {
            viewers.push(run_feed(feed.clone()));
        }
        samples_within(&viewers, "step 6").await;
        let extra = run_feed(feed.clone());
        let events = extra.events_within(1, "step 6").await;
        let FeedEvent::Failed { reason, .. } = &events[0] else {
            panic!("step 6: the first event is {:?}", events[0]);
        };
        assert!(reason.contains("503"), "step 6: the failure is {reason}");
        for viewer in viewers {
            viewer.stop("step 6").await;
        }
        extra.stop("step 6").await;

        let ending = run_feed(feed);
        let samples = ending.sample_within("step 7").await;
        assert!(samples >= 1, "step 7: the feed gave {samples} samples");
        daemon.stop_with_sigterm(&log);
        let events = ending.events_within(3, "step 7").await;
        let FeedEvent::Failed { reason, .. } = &events[0] else {
            panic!("step 7: the first event after SIGTERM is {:?}", events[0]);
        };
        assert!(
            !reason.is_empty(),
            "step 7: the dropped session failed with {reason:?}"
        );
        assert_eq!(
            events[1],
            FeedEvent::Restart,
            "step 7: the second event after SIGTERM is {:?}",
            events[1]
        );
        let FeedEvent::Failed { reason, .. } = &events[2] else {
            panic!("step 7: the third event after SIGTERM is {:?}", events[2]);
        };
        assert!(
            reason.contains("refused"),
            "step 7: the attempt after SIGTERM failed with {reason}"
        );
        assert!(
            !reason.contains(address.as_str()),
            "step 7: the refusal holds the daemon's address"
        );
        ending.stop("step 7").await;
    });
}

/// The daemon closes a live session whose sync frame cannot fit one message,
/// with code 1009, and the viewer's feed tells its view `Oversized` and tries
/// again. The daemon's `fragment_message` check in
/// `crates/iris-api/src/live.rs` ends the session first; the feed's limit in
/// `websocket_config` (`crates/iris-transport/src/feed.rs`) never sees a
/// message over it.
#[test]
fn a_sync_frame_past_the_message_limit_ends_a_live_session_as_oversized() {
    let runtime = Runtime::new().unwrap();
    let plan = Plan {
        gops: 2,
        frames_per_gop: 2,
        frame_ticks: Ticks::new(360_000),
        idr_len: 16 * 1024 * 1024 + 4096,
        trail_len: 400,
        ..Plan::default()
    };
    let camera = start_camera_of(&runtime, plan);
    let dir = tempfile::tempdir().unwrap();
    let reserved = TcpListener::bind("127.0.0.1:0").unwrap();
    let listen = reserved.local_addr().unwrap();
    drop(reserved);
    let config = write_config(dir.path(), listen, camera);
    let notify_path = dir.path().join("notify.sock");
    let notify = UnixDatagram::bind(&notify_path).unwrap();
    notify
        .set_read_timeout(Some(Duration::from_millis(50)))
        .unwrap();
    let log = dir.path().join("daemon.log");
    let mut daemon = Daemon::spawn(&config, &notify_path, &log);
    daemon.wait_until_ready(&notify, &log);

    runtime.block_on(async {
        let origin = ApiOrigin::parse(&format!("http://{listen}"), PlainHttp::LoopbackOnly)
            .expect("step 1: the origin");
        let bearer = Bearer::try_new(TOKEN).expect("step 1: the bearer");
        let tls = iris_tls::client_config(None).expect("step 1: the TLS trust configuration");
        let camera_id = CameraId::try_new("test").expect("step 1: the camera id");
        let feed = Feed {
            origin: origin.clone(),
            token: Some(bearer.clone()),
            camera: camera_id,
            kind: StreamKind::Main,
            tls: Arc::clone(&tls),
        };
        let client = Client::new(origin, Some(bearer), Arc::unwrap_or_clone(tls));

        let running = run_feed(feed);
        let events = running.events_within(2, "step 2").await;
        let FeedEvent::Oversized { retry_in } = &events[0] else {
            panic!("step 2: the first event is {:?}", events[0]);
        };
        assert!(!retry_in.is_zero(), "step 2: the pause is {retry_in:?}");
        assert_eq!(
            events[1],
            FeedEvent::Restart,
            "step 2: the second event is {:?}",
            events[1]
        );
        assert_eq!(
            running.sink.samples(),
            0,
            "step 2: the sink counted {} samples",
            running.sink.samples()
        );

        let events = running.events_within(2, "step 3").await;
        let FeedEvent::Oversized { retry_in } = &events[0] else {
            panic!("step 3: the first event is {:?}", events[0]);
        };
        assert!(!retry_in.is_zero(), "step 3: the pause is {retry_in:?}");
        assert_eq!(
            events[1],
            FeedEvent::Restart,
            "step 3: the second event is {:?}",
            events[1]
        );

        let cameras = client
            .cameras()
            .await
            .unwrap_or_else(|error| panic!("step 4: the camera list: {error}"));
        assert_eq!(
            cameras.len(),
            1,
            "step 4: the camera list holds {} cameras",
            cameras.len()
        );
        assert_eq!(
            cameras[0].id.as_str(),
            "test",
            "step 4: the camera id is {}",
            cameras[0].id.as_str()
        );

        running.stop("step 5").await;
        daemon.stop_with_sigterm(&log);
    });
}

/// Four recorded streams admit sixteen live sessions each, sixty-four in
/// all. A fifth stream's session is refused with 503 and a restart, then
/// admitted once one session ends. The camera list holds five cameras, and
/// SIGTERM stops the daemon with success.
#[test]
fn the_daemon_admits_sixty_four_live_sessions_in_all() {
    let runtime = Runtime::new().unwrap();
    let camera = start_camera(&runtime);
    let dir = tempfile::tempdir().unwrap();
    let reserved = TcpListener::bind("127.0.0.1:0").unwrap();
    let listen = reserved.local_addr().unwrap();
    drop(reserved);
    let config = write_config_of_five(dir.path(), listen, camera);
    let notify_path = dir.path().join("notify.sock");
    let notify = UnixDatagram::bind(&notify_path).unwrap();
    notify
        .set_read_timeout(Some(Duration::from_millis(50)))
        .unwrap();
    let log = dir.path().join("daemon.log");
    let mut daemon = Daemon::spawn(&config, &notify_path, &log);
    daemon.wait_until_ready(&notify, &log);

    runtime.block_on(async {
        let origin = ApiOrigin::parse(&format!("http://{listen}"), PlainHttp::LoopbackOnly)
            .expect("step 1: the origin");
        let bearer = Bearer::try_new(TOKEN).expect("step 1: the bearer");
        let tls = iris_tls::client_config(None).expect("step 1: the TLS trust configuration");
        let client = Client::new(
            origin.clone(),
            Some(bearer.clone()),
            Arc::unwrap_or_clone(tls.clone()),
        );
        let feed = Feed {
            origin,
            token: Some(bearer),
            camera: CameraId::try_new("test").expect("step 2: the camera id"),
            kind: StreamKind::Main,
            tls,
        };

        let mut viewers = Vec::with_capacity(LIVE_SOCKETS);
        for id in ["test", "two", "three", "four"] {
            let camera_feed = Feed {
                camera: CameraId::try_new(id).expect("step 2: the camera id"),
                ..feed.clone()
            };
            for _ in 0..LIVE_SOCKETS_PER_STREAM {
                viewers.push(run_feed(camera_feed.clone()));
            }
        }
        assert_eq!(
            viewers.len(),
            LIVE_SOCKETS,
            "step 2: the feeds number {}",
            viewers.len()
        );
        samples_within(&viewers, "step 2").await;

        let extra = run_feed(Feed {
            camera: CameraId::try_new("five").expect("step 3: the camera id"),
            ..feed.clone()
        });
        let events = extra.events_within(2, "step 3").await;
        let FeedEvent::Failed { reason, .. } = &events[0] else {
            panic!("step 3: the first event is {:?}", events[0]);
        };
        assert!(reason.contains("503"), "step 3: the failure is {reason}");
        assert_eq!(
            events[1],
            FeedEvent::Restart,
            "step 3: the second event is {:?}",
            events[1]
        );
        assert_eq!(
            extra.sink.samples(),
            0,
            "step 3: the sink counted {} samples",
            extra.sink.samples()
        );

        let stopped = viewers.remove(0);
        stopped.stop("step 4").await;
        let samples = extra.sample_within("step 4").await;
        assert!(samples >= 1, "step 4: the feed gave {samples} samples");

        let cameras = client
            .cameras()
            .await
            .unwrap_or_else(|error| panic!("step 5: the camera list: {error}"));
        assert_eq!(
            cameras.len(),
            5,
            "step 5: the camera list holds {} cameras",
            cameras.len()
        );

        for viewer in viewers {
            viewer.stop("step 6").await;
        }
        extra.stop("step 6").await;
        daemon.stop_with_sigterm(&log);
    });
}

/// A camera whose keyframes are twelve seconds apart plays in a live session
/// at once through more than one keyframe interval, with no failed session.
/// A second session joining between two keyframes plays within two seconds.
#[test]
fn a_camera_whose_keyframes_are_twelve_seconds_apart_plays_without_a_failed_session() {
    let runtime = Runtime::new().unwrap();
    let plan = Plan {
        gops: 4,
        frames_per_gop: 120,
        frame_ticks: Ticks::new(9_000),
        idr_len: 20_000,
        trail_len: 400,
        ..Plan::default()
    };
    let camera = start_camera_of(&runtime, plan);
    let dir = tempfile::tempdir().unwrap();
    let reserved = TcpListener::bind("127.0.0.1:0").unwrap();
    let listen = reserved.local_addr().unwrap();
    drop(reserved);
    let config = write_config(dir.path(), listen, camera);
    let notify_path = dir.path().join("notify.sock");
    let notify = UnixDatagram::bind(&notify_path).unwrap();
    notify
        .set_read_timeout(Some(Duration::from_millis(50)))
        .unwrap();
    let log = dir.path().join("daemon.log");
    let mut daemon = Daemon::spawn(&config, &notify_path, &log);
    daemon.wait_until_ready(&notify, &log);

    runtime.block_on(async {
        let origin = ApiOrigin::parse(&format!("http://{listen}"), PlainHttp::LoopbackOnly)
            .expect("step 1: the origin");
        let bearer = Bearer::try_new(TOKEN).expect("step 1: the bearer");
        let tls = iris_tls::client_config(None).expect("step 1: the TLS trust configuration");
        let client = Client::new(
            origin.clone(),
            Some(bearer.clone()),
            Arc::unwrap_or_clone(tls.clone()),
        );
        let feed = Feed {
            origin,
            token: Some(bearer),
            camera: CameraId::try_new("test").expect("step 1: the camera id"),
            kind: StreamKind::Main,
            tls,
        };

        let running = run_feed(feed.clone());
        let samples = running.sample_within("step 2").await;
        assert!(samples >= 1, "step 2: the feed gave {samples} samples");

        let (events, rose) = look_for_fourteen_seconds(&running).await;
        assert!(events.is_empty(), "step 3: the feed sent {events:?}");
        assert!(
            rose >= 100,
            "step 3: the feed counted {rose} samples over fourteen seconds"
        );

        let second = run_feed(feed);
        let samples = second
            .sample_within_limit(Duration::from_secs(2), "step 4")
            .await;
        assert!(
            samples >= 1,
            "step 4: the second feed gave {samples} samples"
        );

        let cameras = client
            .cameras()
            .await
            .unwrap_or_else(|error| panic!("step 5: the camera list: {error}"));
        assert_eq!(
            cameras.len(),
            1,
            "step 5: the camera list holds {} cameras",
            cameras.len()
        );

        running.stop("step 5").await;
        second.stop("step 5").await;
        daemon.stop_with_sigterm(&log);
    });
}
