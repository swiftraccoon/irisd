//! `apple`: the build steps of the Apple viewer, each a subcommand that a
//! `just` recipe of one line runs. `docs/research/15-apple-clients.md` §4
//! decides what each step does.

use std::io::{self, BufRead as _, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;

use anyhow::Context as _;
use clap::{Parser, Subcommand};

mod check;
mod device;
mod ffi;
mod handoff;
mod live;
mod mac;
mod signing;

/// The arguments of `apple`.
#[derive(Parser)]
pub struct Args {
    /// The step to run.
    #[command(subcommand)]
    step: Step,
}

/// A build step of the Apple viewer.
#[derive(Subcommand)]
enum Step {
    /// Build the binding for the Apple targets, generate its Swift, and
    /// package both under `apple/IrisKit/Generated`.
    Ffi,
    /// Package the binding, lint the Swift, and run the tests of the Swift
    /// package.
    Check,
    /// Write the signing settings of the app to a file that git ignores,
    /// when the file is absent.
    Signing,
    /// Build the signed app for the one paired iPhone, install it there,
    /// and launch it.
    Device,
    /// Fetch the camera list of a running daemon through the Swift
    /// transport and pass it through the check of the binding.
    Live,
    /// Build the signed app for this Mac, hand it the daemon that the
    /// environment names, and open it.
    Mac,
}

/// The root of the workspace the command runs in: the directory of the
/// manifest that `cargo locate-project --workspace` names.
fn root() -> anyhow::Result<PathBuf> {
    let output = Command::new("cargo")
        .args(["locate-project", "--workspace", "--message-format", "plain"])
        .stderr(Stdio::inherit())
        .output()
        .context("apple: running cargo locate-project")?;
    anyhow::ensure!(
        output.status.success(),
        "apple: cargo located no workspace ({})",
        output.status
    );
    let manifest = String::from_utf8(output.stdout).context("the manifest path is not UTF-8")?;
    Path::new(manifest.trim())
        .parent()
        .map(Path::to_owned)
        .context("the workspace manifest has no directory")
}

/// The signing file of the app, from the root of the workspace. Git ignores
/// it, and `apple signing` writes it.
const SIGNING: &str = "apple/Signing.local.xcconfig";

/// The command that writes the Xcode project of the app, in the workspace at
/// `root`, from its description.
fn xcodegen(root: &Path) -> Command {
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
fn xcodebuild(root: &Path, destination: &str) -> Command {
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

/// Runs `command` with its output on the terminal. It is an error when the
/// command does not start or does not end with success. The error names
/// `step` and says that `what` failed.
fn finish(step: &str, command: &mut Command, what: &str) -> anyhow::Result<()> {
    let status = command
        .status()
        .with_context(|| format!("{step}: {what}: the command did not start"))?;
    anyhow::ensure!(status.success(), "{step}: {what} failed ({status})");
    Ok(())
}

/// Whether `line`, a line that a compiler or a build printed, holds a
/// warning: the word `warning` and a colon, as `swiftc` and `xcodebuild`
/// write one.
fn holds_warning(line: &[u8]) -> bool {
    line.windows(WARNING.len()).any(|window| window == WARNING)
}

/// What marks a warning in the output of a build.
const WARNING: &[u8] = b"warning:";

/// Passes every byte of `from` on to `to`, and says whether a line among
/// them holds a warning.
fn relay(from: impl Read, mut to: impl Write) -> io::Result<bool> {
    let mut warned = false;
    for line in BufReader::new(from).split(b'\n') {
        let line = line?;
        warned |= holds_warning(&line);
        to.write_all(&line)?;
        to.write_all(b"\n")?;
    }
    Ok(warned)
}

/// Runs `command` as [`finish`] does, for a command that compiles Swift, and
/// passes on what it prints. It is an error too when the command printed a
/// warning. The builds of the Apple viewer end with success whatever they
/// warn of, and a warning of the compiler is a fault of the tree
/// (`apple/README.md`). A command that fails is reported as failed, with a
/// warning or without.
fn finish_without_warnings(step: &str, command: &mut Command, what: &str) -> anyhow::Result<()> {
    let mut child = command
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .with_context(|| format!("{step}: {what}: the command did not start"))?;
    let (out, err) = (child.stdout.take(), child.stderr.take());
    let warned = thread::scope(|scope| {
        let printed = scope.spawn(|| out.map(|out| relay(out, io::stdout())));
        let complained = err.map(|err| relay(err, io::stderr()));
        (printed.join().ok().flatten(), complained)
    });
    let status = child
        .wait()
        .with_context(|| format!("{step}: {what}: waiting for the command"))?;
    anyhow::ensure!(status.success(), "{step}: {what} failed ({status})");
    for relayed in [warned.0, warned.1].into_iter().flatten() {
        let warned = relayed.with_context(|| format!("{step}: {what}: reading its output"))?;
        anyhow::ensure!(!warned, "{step}: {what} printed a warning");
    }
    Ok(())
}

/// Runs the step that `args` names.
pub fn run(args: &Args) -> anyhow::Result<()> {
    let root = root()?;
    match args.step {
        Step::Ffi => ffi::run(&root),
        Step::Check => check::run(&root),
        Step::Signing => signing::run(&root),
        Step::Device => device::run(&root),
        Step::Live => live::run(&root),
        Step::Mac => mac::run(&root),
    }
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
