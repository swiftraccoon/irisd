# iris-tools

The operations and research tools beside the daemon, as one binary with subcommands. They
need no hardware except the two camera probes. No tool changes the recording service or a
camera's configuration: `onvif-call` sends only `Get…` operations and the PullPoint
subscription operations, and refuses any other body before it sends a request. Passwords and
tokens come from environment variables named on the command line (`--password-env`,
`--token-env`), so no operator secret is stored in a file, shown in process listings, or kept
in shell history; `replay-bench` writes the API token it generates for the daemon under test
into its private root.

## What it provides

- `iris-tools daemon-stats LOG` — summarises an `irisd run --stats-interval` log: median,
  minimum, and maximum frames per second per stream between samples, stall intervals
  (samples under half the median), holds, gaps, and camera clock offsets, each event feed keyed
  by camera and source, the writer and catalog latency and queue peaks, catalog
  event-state/pruning/admission totals, the process CPU and RSS range with loop-lag and
  retention peaks, the first 200 `gap`, `selfcheck`, `retention pass`, and slow-I/O lines
  (each cut at 220 characters, then a count of the rest), and every other line deduplicated
  with its timestamps masked (cut at 200 characters). ANSI colour codes are stripped; a
  `journalctl -o cat` export works as input.
- `iris-tools soak-sample --out DIR --unit UNIT [--disk DEV] [--iface IF] [--subnet CIDR]
  [--no-journal] [--print] [--api URL [--token-env VAR] [--ca-file PEM] [--api-check-every MIN]
  [--kinds main,sub]]` — one host-side sample per run, meant for a systemd user timer every
  minute beside a running service. `UNIT` is a system service: its cgroup is read under
  `system.slice`, and `systemctl show` and `journalctl -u` ask the system manager. A sample
  holds the unit's state and restart count, the service cgroup's CPU user/system split, memory
  split, and bytes written per device (write amplification against the daemon's payload
  counter), `/proc/diskstats`, pressure stall information, NIC counters, a TCP retransmit and
  RTT summary for the camera subnet, the NTP offset, the process's RSS, threads, faults, and
  context switches, and the host's available, cached, dirty, and writeback memory, load, and
  uptime, as one JSON line in `host.jsonl`. The unit's journal lines since the previous run
  are appended to `journal.log` through a cursor file; the first export, with no cursor yet,
  covers only the service's running invocation, and a failed export is removed again, so the
  next run exports those lines once. A section that cannot be read becomes an `error` field,
  and a value that cannot be parsed is `null`, never a zero. API checks are off unless
  `--api-check-every` is positive; a check runs in each minute since the epoch that the value
  divides (`health`, selected catalog failure/admission metrics, cameras, the last 15 minutes
  of segments, and a 10-minute VOD playlist per stream with byte-range continuity) and lands
  in `api.jsonl`. Every request, the `/metrics` scrape included, carries the bearer token when
  `--token-env` names one, since `/metrics` requires the root token unless the daemon sets
  `[api] public_metrics`; without a token the scrape works only against public metrics. An
  `https` API behind a proxy with a private CA is verified with the platform's trust store plus
  the authorities in `--ca-file` (the `iris-tls` configuration the viewer uses), built when a
  check is due, so a trust failure is that check's `error`. The API base must be a literal
  loopback URL; redirects, oversized responses, camera ids and stream kinds the daemon would
  not accept, duplicate identities, excessive fan-out, and checks beyond the absolute request
  budget fail explicitly. A missing output directory is created with mode 0700; a directory
  already there must be owned by the caller and not writable by its group or others, and its
  mode is never changed. The directory is locked and accessed without following artifact
  symlinks.
- `iris-tools soak-report DIR [--since TIME] [--until TIME]` — turns a sampler directory into
  the soak figures: runs and restarts with downtime, process CPU and RSS trend with a slope per
  day and first- and last-hour means, loop-lag and retention peaks, writer and catalog
  latency/queue peaks, catalog event-state and admission totals, the container overhead
  between the daemon's file and payload counters, every stream (rate, stalls, reconnects,
  gaps, holds, camera clock offset range) and each event feed keyed by camera and source, gap
  totals per stream and cause with the first 50 gap lines, retention passes, self-checks
  (passed, failed, skipped), host-side figures (cgroup CPU split and memory, write
  amplification as the cgroup's bytes written over the payload received in the same sampled
  intervals, with the share of the span those intervals cover, pressure, NIC and TCP errors,
  NTP offset), the API checks, and a criteria table: soak length and stream count, restarts,
  gaps, drops and disconnections, root free space, API problems, write amplification,
  container overhead, resource trends, catalog and retention failures/rejections, writer
  errors, watchdog/self-check state, and journal problems. Recovery after a crash or power cut
  and the playback, export, and event-latency criteria of `docs/research/08-roadmap.md` need
  evidence of their own. A VOD discontinuity is expected while the checked playlist still
  spans a daemon start the journal shows; outside that bounded horizon, and after the start of
  a capture or a window, it is an API problem. retina's `unknown rtcp ssrc` warnings are
  counted apart from the journal problems: a test camera's sender reports carry an SSRC that
  does not match its stream, and the daemon's clock is authoritative.
  The startup prefix (configuration warnings, the descriptor limit, state-mode repairs,
  unavailable roots, the sandbox decision, and the catalog opening) begins the starting run;
  reconciliation after a prior run's statistics also detects a restart without a `stopped`
  line. Recovery, warnings, and cumulative counters stay separate per run. The interval from
  the preceding run's last observed line to the startup prefix includes possible downtime and
  is labelled as unobserved after an unclean stop. Windowed cumulative values start from the
  last row before `--since`, which no gauge, peak, or sample count includes, and counter
  resets do not become rates. Missing and truncated sampler series, and records that are not
  JSON with a valid `ts`, are reported rather than failing the report; a journal line that is
  not UTF-8 or has an invalid timestamp is skipped and counted. Cgroup write amplification
  stays unmeasured unless two compatible samples establish it. A journal export without
  process identities cannot establish exact crash times or distinguish attempts that emit only
  repeated unavailable-root messages; arbitrary warnings do not prove a restart. The journal
  and the sampler series are read line by line: statistics rows outside the window are dropped
  as they arrive, keeping only the last row before `--since` as the baseline, so a short window
  costs little memory however long the soak. `daemon-stats` also reads line by line. Both
  tools fail on a line longer than 1 MiB.
- `iris-tools replay-bench --file RECORDING --root SCRATCH --irisd BIN --replay BIN
  [--cameras N] [--seconds S] [--port PORT] [--api-port PORT] [--stats-interval 30s]
  [--read-interval-ms MS] [--recv-low-water-kib KIB] [--extra-arg FLAG] [--replay-arg=FLAG]
  [--perf SECONDS] [--label TEXT] [--keep]` — measures the daemon against synthetic cameras
  served by `iris-replay` from a recording, with no hardware involved, and prints one JSON
  line: payload rate, CPU user and system percent of one core, wake-ups per second, RSS,
  frames, reconnects, drops, and cost per megabit. The defaults are one camera, 120 s (25 s to
  a day), replay port 18554, API port 18600, and a 30 s statistics interval (a number with an
  `ms`, `s`, or `m` suffix, from 0.1 s to 1 h). Payload, CPU, and wake-ups use the same
  interval after 20 s of warm-up: timestamped counter snapshots determine the shared
  endpoints, and counters interpolate to those endpoints before subtraction. A run needs two
  statistics snapshots and a positive shared interval; otherwise it fails with a request to
  lengthen the run or shorten `--stats-interval`. The daemon's standard output and error share
  one descriptor of `ROOT/irisd.log`. `--perf` samples the daemon with `perf record -g`
  (through `sudo -n`, kernel frames included) after the warm-up. The tool creates
  `ROOT/perf.data` itself (exclusively, mode 0600, never through a symlink) and hands it to
  `perf record -o -` as standard output, so the privileged process resolves no path inside the
  root and nothing is `chown`ed; afterwards the tool checks through its own descriptor that the
  file is nonempty and still named `perf.data`. The file holds perf's pipe format: read it with
  `perf report -i - < ROOT/perf.data`, or convert it to the seekable format with
  `perf inject -i - -o FILE < ROOT/perf.data`. The root must be at least three components below
  `/`, not named `tmp`, `home`, `var`, `mnt`, or `target`, and neither inside nor containing the
  working directory. It must be fresh, or carry the tool's ownership marker and have mode 0700,
  and its parent must be owned by the caller or root and not writable by others without the
  sticky bit; symlinked, unmarked, and group- or other-accessible roots are rejected. Before a
  run the tool resets `run/`, `state/`, and the previous run's `bench.toml`, logs, and
  `perf.data` in the root; afterwards it deletes `run/` unless `--keep` is given. Child process
  groups have bounded shutdown, SIGINT and SIGTERM stop the run with the same cleanup, replay
  remains monitored, and a result requires the expected positive stream counters without a
  realtime clock step. Results belong in `docs/` with the date and the exact command
  (`AGENTS.md` rule 3).
- `iris-tools rtsp-probe --password-env VAR HOST_IP USER SECONDS SUBTYPE META_OUT
  [KEEPALIVE|0] [PATH|-] [SOCKET_TIMEOUT]` — speaks RTSP over TCP to the literal IPv4 or IPv6
  address `HOST_IP` on port 554 (digest authentication with the password read from the
  environment variable `VAR`), sets up the video track interleaved and the ONVIF metadata
  track when present, and streams for `SECONDS` (0.1 to 86,400). It then reports RTP
  packetisation (FU/AP/single), marker use, sequence gaps, the RTP timestamp delta histogram
  with backward steps counted, RTP clock against host clock drift (ppm), key frames and GOP
  lengths by the H.265 random-access types the daemon uses, RTCP sender-report cadence and
  NTP sanity, and ONVIF metadata traffic. The vendor's `realmonitor` path is built from
  `SUBTYPE`; `PATH` overrides it. `KEEPALIVE` sets the `GET_PARAMETER` period (default 25 s,
  0 disables it) and `SOCKET_TIMEOUT` (default 8 s) ends the run when no data arrives, which is
  how session stalls are measured. The report covers whatever arrived, also when the run stops
  on a stall or an error; a refused request, a malformed response or packet, fewer than two
  frames, or a keepalive left unanswered for the socket timeout then fails the run. Connect,
  request, response, and overall deadlines are bounded, and the end of the run is its own
  outcome rather than a stall or an error. RTSP status/CSeq, control-message limits, and every
  RTP/RTCP length are validated, the channels the camera's `SETUP` answer names are followed,
  the figures are running summaries of bounded size, and a bounded `TEARDOWN` is attempted
  after every successful setup, its failure reported beside any other. `META_OUT` receives
  camera-controlled bytes, so it must be an absent path or a caller-owned regular file with a
  single link; it is emptied when the run starts and then holds this run's sample. A symlink,
  FIFO, device, or hard-linked file is refused before anything is written. Keep it in a
  directory only the caller can write.
- `iris-tools onvif-call --password-env VAR [--no-tls-verify] USER SERVICE_URL BODY_XML LIMIT
  [OFFSET_SECONDS]` — one ONVIF SOAP call with a WS-UsernameToken password digest over the
  password in `VAR`. `BODY_XML` is one `Get…` operation or one of
  `CreatePullPointSubscription`, `PullMessages`, `Renew`, and `Unsubscribe`, whose
  subscriptions expire; any other body is refused before a request is sent. Without
  `OFFSET_SECONDS` the tool first sends the device service the unauthenticated
  `GetSystemDateAndTime` to compensate for the camera's clock offset, so a call makes at most
  two HTTP requests. Some devices misreport UTC by an hour yet check the token against their
  true clock: pass `0` to use host time, or any explicit offset in seconds. At most `LIMIT`
  bytes (1 to 4 MiB) of the response are printed, escaped for the terminal; a longer response
  is cut there and marked, and an HTTP error status is reported with the start of its body.
  `--no-tls-verify` turns certificate verification off (any certificate is accepted), for an
  `https` camera with a self-signed certificate, as the daemon does with `tls_verify = false`.
  Redirects are disabled, the clock response is bounded, camera UTC is checked, and XML text
  is escaped.
- `iris-tools gh-commit -m HEADLINE [--body TEXT] [--repo OWNER/NAME] [--branch NAME]
  [--hostname HOST] [--dry-run]` — commits the difference between the remote branch head and
  the pinned local `HEAD` through the GitHub GraphQL API (`createCommitOnBranch`, through
  `gh`), so GitHub signs the commit. Each run first plans, changing no branch and no recovery
  state; `--dry-run` prints what it would publish, recover, or adopt and stops there. A
  publication first holds the headline and body to the commit rules of `standards`, against
  every path and lockfile package the commit will hold, and publishes nothing when a finding
  stands; `--dry-run` reports the findings too. Before
  adopting a published commit, the tool requires the mutation's answer to show a valid
  signature made by GitHub, exactly one parent equal to the remote head it built on, and the
  requested headline and body; a published commit that fails is reported as published but not
  adopted, keeps its recovery state, and the tool exits non-zero. Recovering a pending
  publication, or adopting a remote head that already carries the local tree, requires the
  REST API's signature verification and a single parent: the recorded remote head, or a commit
  already in the local history. It then verifies the exact tree and compare-and-swap adopts
  that OID locally. The checked-out branch and requested target must match; an identifiable
  GitHub origin must also match, while repositories without one require explicit
  host/repository arguments. Every `gh` call is host-qualified and the git fetches name the
  `origin` remote; each is bounded and supervised, output pipes included, and remote output
  is escaped before it is printed. Durable recovery state preserves a returned published OID
  until local adoption completes. The working tree and submodules must be clean: commit
  locally first, then publish. The API builds on the remote head, so a root commit cannot be
  made this way.
- `iris-tools standards tree | commits RANGE [--lenient] | message FILE | hooks` — the rules of
  `STANDARDS.md` and the root `AGENTS.md` that a program can decide (`STANDARDS.md` §1 lists
  them). `tree` reads every file git tracks or would track, so a breach is found before it is
  staged. It checks the names its documents give against the code of those files. It reads the
  comments of a Swift file under the prose rules, the names of its tests, and the name its
  code gives a preference suite. It refuses two tests of one name in one test target of a
  Swift package, which `xcodebuild` runs under one identifier. It checks
  the rustdoc of each public item of a library for an example, and each error text of a crate
  for a test that asserts it. `commits` reads each commit of a range, its message and the paths
  and lockfile packages it changes; `message` reads the message of the commit being made against
  what is staged, for the `commit-msg` hook; `hooks` writes that hook and a `pre-commit` hook
  that runs `tree` into the clone's git directory, and leaves a hook of another content alone.
  Each check prints one line a finding, as a compiler does
  (`path:line: [rule] what is wrong`), and exits non-zero when one stands. `--lenient` prints
  what a message fails to say of its change as notes and fails only on a message's form.
  `standards.toml` at the repository's root holds the accepted exceptions; the gitignored
  `docs/local/denylist.txt` holds, one a line, the names no committed file may hold.
- `iris-tools doc` — documents the workspace of the working directory with warnings as errors,
  so that the links between its crates resolve. It runs `cargo check --workspace --locked` and
  then `cargo doc --workspace --no-deps --locked --jobs 1`: with jobs in parallel, rustdoc
  leaves links between the crates unresolved and reports nothing. After the check passes it
  empties the output directory, because a page from before the run can hold unresolved links.
  The output directory is `doc` in the target directory that `cargo metadata` names, `target/doc`
  by default. Emptying it has three costs: every run documents every crate, the pages of
  dependencies built there are removed, and a documentation pass that fails leaves only the pages
  it wrote. It makes the directory of each library in the output directory before it documents,
  and it documents again when Cargo empties the output directory for another rustc. The module
  documentation of `src/doc.rs` gives the whole account and the command's limits. It reads the
  target directory, the build directory, and the libraries from `cargo metadata` and reports a
  failure of that command with cargo's standard error. A library with `doc = false` in its
  manifest gets no directory. It refuses to run while `CARGO_BUILD_TARGET` or
  `CARGO_ENCODED_RUSTDOCFLAGS` is set. After the last documentation pass, when that pass
  succeeded, it fails with exit status 1 unless each library directory it made holds
  `index.html`. That is how it fails with `build.target` in a configuration file: Cargo then
  writes the documentation to another directory, where the command made no directory. It exits
  with cargo's status when the check or the documentation fails, and with 128 plus the signal's
  number when a signal stopped cargo. `just doc` runs it.
- `iris-tools viewer-check [--allow-insecure-http] [--ca-file FILE] [--live-gaps SECONDS]` —
  sends the reads of the Linux viewer's transport to a running daemon. Each answer passes the check
  of `iris-client`. The calls are the camera list, the segments of the first camera's main stream
  in the last ten minutes, and its events in the last day. They also include the playlist of that
  window and a keyframe at the start of the last segment. It reads thirty samples of a live feed of
  its sub stream, of its main stream, and of its sound when the camera has it. It requires that
  each init segment's configuration suits its feed, and prints what it configured.
  `--live-gaps SECONDS` reads each live feed of the camera for SECONDS seconds after the live feed
  checks. It prints the messages heard, the largest gap between two of them, and the sessions
  begun, as `gaps: 1500 messages of the sub stream in 60 s, the largest gap 68 ms, 1 session`. A
  feed of more than one session writes the plural, as `2 sessions`. SECONDS is at least one.
  The command also downloads an export of a minute of the main stream, written under the
  system's temporary directory and removed whether its init segment and scan pass the check of
  `iris_client::export_file` or fail.
  The export is asked for only when the last segment begins at or before the start of that minute
  and ends at or after its end. When it does not, the command prints that the last segment does not
  hold the minute of the export and asks for no export. `IRISD_API` names the origin and
  `IRISD_TOKEN` its bearer; neither is printed. A failure names no URL of the daemon, and an origin
  refused for plain HTTP is reported without its host. A failure of a TLS handshake keeps the words
  of the platform's verifier, which can name the subject of the certificate that the server
  presented.
  Every read leaves the daemon as it was. The command stops at the first read that fails, with a
  line naming it. It prints one line per read with counts and milliseconds, and a final line naming
  the reads that passed. A ten-minute window without a segment asks for no playlist, no keyframe,
  no live feed, and no export, and the command says so. The tests of `tests/viewer_check.rs` run
  the command as a process, some against a fake daemon on the loopback. `--allow-insecure-http`
  admits a plain-HTTP origin that is not the loopback, as the viewer's option of the same name
  does. `--ca-file FILE` trusts a CA besides the platform's roots, as the viewer's option of the
  same name.
- `iris-tools apple ffi` — on a Mac with Xcode, packages the binding of the Apple viewer.
  It builds `iris-ffi` alone as a static library for five targets: iOS, the iOS simulator on
  two architectures, and macOS on two. It builds at the deployment targets iOS 27.0 and macOS
  27.0, in a target directory named for them. It merges the simulator libraries and the macOS
  libraries with `lipo`, generates the Swift from the macOS library with the generator that
  `iris-ffi` builds, and assembles an XCFramework with `xcodebuild`. It packages the XCFramework
  and the Swift in the directory `package/generated` of that target directory. It puts that
  package under `apple/IrisKit/Generated/`, which git ignores, only when the two differ. They
  differ in a byte of a file, in a file that one of them lacks, or in a file that one has beyond
  the other. A package that is the same stays as it is, with its modification times, so the
  builds that follow compile no Swift again for a binding that did not change. The last line of
  the command says which it did: `the binding packaged`, or `the binding is the same as the one
  packaged, which stays as it is`. Before any build it lists the graph of the binding for each
  of the five targets, in one call of `cargo tree`. It stops when a graph holds `reqwest`,
  `tokio`, `rustls`, `cc`, a crate of the `aws-lc` family, or a crate whose name ends in `-sys`.
  It empties its directory `package` only after every library is built, and a run that fails
  leaves the package of an earlier run as it was. `just apple-ffi` runs it.
- `iris-tools apple check` — on a Mac, checks the Swift tree of the Apple viewer. It runs
  `apple ffi` first. It then runs `swift format lint --strict --recursive` over the
  hand-written Swift that exists: the manifest, the sources, and the tests of the package, and
  the sources of the app. It never lints the generated Swift. It then runs `swift test` over
  the package, with SwiftPM's build under `target/apple-swiftpm`. It then runs the tests of
  the package in an iOS simulator, with `xcodebuild test` over the scheme `IrisKit-Package`
  and its build under `target/apple-xcode-package`. It picks the simulator from what `xcrun
  simctl list devices available --json` prints: an iPhone of the newest iOS runtime listed, a
  booted one before any other. It boots, shuts down, and erases none, and it stops when no
  iPhone is listed. It keeps the output of that run in `target/apple-simulator/xcodebuild.log`
  and its result bundle in `target/apple-simulator/tests.xcresult`, and removes the bundle of
  an earlier run first. The exit status of `xcodebuild` alone does not pass the run: a run
  that lost its test process can end with success after a part of its tests
  (`docs/research/15-apple-clients.md` §3.27). The run fails when `xcodebuild` fails. It fails
  when the log holds `Restarting after unexpected exit` or `If you believe this error
  represents a bug`, or a warning of the compiler at a place in a source file. It fails unless
  the summary that `xcrun xcresulttool get test-results summary` gives says `Passed`, counts
  no failed test, and counts at least one test. The error names each of these that failed,
  the log, and the bundle. A run that passed prints one line with the tests that passed and
  the tests that were skipped. It then writes the Xcode
  project with `xcodegen` and builds the app with `xcodebuild` for macOS, the iOS simulator,
  and iOS, under `target/apple-xcode`. Each build is signed with the team of
  `apple/Signing.local.xcconfig`, and may ask Apple for a provisioning profile. The command
  stops before anything else when that file is absent. It stops at the first command that
  fails. It stops too when the tests or a build of the app print a warning: those commands
  end with success whatever the compiler warns of. Such a command runs to its end though
  what it prints can be passed on no further, and a warning in what it prints still counts.
  `just apple-check` runs it.
- `iris-tools apple signing` — on a Mac, writes `apple/Signing.local.xcconfig`, which git
  ignores, when the file is absent. The file sets automatic signing, the team, and the bundle
  identifier of the app. It lists the Apple Development certificates with `security`, reads
  the subject of each with `openssl`, and takes the team from the organizational unit. It
  stops when the certificates name no team or more than one. The bundle identifier is a fixed
  prefix and sixteen hexadecimal digits from the random source of the system. The file is
  created for its owner alone. No message of the command holds the team or the identifier.
  `just apple-signing` runs it.
- `iris-tools apple device` — on a Mac, packages the binding as `apple ffi` does, builds the
  signed app for one iPhone, installs it there with `xcrun devicectl`, and launches it. The
  phone is the one that the variable `IRIS_DEVICE` names, or else a line `IRIS_DEVICE = <udid>`
  of the signing file. Without either, it is the one paired physical iPhone that `devicectl`
  lists, and the command stops when that list holds none or more than one. The bundle
  identifier to launch is the one of the signing file. No message of the command holds a
  device identifier or the bundle identifier. `just apple-device` runs it.
  When `IRISD_API` and `IRISD_TOKEN` name a daemon, the command hands both to the app between
  the install and the launch. It writes them to a file for its owner alone under
  `target/apple-device`, has `devicectl` copy the file into the container of the app, and
  removes its own copy. One variable without the other stops the command.
- `iris-tools apple mac` — on a Mac, packages the binding, builds the signed Mac app, and
  opens it. When `IRISD_API` and `IRISD_TOKEN` name a daemon, it first leaves both for the app
  in a file for its owner alone. The file is in the directory of Application Support, under
  the home directory, named by the bundle identifier of the signing file. The file is moved
  into place whole, since the app reads it the moment it arrives. When the app cannot be
  opened, the command removes the file, so the bearer stays in no file that no app reads.
  `just apple-mac` runs it.
- `iris-tools apple live` — on a Mac, packages the binding and runs the suite `LiveDaemon` of the
  Swift package alone. The suite fetches the camera list of a running daemon and checks it. It
  reads a live feed of each kind of the first camera: its sub stream, its main stream, and its
  sound when it has sound. It notes what each init segment configured. It fetches the recording of
  a window of that camera through its checks. It reads the events of a day of that camera page
  after page, and downloads an export of a minute of that camera's main stream through the app's
  export and finds it whole. It leaves the line `export` with a note of its bytes. `IRISD_API`
  names the origin of the daemon and `IRISD_TOKEN` its bearer. The command stops when either is
  missing or empty. It reads neither value, and the suite inherits both. It fails when the tests
  end well without the line that each check of the suite leaves in a mark when it passed.
  `just apple-live` runs it.

## How it is used

```sh
cargo build --release -p irisd -p iris-replay -p iris-tools
target/release/iris-tools daemon-stats daemon.log
target/release/iris-tools soak-sample --out SOAK_DIR --unit irisd --disk DISK --iface IFACE \
  --subnet 192.0.2.0/24 --api http://127.0.0.1:8554 --token-env IRISD_API_TOKEN --api-check-every 60
target/release/iris-tools soak-report SOAK_DIR --since 2026-01-01T00:00:00Z
target/release/iris-tools replay-bench --file RECORDING.mp4 --cameras 14 --seconds 90 \
  --root SCRATCH --irisd target/release/irisd --replay target/release/iris-replay \
  --replay-arg=--pace
read -rs CAMERA_PASSWORD && export CAMERA_PASSWORD   # reads it without echo or shell history
mkdir -m 700 -p probe
target/release/iris-tools rtsp-probe --password-env CAMERA_PASSWORD HOST_IP user 90 0 probe/meta.xml
target/release/iris-tools onvif-call --password-env CAMERA_PASSWORD user \
  http://HOST_IP/onvif/event_service \
  '<GetEventProperties xmlns="http://www.onvif.org/ver10/events/wsdl"/>' 60000
target/release/iris-tools gh-commit -m 'fix(store): keep the sync phase across rotations'
```

`SCRATCH` lies at least three components below `/` and outside the working tree.

`iris-replay` on its own: `iris-replay --listen 127.0.0.1:8554 --mount main=recording.mp4`
serves `rtsp://127.0.0.1:8554/main` to at most `--max-connections` (default 256) clients at
once; a listener outside loopback needs `--allow-remote`, since the server has no
authentication; `--synth cam` serves a synthetic 1080p stream without a
file; `--drop-every N` and `--stall-after 30s --stall-for 10s` inject faults; `--once` stops
at the end of the file instead of repeating it. By default every RTP packet is written with
its own system call, as cameras send one TCP segment per packet, which reproduces the
receiver's per-packet wake-ups over loopback; `--burst` writes a whole frame at once and
`--pace` spreads a frame's packets over the frame interval as a camera on a slow link
delivers them. Pass replay flags through the driver as `--replay-arg=--pace`.

## Invariants and limits

- The statistics line field names and the startup messages the daemon writes
  (`07-architecture.md §9`) are the contract between `irisd` and `daemon-stats` and
  `soak-report`; a renamed field or reworded message changes all three.
- `soak-sample` never writes anywhere but its descriptor-pinned output directory, never opens
  a camera session, and asks the API only over a literal loopback address; a failed section
  becomes an `error` field in the sample rather than a false successful measurement.
- `replay-bench` binds only loopback ports and deletes only inside its marker-owned root;
  every child is supervised as a process group and reaped on exit.
- `rtsp-probe` opens one RTSP session and tears it down; `onvif-call` makes at most two
  sequential HTTP requests, the clock read unless `OFFSET_SECONDS` is given and then the call.
  The limits in the root `AGENTS.md` (rule 6) apply to running them.
- `gh-commit` reads additions from committed Git blobs and rejects added or changed
  symlinks, executable files, and submodules: the commit API cannot preserve their modes.
  It never follows a worktree symlink to obtain publishable bytes or overwrites a branch that
  moved after planning.

## Tests and measurements

Unit tests cover terminal-safe log parsing and statistics classification, strict RFC 3339
and camera UTC parsing, playlist and RTSP/RTP/RTCP/H.265 payload bounds, and output-path
confinement. They cover report completeness and window semantics: the baseline kept out of
gauges, the restart horizon, the writer's fractional `mib` total, container overhead across
daemon versions, and write amplification over matched intervals. They cover benchmark
root/config/clock safety and the perf command line, sampler directory modes, and the
authenticated metrics scrape. They cover passwords read from the environment and redacted from
`Debug`, metadata output refusing links and FIFOs, and the `onvif-call` operation check and
WS-Security digest. They cover GitHub target/mode parsing and the gh-commit plan, signature,
parent, and message checks. They cover every rule of `standards` with a text that breaks it and
texts that must pass, and its tree, range, and message modes against a git repository made for
the test. Of `doc` they cover the step after its first pass, its reading of `cargo metadata`,
the order of its steps, and its check of the index pages. They also run the probe's receive path
end to end against `iris-replay` on loopback, a clean end at the deadline and a stall included.
An integration test, `tests/doc.rs`, runs `doc` against a script in place of cargo: the commands
it runs, the status it exits with, the lines it prints, and the environment it refuses. Two
libFuzzer targets include the parser files by path: `tools_protocol` (the
probes' camera-facing parsers) and `tools_logs` (the log parsers). Measured results are in
`docs/research/11-multi-camera-results.md` (soak, and the reports' memory, which follows the
window rather than the soak) and `12-ingest-cost.md` (bench).

## Further reading

- [`docs/research/07-architecture.md`](../../docs/research/07-architecture.md) §9 — the
  statistics lines.
- [`docs/research/12-ingest-cost.md`](../../docs/research/12-ingest-cost.md) — the
  benchmark method and results.
- [`docs/research/01-camera-probe.md`](../../docs/research/01-camera-probe.md) — the probe
  session the camera tools were written for.
- [`crates/iris-replay/README.md`](../iris-replay/README.md) — the replay server.
- [`STANDARDS.md`](../../STANDARDS.md) §9 — the commit policy `gh-commit` serves.
