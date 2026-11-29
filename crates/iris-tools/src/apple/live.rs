//! `apple live`: three checks against a running daemon. The first is its
//! camera list, fetched by the Swift transport and passed through the check
//! of `iris-client`. The second is a live feed of its first camera, read
//! through the live decoder. The third is the recording of a window of that
//! camera, passed through its checks. The step packages the binding and runs
//! the one suite of the Swift package that talks to a daemon, on macOS.
//!
//! The environment names the daemon: `IRISD_API` its origin and
//! `IRISD_TOKEN` its bearer. The step asks whether each is set and reads
//! neither. The suite inherits them, so neither is an argument of a command.
//!
//! `swift test` ends with success when its filter matches no test. So each
//! check of the suite leaves its line in a file where the step tells it to
//! when it passed, and the step asks for the line of each.

use std::path::Path;
use std::process::Command;
use std::{env, fs, io};

use anyhow::Context as _;

use super::ffi;

/// The step's name in its messages.
const STEP: &str = "apple-live";

/// The variables that name the daemon, each with what to do when it is
/// missing, in the order they are asked for.
const VARIABLES: [(&str, &str); 2] = [
    ("IRISD_API", "export the daemon's origin as IRISD_API"),
    ("IRISD_TOKEN", "export the bearer as IRISD_TOKEN"),
];

/// What to do about the first variable of [`VARIABLES`] that is not
/// `present`, or nothing when each is.
fn missing(present: impl Fn(&str) -> bool) -> Option<&'static str> {
    VARIABLES
        .iter()
        .find(|(name, _)| !present(name))
        .map(|(_, advice)| *advice)
}

/// The checks of the suite, each with the line it leaves in the mark and
/// what it checks, in the order they are asked for.
const CHECKS: [(&str, &str); 3] = [
    ("cameras", "the camera list"),
    ("feed", "a live feed"),
    ("recording", "a recording"),
];

/// What the first check of [`CHECKS`] checks that left no line in `mark`,
/// or nothing when each left its line.
fn unchecked(mark: &str) -> Option<&'static str> {
    CHECKS
        .iter()
        .find(|(line, _)| !mark.lines().any(|left| left == *line))
        .map(|(_, what)| *what)
}

/// Runs the step in the workspace at `root`.
pub fn run(root: &Path) -> anyhow::Result<()> {
    let set = |name: &str| env::var_os(name).is_some_and(|value| !value.is_empty());
    if let Some(advice) = missing(set) {
        anyhow::bail!("{STEP}: {advice}");
    }
    ffi::run(root)?;
    let dir = root.join("target/apple-live");
    fs::create_dir_all(&dir).with_context(|| format!("{STEP}: creating {}", dir.display()))?;
    let passed = dir.join("passed");
    match fs::remove_file(&passed) {
        Err(error) if error.kind() != io::ErrorKind::NotFound => {
            return Err(error).with_context(|| format!("{STEP}: removing an earlier mark"));
        }
        _ => {}
    }
    let mut test = Command::new("swift");
    test.current_dir(root)
        .arg("test")
        .arg("--package-path")
        .arg(root.join("apple/IrisKit"))
        .arg("--scratch-path")
        .arg(root.join("target/apple-swiftpm"))
        .args(["--filter", "LiveDaemon"])
        .env("IRIS_LIVE", "1")
        .env("IRIS_LIVE_PASSED", &passed);
    super::finish_without_warnings(STEP, &mut test, "the check of the daemon")?;
    let mark = match fs::read_to_string(&passed) {
        Ok(mark) => {
            fs::remove_file(&passed).with_context(|| format!("{STEP}: removing the mark"))?;
            mark
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => String::new(),
        Err(error) => return Err(error).with_context(|| format!("{STEP}: reading the mark")),
    };
    if let Some(what) = unchecked(&mark) {
        anyhow::bail!("{STEP}: the tests ran no check of {what}");
    }
    println!(
        "{STEP}: the camera list, a live feed, and a recording of the daemon passed the check"
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_mark_with_the_line_of_each_check_leaves_nothing_unchecked() {
        assert_eq!(unchecked("cameras\nfeed\nrecording\n"), None);
    }

    #[test]
    fn a_mark_without_the_recording_leaves_a_recording_unchecked() {
        assert_eq!(unchecked("cameras\nfeed\n"), Some("a recording"));
    }

    #[test]
    fn an_empty_mark_leaves_the_camera_list_unchecked() {
        assert_eq!(unchecked(""), Some("the camera list"));
    }

    #[test]
    fn a_mark_of_the_cameras_alone_leaves_a_feed_unchecked() {
        assert_eq!(unchecked("cameras\n"), Some("a live feed"));
    }

    #[test]
    fn a_mark_of_the_feed_alone_leaves_the_camera_list_unchecked() {
        assert_eq!(unchecked("feed\n"), Some("the camera list"));
    }

    #[test]
    fn a_line_that_holds_more_than_a_check_is_no_line_of_it() {
        assert_eq!(unchecked("cameras\nfeed \n"), Some("a live feed"));
    }

    #[test]
    fn nothing_is_missing_when_both_variables_are_present() {
        assert_eq!(missing(|_| true), None);
    }

    #[test]
    fn the_origin_is_named_first_when_both_are_missing() {
        assert_eq!(
            missing(|_| false),
            Some("export the daemon's origin as IRISD_API")
        );
    }

    #[test]
    fn the_origin_is_named_when_it_alone_is_missing() {
        assert_eq!(
            missing(|name| name == "IRISD_TOKEN"),
            Some("export the daemon's origin as IRISD_API")
        );
    }

    #[test]
    fn the_bearer_is_named_when_the_origin_is_present() {
        assert_eq!(
            missing(|name| name == "IRISD_API"),
            Some("export the bearer as IRISD_TOKEN")
        );
    }
}
