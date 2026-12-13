//! `apple mac`: the signed app on this Mac. The step packages the binding,
//! builds the app for macOS, hands it the daemon that the environment names
//! (`handoff.rs`), and opens it.
//!
//! The Mac app has no container. Its handoff goes to the directory of
//! Application Support, under the home directory, that has the bundle
//! identifier of the app as its name: `Handoff.swift` looks there. The
//! bundle identifier is the one of the signing file, and no message of the
//! step holds it. An app that opens reads the handoff and removes it. When
//! the app cannot be opened, the step removes the handoff it wrote, so the
//! bearer stays in no file that no app reads.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::{env, fs};

use anyhow::Context as _;

use super::signing::{self, SIGNING};
use super::{child, device, ffi, files, handoff};

/// The step's name in its messages.
const STEP: &str = "apple-mac";

/// The app that a build for macOS leaves, from the root of the workspace.
const APP: &str = "target/apple-xcode/Build/Products/Release/Iris.app";

/// The destination of the build.
const DESTINATION: &str = "generic/platform=macOS";

/// Whether `identifier` can name one directory: parts of ASCII letters,
/// digits, and hyphens, with a dot between two parts. So it holds no path
/// separator, and no part is empty.
fn names_a_directory(identifier: &str) -> bool {
    identifier.split('.').all(device::is_identifier)
}

/// The directory the app with the bundle identifier `app` takes handoffs
/// from, for a person whose home directory is `home`.
fn handoffs(home: &Path, app: &str) -> PathBuf {
    home.join("Library/Application Support").join(app)
}

/// Runs the step in the workspace at `root`.
pub fn run(root: &Path) -> anyhow::Result<()> {
    let signing = signing::text(STEP, root)?;
    let app = signing::bundle_identifier(STEP, &signing)?;
    anyhow::ensure!(
        names_a_directory(app),
        "{STEP}: the bundle identifier of {SIGNING} cannot name a directory"
    );
    let handed = handoff::from_environment(STEP)?;
    let home = env::var_os("HOME").filter(|home| !home.is_empty());
    anyhow::ensure!(
        handed.is_none() || home.is_some(),
        "{STEP}: HOME is not set, so the handoff has no place"
    );
    ffi::run(root)?;
    child::finish(
        STEP,
        &mut child::xcodegen(root),
        "generating the Xcode project",
    )?;
    child::finish_without_warnings(
        STEP,
        &mut child::xcodebuild(root, DESTINATION),
        &format!("building the app for {DESTINATION}"),
    )?;
    let written = if let (Some(handed), Some(home)) = (&handed, &home) {
        let dir = handoffs(Path::new(home), app);
        fs::create_dir_all(&dir)
            .with_context(|| format!("{STEP}: creating the directory of the handoff"))?;
        let file = dir.join("handoff.json");
        handed.write(STEP, &file)?;
        println!("{STEP}: the daemon handed to the app");
        Some(file)
    } else {
        println!("{STEP}: {}", handoff::NONE);
        None
    };
    let mut open = Command::new("open");
    open.current_dir(root).arg(root.join(APP));
    let opened = child::finish(STEP, &mut open, "opening the app");
    if let (Err(_), Some(file)) = (&opened, &written) {
        // No app reads the handoff, so the bearer does not stay in its file.
        files::unless_absent(fs::remove_file(file))
            .with_context(|| format!("{STEP}: removing the handoff"))?;
    }
    opened?;
    println!("{STEP}: the app opened");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_reverse_domain_name_names_a_directory() {
        assert!(names_a_directory("app.viewer.v0123456789abcdef"));
    }

    #[test]
    fn a_hyphen_is_part_of_an_identifier() {
        assert!(names_a_directory("app.my-viewer"));
    }

    #[test]
    fn a_path_separator_names_no_directory() {
        assert!(!names_a_directory("app/viewer"));
    }

    #[test]
    fn two_dots_name_no_directory() {
        assert!(!names_a_directory(".."));
    }

    #[test]
    fn an_empty_part_names_no_directory() {
        assert!(!names_a_directory("app..viewer"));
    }

    #[test]
    fn an_empty_identifier_names_no_directory() {
        assert!(!names_a_directory(""));
    }

    #[test]
    fn a_blank_names_no_directory() {
        assert!(!names_a_directory("app viewer"));
    }

    #[test]
    fn the_handoffs_of_an_app_are_under_its_identifier_in_application_support() {
        assert_eq!(
            handoffs(Path::new("/person"), "app.viewer"),
            Path::new("/person/Library/Application Support/app.viewer")
        );
    }
}
