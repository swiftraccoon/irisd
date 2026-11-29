//! `apple check`: the checks of the Swift tree of the Apple viewer that run
//! on a Mac. The step packages the binding first, so the Swift is checked
//! against the library of the same tree. Then `swift format` lints the
//! hand-written Swift, and `swift test` runs the tests of the package on
//! macOS. Then XcodeGen writes the Xcode project, and `xcodebuild` builds
//! the app for macOS, the iOS simulator, and iOS. Each build is signed with
//! the team of the signing file, which `apple signing` writes. The step
//! stops at once when that file is absent.

use std::path::{Path, PathBuf};
use std::process::Command;

use super::{SIGNING, ffi};

/// The step's name in its messages.
const STEP: &str = "apple-check";

/// The Swift package of the viewer.
const PACKAGE: &str = "apple/IrisKit";

/// The destinations the app is built for, in order.
const DESTINATIONS: [&str; 3] = [
    "generic/platform=macOS",
    "generic/platform=iOS Simulator",
    "generic/platform=iOS",
];

/// The hand-written Swift of the tree, each path a directory or a file. The
/// Swift that `apple ffi` generates is not among them.
const HAND_WRITTEN: [&str; 4] = [
    "apple/IrisKit/Package.swift",
    "apple/IrisKit/Sources",
    "apple/IrisKit/Tests",
    "apple/Iris",
];

/// The paths that `swift format lint` reads under `root`: those of
/// [`HAND_WRITTEN`] that exist.
fn linted(root: &Path) -> Vec<PathBuf> {
    HAND_WRITTEN
        .iter()
        .map(|path| root.join(path))
        .filter(|path| path.exists())
        .collect()
}

/// Runs the step in the workspace at `root`, and prints its last line when
/// every check passes.
pub fn run(root: &Path) -> anyhow::Result<()> {
    anyhow::ensure!(
        root.join(SIGNING).exists(),
        "{STEP}: run just apple-signing first (apple/README.md)"
    );
    ffi::run(root)?;
    let paths = linted(root);
    // With no path to read, `swift format` would wait on its standard input.
    if !paths.is_empty() {
        let mut lint = Command::new("swift");
        lint.current_dir(root)
            .args(["format", "lint", "--strict", "--recursive"])
            .args(paths);
        super::finish(STEP, &mut lint, "the lint of the Swift")?;
    }
    let mut test = Command::new("swift");
    test.current_dir(root)
        .arg("test")
        .arg("--package-path")
        .arg(root.join(PACKAGE))
        .arg("--scratch-path")
        .arg(root.join("target/apple-swiftpm"));
    super::finish_without_warnings(STEP, &mut test, "the tests of the package")?;
    super::finish(
        STEP,
        &mut super::xcodegen(root),
        "generating the Xcode project",
    )?;
    for destination in DESTINATIONS {
        super::finish_without_warnings(
            STEP,
            &mut super::xcodebuild(root, destination),
            &format!("building the app for {destination}"),
        )?;
    }
    println!("{STEP}: the Swift tree checked");
    Ok(())
}

#[cfg(test)]
mod tests {
    use std::fs;

    use super::*;

    /// A workspace that holds each of `paths`, a directory when the path ends
    /// in `/` and a file otherwise.
    fn workspace(paths: &[&str]) -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        for path in paths {
            let whole = dir.path().join(path);
            if path.ends_with('/') {
                fs::create_dir_all(&whole).unwrap();
            } else {
                fs::create_dir_all(whole.parent().unwrap()).unwrap();
                fs::write(&whole, "").unwrap();
            }
        }
        dir
    }

    /// What `linted` gives for a workspace that holds `paths`, each without
    /// the path of the workspace.
    fn linted_of(paths: &[&str]) -> Vec<String> {
        let dir = workspace(paths);
        linted(dir.path())
            .iter()
            .map(|path| {
                let inside = path.strip_prefix(dir.path()).unwrap();
                inside.to_str().unwrap().to_owned()
            })
            .collect()
    }

    #[test]
    fn the_tests_of_the_package_are_linted() {
        assert_eq!(
            linted_of(&["apple/IrisKit/Tests/"]),
            ["apple/IrisKit/Tests"]
        );
    }

    #[test]
    fn the_sources_of_the_package_are_linted() {
        assert_eq!(
            linted_of(&["apple/IrisKit/Sources/"]),
            ["apple/IrisKit/Sources"]
        );
    }

    #[test]
    fn the_sources_of_the_app_are_linted() {
        assert_eq!(linted_of(&["apple/Iris/"]), ["apple/Iris"]);
    }

    #[test]
    fn the_manifest_of_the_package_is_linted() {
        assert_eq!(
            linted_of(&["apple/IrisKit/Package.swift"]),
            ["apple/IrisKit/Package.swift"]
        );
    }

    #[test]
    fn a_directory_that_does_not_exist_is_left_out() {
        assert_eq!(linted_of(&["apple/"]), [""; 0]);
    }

    #[test]
    fn the_generated_swift_is_never_linted() {
        assert_eq!(linted_of(&["apple/IrisKit/Generated/IrisFFI/"]), [""; 0]);
    }
}
