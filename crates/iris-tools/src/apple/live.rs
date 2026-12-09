//! `apple live`: five checks against a running daemon. The first is its
//! camera list, fetched by the Swift transport and passed through the check
//! of `iris-client`. The second is a live feed of each kind of its first
//! camera: the sub stream, the main stream, and the sound when the camera has
//! it, read through the live decoder. Each init segment's configuration is
//! checked against its kind, and the step prints a note of what it configured.
//! The third is the recording of a window of that camera, passed through its
//! checks. The fourth is the events of a day of that camera, read page after
//! page. The fifth is an export of a minute of that camera's main stream,
//! downloaded by the app's export model and checked by the binding. The step
//! packages the binding and runs the one suite of the Swift package that
//! talks to a daemon, on macOS.
//!
//! The environment names the daemon: `IRISD_API` its origin and
//! `IRISD_TOKEN` its bearer. The step asks whether each is set and reads
//! neither. The suite inherits them, so neither is an argument of a command.
//!
//! `swift test` ends with success when its filter matches no test. So each
//! check of the suite leaves its line in a file where the step tells it to
//! when it passed, and the step asks for the line of each. A check may leave
//! a note of counts beside its line, and the step prints each note.

use std::path::Path;
use std::process::Command;
use std::{env, fs, io};

use anyhow::Context as _;

use super::ffi;
use crate::daemon;

/// The step's name in its messages.
const STEP: &str = "apple-live";

/// The checks of the suite, each with the line it leaves in the mark and
/// what it checks, in the order they are asked for.
const CHECKS: [(&str, &str); 5] = [
    ("cameras", "the camera list"),
    ("feed", "the live feeds"),
    ("recording", "a recording"),
    ("events", "the events of a day"),
    ("export", "an export"),
];

/// What the first check of [`CHECKS`] checks that left no line in `mark`,
/// or nothing when each left its line.
fn unchecked(mark: &str) -> Option<&'static str> {
    CHECKS
        .iter()
        .find(|(line, _)| !mark.lines().any(|left| left == *line))
        .map(|(_, what)| *what)
}

/// The notes of `mark`, in the order they were left: each line that is the
/// line of a check of [`CHECKS`], a colon, a space, and a text that is not
/// empty.
fn notes(mark: &str) -> Vec<&str> {
    mark.lines()
        .filter(|left| {
            let Some((line, text)) = left.split_once(": ") else {
                return false;
            };
            !text.is_empty() && CHECKS.iter().any(|(check, _)| *check == line)
        })
        .collect()
}

/// Runs the step in the workspace at `root`.
pub fn run(root: &Path) -> anyhow::Result<()> {
    let set = |name: &str| env::var_os(name).is_some_and(|value| !value.is_empty());
    if let Some(advice) = daemon::missing(set) {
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
    for note in notes(&mark) {
        println!("{STEP}: {note}");
    }
    println!(
        "{STEP}: the camera list, the live feeds, a recording, the events of a day, and an \
         export of the daemon passed the check"
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_mark_with_the_line_of_each_check_leaves_nothing_unchecked() {
        assert_eq!(
            unchecked("cameras\nfeed\nrecording\nevents\nexport\n"),
            None
        );
    }

    #[test]
    fn a_mark_without_the_export_leaves_an_export_unchecked() {
        assert_eq!(
            unchecked("cameras\nfeed\nrecording\nevents\n"),
            Some("an export")
        );
    }

    #[test]
    fn a_note_of_the_export_is_given() {
        assert_eq!(
            notes("export\nexport: 1 bytes of one minute\n"),
            ["export: 1 bytes of one minute"]
        );
    }

    #[test]
    fn a_mark_without_the_events_leaves_the_events_of_a_day_unchecked() {
        assert_eq!(
            unchecked("cameras\nfeed\nrecording\n"),
            Some("the events of a day")
        );
    }

    #[test]
    fn a_note_is_no_line_of_its_check() {
        assert_eq!(
            unchecked("cameras\nfeed\nrecording\nevents: 5 in 1 requests\n"),
            Some("the events of a day")
        );
    }

    #[test]
    fn a_note_of_a_check_is_given() {
        assert_eq!(
            notes("events\nevents: 5 in 1 requests\n"),
            ["events: 5 in 1 requests"]
        );
    }

    #[test]
    fn notes_of_one_check_are_given_in_the_order_they_were_left() {
        assert_eq!(
            notes(
                "feed\nfeed: sub HEVC 64x48, 3 parameter sets\n\
                 feed: main HEVC 128x96, 3 parameter sets\n"
            ),
            [
                "feed: sub HEVC 64x48, 3 parameter sets",
                "feed: main HEVC 128x96, 3 parameter sets"
            ]
        );
    }

    #[test]
    fn the_line_of_a_check_is_no_note() {
        assert_eq!(notes("events\ncameras\n"), [] as [&str; 0]);
    }

    #[test]
    fn a_line_that_names_no_check_is_no_note() {
        assert_eq!(notes("other: 5\n"), [] as [&str; 0]);
    }

    #[test]
    fn a_note_without_a_text_is_no_note() {
        assert_eq!(notes("events: \n"), [] as [&str; 0]);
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
        assert_eq!(unchecked("cameras\n"), Some("the live feeds"));
    }

    #[test]
    fn a_mark_of_the_feed_alone_leaves_the_camera_list_unchecked() {
        assert_eq!(unchecked("feed\n"), Some("the camera list"));
    }

    #[test]
    fn a_line_that_holds_more_than_a_check_is_no_line_of_it() {
        assert_eq!(unchecked("cameras\nfeed \n"), Some("the live feeds"));
    }
}
