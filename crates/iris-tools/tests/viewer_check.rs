//! The `viewer-check` command as a process against a fake daemon on the
//! loopback: its failures before any request, its lines when the daemon lists a
//! camera with no recording, and the requests the fake hears. The playlist, the
//! keyframe, the live feed, and the export need a daemon with a recording; the
//! run against a daemon holds them.

use std::collections::HashMap;
use std::ffi::OsString;
use std::io::{self, BufRead as _, BufReader, Write as _};
use std::net::{TcpListener, TcpStream};
use std::os::unix::ffi::OsStringExt as _;
use std::os::unix::process::ExitStatusExt as _;
use std::process::{Child, Command, Output, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use rustix::process::{Pid, Signal, kill_process};

/// The bearer every request carries.
const BEARER: &str = "sentinel-token";
/// The camera list of a fake daemon that runs one camera.
const CAMERAS: &str = r#"[{"id":"cam1","name":"Front","provisioned":false}]"#;

/// Runs `iris-tools viewer-check` with `variables` set or removed explicitly.
fn run(variables: &[(&str, &str)]) -> Output {
    run_with(variables, &[])
}

/// Runs `iris-tools viewer-check` with `args` after its subcommand, and with
/// `variables` set or removed explicitly.
fn run_with(variables: &[(&str, &str)], args: &[&str]) -> Output {
    let mut command = Command::new(env!("CARGO_BIN_EXE_iris-tools"));
    command
        .args(["viewer-check"])
        .args(args.iter().copied())
        .env_remove("IRISD_API")
        .env_remove("IRISD_TOKEN")
        .envs(variables.iter().copied());
    command.output().expect("the command runs")
}

/// What the command wrote to its standard output.
fn stdout(output: &Output) -> String {
    String::from_utf8_lossy(&output.stdout).into_owned()
}

/// What the command wrote to its standard error.
fn stderr(output: &Output) -> String {
    String::from_utf8_lossy(&output.stderr).into_owned()
}

/// `line` with its milliseconds replaced by `<ms>`.
fn timed(line: &str) -> String {
    let (head, rest) = line.rsplit_once(" in ").expect("a timed line");
    let millis = rest.strip_suffix(" ms").expect("a line of milliseconds");
    assert!(millis.chars().all(|c| c.is_ascii_digit()), "{line}");
    format!("{head} in <ms> ms")
}

/// One request the fake heard: its request line and whether the bearer crossed.
struct Seen {
    line: String,
    bearer: bool,
}

/// A fake daemon on the loopback that answers by path, and records each
/// request.
struct Fake {
    origin: String,
    seen: Arc<Mutex<Vec<Seen>>>,
    stop: Arc<AtomicBool>,
    running: Option<JoinHandle<()>>,
}

impl Fake {
    /// Starts a fake that answers `replies`, and gives 404 to every other path.
    fn serve(replies: &[(&str, u16, &str)]) -> Fake {
        let listener = TcpListener::bind("127.0.0.1:0").expect("a loopback listener");
        listener
            .set_nonblocking(true)
            .expect("a nonblocking listener");
        let port = listener
            .local_addr()
            .expect("the listener's address")
            .port();
        let replies: HashMap<String, (u16, String)> = replies
            .iter()
            .map(|(path, status, body)| ((*path).to_owned(), (*status, (*body).to_owned())))
            .collect();
        let seen = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let recorded = Arc::clone(&seen);
        let ended = Arc::clone(&stop);
        let running = thread::spawn(move || {
            while !ended.load(Ordering::Relaxed) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        if let Ok(request) = answer(stream, &replies) {
                            recorded.lock().expect("the requests").push(request);
                        }
                    }
                    Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(1));
                    }
                    Err(_) => break,
                }
            }
        });
        Fake {
            origin: format!("http://127.0.0.1:{port}"),
            seen,
            stop,
            running: Some(running),
        }
    }

    /// Starts a fake that reads one request to its blank line, records it, and
    /// answers nothing.
    fn silent() -> Fake {
        let listener = TcpListener::bind("127.0.0.1:0").expect("a loopback listener");
        listener
            .set_nonblocking(true)
            .expect("a nonblocking listener");
        let port = listener
            .local_addr()
            .expect("the listener's address")
            .port();
        let seen = Arc::new(Mutex::new(Vec::new()));
        let stop = Arc::new(AtomicBool::new(false));
        let recorded = Arc::clone(&seen);
        let ended = Arc::clone(&stop);
        let running = thread::spawn(move || {
            let mut open = Vec::new();
            while !ended.load(Ordering::Relaxed) {
                match listener.accept() {
                    Ok((stream, _)) => {
                        stream
                            .set_nonblocking(false)
                            .expect("a blocking connection");
                        if let Ok(request) = read_request(&stream) {
                            recorded.lock().expect("the requests").push(request);
                            open.push(stream);
                        }
                    }
                    Err(error) if error.kind() == io::ErrorKind::WouldBlock => {
                        thread::sleep(Duration::from_millis(1));
                    }
                    Err(_) => break,
                }
            }
            drop(open);
        });
        Fake {
            origin: format!("http://127.0.0.1:{port}"),
            seen,
            stop,
            running: Some(running),
        }
    }

    /// The fake's origin.
    fn origin(&self) -> &str {
        &self.origin
    }

    /// Whether the fake heard a request.
    fn heard(&self) -> bool {
        !self.seen.lock().expect("the requests").is_empty()
    }

    /// The path before the query of each request, in order.
    fn paths(&self) -> Vec<String> {
        self.seen
            .lock()
            .expect("the requests")
            .iter()
            .map(|seen| path_of(&seen.line).to_owned())
            .collect()
    }

    /// Whether each request carried the bearer, in order.
    fn bearers(&self) -> Vec<bool> {
        self.seen
            .lock()
            .expect("the requests")
            .iter()
            .map(|seen| seen.bearer)
            .collect()
    }
}

impl Drop for Fake {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(running) = self.running.take() {
            running.join().expect("the fake ends");
        }
    }
}

/// Reads one request of `stream` to its blank line, giving its request line
/// and whether its head carried the bearer.
fn read_request(stream: &TcpStream) -> io::Result<Seen> {
    let mut reader = BufReader::new(stream.try_clone()?);
    let mut request_line = String::new();
    if reader.read_line(&mut request_line)? == 0 {
        return Err(io::Error::new(
            io::ErrorKind::UnexpectedEof,
            "no request line",
        ));
    }
    let mut bearer = false;
    loop {
        let mut header = String::new();
        if reader.read_line(&mut header)? == 0 {
            break;
        }
        let header = header.trim_end_matches("\r\n");
        if header.is_empty() {
            break;
        }
        if let Some((name, value)) = header.split_once(':')
            && name.trim().eq_ignore_ascii_case("authorization")
            && value.trim() == "Bearer sentinel-token"
        {
            bearer = true;
        }
    }
    Ok(Seen {
        line: request_line.trim_end().to_owned(),
        bearer,
    })
}

/// Answers one request of `stream` by its path, giving its request line and
/// whether its head carried the bearer.
fn answer(stream: TcpStream, replies: &HashMap<String, (u16, String)>) -> io::Result<Seen> {
    stream.set_nonblocking(false)?;
    let seen = read_request(&stream)?;
    let path = path_of(&seen.line);
    let (status, body) = replies
        .get(path)
        .cloned()
        .unwrap_or((404, "{\"error\":\"none\"}".to_owned()));
    let reason = match status {
        200 => "OK",
        401 => "Unauthorized",
        404 => "Not Found",
        _ => "",
    };
    let response = format!(
        "HTTP/1.1 {status} {reason}\r\ncontent-type: application/json\r\n\
         content-length: {}\r\nconnection: close\r\n\r\n{body}",
        body.len()
    );
    let mut writer = stream;
    writer.write_all(response.as_bytes())?;
    Ok(seen)
}

/// The path of `request_line` before its query.
fn path_of(request_line: &str) -> &str {
    request_line
        .split(' ')
        .nth(1)
        .unwrap_or_default()
        .split('?')
        .next()
        .unwrap_or_default()
}

/// A child of `viewer-check`, killed when it drops.
struct Running(Option<Child>);

impl Running {
    /// Starts the command with `variables` set or removed explicitly.
    fn start(variables: &[(&str, &str)]) -> Running {
        let mut command = Command::new(env!("CARGO_BIN_EXE_iris-tools"));
        command
            .args(["viewer-check"])
            .env_remove("IRISD_API")
            .env_remove("IRISD_TOKEN")
            .envs(variables.iter().copied())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());
        Running(Some(command.spawn().expect("the command starts")))
    }

    /// The child's process id.
    fn pid(&self) -> Pid {
        let child = self.0.as_ref().expect("the child runs");
        let raw = i32::try_from(child.id()).expect("a process id fits in i32");
        Pid::from_raw(raw).expect("a process id")
    }

    /// Waits for the child's exit within ten seconds, killing it when it does
    /// not exit, and gives its output.
    fn wait(mut self) -> Output {
        let mut child = self.0.take().expect("the child runs");
        let deadline = Instant::now() + Duration::from_secs(10);
        while Instant::now() < deadline {
            if child.try_wait().expect("the child's status").is_some() {
                return child.wait_with_output().expect("the child's output");
            }
            thread::sleep(Duration::from_millis(10));
        }
        child.kill().expect("the child is killed");
        let output = child.wait_with_output().expect("the child's output");
        panic!("the child did not exit within ten seconds: {output:?}");
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        if let Some(mut child) = self.0.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }
}

/// Runs `viewer-check` against a fake that answers nothing, sends `signal`
/// once its first request is heard, and gives its output.
fn run_at_signal(signal: Signal) -> Output {
    let fake = Fake::silent();
    let child = Running::start(&[("IRISD_API", fake.origin()), ("IRISD_TOKEN", BEARER)]);
    let deadline = Instant::now() + Duration::from_secs(10);
    while !fake.heard() && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(10));
    }
    assert!(fake.heard(), "the child sent its first request");
    kill_process(child.pid(), signal).expect("the signal reaches the child");
    child.wait()
}

#[test]
fn a_run_without_the_variables_names_the_origin() {
    let output = run(&[]);
    assert_eq!(output.status.code(), Some(1));
    assert!(
        stderr(&output).contains("viewer-check: export the daemon's origin as IRISD_API"),
        "{}",
        stderr(&output)
    );
    assert_eq!(stdout(&output), "");
}

#[test]
fn an_empty_origin_is_absent() {
    let output = run(&[("IRISD_API", ""), ("IRISD_TOKEN", BEARER)]);
    assert_eq!(output.status.code(), Some(1));
    assert!(
        stderr(&output).contains("viewer-check: export the daemon's origin as IRISD_API"),
        "{}",
        stderr(&output)
    );
    assert_eq!(stdout(&output), "");
}

#[test]
fn an_empty_bearer_is_absent() {
    let output = run(&[("IRISD_API", "http://127.0.0.1:1"), ("IRISD_TOKEN", "")]);
    assert_eq!(output.status.code(), Some(1));
    assert!(
        stderr(&output).contains("viewer-check: export the bearer as IRISD_TOKEN"),
        "{}",
        stderr(&output)
    );
    assert_eq!(stdout(&output), "");
}

#[test]
fn an_origin_that_is_no_url_names_the_origin() {
    let output = run(&[("IRISD_API", "not a url"), ("IRISD_TOKEN", BEARER)]);
    assert_eq!(output.status.code(), Some(1));
    assert!(
        stderr(&output).contains("viewer-check: the origin"),
        "{}",
        stderr(&output)
    );
}

#[test]
fn a_plain_http_origin_outside_the_loopback_is_refused() {
    let output = run(&[
        ("IRISD_API", "http://192.0.2.1:8080"),
        ("IRISD_TOKEN", BEARER),
    ]);
    assert_eq!(output.status.code(), Some(1));
    assert!(
        stderr(&output).contains("viewer-check: the origin"),
        "{}",
        stderr(&output)
    );
    assert!(
        stderr(&output).contains("refusing plain HTTP"),
        "{}",
        stderr(&output)
    );
}

#[test]
fn a_run_on_a_recordingless_camera_prints_each_line() {
    let fake = Fake::serve(&[
        ("/api/cameras", 200, CAMERAS),
        ("/api/streams/cam1/main/segments", 200, "[]"),
        ("/api/events", 200, "[]"),
    ]);
    let output = run(&[("IRISD_API", fake.origin()), ("IRISD_TOKEN", BEARER)]);
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    let lines: Vec<String> = stdout(&output).lines().map(str::to_owned).collect();
    assert_eq!(lines.len(), 5, "{lines:?}");
    assert_eq!(timed(&lines[0]), "cameras: 1 in <ms> ms");
    assert_eq!(
        timed(&lines[1]),
        "segments: 0 in the last ten minutes, in <ms> ms"
    );
    assert_eq!(timed(&lines[2]), "events: 0 in the last day, in <ms> ms");
    assert_eq!(
        lines[3],
        "nothing was recorded in the last ten minutes: \
         no playlist and no keyframe were asked for"
    );
    assert_eq!(
        lines[4],
        "viewer-check: the camera list, the segments, and the events \
         of the daemon passed the check"
    );
}

#[test]
fn a_run_on_a_recordingless_camera_hears_three_requests() {
    let fake = Fake::serve(&[
        ("/api/cameras", 200, CAMERAS),
        ("/api/streams/cam1/main/segments", 200, "[]"),
        ("/api/events", 200, "[]"),
    ]);
    let output = run(&[("IRISD_API", fake.origin()), ("IRISD_TOKEN", BEARER)]);
    assert_eq!(output.status.code(), Some(0), "{output:?}");
    assert_eq!(
        fake.paths(),
        vec![
            "/api/cameras".to_owned(),
            "/api/streams/cam1/main/segments".to_owned(),
            "/api/events".to_owned(),
        ]
    );
    assert_eq!(fake.bearers(), vec![true, true, true]);
}

#[test]
fn an_empty_camera_list_stops_the_run() {
    let fake = Fake::serve(&[("/api/cameras", 200, "[]")]);
    let output = run(&[("IRISD_API", fake.origin()), ("IRISD_TOKEN", BEARER)]);
    assert_eq!(output.status.code(), Some(1));
    assert!(
        stderr(&output).contains("viewer-check: the daemon lists no camera"),
        "{}",
        stderr(&output)
    );
}

#[test]
fn a_zero_length_of_gaps_is_refused_without_a_request() {
    let fake = Fake::serve(&[]);
    let output = run_with(
        &[("IRISD_API", fake.origin()), ("IRISD_TOKEN", BEARER)],
        &["--live-gaps", "0"],
    );
    assert_ne!(output.status.code(), Some(0), "{output:?}");
    let text = stderr(&output);
    assert!(text.contains("live-gaps"), "{text}");
    assert!(!text.contains(fake.origin()), "{text}");
    assert!(stdout(&output).is_empty(), "{}", stdout(&output));
    assert!(fake.paths().is_empty(), "{:?}", fake.paths());
}

#[test]
fn a_refused_camera_list_names_no_bearer() {
    let fake = Fake::serve(&[(
        "/api/cameras",
        401,
        r#"{"error":"the bearer is not valid"}"#,
    )]);
    let output = run(&[("IRISD_API", fake.origin()), ("IRISD_TOKEN", BEARER)]);
    assert_eq!(output.status.code(), Some(1));
    assert!(
        stderr(&output).contains("viewer-check: the camera list"),
        "{}",
        stderr(&output)
    );
    assert!(!stderr(&output).contains(BEARER), "{}", stderr(&output));
    assert!(!stdout(&output).contains(BEARER), "{}", stdout(&output));
}

#[test]
fn a_daemon_that_cannot_be_reached_names_no_origin() {
    let listener = TcpListener::bind("127.0.0.1:0").expect("a loopback listener");
    let port = listener.local_addr().unwrap().port();
    drop(listener);
    let origin = format!("http://127.0.0.1:{port}");
    let output = run(&[("IRISD_API", &origin), ("IRISD_TOKEN", BEARER)]);
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    let err = stderr(&output);
    assert!(err.contains("viewer-check: the camera list"), "{err}");
    assert!(!err.contains("127.0.0.1"), "{err}");
    assert!(!err.contains(&port.to_string()), "{err}");
    assert!(!err.contains(BEARER), "{err}");
    let out = stdout(&output);
    assert!(!out.contains("127.0.0.1"), "{out}");
    assert!(!out.contains(&port.to_string()), "{out}");
    assert!(!out.contains(BEARER), "{out}");
}

#[test]
fn a_refused_plain_http_origin_names_no_host() {
    // The refusal comes before any request, so nothing is sent to the address.
    let output = run(&[
        ("IRISD_API", "http://192.0.2.1:8080"),
        ("IRISD_TOKEN", BEARER),
    ]);
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    let err = stderr(&output);
    assert!(err.contains("viewer-check: the origin"), "{err}");
    assert!(err.contains("refusing plain HTTP"), "{err}");
    assert!(!err.contains("192.0.2.1"), "{err}");
    assert!(!err.contains("8080"), "{err}");
    assert!(!err.contains(BEARER), "{err}");
    let out = stdout(&output);
    assert!(!out.contains("192.0.2.1"), "{out}");
    assert!(!out.contains("8080"), "{out}");
    assert!(!out.contains(BEARER), "{out}");
}

#[test]
fn a_bearer_that_is_not_utf8_is_not_printed() {
    let mut bytes = BEARER.as_bytes().to_vec();
    bytes.push(0xff);
    let bearer = OsString::from_vec(bytes);
    let output = Command::new(env!("CARGO_BIN_EXE_iris-tools"))
        .args(["viewer-check"])
        .env_remove("IRISD_API")
        .env_remove("IRISD_TOKEN")
        .env("IRISD_API", "http://127.0.0.1:1")
        .env("IRISD_TOKEN", bearer)
        .output()
        .expect("the command runs");
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    assert!(!stdout(&output).contains(BEARER), "{}", stdout(&output));
    assert!(!stderr(&output).contains(BEARER), "{}", stderr(&output));
    assert!(
        stderr(&output).contains("IRISD_TOKEN is not valid UTF-8"),
        "{}",
        stderr(&output)
    );
}

#[test]
fn an_origin_that_is_not_utf8_is_not_printed() {
    let mut bytes = b"http://viewer:sentinel-password@127.0.0.1:9/".to_vec();
    bytes.push(0xff);
    let origin = OsString::from_vec(bytes);
    let output = Command::new(env!("CARGO_BIN_EXE_iris-tools"))
        .args(["viewer-check"])
        .env_remove("IRISD_API")
        .env_remove("IRISD_TOKEN")
        .env("IRISD_API", origin)
        .env("IRISD_TOKEN", BEARER)
        .output()
        .expect("the command runs");
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    assert!(
        !stdout(&output).contains("sentinel-password"),
        "{}",
        stdout(&output)
    );
    assert!(
        !stderr(&output).contains("sentinel-password"),
        "{}",
        stderr(&output)
    );
}

#[test]
fn a_run_ends_with_its_step_at_sigint() {
    let output = run_at_signal(Signal::INT);
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    assert_eq!(output.status.signal(), None, "{output:?}");
    assert!(
        stderr(&output).contains("viewer-check: interrupted"),
        "{}",
        stderr(&output)
    );
    assert!(!stdout(&output).contains(BEARER), "{}", stdout(&output));
    assert!(!stderr(&output).contains(BEARER), "{}", stderr(&output));
}

#[test]
fn a_run_ends_with_its_step_at_sigterm() {
    let output = run_at_signal(Signal::TERM);
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    assert_eq!(output.status.signal(), None, "{output:?}");
    assert!(
        stderr(&output).contains("viewer-check: interrupted"),
        "{}",
        stderr(&output)
    );
    assert!(!stdout(&output).contains(BEARER), "{}", stdout(&output));
    assert!(!stderr(&output).contains(BEARER), "{}", stderr(&output));
}
