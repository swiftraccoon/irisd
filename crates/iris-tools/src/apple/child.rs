//! The commands that more than one step runs, and how a step runs a command
//! to its end: with its output on the terminal, or with its output passed on
//! and read for a warning.

use std::io::{self, BufRead as _, BufReader, Read, Write};
use std::path::Path;
use std::process::{Command, Stdio};
use std::thread;

use anyhow::Context as _;

/// The Swift package of the viewer, from the root of the workspace.
pub(super) const PACKAGE: &str = "apple/IrisKit";

/// The command that writes the Xcode project of the app, in the workspace at
/// `root`, from its description.
pub(super) fn xcodegen(root: &Path) -> Command {
    let mut generate = Command::new("xcodegen");
    generate
        .current_dir(root)
        .args(["generate", "--quiet", "--spec"])
        .arg(root.join("apple/project.yml"));
    generate
}

/// The command that builds the app in the workspace at `root` for
/// `destination`, in release and signed. It lets `xcodebuild` ask Apple for
/// a provisioning profile and register the device of the destination.
pub(super) fn xcodebuild(root: &Path, destination: &str) -> Command {
    let mut build = Command::new("xcodebuild");
    build
        .current_dir(root)
        .args(["-quiet", "-project"])
        .arg(root.join("apple/Iris.xcodeproj"))
        .args(["-scheme", "Iris", "-configuration", "Release"])
        .arg("-derivedDataPath")
        .arg(root.join("target/apple-xcode"))
        .args([
            "-allowProvisioningUpdates",
            "-allowProvisioningDeviceRegistration",
        ])
        .args(["-destination", destination, "build"]);
    build
}

/// The command that runs the tests of the Swift package of the workspace at
/// `root` on this Mac, with their build under `target/apple-swiftpm`.
pub(super) fn swift_test(root: &Path) -> Command {
    let mut test = Command::new("swift");
    test.current_dir(root)
        .arg("test")
        .arg("--package-path")
        .arg(root.join(PACKAGE))
        .arg("--scratch-path")
        .arg(root.join("target/apple-swiftpm"));
    test
}

/// Runs `command` with its output on the terminal. It is an error when the
/// command does not start or does not end with success. The error names
/// `step` and says that `what` failed.
pub(super) fn finish(step: &str, command: &mut Command, what: &str) -> anyhow::Result<()> {
    let status = command
        .status()
        .with_context(|| format!("{step}: {what}: the command did not start"))?;
    anyhow::ensure!(status.success(), "{step}: {what} failed ({status})");
    Ok(())
}

/// Whether `line`, a line that a compiler or a build printed, holds a
/// warning: the word `warning` and a colon, wherever they stand, as `swiftc`
/// and `xcodebuild` write one. The tests in a simulator read their log by a
/// narrower rule (`simulator.rs`).
fn holds_warning(line: &[u8]) -> bool {
    line.windows(WARNING.len()).any(|window| window == WARNING)
}

/// What marks a warning in the output of a build.
const WARNING: &[u8] = b"warning:";

/// Reads `from` to its end, passes every line on to `to`, and says whether
/// a line among them holds a warning. Once `to` refuses a write, it reads
/// the rest and passes none of it on. So a command whose output has nowhere
/// to go is not stopped half way, and a warning in that output still counts.
/// The one error is a read that fails.
fn relay(from: impl Read, mut to: impl Write) -> io::Result<bool> {
    let mut warned = false;
    let mut taken = true;
    for line in BufReader::new(from).split(b'\n') {
        let line = line?;
        warned |= holds_warning(&line);
        taken = taken && to.write_all(&line).is_ok() && to.write_all(b"\n").is_ok();
    }
    Ok(warned)
}

/// Runs `command` as [`finish`] does, for a command that compiles Swift, and
/// passes on what it prints. It is an error too when the command printed a
/// warning. The builds of the Apple viewer end with success whatever they
/// warn of, and a warning of the compiler is a fault of the tree
/// (`apple/README.md`). A command that fails is reported as failed, with a
/// warning or without. The command runs to its end whether its output can be
/// passed on or not, as [`relay`] reads it.
pub(super) fn finish_without_warnings(
    step: &str,
    command: &mut Command,
    what: &str,
) -> anyhow::Result<()> {
    let mut child = command
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .with_context(|| format!("{step}: {what}: the command did not start"))?;
    let (out, err) = (child.stdout.take(), child.stderr.take());
    let (printed, complained) = thread::scope(|scope| {
        let printed = scope.spawn(|| out.map(|out| relay(out, io::stdout())));
        let complained = err.map(|err| relay(err, io::stderr()));
        (printed.join(), complained)
    });
    let status = child
        .wait()
        .with_context(|| format!("{step}: {what}: waiting for the command"))?;
    anyhow::ensure!(status.success(), "{step}: {what} failed ({status})");
    verdict(step, what, printed, complained)
}

/// What the relays of the two streams of a command that ended with success
/// say of it, for the step `step` and the command `what`. `printed` is what
/// the thread that relayed its standard output left, and `complained` what
/// the relay of its standard error gave. A stream that was not piped has no
/// relay.
///
/// It is an error when that thread panicked, since its stream was then not
/// read for a warning. It is an error when a relay could not read its
/// stream, and when one found a warning.
fn verdict(
    step: &str,
    what: &str,
    printed: thread::Result<Option<io::Result<bool>>>,
    complained: Option<io::Result<bool>>,
) -> anyhow::Result<()> {
    let Ok(printed) = printed else {
        anyhow::bail!("{step}: {what}: the relay of its output panicked");
    };
    for relayed in [printed, complained].into_iter().flatten() {
        let warned = relayed.with_context(|| format!("{step}: {what}: reading its output"))?;
        anyhow::ensure!(!warned, "{step}: {what} printed a warning");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// What `relay` passes on of `printed`, and whether it found a warning.
    fn relayed(printed: &[u8]) -> (Vec<u8>, bool) {
        let mut passed = Vec::new();
        let warned = relay(printed, &mut passed).expect("a buffer takes every write");
        (passed, warned)
    }

    /// A place that takes no write, as a pipe that no one reads.
    struct Closed;

    impl Write for Closed {
        fn write(&mut self, _: &[u8]) -> io::Result<usize> {
            Err(io::ErrorKind::BrokenPipe.into())
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    /// What `verdict` says of the two relays, as the text of its error.
    fn verdict_of(
        printed: thread::Result<Option<io::Result<bool>>>,
        complained: Option<io::Result<bool>>,
    ) -> Result<(), String> {
        verdict("apple-test", "the build", printed, complained).map_err(|error| error.to_string())
    }

    #[test]
    fn a_warning_is_found_in_output_that_cannot_be_passed_on() {
        let printed = b"compiling\nView.swift:1:1: warning: unused\ndone\n";
        let warned = relay(&printed[..], Closed);
        assert_eq!(warned.ok(), Some(true));
    }

    #[test]
    fn output_that_cannot_be_passed_on_is_read_to_its_end() {
        let printed = vec![b'\n'; 1 << 20];
        let mut rest = &printed[..];
        let _ = relay(&mut rest, Closed);
        assert_eq!(rest.len(), 0);
    }

    #[test]
    fn a_relay_that_panicked_is_an_error() {
        assert_eq!(
            verdict_of(Err(Box::new("a panic")), Some(Ok(false))),
            Err("apple-test: the build: the relay of its output panicked".to_owned())
        );
    }

    #[test]
    fn a_relay_that_could_not_read_is_an_error() {
        let unread = Err(io::ErrorKind::UnexpectedEof.into());
        assert_eq!(
            verdict_of(Ok(Some(unread)), Some(Ok(false))),
            Err("apple-test: the build: reading its output".to_owned())
        );
    }

    #[test]
    fn a_warning_on_the_standard_output_is_an_error() {
        assert_eq!(
            verdict_of(Ok(Some(Ok(true))), Some(Ok(false))),
            Err("apple-test: the build printed a warning".to_owned())
        );
    }

    #[test]
    fn a_warning_on_the_standard_error_is_an_error() {
        assert_eq!(
            verdict_of(Ok(Some(Ok(false))), Some(Ok(true))),
            Err("apple-test: the build printed a warning".to_owned())
        );
    }

    #[test]
    fn two_streams_without_a_warning_pass() {
        assert_eq!(verdict_of(Ok(Some(Ok(false))), Some(Ok(false))), Ok(()));
    }

    #[test]
    fn a_stream_that_was_not_piped_passes() {
        assert_eq!(verdict_of(Ok(None), None), Ok(()));
    }

    #[test]
    fn a_line_of_a_compiler_with_a_warning_holds_one() {
        assert!(holds_warning(
            b"Sources/View.swift:7:3: warning: a value is never read"
        ));
    }

    #[test]
    fn a_line_of_a_build_that_starts_with_a_warning_holds_one() {
        assert!(holds_warning(b"warning: no rule to process a file"));
    }

    #[test]
    fn a_line_without_the_word_holds_no_warning() {
        assert!(!holds_warning(b"Test run with 4 tests passed"));
    }

    #[test]
    fn the_word_without_its_colon_is_no_warning() {
        assert!(!holds_warning(b"Test aWarningIsShown() passed"));
    }

    #[test]
    fn an_empty_line_holds_no_warning() {
        assert!(!holds_warning(b""));
    }

    #[test]
    fn every_line_is_passed_on() {
        assert_eq!(relayed(b"one\ntwo\n").0, b"one\ntwo\n");
    }

    #[test]
    fn a_last_line_without_its_break_is_passed_on_with_one() {
        assert_eq!(relayed(b"one\ntwo").0, b"one\ntwo\n");
    }

    #[test]
    fn bytes_that_are_no_text_are_passed_on() {
        assert_eq!(relayed(&[0xff, 0xfe, b'\n']).0, [0xff, 0xfe, b'\n']);
    }

    #[test]
    fn output_with_a_warning_on_a_later_line_is_reported() {
        assert!(relayed(b"compiling\nView.swift:1:1: warning: unused\ndone\n").1);
    }

    #[test]
    fn output_without_a_warning_is_not_reported() {
        assert!(!relayed(b"compiling\ndone\n").1);
    }
}
