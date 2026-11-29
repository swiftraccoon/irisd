//! `apple ffi`: the binding built for the Apple targets and packaged for the
//! Swift package of the viewer.
//!
//! The step builds `iris-ffi` alone, so the features of its dependencies are
//! those its own graph asks for, and it stops when that graph holds a
//! networking, TLS, or C crate. It builds a static library for each of five
//! targets with `cargo rustc --crate-type staticlib`, the form under which
//! cargo applies the link-time optimisation of the release profile. Cargo
//! does not rebuild when a deployment target changes, so the build has a
//! target directory named for the two deployment targets.
//!
//! The Swift comes from the generator that `iris-ffi` builds, and so from
//! the UniFFI release of the library. The step empties what an earlier run
//! packaged only after every library is built. A run that fails to build
//! leaves the earlier package as it was.

use std::path::{Path, PathBuf};
use std::process::Command;
use std::{fs, io};

use anyhow::Context as _;

/// The deployment target of the iOS and iOS simulator libraries.
const IOS: &str = "27.0";

/// The deployment target of the macOS libraries.
const MACOS: &str = "27.0";

/// The target of the iOS device library.
const DEVICE: &str = "aarch64-apple-ios";

/// The targets of the two iOS simulator libraries.
const SIMULATOR: [&str; 2] = ["aarch64-apple-ios-sim", "x86_64-apple-ios"];

/// The targets of the two macOS libraries. The generator reads the first.
const MAC: [&str; 2] = ["aarch64-apple-darwin", "x86_64-apple-darwin"];

/// The step's name in its messages.
const STEP: &str = "apple-ffi";

/// The crate of the binding.
const CRATE: &str = "iris-ffi";

/// The file name of its static library.
const LIBRARY: &str = "libiris_ffi.a";

/// The C module that the generated Swift imports, and the XCFramework's name.
const MODULE: &str = "iris_ffiFFI";

/// The directory of the Swift package that holds what the step writes.
const GENERATED: &str = "apple/IrisKit/Generated";

/// The crates of `tree`, a `cargo tree --prefix none` listing, that the
/// Apple build may not hold, each once: `reqwest`, `tokio`, `rustls`, `cc`,
/// a crate of the `aws-lc` family, and a crate whose name ends in `-sys`.
/// A line starts with the name of its crate.
fn forbidden(tree: &str) -> Vec<&str> {
    let mut found: Vec<&str> = Vec::new();
    for line in tree.lines() {
        let name = line.split(' ').next().unwrap_or("");
        let refused = ["reqwest", "tokio", "rustls", "cc"].contains(&name)
            || name.starts_with("aws-lc-")
            || name.ends_with("-sys");
        if refused && !found.contains(&name) {
            found.push(name);
        }
    }
    found
}

/// The target directory of the Apple build under `root`, named for the two
/// deployment targets.
fn target_dir(root: &Path) -> PathBuf {
    root.join(format!("target/apple-ios{IOS}-macos{MACOS}"))
}

/// The static library that the build for `target` leaves under `target_dir`.
fn library(target_dir: &Path, target: &str) -> PathBuf {
    target_dir.join(target).join("release").join(LIBRARY)
}

/// `program` as a child of the Apple build in `root`: it runs there, with
/// the deployment targets and the target directory in its environment.
fn child(program: &str, root: &Path) -> Command {
    let mut command = Command::new(program);
    command
        .current_dir(root)
        .env("IPHONEOS_DEPLOYMENT_TARGET", IOS)
        .env("MACOSX_DEPLOYMENT_TARGET", MACOS)
        .env("CARGO_TARGET_DIR", target_dir(root));
    command
}

/// Runs `command` as [`super::finish`] does, for this step.
fn finish(command: &mut Command, what: &str) -> anyhow::Result<()> {
    super::finish(STEP, command, what)
}

/// Removes `dir` with what it holds, and makes it again, empty.
fn empty(dir: &Path) -> anyhow::Result<()> {
    match fs::remove_dir_all(dir) {
        Ok(()) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => {
            return Err(error).with_context(|| format!("{STEP}: removing {}", dir.display()));
        }
    }
    fs::create_dir_all(dir).with_context(|| format!("{STEP}: making {}", dir.display()))
}

/// Moves the file `name` from `from` to `to`, a directory that exists.
fn put(name: &str, from: &Path, to: &Path) -> anyhow::Result<()> {
    fs::rename(from.join(name), to.join(name))
        .with_context(|| format!("{STEP}: moving {name} to {}", to.display()))
}

/// Stops when the graph of the binding for an Apple target holds a crate
/// that [`forbidden`] names.
fn check_graph(root: &Path) -> anyhow::Result<()> {
    let output = child("cargo", root)
        .args(["tree", "--locked", "-p", CRATE, "-e", "normal,build"])
        .args(["--target", DEVICE, "--prefix", "none"])
        .output()
        .context("apple-ffi: listing the graph of the binding: the command did not start")?;
    anyhow::ensure!(
        output.status.success(),
        "apple-ffi: listing the graph of the binding failed ({})",
        output.status
    );
    let tree = String::from_utf8_lossy(&output.stdout);
    let refused = forbidden(&tree);
    anyhow::ensure!(
        refused.is_empty(),
        "apple-ffi: the graph of the binding holds a networking, TLS, or C crate: {}",
        refused.join(", ")
    );
    Ok(())
}

/// Merges the libraries of the two `targets` into one under
/// `package/platform`, and returns it.
fn merge(
    root: &Path,
    package: &Path,
    platform: &str,
    targets: [&str; 2],
) -> anyhow::Result<PathBuf> {
    let merged = package.join(platform).join(LIBRARY);
    empty(&package.join(platform))?;
    let target_dir = target_dir(root);
    let mut lipo = child("lipo", root);
    lipo.arg("-create")
        .args(targets.map(|target| library(&target_dir, target)))
        .arg("-output")
        .arg(&merged);
    finish(&mut lipo, &format!("merging the libraries of {platform}"))?;
    Ok(merged)
}

/// Runs the step in the workspace at `root`, and prints its last line when
/// the binding is packaged.
pub fn run(root: &Path) -> anyhow::Result<()> {
    check_graph(root)?;
    let target_dir = target_dir(root);
    for target in [DEVICE].into_iter().chain(SIMULATOR).chain(MAC) {
        let mut build = child("cargo", root);
        build
            .args(["rustc", "--locked", "--release", "-p", CRATE, "--lib"])
            .args(["--crate-type", "staticlib", "--target", target]);
        finish(&mut build, &format!("building the binding for {target}"))?;
    }
    let package = target_dir.join("package");
    let generated = root.join(GENERATED);
    empty(&package)?;
    empty(&generated)?;
    let simulator = merge(root, &package, "ios-simulator", SIMULATOR)?;
    let mac = merge(root, &package, "macos", MAC)?;
    let swift = package.join("swift");
    let mut generate = child("cargo", root);
    generate
        .args(["run", "--locked", "--quiet", "-p", CRATE])
        .args([
            "--features",
            "bindgen",
            "--bin",
            "uniffi-bindgen-swift",
            "--",
        ])
        .args(["--swift-sources", "--headers", "--modulemap"])
        .args(["--module-name", MODULE])
        .args(["--modulemap-filename", "module.modulemap"])
        .arg(library(&target_dir, MAC[0]))
        .arg(&swift);
    finish(&mut generate, "generating the Swift")?;
    let headers = package.join("headers");
    empty(&headers)?;
    put(&format!("{MODULE}.h"), &swift, &headers)?;
    put("module.modulemap", &swift, &headers)?;
    let sources = generated.join("IrisFFI");
    empty(&sources)?;
    put("iris_ffi.swift", &swift, &sources)?;
    let mut assemble = child("xcodebuild", root);
    assemble.arg("-create-xcframework");
    for library in [library(&target_dir, DEVICE), simulator, mac] {
        assemble.arg("-library").arg(library);
        assemble.arg("-headers").arg(&headers);
    }
    assemble
        .arg("-output")
        .arg(generated.join(format!("{MODULE}.xcframework")));
    finish(&mut assemble, "assembling the XCFramework")?;
    println!("apple-ffi: the binding packaged");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reqwest_is_refused() {
        assert_eq!(forbidden("url v2.5.8\nreqwest v0.13.5\n"), ["reqwest"]);
    }

    #[test]
    fn tokio_is_refused() {
        assert_eq!(forbidden("tokio v1.52.0\n"), ["tokio"]);
    }

    #[test]
    fn rustls_is_refused() {
        assert_eq!(forbidden("rustls v0.24.0\n"), ["rustls"]);
    }

    #[test]
    fn a_crate_of_aws_lc_is_refused() {
        assert_eq!(forbidden("aws-lc-rs v1.16.0\n"), ["aws-lc-rs"]);
    }

    #[test]
    fn cc_is_refused() {
        assert_eq!(forbidden("cc v1.2.60 (build)\n"), ["cc"]);
    }

    #[test]
    fn a_crate_whose_name_ends_in_sys_is_refused() {
        assert_eq!(forbidden("ring-sys v0.1.0\n"), ["ring-sys"]);
    }

    #[test]
    fn a_crate_whose_name_only_starts_with_cc_passes() {
        assert_eq!(forbidden("ccm v0.5.0\n"), [""; 0]);
    }

    #[test]
    fn a_crate_whose_name_only_starts_with_tokio_passes() {
        assert_eq!(forbidden("tokio-util v0.7.18\n"), [""; 0]);
    }

    #[test]
    fn a_crate_whose_name_only_holds_sys_passes() {
        assert_eq!(forbidden("system-configuration v0.7.0\n"), [""; 0]);
    }

    #[test]
    fn aws_lc_alone_names_no_crate_of_its_family() {
        assert_eq!(forbidden("aws-lc v1.0.0\n"), [""; 0]);
    }

    #[test]
    fn a_clean_graph_gives_nothing() {
        let tree = "iris-ffi v0.1.0 (/a/crates/iris-ffi)\nurl v2.5.8\nuniffi v0.32.2\n";
        assert_eq!(forbidden(tree), [""; 0]);
    }

    #[test]
    fn a_name_is_matched_at_the_start_of_its_line_alone() {
        assert_eq!(forbidden("iris-ffi v0.1.0 (/a/cc v1/reqwest)\n"), [""; 0]);
    }

    #[test]
    fn a_crate_listed_twice_is_named_once() {
        assert_eq!(forbidden("cc v1.2.60\ncc v1.2.60 (*)\n"), ["cc"]);
    }

    #[test]
    fn the_target_directory_is_named_for_the_two_deployment_targets() {
        assert_eq!(
            target_dir(Path::new("/a")),
            Path::new("/a/target/apple-ios27.0-macos27.0")
        );
    }
}
