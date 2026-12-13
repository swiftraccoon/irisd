# iris-tools — rules for changing this crate

Read the root `AGENTS.md` and `STANDARDS.md` first. This crate is the one binary for the
project's own tooling; the reference pack rules out Python and other interpreters for
project tools, so every tool is a subcommand here. It has no library target and no public
API: `pub` marks what other modules of the binary use, every such item keeps its `///` docs,
and instants are `f64` seconds since the epoch because the reports compute rates and fits
over them.

## Invariants

- `rtsp-probe` opens one RTSP session and tears it down; `onvif-call` makes at most two
  sequential HTTP requests (the clock read unless `OFFSET_SECONDS` is given, then the call).
  Both read the password from the environment variable `--password-env` names
  (`secret::Password`, whose `Debug` is redacted), never from a positional argument or a file
  in the repository. Running them is bound by root rules 6 and 9.
- `onvif-call` refuses every body but one `Get…` operation or one PullPoint subscription
  operation (`check_read_only`) before it sends a request; keep that check in front of every
  request the tool makes.
- `rtsp-probe` writes its metadata sample only to an absent path or a caller-owned
  single-link regular file, opened without following links or blocking on a FIFO. The end of
  a run is an outcome (`Outcome::Completed`), not a stall or an error, and the report prints
  for whatever arrived before the verdict.
- Parsers of camera-controlled bytes live in `probe_parser.rs` and the log parsers in
  `logs.rs`; they never panic on input (root rule 8). The `tools_protocol` and `tools_logs`
  fuzz targets include `probe_parser.rs`, `logs.rs`, and `time.rs` by path, so those files use
  only the standard library, `anyhow`, and `crate::time`; a change to them runs
  `just fuzz-build`, and every parser added there joins a target.
- `soak-sample` is read-only towards the host and the service: `/proc`, `/sys`, the
  journal, `systemctl show`, `ss`, `chronyc`, and the API over loopback. A section that
  fails yields an `error` field, never a failed sample, so a timer keeps the series intact;
  a value that cannot be parsed is `null`; a failed journal export is truncated away, and the
  first one (no cursor yet) covers only the running invocation, which fits the helper timeout.
- The report tools parse the daemon's statistics lines by field name through
  `logs::statistics` and its startup messages by text (`report::startup_stage`), as
  `docs/research/07-architecture.md §9` lists them; a field renamed or a message reworded
  in the daemon changes here in the same change. Event-feed counters are independent per
  `(camera, source)` pair.
- Catalog summaries retain queue count/byte peaks, event-state/pruning fields, overload
  rejections, and reconciliation-required state so bounded-admission failures remain visible.
- Windowed figures keep the last row before `--since` apart (`report::Window`): it starts the
  cumulative counters and enters no gauge, peak, rate, or sample count. Container overhead
  reads the earliest daemon's file counters from its `process` line (`report::file_counters`).
- `replay-bench` is the harness behind every cost figure in `docs/research/12-ingest-cost.md`;
  rate calculations use counter deltas over a shared post-warm-up window for payload,
  CPU, and wake-ups. Changes to these calculations require remeasurement before making
  performance claims; saved results retain the provenance of their original harness.
- `gh-commit` publishes exactly the difference between `origin/<branch>` and the local
  `HEAD` and refuses a dirty working tree; it never force-updates a branch. Planning (`plan`)
  changes no branch and no recovery state, and `--dry-run` stops after it. Additions read
  committed blobs, and modes other than `100644` are rejected because the API cannot
  preserve executable files, symlinks, or submodules. Never read a symlink's worktree target.
  Nothing is adopted locally unless GitHub reports a valid GitHub signature, exactly one
  parent (the remote head the mutation built on, recorded in the recovery state), and the
  requested message (`verify_published_commit`); recovery, and adoption of a remote head
  that already carries the local tree, require REST verification and a single parent
  (`verified_rest_parent`). A failed check keeps the recovery state and exits non-zero.
- `soak-sample` sends the bearer to every API request it makes, `/metrics` included; it
  creates a missing output directory with mode 0700, never changes the mode of one it finds,
  and refuses one that its group or others can write. `replay-bench` writes `perf.data`
  through a descriptor it created; no privileged command touches a path inside the
  benchmark root.
- Startup messages (configuration warnings, the descriptor limit, state-mode repairs,
  unavailable roots, the sandbox decision, and catalog open) precede reconciliation and
  belong to the starting soak run. Their ordered stages distinguish repeated startup
  attempts; repeated state-mode and unavailable-root messages can belong to one attempt.
  Reconciliation after statistics or another reconciliation also starts a separate run,
  even without a `stopped` line. Keep recovery and cumulative counters separate per run;
  an unclean stop's unobserved interval is not an exact downtime measurement. Arbitrary
  warnings cannot establish a restart, and `catalog open` is not a catalog statistics row.
- `standards` is how `STANDARDS.md` and the root `AGENTS.md` are held to: a rule one of them
  states and a program can decide has its check, and a change to such a rule changes the check
  and `STANDARDS.md` §1 in the same commit. A rule that reads a fact (an address, a path that
  must exist, the width of Markdown prose) takes no waiver. The rules that read meaning from
  words or shapes do, the widths of Rust lines among them, and a waiver is a line in
  `standards.toml` with its reason. It is never a pattern loosened to let one text pass. A
  waiver also covers the breaches of a rule in text written before it, and its count only
  falls. Every rule has a test with a text that breaks it and texts that must pass. The checks
  add no dependency: they scan text with `text.rs`. `tree` reads each file once. From what it
  read it builds, once a run, the names of the tree's code that `unknown-name` checks prose
  against, and the module tree of each crate that `missing-example` and
  `unasserted-error-text` read.
- `apple ffi` removes nothing but `apple/IrisKit/Generated/` and the directory `package` in
  its target directory. It empties `package` only after every library is built. It packages
  under `package/generated`, and replaces `Generated` only once the whole package is assembled
  there and differs from it in a byte, a missing file, or a file beyond it. A package that is
  the same is left untouched, its modification times too: the builds that follow compile
  again whatever is written there, so a run that changes nothing writes nothing there. The
  last line of the step says which it did. It lists the graph of the binding for every target
  it builds for, never for one of them. It sets the deployment targets and the target
  directory on each child and not on itself. Each decision is a function with a test for each
  behaviour, and `tests/apple.rs` runs each step as a process with one script in place of
  cargo, `lipo`, `xcodebuild`, and `swift`. A build step of the Apple viewer is a subcommand
  here and a `just` recipe of one line, never a shell script in the tree.
- `apple signing` prints neither the team nor the bundle identifier, in a message or in an
  error, and passes on no output of a child that holds a certificate's subject. It never
  writes over a signing file that is there. Its tests use the team `SENTINEL10` and assert
  that no captured text holds it.
- `apple device` prints no device identifier and no bundle identifier, in a message or in an
  error. It removes the list of devices that `devicectl` writes once it is read. A device
  named to it goes into the destination of a build, so it takes letters, digits, and hyphens
  alone. Its tests name devices `DEVICE-1` and the like, never a real one.
- `apple live` puts neither the origin nor the bearer in an argument, a message, or a file: it
  asks whether each variable is set, and the suite inherits both. Its tests use the bearer
  `sentinel-token` and an origin of a documentation range, and assert that no captured text
  holds either.
- A step that compiles Swift runs its command through `finish_without_warnings` of
  `src/apple/child.rs`: the tests of the package, each build of the app, and the live check. A
  line that holds `warning:` fails the step. A clean build prints none, and a warning of the
  compiler is a fault of the Swift tree that neither `swift test` nor `xcodebuild` fails on.
  The relay of such a command reads its output to the end. When a line can be passed on no
  further, it drops the rest and still reads it for a warning, so the command is not stopped
  half way. A relay that panicked fails the step: its stream was not read.
  The tests in a simulator are the one exception: their output goes to a log, where a tool
  of the build writes the word whatever the tree holds. There the step fails on `warning:`
  after a place in a source file, a line and a column, as the compiler writes one.
- The tests in a simulator (`src/apple/simulator.rs`) never pass on the exit status of
  `xcodebuild` alone. A run also fails on either line that a lost test process leaves in the
  log. It fails unless the summary of its result bundle says `Passed`, with no failed test
  and at least one test. The step boots, shuts down, and erases no simulator. It removes nothing
  but the result bundle of an earlier run, `target/apple-simulator/tests.xcresult`. No
  message of the step holds the identifier of a simulator, which goes into the destination of
  the run and so takes letters, digits, and hyphens alone. The choice of the simulator and
  the faults of a run are pure functions, each with a test for each behaviour.
- The handoff of `src/apple/handoff.rs` is the one place the `apple` steps read a bearer. The
  type that holds it has no `Debug`. The bearer goes into a file of mode 0600 and nowhere else: no
  argument, no message, no error. A step removes the copy it made for `devicectl`, whether
  the copy to the phone was made or not. `apple mac` removes the handoff it wrote when the app
  cannot be opened, since no app is there to read and remove it. The file reaches its name by
  a move, never by a write in place: the Mac app reads it the moment it appears.
- `doc` removes nothing but the output directory, `doc` in the target directory that
  `cargo metadata` names, and it reads the target directory, the build directory, and the
  libraries from that one `cargo metadata` document. It empties the output directory after the
  check passes and before it documents: a page from before the run can hold unresolved links,
  and Cargo keeps such a page until it documents the crate again. Every pass of `cargo doc` runs
  with `--jobs 1`, after one `cargo check --workspace --locked`: with jobs in parallel the links
  between the crates do not resolve, and neither rustdoc nor Cargo reports it. After the last
  pass, when that pass succeeded, `doc` fails unless each library directory it made holds
  `index.html`. Cargo writes the documentation to another directory when `build.target` is in a
  configuration file, and `doc` cannot see that key. It makes no directory for a library with
  `doc = false`, and so does not check one. The step after its first pass is the pure function
  `after_first_pass`, and `check_and_document` takes the cargo runs as closures, so the unit
  tests cover both without running cargo. The module documentation of `doc.rs` says why each
  step is there.

## Where things are

- `main.rs` — the clap subcommand table.
- `logs.rs` — line reading with its length bound, terminal safety, the timestamp and level
  split, `key=value` pairs, and the statistics-row classifier.
- `summary.rs` — the rows, column extremes, means, rates, stalls, and bounded text both
  reports share.
- `time.rs` — the RFC 3339 helpers every tool uses.
- `daemon.rs` — the environment that names a daemon: `IRISD_API` its origin and `IRISD_TOKEN`
  its bearer.
- `viewer_check.rs` — the `viewer-check` subcommand: the calls, the live feeds, and the export
  download of the Linux viewer's transport against a daemon. Each answer passes the check of
  `iris-client`, and the lines print counts and milliseconds. It requires that each init
  segment's configuration suits its feed, and prints what it configured.
  `tests/viewer_check.rs` runs the subcommand as a process, with a fake daemon on the loopback
  for the runs that need one.
- No text that `viewer-check` prints holds a part of the value of `IRISD_API` or
  of `IRISD_TOKEN`; a text added to the command keeps that. The origin is parsed through
  `origin_of`, which gives the refusal of plain HTTP as a fixed text without the host, and
  a failure of the transport names no URL (`crates/iris-transport`). The five unit tests
  of `origin_of` and the process tests `a_daemon_that_cannot_be_reached_names_no_origin`
  and `a_refused_plain_http_origin_names_no_host` hold it.
- `probe_parser.rs` — the bounded parsers of the camera tools.
- `stats.rs`, `report.rs`, `sample.rs`, `bench.rs`, `rtsp_probe.rs`, `onvif_call.rs`,
  `gh_commit.rs` — one subcommand each, with `Args` and `run`.
- `doc.rs` — the `doc` subcommand, which takes no arguments: `run`, the reading of
  `cargo metadata`, the order of the steps, the step after the first pass of `cargo doc`, and
  the check of the index pages.
  `tests/doc.rs` runs the subcommand as a process, with a script in place of cargo.
- `apple.rs` and `apple/` — the `apple` subcommand and one module for each build step of the
  Apple viewer. `ffi.rs` packages the binding. `check.rs` lints and tests the Swift and builds
  the signed app. `simulator.rs` runs the tests of the package in an iOS simulator, as a
  part of the check. `signing.rs` writes the signing settings. `device.rs` installs the app on
  an iPhone. `live.rs` runs the check against a daemon. `mac.rs` opens the Mac app.
  `handoff.rs` writes the file that hands a daemon to the app. `apple.rs` declares the modules
  and holds no code. `command.rs` holds the arguments, the steps with their help, and `run`.
  What more than one step needs has one definition, in a leaf module. `child.rs` holds the
  commands that write the Xcode project, build the app, and test the package, and the two ways
  a step runs a command to its end. `files.rs` holds the removal that passes over what is
  absent, the file made for its owner alone, and the comparison of two trees. The path of the
  signing file and the advice to write it are in `signing.rs`, and the form of an identifier
  is in `device.rs`.
  `tests/apple.rs` runs each step as a process.
- `secret.rs` — `Password` and the `--password-env` value parser the camera tools share.
- `standards.rs` and `standards/` — the checks of `STANDARDS.md` §1: `command.rs` (the three
  modes and their git calls), `finding.rs` (the rules' names), `config.rs` (`standards.toml`),
  `installation.rs`, `prose.rs`, `markdown.rs`, `rust.rs`, `swift.rs`, `layout.rs`,
  `names.rs`, `examples.rs`, `error_texts.rs`, and `commits.rs` (one family of rules each),
  `modules.rs`
  (the items and the module tree of a crate, which the rules that read a whole crate share),
  and `text.rs` (scanning without a pattern library). One rule of `swift.rs` reads the Swift
  files of a test target together, and `command.rs` runs it once over the tree.

## Testing

Unit tests run without hardware, on Linux and on macOS; the probe's receive path runs against
`iris-replay` on loopback. Two tests that make a FIFO run on Linux alone, because `rustix`
gives `mkfifoat` there and not on macOS. A change to a report is checked against a saved soak
directory or daemon log; a change to `replay-bench` against a recording through `iris-replay`;
the camera probes against a live camera within the root rules. A change to a file the fuzz
targets include runs `just fuzz-build` and `just fuzz-clippy`.
