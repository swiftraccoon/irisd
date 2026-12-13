//! The `apple` command: its steps, the workspace it runs them in, and the
//! step that its arguments name.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use anyhow::Context as _;
use clap::{Parser, Subcommand};

use super::{check, device, ffi, live, mac, signing};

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
    /// package both under `apple/IrisKit/Generated`, where a package that
    /// is the same stays as it is.
    Ffi,
    /// Package the binding, lint the Swift, run the tests of the Swift
    /// package on this Mac and in an iOS simulator, and build the signed
    /// app.
    Check,
    /// Write the signing settings of the app to a file that git ignores,
    /// when the file is absent.
    Signing,
    /// Build the signed app for the one paired iPhone, install it there,
    /// hand it the daemon that the environment names, and launch it.
    Device,
    /// Check the daemon that the environment names through the Swift of
    /// the viewer: the camera list, the live feeds of its first camera, a
    /// recording, the events of a day, and an export.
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
    use clap::CommandFactory as _;

    use super::*;

    /// The help of the step `step`, as `apple --help` prints it.
    fn help_of(step: &str) -> String {
        let command = Args::command();
        let step = command.find_subcommand(step).expect("a step of the name");
        step.get_about().expect("a step has its help").to_string()
    }

    #[test]
    fn the_help_of_the_live_step_names_each_check_it_runs() {
        let help = help_of("live");
        let unnamed: Vec<&str> = live::CHECKS
            .iter()
            .map(|(_, what)| *what)
            .filter(|what| !help.contains(what))
            .collect();
        assert_eq!(unnamed, [""; 0], "{help}");
    }

    #[test]
    fn the_help_of_the_device_step_states_the_handoff() {
        let help = help_of("device");
        assert!(help.contains("hand it the daemon"), "{help}");
    }

    #[test]
    fn the_help_of_the_mac_step_states_the_handoff() {
        let help = help_of("mac");
        assert!(help.contains("hand it the daemon"), "{help}");
    }
}
