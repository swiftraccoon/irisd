//! `apple ffi`: the binding built for the Apple targets and packaged for the
//! Swift package of the viewer.
//!
//! The step builds `iris-ffi` alone, so the features of its dependencies are
//! those its own graph asks for. It lists that graph for each of the five
//! targets it builds for, in one call of `cargo tree`, and stops when the
//! graph of one of them holds a networking, TLS, or C crate. It builds a
//! static library for each target with `cargo rustc --crate-type staticlib`,
//! the form under which cargo applies the link-time optimisation of the
//! release profile. Cargo does not rebuild when a deployment target changes,
//! so the build has a target directory named for the two deployment targets.
//!
//! The Swift comes from the generator that `iris-ffi` builds, and so from
//! the UniFFI release of the library.
//!
//! The step packages into the directory `package/generated` of its target
//! directory. It puts that package in the place of the one under
//! `apple/IrisKit/Generated` only when the two differ. They differ in a byte
//! of a file, in a file that one of them lacks, or in a file that one has
//! beyond the other. A package that is the same stays as it is, with its
//! modification times, so the builds that follow compile no Swift again for
//! a binding that did not change. A run that fails leaves the earlier
//! package as it was.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use anyhow::Context as _;

use super::files;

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

/// The five targets the step builds the library for, in the order it builds
/// them.
fn targets() -> impl Iterator<Item = &'static str> {
    [DEVICE].into_iter().chain(SIMULATOR).chain(MAC)
}

/// The crates of `tree`, a `cargo tree --prefix none` listing, that the
/// Apple build may not hold, each once: `reqwest`, `tokio`, `rustls`, `cc`,
/// a crate of the `aws-lc` family, and a crate whose name ends in `-sys`.
/// A line starts with the name of its crate. A listing for several targets
/// is the graph of each, with an empty line between two.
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

/// Runs `command` as [`super::child::finish`] does, for this step.
fn finish(command: &mut Command, what: &str) -> anyhow::Result<()> {
    super::child::finish(STEP, command, what)
}

/// Removes `dir` with what it holds, and makes it again, empty.
fn empty(dir: &Path) -> anyhow::Result<()> {
    files::unless_absent(fs::remove_dir_all(dir))
        .with_context(|| format!("{STEP}: removing {}", dir.display()))?;
    fs::create_dir_all(dir).with_context(|| format!("{STEP}: making {}", dir.display()))
}

/// Puts the package at `staged` in the place of the one at `generated`,
/// which it removes with what it holds.
fn replace(staged: &Path, generated: &Path) -> anyhow::Result<()> {
    files::unless_absent(fs::remove_dir_all(generated))
        .with_context(|| format!("{STEP}: removing {}", generated.display()))?;
    if let Some(parent) = generated.parent() {
        fs::create_dir_all(parent)
            .with_context(|| format!("{STEP}: making {}", parent.display()))?;
    }
    fs::rename(staged, generated)
        .with_context(|| format!("{STEP}: moving the package to {}", generated.display()))
}

/// Moves the file `name` from `from` to `to`, a directory that exists.
fn put(name: &str, from: &Path, to: &Path) -> anyhow::Result<()> {
    fs::rename(from.join(name), to.join(name))
        .with_context(|| format!("{STEP}: moving {name} to {}", to.display()))
}

/// The property list of an XCFramework with its libraries in the order of
/// their text, so that two lists of the same libraries are the same bytes.
/// `xcodebuild` writes them in an order that varies from one run to the
/// next, and a package is compared with the one before it byte by byte. A
/// list of another shape is given back as it is.
fn ordered(list: &str) -> String {
    const OPEN: &str = "\t\t<dict>\n";
    const CLOSE: &str = "\t\t</dict>\n";
    let (Some(start), Some(close)) = (list.find(OPEN), list.rfind(CLOSE)) else {
        return list.to_owned();
    };
    let end = close + CLOSE.len();
    let Some(libraries) = list.get(start..end) else {
        return list.to_owned();
    };
    let mut libraries: Vec<&str> = libraries.split_inclusive(CLOSE).collect();
    if libraries
        .iter()
        .any(|library| !library.starts_with(OPEN) || !library.ends_with(CLOSE))
    {
        return list.to_owned();
    }
    libraries.sort_unstable();
    format!("{}{}{}", &list[..start], libraries.concat(), &list[end..])
}

/// Stops when the graph of the binding for one of the [`targets`] holds a
/// crate that [`forbidden`] names. One call of `cargo tree` lists the graph
/// of each target it is given.
fn check_graph(root: &Path) -> anyhow::Result<()> {
    let output = child("cargo", root)
        .args(["tree", "--locked", "-p", CRATE, "-e", "normal,build"])
        .args(targets().flat_map(|target| ["--target", target]))
        .args(["--prefix", "none"])
        .output()
        .with_context(|| {
            format!("{STEP}: listing the graph of the binding: the command did not start")
        })?;
    anyhow::ensure!(
        output.status.success(),
        "{STEP}: listing the graph of the binding failed ({})",
        output.status
    );
    let tree = String::from_utf8_lossy(&output.stdout);
    let refused = forbidden(&tree);
    anyhow::ensure!(
        refused.is_empty(),
        "{STEP}: the graph of the binding holds a networking, TLS, or C crate: {}",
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

/// Runs the step in the workspace at `root`. Its last line says whether it
/// put a package under `apple/IrisKit/Generated` or left the one there, which
/// was the same.
pub fn run(root: &Path) -> anyhow::Result<()> {
    check_graph(root)?;
    let target_dir = target_dir(root);
    for target in targets() {
        let mut build = child("cargo", root);
        build
            .args(["rustc", "--locked", "--release", "-p", CRATE, "--lib"])
            .args(["--crate-type", "staticlib", "--target", target]);
        finish(&mut build, &format!("building the binding for {target}"))?;
    }
    let package = target_dir.join("package");
    let staged = package.join("generated");
    empty(&package)?;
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
    let sources = staged.join("IrisFFI");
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
        .arg(staged.join(format!("{MODULE}.xcframework")));
    finish(&mut assemble, "assembling the XCFramework")?;
    let list = staged
        .join(format!("{MODULE}.xcframework"))
        .join("Info.plist");
    let written =
        fs::read_to_string(&list).with_context(|| format!("{STEP}: reading {}", list.display()))?;
    fs::write(&list, ordered(&written))
        .with_context(|| format!("{STEP}: writing {}", list.display()))?;
    let generated = root.join(GENERATED);
    let same = files::same_tree(&staged, &generated)
        .with_context(|| format!("{STEP}: comparing the package with the one packaged"))?;
    if same {
        println!("{STEP}: the binding is the same as the one packaged, which stays as it is");
    } else {
        replace(&staged, &generated)?;
        println!("{STEP}: the binding packaged");
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A property list as `xcodebuild` lays one out, with a library for each
    /// of `identifiers`.
    fn list(identifiers: &[&str]) -> String {
        let library = |identifier: &&str| {
            format!(
                "\t\t<dict>\n\t\t\t<key>LibraryIdentifier</key>\n\
                     \t\t\t<string>{identifier}</string>\n\t\t\t<array>\n\
                     \t\t\t\t<string>arm64</string>\n\t\t\t</array>\n\t\t</dict>\n"
            )
        };
        let libraries = identifiers.iter().map(library).collect::<Vec<_>>().concat();
        format!(
            "<plist>\n<dict>\n\t<key>AvailableLibraries</key>\n\t<array>\n{libraries}\
             \t</array>\n\t<key>XCFrameworkFormatVersion</key>\n</dict>\n</plist>\n"
        )
    }

    #[test]
    fn the_libraries_of_a_property_list_are_put_in_the_order_of_their_text() {
        assert_eq!(
            ordered(&list(&["macos", "ios", "simulator"])),
            list(&["ios", "macos", "simulator"])
        );
    }

    #[test]
    fn a_property_list_whose_libraries_are_in_order_stays_as_it_is() {
        let list = list(&["ios-arm64", "macos-arm64_x86_64"]);
        assert_eq!(ordered(&list), list);
    }

    #[test]
    fn a_property_list_with_no_library_stays_as_it_is() {
        assert_eq!(ordered("the plist\n"), "the plist\n");
    }

    #[test]
    fn a_property_list_of_another_shape_stays_as_it_is() {
        let list = "\t\t</dict>\nb\n\t\t<dict>\na\n\t\t</dict>\nstray\n\t\t<dict>\n\t\t</dict>\n";
        assert_eq!(ordered(list), list);
    }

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
    fn a_crate_in_the_graph_of_a_later_target_is_refused() {
        let trees = "iris-ffi v0.1.0\nurl v2.5.8\n\niris-ffi v0.1.0\nurl v2.5.8\ncc v1.2.60\n";
        assert_eq!(forbidden(trees), ["cc"]);
    }

    #[test]
    fn the_empty_line_between_two_graphs_names_no_crate() {
        let trees = "iris-ffi v0.1.0\nurl v2.5.8\n\niris-ffi v0.1.0\nurl v2.5.8\n";
        assert_eq!(forbidden(trees), [""; 0]);
    }

    #[test]
    fn the_targets_are_the_device_the_two_simulators_then_the_two_macs() {
        assert_eq!(
            targets().collect::<Vec<_>>(),
            [
                "aarch64-apple-ios",
                "aarch64-apple-ios-sim",
                "x86_64-apple-ios",
                "aarch64-apple-darwin",
                "x86_64-apple-darwin"
            ]
        );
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
