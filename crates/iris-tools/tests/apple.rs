//! The steps of `iris-tools apple` as processes, with one script in place of
//! every command a step runs. The tests read the commands a step runs and
//! their order, the environment it gives them, the files it leaves, and the
//! lines it prints when a command fails.

#![expect(
    clippy::unwrap_used,
    reason = "a helper of a test fails as the test does, by panicking"
)]

use std::ffi::OsString;
use std::fs::{self, Permissions};
use std::path::Path;
use std::process::{Command, Output};
use std::sync::Mutex;
use std::{env, io};

use tempfile::TempDir;

/// The script that stands for each command of `NAMES`, by the name it is
/// called under. `security` prints two certificates, and `openssl` appends
/// what it is handed to the file `handed` and prints a subject of the team
/// `SENTINEL10`. `xcrun devicectl list devices` writes `FAKE_DEVICES`, or a
/// list of one paired physical iPhone named `DEVICE-1`, to the file its last
/// argument names, and writes no file when `FAKE_NO_LIST` is set.
/// `xcrun devicectl device copy to` copies the file its `--source` names to
/// the file `handed-file`. The script
/// appends its name and arguments to the file `calls` beside it, and the
/// three variables of the Apple build to the file `environment`. `swift
/// test` appends the two variables of the live check to the file `live`.
/// It writes the file that `IRIS_LIVE_PASSED` names unless `FAKE_NO_MARK`
/// is set: a line for each check of the suite, or the lines that
/// `FAKE_MARK` holds, then the line that `FAKE_NOTE` holds. With
/// `FAKE_MARK_DIRECTORY` it makes a directory there, which no step can read
/// as a mark.
/// `cargo locate-project` prints a manifest beside the script. `cargo tree`
/// prints `FAKE_TREE`, or a clean graph. `cargo rustc` writes the library of
/// its target, `cargo run` writes the three files the generator does, and
/// `lipo` and `xcodebuild` write what their last argument names. A call
/// whose name and first argument are `FAKE_FAIL` exits with 7, and so does a
/// call whose name and arguments start with `FAKE_FAIL_AT`. A call whose name
/// and first argument are `FAKE_WARN` prints the warning of a compiler to its
/// standard output and goes on, and one named by `FAKE_WARN_ON_STDERR`
/// prints it to its standard error.
const SCRIPT: &str = r#"#!/bin/sh
here=$(dirname "$0")
name=$(basename "$0")
echo "$name $*" >> "$here/calls"
ios=${IPHONEOS_DEPLOYMENT_TARGET:-unset}
macos=${MACOSX_DEPLOYMENT_TARGET:-unset}
echo "$name $1 $ios $macos ${CARGO_TARGET_DIR:-unset}" >> "$here/environment"
if [ "$FAKE_WARN" = "$name $1" ]; then
    echo "Sources/View.swift:7:3: warning: a value is never read"
fi
if [ "$FAKE_WARN_ON_STDERR" = "$name $1" ]; then
    echo "Sources/View.swift:7:3: warning: a value is never read" >&2
fi
if [ "$FAKE_FAIL" = "$name $1" ]; then
    exit 7
fi
if [ -n "$FAKE_FAIL_AT" ]; then
    case "$name $*" in
        "$FAKE_FAIL_AT"*) exit 7 ;;
    esac
fi
iphone='{"deviceType":"iPhone","reality":"physical","udid":"DEVICE-1"}'
paired='{"connectionProperties":{"pairingState":"paired"},"hardwareProperties":'
for last; do :; done
case "$name $1" in
    "cargo locate-project") echo "$here/Cargo.toml" ;;
    "cargo tree") printf '%s\n' "${FAKE_TREE:-iris-ffi v0.1.0}" ;;
    "cargo rustc")
        mkdir -p "$CARGO_TARGET_DIR/$last/release"
        echo "$last" > "$CARGO_TARGET_DIR/$last/release/libiris_ffi.a"
        ;;
    "cargo run")
        mkdir -p "$last"
        echo "the swift" > "$last/iris_ffi.swift"
        echo "the header" > "$last/iris_ffiFFI.h"
        echo "the module map" > "$last/module.modulemap"
        ;;
    "lipo -create")
        mkdir -p "$(dirname "$last")"
        echo "merged" > "$last"
        ;;
    "xcodebuild -create-xcframework")
        mkdir -p "$last"
        echo "the plist" > "$last/Info.plist"
        ;;
    "security find-certificate")
        printf '%s\n' "-----BEGIN CERTIFICATE-----" "one" "-----END CERTIFICATE-----"
        printf '%s\n' "-----BEGIN CERTIFICATE-----" "two" "-----END CERTIFICATE-----"
        ;;
    "openssl x509")
        cat >> "$here/handed"
        echo "subject=C=US,OU=SENTINEL10,CN=Apple Development: An Owner"
        ;;
    "swift test")
        echo "${IRIS_LIVE:-unset} ${IRIS_LIVE_PASSED:-unset}" >> "$here/live"
        if [ -n "$IRIS_LIVE_PASSED" ] && [ -n "$FAKE_MARK_DIRECTORY" ]; then
            mkdir "$IRIS_LIVE_PASSED"
        elif [ -n "$IRIS_LIVE_PASSED" ] && [ -z "$FAKE_NO_MARK" ]; then
            printf '%s\n' ${FAKE_MARK:-cameras feed recording events export} > "$IRIS_LIVE_PASSED"
            if [ -n "$FAKE_NOTE" ]; then
                printf '%s\n' "$FAKE_NOTE" >> "$IRIS_LIVE_PASSED"
            fi
        fi
        ;;
    "xcrun devicectl")
        if [ "$2 $3" = "list devices" ] && [ -z "$FAKE_NO_LIST" ]; then
            one="{\"result\":{\"devices\":[$paired$iphone}]}}"
            printf '%s' "${FAKE_DEVICES:-$one}" > "$last"
        fi
        if [ "$2 $3 $4" = "device copy to" ]; then
            before=""
            for argument; do
                if [ "$before" = "--source" ]; then
                    cp "$argument" "$here/handed-file"
                fi
                before=$argument
            done
        fi
        ;;
esac
exit 0
"#;

/// Held while a test writes the scripts and runs the command, as the tests
/// of `doc` hold theirs: Linux refuses to execute a file that a process
/// holds open for writing.
static ONE_AT_A_TIME: Mutex<()> = Mutex::new(());

/// What a run of `iris-tools apple ffi` against the script left.
struct Run {
    /// The workspace the script names, which holds what the run wrote.
    dir: TempDir,
    /// The exit status and the output streams of `iris-tools`.
    output: Output,
}

impl Run {
    /// The lines of the file `name` beside the script, with the path of the
    /// workspace written as `ROOT`.
    fn lines(&self, name: &str) -> Vec<String> {
        let root = self.dir.path().to_str().unwrap();
        fs::read_to_string(self.dir.path().join(name))
            .unwrap_or_default()
            .lines()
            .map(|line| line.replace(root, "ROOT"))
            .collect()
    }

    /// The name and the first argument of each call, in order.
    fn steps(&self) -> Vec<String> {
        self.lines("calls")
            .iter()
            .map(|call| call.split(' ').take(2).collect::<Vec<_>>().join(" "))
            .collect()
    }

    /// What `iris-tools` wrote to its standard error.
    fn standard_error(&self) -> String {
        String::from_utf8_lossy(&self.output.stderr).into_owned()
    }

    /// The text of the file at `path` under the workspace, if it is there.
    fn file(&self, path: &str) -> Option<String> {
        fs::read_to_string(self.dir.path().join(path)).ok()
    }
}

/// The commands the script stands for.
const NAMES: [&str; 9] = [
    "cargo",
    "lipo",
    "xcodebuild",
    "swift",
    "security",
    "openssl",
    "xcodegen",
    "xcrun",
    "open",
];

/// Writes the script under each name of `NAMES` and runs `command`, with
/// `ONE_AT_A_TIME` held from before the first write until the command ends.
fn run_in_turn(dir: &Path, command: &mut Command) -> io::Result<Output> {
    use std::os::unix::fs::PermissionsExt as _;

    let _turn = ONE_AT_A_TIME.lock().expect("one at a time");
    for name in NAMES {
        let script = dir.join(name);
        fs::write(&script, SCRIPT)?;
        fs::set_permissions(&script, Permissions::from_mode(0o755))?;
    }
    command.output()
}

/// Runs `iris-tools apple ffi` in `dir` with the script first on the search
/// path and `variables` set.
fn run_in(dir: TempDir, variables: &[(&str, &str)]) -> Run {
    run_step_in(dir, "ffi", variables)
}

/// Runs the step `step` of `iris-tools apple` in `dir` with the script first
/// on the search path, `dir` as the home directory, and `variables` set.
fn run_step_in(dir: TempDir, step: &str, variables: &[(&str, &str)]) -> Run {
    let mut path = OsString::from(dir.path());
    path.push(":");
    path.push(env::var_os("PATH").unwrap_or_default());
    let mut command = Command::new(env!("CARGO_BIN_EXE_iris-tools"));
    command
        .args(["apple", step])
        .current_dir(dir.path())
        .env("PATH", path)
        .env("HOME", dir.path())
        .env_remove("IPHONEOS_DEPLOYMENT_TARGET")
        .env_remove("MACOSX_DEPLOYMENT_TARGET")
        .env_remove("CARGO_TARGET_DIR")
        .env_remove("RUST_BACKTRACE")
        .env_remove("RUST_LIB_BACKTRACE")
        .env_remove("IRIS_DEVICE")
        .env_remove("IRIS_LIVE")
        .env_remove("IRIS_LIVE_PASSED")
        .env_remove("IRISD_API")
        .env_remove("IRISD_TOKEN")
        .envs(variables.iter().copied());
    let output = run_in_turn(dir.path(), &mut command).unwrap();
    Run { dir, output }
}

/// Runs `iris-tools apple ffi` in an empty workspace.
fn run(variables: &[(&str, &str)]) -> Run {
    run_in(tempfile::tempdir().unwrap(), variables)
}

/// The target directory of the Apple build, under `ROOT`.
const TARGET: &str = "ROOT/target/apple-ios27.0-macos27.0";

#[test]
fn a_packaged_binding_ends_with_its_line() {
    let run = run(&[]);
    assert_eq!(
        (
            run.output.status.code(),
            String::from_utf8_lossy(&run.output.stdout).as_ref()
        ),
        (Some(0), "apple-ffi: the binding packaged\n")
    );
}

#[test]
fn the_graph_is_listed_for_the_binding_alone_on_an_apple_target() {
    let run = run(&[]);
    assert_eq!(
        run.lines("calls")[1],
        "cargo tree --locked -p iris-ffi -e normal,build --target aarch64-apple-ios --prefix none"
    );
}

#[test]
fn the_library_is_built_for_the_five_targets_in_release() {
    let run = run(&[]);
    let built = "cargo rustc --locked --release -p iris-ffi --lib --crate-type staticlib --target";
    assert_eq!(
        run.lines("calls")[2..7],
        [
            format!("{built} aarch64-apple-ios"),
            format!("{built} aarch64-apple-ios-sim"),
            format!("{built} x86_64-apple-ios"),
            format!("{built} aarch64-apple-darwin"),
            format!("{built} x86_64-apple-darwin"),
        ]
    );
}

#[test]
fn the_two_simulator_libraries_are_merged() {
    let run = run(&[]);
    assert_eq!(
        run.lines("calls")[7],
        format!(
            "lipo -create {TARGET}/aarch64-apple-ios-sim/release/libiris_ffi.a \
             {TARGET}/x86_64-apple-ios/release/libiris_ffi.a \
             -output {TARGET}/package/ios-simulator/libiris_ffi.a"
        )
    );
}

#[test]
fn the_two_mac_libraries_are_merged() {
    let run = run(&[]);
    assert_eq!(
        run.lines("calls")[8],
        format!(
            "lipo -create {TARGET}/aarch64-apple-darwin/release/libiris_ffi.a \
             {TARGET}/x86_64-apple-darwin/release/libiris_ffi.a \
             -output {TARGET}/package/macos/libiris_ffi.a"
        )
    );
}

#[test]
fn the_swift_is_generated_from_the_mac_library_by_the_generator_of_the_binding() {
    let run = run(&[]);
    assert_eq!(
        run.lines("calls")[9],
        format!(
            "cargo run --locked --quiet -p iris-ffi --features bindgen --bin \
             uniffi-bindgen-swift -- --swift-sources --headers --modulemap --module-name \
             iris_ffiFFI --modulemap-filename module.modulemap \
             {TARGET}/aarch64-apple-darwin/release/libiris_ffi.a {TARGET}/package/swift"
        )
    );
}

#[test]
fn the_framework_takes_the_three_libraries_each_with_the_headers() {
    let run = run(&[]);
    assert_eq!(
        run.lines("calls")[10],
        format!(
            "xcodebuild -create-xcframework \
             -library {TARGET}/aarch64-apple-ios/release/libiris_ffi.a \
             -headers {TARGET}/package/headers \
             -library {TARGET}/package/ios-simulator/libiris_ffi.a \
             -headers {TARGET}/package/headers \
             -library {TARGET}/package/macos/libiris_ffi.a \
             -headers {TARGET}/package/headers \
             -output ROOT/apple/IrisKit/Generated/iris_ffiFFI.xcframework"
        )
    );
}

#[test]
fn the_framework_is_the_last_step() {
    assert_eq!(run(&[]).lines("calls").len(), 11);
}

#[test]
fn every_step_builds_for_the_deployment_targets_in_the_keyed_directory() {
    let run = run(&[]);
    let steps = [
        "cargo tree",
        "cargo rustc",
        "cargo rustc",
        "cargo rustc",
        "cargo rustc",
        "cargo rustc",
        "lipo -create",
        "lipo -create",
        "cargo run",
        "xcodebuild -create-xcframework",
    ];
    let expected: Vec<String> = steps
        .iter()
        .map(|step| format!("{step} 27.0 27.0 {TARGET}"))
        .collect();
    assert_eq!(run.lines("environment")[1..], expected);
}

#[test]
fn the_generated_swift_is_put_in_its_target_of_the_package() {
    let run = run(&[]);
    assert_eq!(
        run.file("apple/IrisKit/Generated/IrisFFI/iris_ffi.swift")
            .as_deref(),
        Some("the swift\n")
    );
}

#[test]
fn the_header_is_put_with_the_headers_of_the_framework() {
    let run = run(&[]);
    assert_eq!(
        run.file("target/apple-ios27.0-macos27.0/package/headers/iris_ffiFFI.h")
            .as_deref(),
        Some("the header\n")
    );
}

#[test]
fn the_module_map_is_put_with_the_headers_of_the_framework() {
    let run = run(&[]);
    assert_eq!(
        run.file("target/apple-ios27.0-macos27.0/package/headers/module.modulemap")
            .as_deref(),
        Some("the module map\n")
    );
}

#[test]
fn a_file_generated_by_an_earlier_run_is_removed() {
    let dir = tempfile::tempdir().unwrap();
    let stale = dir
        .path()
        .join("apple/IrisKit/Generated/IrisFFI/stale.swift");
    fs::create_dir_all(stale.parent().unwrap()).unwrap();
    fs::write(&stale, "stale").unwrap();
    let run = run_in(dir, &[]);
    assert_eq!((run.output.status.code(), stale.exists()), (Some(0), false));
}

#[test]
fn a_file_packaged_by_an_earlier_run_is_removed() {
    let dir = tempfile::tempdir().unwrap();
    let stale = dir
        .path()
        .join("target/apple-ios27.0-macos27.0/package/headers/stale.h");
    fs::create_dir_all(stale.parent().unwrap()).unwrap();
    fs::write(&stale, "stale").unwrap();
    let run = run_in(dir, &[]);
    assert_eq!((run.output.status.code(), stale.exists()), (Some(0), false));
}

#[test]
fn a_graph_with_a_forbidden_crate_stops_before_any_build() {
    let run = run(&[("FAKE_TREE", "iris-ffi v0.1.0\nreqwest v0.13.5\ncc v1.2.60")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-ffi: the graph of the binding holds a networking, TLS, or C crate: \
             reqwest, cc\n",
            2
        )
    );
}

#[test]
fn a_graph_that_cannot_be_listed_stops_the_step() {
    let run = run(&[("FAKE_FAIL", "cargo tree")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-ffi: listing the graph of the binding failed (exit status: 7)\n",
            2
        )
    );
}

#[test]
fn a_build_that_fails_stops_the_step() {
    let run = run(&[("FAKE_FAIL", "cargo rustc")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-ffi: building the binding for aarch64-apple-ios failed (exit status: \
             7)\n",
            3
        )
    );
}

#[test]
fn a_build_that_fails_leaves_the_generated_files_of_an_earlier_run() {
    let dir = tempfile::tempdir().unwrap();
    let kept = dir
        .path()
        .join("apple/IrisKit/Generated/IrisFFI/iris_ffi.swift");
    fs::create_dir_all(kept.parent().unwrap()).unwrap();
    fs::write(&kept, "earlier").unwrap();
    let run = run_in(dir, &[("FAKE_FAIL", "cargo rustc")]);
    assert_eq!(
        run.file("apple/IrisKit/Generated/IrisFFI/iris_ffi.swift")
            .as_deref(),
        Some("earlier")
    );
}

#[test]
fn a_merge_that_fails_stops_the_step() {
    let run = run(&[("FAKE_FAIL", "lipo -create")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-ffi: merging the libraries of ios-simulator failed (exit status: 7)\n",
            8
        )
    );
}

#[test]
fn a_generator_that_fails_stops_the_step() {
    let run = run(&[("FAKE_FAIL", "cargo run")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-ffi: generating the Swift failed (exit status: 7)\n",
            10
        )
    );
}

#[test]
fn a_framework_that_fails_stops_the_step() {
    let run = run(&[("FAKE_FAIL", "xcodebuild -create-xcframework")]);
    assert_eq!(
        (
            run.standard_error().as_str(),
            run.output.status.code(),
            String::from_utf8_lossy(&run.output.stdout).as_ref()
        ),
        (
            "Error: apple-ffi: assembling the XCFramework failed (exit status: 7)\n",
            Some(1),
            ""
        )
    );
}

#[test]
fn a_workspace_that_cargo_cannot_locate_stops_the_command() {
    let run = run(&[("FAKE_FAIL", "cargo locate-project")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple: cargo located no workspace (exit status: 7)\n",
            1
        )
    );
}

/// A workspace with a signing file, which holds nothing.
fn signed_workspace() -> TempDir {
    let dir = tempfile::tempdir().unwrap();
    fs::create_dir(dir.path().join("apple")).unwrap();
    fs::write(dir.path().join("apple/Signing.local.xcconfig"), "").unwrap();
    dir
}

/// A workspace with a signing file and the directory of the package's
/// tests, which the check lints.
fn workspace_with_tests() -> TempDir {
    let dir = signed_workspace();
    fs::create_dir_all(dir.path().join("apple/IrisKit/Tests")).unwrap();
    dir
}

/// Runs `iris-tools apple check` in a workspace with the package's tests.
fn check(variables: &[(&str, &str)]) -> Run {
    run_step_in(workspace_with_tests(), "check", variables)
}

#[test]
fn a_checked_tree_ends_with_its_line() {
    let run = check(&[]);
    assert_eq!(
        (
            run.output.status.code(),
            String::from_utf8_lossy(&run.output.stdout).as_ref()
        ),
        (
            Some(0),
            "apple-ffi: the binding packaged\napple-check: the Swift tree checked\n"
        )
    );
}

#[test]
fn the_swift_is_linted_once_the_binding_is_packaged() {
    let run = check(&[]);
    assert_eq!(
        run.lines("calls")[11],
        "swift format lint --strict --recursive ROOT/apple/IrisKit/Tests"
    );
}

#[test]
fn the_package_is_tested_once_its_swift_is_linted() {
    let run = check(&[]);
    assert_eq!(
        run.lines("calls")[12],
        "swift test --package-path ROOT/apple/IrisKit --scratch-path ROOT/target/apple-swiftpm"
    );
}

#[test]
fn the_project_is_generated_once_the_package_is_tested() {
    let run = check(&[]);
    assert_eq!(
        run.lines("calls")[13],
        "xcodegen generate --quiet --spec ROOT/apple/project.yml"
    );
}

#[test]
fn the_app_is_built_signed_for_macos_the_simulator_then_ios() {
    let run = check(&[]);
    let build = "xcodebuild -quiet -project ROOT/apple/Iris.xcodeproj -scheme Iris -configuration \
                 Release -derivedDataPath ROOT/target/apple-xcode -allowProvisioningUpdates \
                 -allowProvisioningDeviceRegistration -destination";
    assert_eq!(
        run.lines("calls")[14..],
        [
            format!("{build} generic/platform=macOS build"),
            format!("{build} generic/platform=iOS Simulator build"),
            format!("{build} generic/platform=iOS build"),
        ]
    );
}

#[test]
fn a_tree_with_no_hand_written_swift_is_tested_without_a_lint() {
    let run = run_step_in(signed_workspace(), "check", &[]);
    assert_eq!(run.steps()[11], "swift test");
}

#[test]
fn an_absent_signing_file_stops_the_check_before_the_binding_is_packaged() {
    let dir = tempfile::tempdir().unwrap();
    fs::create_dir_all(dir.path().join("apple/IrisKit/Tests")).unwrap();
    let run = run_step_in(dir, "check", &[]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-check: run just apple-signing first (apple/README.md)\n",
            1
        )
    );
}

#[test]
fn a_project_that_cannot_be_generated_stops_the_check() {
    let run = check(&[("FAKE_FAIL", "xcodegen generate")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-check: generating the Xcode project failed (exit status: 7)\n",
            14
        )
    );
}

#[test]
fn a_build_of_the_app_that_fails_stops_the_check() {
    let run = check(&[("FAKE_FAIL", "xcodebuild -quiet")]);
    assert_eq!(
        (
            run.standard_error().as_str(),
            run.steps().len(),
            String::from_utf8_lossy(&run.output.stdout).as_ref()
        ),
        (
            "Error: apple-check: building the app for generic/platform=macOS failed (exit \
             status: 7)\n",
            15,
            "apple-ffi: the binding packaged\n"
        )
    );
}

#[test]
fn a_binding_that_is_not_packaged_stops_the_check() {
    let run = check(&[("FAKE_FAIL", "cargo rustc")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-ffi: building the binding for aarch64-apple-ios failed (exit status: \
             7)\n",
            3
        )
    );
}

#[test]
fn a_lint_that_fails_stops_the_check() {
    let run = check(&[("FAKE_FAIL", "swift format")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-check: the lint of the Swift failed (exit status: 7)\n",
            12
        )
    );
}

#[test]
fn tests_that_fail_stop_the_check() {
    let run = check(&[("FAKE_FAIL", "swift test")]);
    assert_eq!(
        (
            run.standard_error().as_str(),
            run.output.status.code(),
            String::from_utf8_lossy(&run.output.stdout).as_ref()
        ),
        (
            "Error: apple-check: the tests of the package failed (exit status: 7)\n",
            Some(1),
            "apple-ffi: the binding packaged\n"
        )
    );
}

#[test]
fn a_generated_directory_that_cannot_be_removed_stops_the_step() {
    let dir = tempfile::tempdir().unwrap();
    fs::create_dir_all(dir.path().join("apple/IrisKit")).unwrap();
    fs::write(dir.path().join("apple/IrisKit/Generated"), "a file").unwrap();
    let run = run_in(dir, &[]);
    let error = run
        .standard_error()
        .replace(run.dir.path().to_str().unwrap(), "ROOT");
    assert_eq!(
        error.lines().next(),
        Some("Error: apple-ffi: removing ROOT/apple/IrisKit/Generated")
    );
}

/// Runs `iris-tools apple signing` in a workspace that has the directory of
/// the Swift tree and no signing file.
fn sign(variables: &[(&str, &str)]) -> Run {
    let dir = tempfile::tempdir().unwrap();
    fs::create_dir(dir.path().join("apple")).unwrap();
    run_step_in(dir, "signing", variables)
}

#[test]
fn the_signing_file_is_reported_by_its_path_alone() {
    let run = sign(&[]);
    assert_eq!(
        (
            run.output.status.code(),
            String::from_utf8_lossy(&run.output.stdout).as_ref()
        ),
        (
            Some(0),
            "apple-signing: wrote apple/Signing.local.xcconfig\n"
        )
    );
}

#[test]
fn the_signing_file_names_the_team_of_the_certificates() {
    let run = sign(&[]);
    let file = run.file("apple/Signing.local.xcconfig").unwrap();
    assert_eq!(
        file.lines().take(2).collect::<Vec<_>>(),
        [
            "CODE_SIGN_STYLE = Automatic",
            "DEVELOPMENT_TEAM = SENTINEL10"
        ]
    );
}

#[test]
fn the_bundle_identifier_ends_in_sixteen_hexadecimal_digits() {
    let run = sign(&[]);
    let file = run.file("apple/Signing.local.xcconfig").unwrap();
    let identifier = file.lines().nth(2).unwrap();
    let suffix = identifier
        .strip_prefix("PRODUCT_BUNDLE_IDENTIFIER = app.viewer.v")
        .unwrap();
    let digits = suffix
        .bytes()
        .filter(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(byte))
        .count();
    assert_eq!((suffix.len(), digits), (16, 16));
}

#[test]
fn the_certificates_are_listed_then_each_is_read() {
    let run = sign(&[]);
    assert_eq!(
        run.lines("calls")[1..],
        [
            "security find-certificate -a -c Apple Development -p",
            "openssl x509 -noout -subject -nameopt RFC2253",
            "openssl x509 -noout -subject -nameopt RFC2253",
        ]
    );
}

#[test]
fn each_certificate_is_handed_to_the_reader_whole() {
    let run = sign(&[]);
    assert_eq!(
        run.file("handed").as_deref(),
        Some(
            "-----BEGIN CERTIFICATE-----\none\n-----END CERTIFICATE-----\n\
             -----BEGIN CERTIFICATE-----\ntwo\n-----END CERTIFICATE-----\n"
        )
    );
}

#[test]
fn certificates_that_cannot_be_listed_stop_the_step() {
    let run = sign(&[("FAKE_FAIL", "security find-certificate")]);
    assert_eq!(
        (
            run.standard_error().as_str(),
            run.file("apple/Signing.local.xcconfig")
        ),
        (
            "Error: apple-signing: listing the certificates failed (exit status: 7)\n",
            None
        )
    );
}

#[test]
fn a_certificate_that_cannot_be_read_stops_the_step() {
    let run = sign(&[("FAKE_FAIL", "openssl x509")]);
    assert_eq!(
        (
            run.standard_error().as_str(),
            run.file("apple/Signing.local.xcconfig")
        ),
        (
            "Error: apple-signing: reading a certificate failed (exit status: 7)\n",
            None
        )
    );
}

#[test]
fn two_runs_draw_two_identifiers() {
    let first = sign(&[]).file("apple/Signing.local.xcconfig");
    let second = sign(&[]).file("apple/Signing.local.xcconfig");
    assert_ne!(first, second);
}

/// Runs `iris-tools apple device` in a workspace whose signing file holds
/// `signing`.
fn install_with(signing: &str, variables: &[(&str, &str)]) -> Run {
    let dir = tempfile::tempdir().unwrap();
    fs::create_dir(dir.path().join("apple")).unwrap();
    fs::write(dir.path().join("apple/Signing.local.xcconfig"), signing).unwrap();
    run_step_in(dir, "device", variables)
}

/// Runs `iris-tools apple device` in a workspace whose signing file names
/// the bundle identifier `app.viewer.vtest`.
fn install(variables: &[(&str, &str)]) -> Run {
    install_with("PRODUCT_BUNDLE_IDENTIFIER = app.viewer.vtest\n", variables)
}

/// The list of devices that holds a paired physical iPhone for each of
/// `udids`.
fn iphones(udids: &[&str]) -> String {
    let devices: Vec<serde_json::Value> = udids
        .iter()
        .map(|udid| {
            serde_json::json!({
                "connectionProperties": { "pairingState": "paired" },
                "hardwareProperties": {
                    "deviceType": "iPhone",
                    "reality": "physical",
                    "udid": udid,
                },
            })
        })
        .collect();
    serde_json::json!({ "result": { "devices": devices } }).to_string()
}

/// The call that builds the app for the device `device`.
fn build_for(device: &str) -> String {
    format!(
        "xcodebuild -quiet -project ROOT/apple/Iris.xcodeproj -scheme Iris -configuration Release \
         -derivedDataPath ROOT/target/apple-xcode -allowProvisioningUpdates \
         -allowProvisioningDeviceRegistration -destination platform=iOS,id={device} build"
    )
}

#[test]
fn the_app_is_built_installed_then_launched_on_the_one_iphone() {
    let run = install(&[]);
    assert_eq!(
        run.lines("calls")[11..],
        [
            "xcrun devicectl list devices --quiet --json-output \
             ROOT/target/apple-device/devices.json"
                .to_owned(),
            "xcodegen generate --quiet --spec ROOT/apple/project.yml".to_owned(),
            build_for("DEVICE-1"),
            "xcrun devicectl device install app --device DEVICE-1 \
             ROOT/target/apple-xcode/Build/Products/Release-iphoneos/Iris.app"
                .to_owned(),
            "xcrun devicectl device process launch --terminate-existing --device DEVICE-1 \
             app.viewer.vtest"
                .to_owned(),
        ]
    );
}

#[test]
fn an_installed_app_is_reported_without_a_device_or_an_identifier() {
    let run = install(&[]);
    assert_eq!(
        (
            run.output.status.code(),
            String::from_utf8_lossy(&run.output.stdout).as_ref()
        ),
        (
            Some(0),
            "apple-ffi: the binding packaged\n\
             apple-device: no daemon handed to the app: IRISD_API and IRISD_TOKEN are not set\n\
             apple-device: the app installed and launched\n"
        )
    );
}

#[test]
fn the_list_of_devices_is_removed_once_read() {
    let run = install(&[]);
    assert_eq!(run.file("target/apple-device/devices.json"), None);
}

#[test]
fn a_device_named_in_the_environment_is_used_without_a_list() {
    let run = install(&[("IRIS_DEVICE", "NAMED-1")]);
    assert_eq!(
        run.lines("calls")[11..13],
        [
            "xcodegen generate --quiet --spec ROOT/apple/project.yml".to_owned(),
            build_for("NAMED-1"),
        ]
    );
}

#[test]
fn a_device_named_in_the_signing_file_is_used_without_a_list() {
    let signing = "PRODUCT_BUNDLE_IDENTIFIER = app.viewer.vtest\nIRIS_DEVICE = FILED-1\n";
    let run = install_with(signing, &[]);
    assert_eq!(
        run.lines("calls")[11..13],
        [
            "xcodegen generate --quiet --spec ROOT/apple/project.yml".to_owned(),
            build_for("FILED-1"),
        ]
    );
}

#[test]
fn the_environment_names_the_device_over_the_signing_file() {
    let signing = "PRODUCT_BUNDLE_IDENTIFIER = app.viewer.vtest\nIRIS_DEVICE = FILED-1\n";
    let run = install_with(signing, &[("IRIS_DEVICE", "NAMED-1")]);
    assert_eq!(run.lines("calls")[12], build_for("NAMED-1"));
}

#[test]
fn an_empty_name_in_the_environment_names_no_device() {
    let run = install(&[("IRIS_DEVICE", " ")]);
    assert_eq!(run.lines("calls")[13], build_for("DEVICE-1"));
}

#[test]
fn two_paired_iphones_stop_the_step_before_any_build() {
    let devices = iphones(&["DEVICE-1", "DEVICE-2"]);
    let run = install(&[("FAKE_DEVICES", &devices)]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-device: 2 paired iPhones; name one in IRIS_DEVICE\n",
            12
        )
    );
}

#[test]
fn no_paired_iphone_stops_the_step_before_any_build() {
    let run = install(&[("FAKE_DEVICES", &iphones(&[]))]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-device: 0 paired iPhones; name one in IRIS_DEVICE\n",
            12
        )
    );
}

#[test]
fn an_absent_signing_file_stops_the_step_before_the_binding_is_packaged() {
    let run = run_step_in(tempfile::tempdir().unwrap(), "device", &[]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-device: run just apple-signing first (apple/README.md)\n",
            1
        )
    );
}

#[test]
fn a_signing_file_with_no_bundle_identifier_stops_the_step_at_once() {
    let run = install_with("DEVELOPMENT_TEAM = SENTINEL10\n", &[]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-device: apple/Signing.local.xcconfig sets no \
             PRODUCT_BUNDLE_IDENTIFIER\n",
            1
        )
    );
}

#[test]
fn devices_that_cannot_be_listed_stop_the_step() {
    let run = install(&[("FAKE_FAIL_AT", "xcrun devicectl list")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-device: listing the devices failed (exit status: 7)\n",
            12
        )
    );
}

#[test]
fn a_list_that_was_not_written_stops_the_step() {
    let run = install(&[("FAKE_NO_LIST", "1")]);
    let error = run.standard_error();
    assert_eq!(
        (error.lines().next(), run.steps().len()),
        (Some("Error: apple-device: reading the list of devices"), 12)
    );
}

#[test]
fn a_list_that_is_not_json_stops_the_step() {
    let run = install(&[("FAKE_DEVICES", "not a list")]);
    let error = run.standard_error();
    assert_eq!(
        (
            error.lines().next(),
            run.steps().len(),
            run.file("target/apple-device/devices.json")
        ),
        (
            Some("Error: apple-device: the list of devices is not JSON"),
            12,
            None
        )
    );
}

#[test]
fn a_project_that_cannot_be_generated_stops_the_install() {
    let run = install(&[("FAKE_FAIL", "xcodegen generate")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-device: generating the Xcode project failed (exit status: 7)\n",
            13
        )
    );
}

#[test]
fn a_build_for_the_device_that_fails_stops_the_step_without_naming_the_device() {
    let run = install(&[("FAKE_FAIL", "xcodebuild -quiet")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-device: building the app for the device failed (exit status: 7)\n",
            14
        )
    );
}

#[test]
fn an_install_that_fails_stops_the_step() {
    let run = install(&[("FAKE_FAIL_AT", "xcrun devicectl device install")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-device: installing the app failed (exit status: 7)\n",
            15
        )
    );
}

#[test]
fn a_launch_that_fails_is_the_error_of_the_step() {
    let run = install(&[("FAKE_FAIL_AT", "xcrun devicectl device process")]);
    assert_eq!(
        (
            run.standard_error().as_str(),
            String::from_utf8_lossy(&run.output.stdout).as_ref()
        ),
        (
            "Error: apple-device: launching the app failed (exit status: 7)\n",
            "apple-ffi: the binding packaged\n\
             apple-device: no daemon handed to the app: IRISD_API and IRISD_TOKEN are not set\n"
        )
    );
}

#[test]
fn a_signing_file_that_cannot_be_read_is_not_called_absent() {
    let dir = tempfile::tempdir().unwrap();
    fs::create_dir_all(dir.path().join("apple/Signing.local.xcconfig")).unwrap();
    let run = run_step_in(dir, "device", &[]);
    let error = run.standard_error();
    assert_eq!(
        (error.lines().next(), run.steps().len()),
        (
            Some("Error: apple-device: reading apple/Signing.local.xcconfig"),
            1
        )
    );
}

/// The two variables of the live check, as a test sets them. The origin is
/// an address of a documentation range.
const DAEMON: [(&str, &str); 2] = [
    ("IRISD_API", "https://192.0.2.1:8443"),
    ("IRISD_TOKEN", "sentinel-token"),
];

/// Runs `iris-tools apple live` in an empty workspace with `variables` set.
fn live(variables: &[(&str, &str)]) -> Run {
    run_step_in(tempfile::tempdir().unwrap(), "live", variables)
}

/// Runs `iris-tools apple live` with the two variables of `DAEMON` and then
/// `variables`.
fn live_with_daemon(variables: &[(&str, &str)]) -> Run {
    live(&[&DAEMON[..], variables].concat())
}

#[test]
fn the_live_suite_alone_is_run_once_the_binding_is_packaged() {
    let run = live_with_daemon(&[]);
    assert_eq!(
        run.lines("calls")[11..],
        [
            "swift test --package-path ROOT/apple/IrisKit --scratch-path \
          ROOT/target/apple-swiftpm --filter LiveDaemon"
        ]
    );
}

/// The two fields that the stand-in for `swift test` recorded: the value of
/// `IRIS_LIVE` and that of `IRIS_LIVE_PASSED`.
fn told(run: &Run) -> (String, String) {
    let lines = run.lines("live");
    let (on, mark) = lines.first().unwrap().split_once(' ').unwrap();
    (on.to_owned(), mark.to_owned())
}

#[test]
fn the_suite_is_switched_on() {
    assert_eq!(told(&live_with_daemon(&[])).0, "1");
}

#[test]
fn the_suite_is_told_where_to_leave_its_mark() {
    assert_eq!(
        told(&live_with_daemon(&[])).1,
        "ROOT/target/apple-live/passed"
    );
}

#[test]
fn a_check_that_passed_ends_with_its_line() {
    let run = live_with_daemon(&[]);
    assert_eq!(
        (
            run.output.status.code(),
            String::from_utf8_lossy(&run.output.stdout).as_ref()
        ),
        (
            Some(0),
            "apple-ffi: the binding packaged\n\
             apple-live: the camera list, the live feeds, a recording, the events of a day, and \
             an export of the daemon passed the check\n"
        )
    );
}

#[test]
fn the_mark_is_removed_once_seen() {
    let run = live_with_daemon(&[]);
    assert_eq!(run.file("target/apple-live/passed"), None);
}

#[test]
fn a_missing_origin_stops_the_step_before_any_command() {
    let run = live(&[("IRISD_TOKEN", "sentinel-token")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-live: export the daemon's origin as IRISD_API\n",
            1
        )
    );
}

#[test]
fn a_missing_bearer_stops_the_step_before_any_command() {
    let run = live(&[("IRISD_API", "https://192.0.2.1:8443")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        ("Error: apple-live: export the bearer as IRISD_TOKEN\n", 1)
    );
}

#[test]
fn an_empty_origin_counts_as_missing() {
    let run = live(&[("IRISD_API", ""), ("IRISD_TOKEN", "sentinel-token")]);
    assert_eq!(
        run.standard_error(),
        "Error: apple-live: export the daemon's origin as IRISD_API\n"
    );
}

#[test]
fn an_empty_bearer_counts_as_missing() {
    let run = live(&[("IRISD_API", "https://192.0.2.1:8443"), ("IRISD_TOKEN", "")]);
    assert_eq!(
        run.standard_error(),
        "Error: apple-live: export the bearer as IRISD_TOKEN\n"
    );
}

#[test]
fn a_suite_that_fails_stops_the_step() {
    let run = live_with_daemon(&[("FAKE_FAIL", "swift test")]);
    assert_eq!(
        (
            run.standard_error().as_str(),
            String::from_utf8_lossy(&run.output.stdout).as_ref()
        ),
        (
            "Error: apple-live: the check of the daemon failed (exit status: 7)\n",
            "apple-ffi: the binding packaged\n"
        )
    );
}

#[test]
fn tests_that_end_well_without_the_mark_are_no_check() {
    let run = live_with_daemon(&[("FAKE_NO_MARK", "1")]);
    assert_eq!(
        (
            run.standard_error().as_str(),
            String::from_utf8_lossy(&run.output.stdout).as_ref()
        ),
        (
            "Error: apple-live: the tests ran no check of the camera list\n",
            "apple-ffi: the binding packaged\n"
        )
    );
}

#[test]
fn a_mark_without_the_line_of_the_feed_is_no_check_of_a_feed() {
    let run = live_with_daemon(&[("FAKE_MARK", "cameras")]);
    assert_eq!(
        (
            run.standard_error().as_str(),
            String::from_utf8_lossy(&run.output.stdout).as_ref()
        ),
        (
            "Error: apple-live: the tests ran no check of the live feeds\n",
            "apple-ffi: the binding packaged\n"
        )
    );
}

#[test]
fn a_mark_without_the_line_of_the_cameras_is_no_check_of_the_list() {
    let run = live_with_daemon(&[("FAKE_MARK", "feed")]);
    assert_eq!(
        run.standard_error(),
        "Error: apple-live: the tests ran no check of the camera list\n"
    );
}

#[test]
fn a_line_that_only_starts_as_a_check_is_no_check() {
    let run = live_with_daemon(&[("FAKE_MARK", "cameras feeds")]);
    assert_eq!(
        run.standard_error(),
        "Error: apple-live: the tests ran no check of the live feeds\n"
    );
}

#[test]
fn the_lines_of_a_mark_are_taken_in_any_order() {
    let run = live_with_daemon(&[("FAKE_MARK", "events recording feed cameras export")]);
    assert_eq!(run.output.status.code(), Some(0));
}

#[test]
fn a_mark_without_the_line_of_the_export_is_no_check_of_an_export() {
    let run = live_with_daemon(&[("FAKE_MARK", "cameras feed recording events")]);
    assert_eq!(
        run.standard_error(),
        "Error: apple-live: the tests ran no check of an export\n"
    );
}

#[test]
fn a_note_of_the_export_is_printed() {
    let run = live_with_daemon(&[("FAKE_NOTE", "export: 1 bytes of one minute")]);
    assert_eq!(
        String::from_utf8_lossy(&run.output.stdout),
        "apple-ffi: the binding packaged\n\
         apple-live: export: 1 bytes of one minute\n\
         apple-live: the camera list, the live feeds, a recording, the events of a day, and an \
         export of the daemon passed the check\n"
    );
}

#[test]
fn a_mark_without_the_line_of_the_recording_is_no_check_of_a_recording() {
    let run = live_with_daemon(&[("FAKE_MARK", "cameras feed")]);
    assert_eq!(
        run.standard_error(),
        "Error: apple-live: the tests ran no check of a recording\n"
    );
}

#[test]
fn a_mark_that_cannot_be_read_stops_the_step() {
    let run = live_with_daemon(&[("FAKE_MARK_DIRECTORY", "1")]);
    assert_eq!(
        run.standard_error().lines().next(),
        Some("Error: apple-live: reading the mark")
    );
}

#[test]
fn a_mark_that_fell_short_is_removed() {
    let run = live_with_daemon(&[("FAKE_MARK", "cameras")]);
    assert_eq!(run.file("target/apple-live/passed"), None);
}

#[test]
fn a_mark_of_an_earlier_run_is_no_check() {
    let dir = tempfile::tempdir().unwrap();
    fs::create_dir_all(dir.path().join("target/apple-live")).unwrap();
    fs::write(dir.path().join("target/apple-live/passed"), "").unwrap();
    let run = run_step_in(
        dir,
        "live",
        &[&DAEMON[..], &[("FAKE_NO_MARK", "1")]].concat(),
    );
    assert_eq!(
        run.standard_error(),
        "Error: apple-live: the tests ran no check of the camera list\n"
    );
}

/// Every text a run of the live check left: the arguments of its commands,
/// what the stand-in for `swift test` recorded, and its two output streams.
fn left(run: &Run) -> String {
    [
        run.lines("calls").join("\n"),
        run.lines("live").join("\n"),
        String::from_utf8_lossy(&run.output.stdout).into_owned(),
        run.standard_error(),
    ]
    .concat()
}

#[test]
fn the_bearer_is_in_nothing_the_step_leaves() {
    assert!(!left(&live_with_daemon(&[])).contains("sentinel-token"));
}

#[test]
fn the_origin_is_in_nothing_the_step_leaves() {
    assert!(!left(&live_with_daemon(&[])).contains("192.0.2.1"));
}

#[test]
fn an_earlier_mark_that_cannot_be_removed_stops_the_step_before_the_suite() {
    let dir = tempfile::tempdir().unwrap();
    fs::create_dir_all(dir.path().join("target/apple-live/passed")).unwrap();
    let run = run_step_in(dir, "live", &DAEMON);
    let error = run.standard_error();
    assert_eq!(
        (error.lines().next(), run.steps().len()),
        (Some("Error: apple-live: removing an earlier mark"), 11)
    );
}

/// The handoff that the tests of a step expect, as a value.
fn handoff_of_the_daemon() -> serde_json::Value {
    serde_json::json!({ "origin": "https://192.0.2.1:8443", "bearer": "sentinel-token" })
}

/// The file at `path` under the workspace of `run`, read as JSON.
fn json_at(run: &Run, path: &str) -> Option<serde_json::Value> {
    run.file(path)
        .map(|text| serde_json::from_str(&text).unwrap())
}

/// The call that copies a handoff to the device `DEVICE-1`.
const COPY: &str = "xcrun devicectl device copy to --device DEVICE-1 --domain-type \
                    appDataContainer --domain-identifier app.viewer.vtest --source \
                    ROOT/target/apple-device/handoff.json --destination Library/Application \
                    Support/handoff.json";

#[test]
fn the_daemon_is_handed_to_the_phone_once_the_app_is_installed() {
    let run = install(&DAEMON);
    assert_eq!(
        run.lines("calls")[14..],
        [
            "xcrun devicectl device install app --device DEVICE-1 \
             ROOT/target/apple-xcode/Build/Products/Release-iphoneos/Iris.app",
            COPY,
            "xcrun devicectl device process launch --terminate-existing --device DEVICE-1 \
             app.viewer.vtest",
        ]
    );
}

#[test]
fn the_file_copied_to_the_phone_holds_the_daemon() {
    let run = install(&DAEMON);
    assert_eq!(json_at(&run, "handed-file"), Some(handoff_of_the_daemon()));
}

#[test]
fn the_copy_of_the_handoff_on_the_mac_is_removed() {
    let run = install(&DAEMON);
    assert_eq!(run.file("target/apple-device/handoff.json"), None);
}

#[test]
fn a_handed_daemon_is_reported_without_its_values() {
    let run = install(&DAEMON);
    assert_eq!(
        String::from_utf8_lossy(&run.output.stdout),
        "apple-ffi: the binding packaged\n\
         apple-device: the daemon handed to the app\n\
         apple-device: the app installed and launched\n"
    );
}

#[test]
fn the_bearer_is_in_no_argument_of_the_device_step() {
    let run = install(&DAEMON);
    assert!(!left(&run).contains("sentinel-token"));
}

#[test]
fn the_origin_is_in_no_argument_of_the_device_step() {
    let run = install(&DAEMON);
    assert!(!left(&run).contains("192.0.2.1"));
}

#[test]
fn no_file_is_copied_to_the_phone_without_a_daemon() {
    let run = install(&[]);
    assert_eq!(run.lines("calls").len(), 16);
}

#[test]
fn an_origin_without_a_bearer_stops_the_device_step_before_any_command() {
    let run = install(&[("IRISD_API", "https://192.0.2.1:8443")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-device: IRISD_API is set and IRISD_TOKEN is not; set both to hand \
             the daemon to the app, or neither\n",
            1
        )
    );
}

#[test]
fn a_handoff_that_cannot_be_copied_stops_the_step_before_the_launch() {
    let run = install(
        &[
            &DAEMON[..],
            &[("FAKE_FAIL_AT", "xcrun devicectl device copy")],
        ]
        .concat(),
    );
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-device: handing the daemon to the app failed (exit status: 7)\n",
            16
        )
    );
}

#[test]
fn a_handoff_that_cannot_be_copied_is_removed_from_the_mac() {
    let run = install(
        &[
            &DAEMON[..],
            &[("FAKE_FAIL_AT", "xcrun devicectl device copy")],
        ]
        .concat(),
    );
    assert_eq!(run.file("target/apple-device/handoff.json"), None);
}

/// Runs `iris-tools apple mac` in a workspace whose signing file holds
/// `signing`.
fn open_with(signing: &str, variables: &[(&str, &str)]) -> Run {
    let dir = tempfile::tempdir().unwrap();
    fs::create_dir(dir.path().join("apple")).unwrap();
    fs::write(dir.path().join("apple/Signing.local.xcconfig"), signing).unwrap();
    run_step_in(dir, "mac", variables)
}

/// Runs `iris-tools apple mac` in a workspace whose signing file names the
/// bundle identifier `app.viewer.vtest`.
fn open(variables: &[(&str, &str)]) -> Run {
    open_with("PRODUCT_BUNDLE_IDENTIFIER = app.viewer.vtest\n", variables)
}

/// The handoff of the Mac app, under the home directory of a test.
const MAC_HANDOFF: &str = "Library/Application Support/app.viewer.vtest/handoff.json";

#[test]
fn the_mac_app_is_built_then_opened() {
    let run = open(&[]);
    assert_eq!(
        run.lines("calls")[11..],
        [
            "xcodegen generate --quiet --spec ROOT/apple/project.yml",
            "xcodebuild -quiet -project ROOT/apple/Iris.xcodeproj -scheme Iris -configuration \
             Release -derivedDataPath ROOT/target/apple-xcode -allowProvisioningUpdates \
             -allowProvisioningDeviceRegistration -destination generic/platform=macOS build",
            "open ROOT/target/apple-xcode/Build/Products/Release/Iris.app",
        ]
    );
}

#[test]
fn the_daemon_is_handed_to_the_mac_app_under_its_identifier() {
    let run = open(&DAEMON);
    assert_eq!(json_at(&run, MAC_HANDOFF), Some(handoff_of_the_daemon()));
}

#[test]
fn the_handoff_of_the_mac_app_is_readable_by_its_owner_alone() {
    use std::os::unix::fs::PermissionsExt as _;

    let run = open(&DAEMON);
    let mode = fs::metadata(run.dir.path().join(MAC_HANDOFF))
        .unwrap()
        .permissions()
        .mode();
    assert_eq!(mode & 0o777, 0o600);
}

#[test]
fn a_mac_app_that_was_handed_a_daemon_is_reported_without_its_values() {
    let run = open(&DAEMON);
    assert_eq!(
        (
            run.output.status.code(),
            String::from_utf8_lossy(&run.output.stdout).as_ref()
        ),
        (
            Some(0),
            "apple-ffi: the binding packaged\n\
             apple-mac: the daemon handed to the app\n\
             apple-mac: the app opened\n"
        )
    );
}

#[test]
fn a_mac_app_is_opened_without_a_daemon() {
    let run = open(&[]);
    assert_eq!(
        (
            String::from_utf8_lossy(&run.output.stdout).as_ref(),
            run.file(MAC_HANDOFF)
        ),
        (
            "apple-ffi: the binding packaged\n\
             apple-mac: no daemon handed to the app: IRISD_API and IRISD_TOKEN are not set\n\
             apple-mac: the app opened\n",
            None
        )
    );
}

#[test]
fn the_bearer_is_in_no_argument_of_the_mac_step() {
    assert!(!left(&open(&DAEMON)).contains("sentinel-token"));
}

#[test]
fn the_origin_is_in_no_argument_of_the_mac_step() {
    assert!(!left(&open(&DAEMON)).contains("192.0.2.1"));
}

#[test]
fn an_absent_signing_file_stops_the_mac_step_before_the_binding_is_packaged() {
    let run = run_step_in(tempfile::tempdir().unwrap(), "mac", &[]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-mac: run just apple-signing first (apple/README.md)\n",
            1
        )
    );
}

#[test]
fn a_signing_file_with_no_bundle_identifier_stops_the_mac_step_at_once() {
    let run = open_with("DEVELOPMENT_TEAM = SENTINEL10\n", &[]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-mac: apple/Signing.local.xcconfig sets no PRODUCT_BUNDLE_IDENTIFIER\n",
            1
        )
    );
}

#[test]
fn a_bundle_identifier_that_climbs_out_of_its_directory_is_refused() {
    let run = open_with("PRODUCT_BUNDLE_IDENTIFIER = ../../outside\n", &DAEMON);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-mac: the bundle identifier of apple/Signing.local.xcconfig cannot \
             name a directory\n",
            1
        )
    );
}

#[test]
fn a_bearer_without_an_origin_stops_the_mac_step_before_any_command() {
    let run = open(&[("IRISD_TOKEN", "sentinel-token")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-mac: IRISD_TOKEN is set and IRISD_API is not; set both to hand the \
             daemon to the app, or neither\n",
            1
        )
    );
}

#[test]
fn a_daemon_with_no_home_directory_stops_the_mac_step_before_any_command() {
    let run = open(&[&DAEMON[..], &[("HOME", "")]].concat());
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-mac: HOME is not set, so the handoff has no place\n",
            1
        )
    );
}

#[test]
fn a_mac_build_that_fails_hands_over_nothing() {
    let run = open(&[&DAEMON[..], &[("FAKE_FAIL", "xcodebuild -quiet")]].concat());
    assert_eq!(
        (run.standard_error().as_str(), run.file(MAC_HANDOFF)),
        (
            "Error: apple-mac: building the app for generic/platform=macOS failed (exit \
             status: 7)\n",
            None
        )
    );
}

#[test]
fn an_app_that_cannot_be_opened_is_the_error_of_the_mac_step() {
    let run = open(&[("FAKE_FAIL_AT", "open ")]);
    assert_eq!(
        run.standard_error(),
        "Error: apple-mac: opening the app failed (exit status: 7)\n"
    );
}

/// The warning that the stand-in for a compiler prints.
const WARNING: &str = "Sources/View.swift:7:3: warning: a value is never read\n";

#[test]
fn a_build_of_the_app_that_prints_a_warning_stops_the_check() {
    let run = check(&[("FAKE_WARN", "xcodebuild -quiet")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-check: building the app for generic/platform=macOS printed a \
             warning\n",
            15
        )
    );
}

#[test]
fn the_tests_of_the_package_that_print_a_warning_stop_the_check() {
    let run = check(&[("FAKE_WARN", "swift test")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-check: the tests of the package printed a warning\n",
            13
        )
    );
}

#[test]
fn a_warning_that_stops_the_check_is_passed_on() {
    let run = check(&[("FAKE_WARN", "swift test")]);
    assert_eq!(
        String::from_utf8_lossy(&run.output.stdout),
        format!("apple-ffi: the binding packaged\n{WARNING}")
    );
}

#[test]
fn a_warning_on_the_standard_error_of_a_build_stops_the_check() {
    let run = check(&[("FAKE_WARN_ON_STDERR", "xcodebuild -quiet")]);
    assert_eq!(
        run.standard_error(),
        format!(
            "{WARNING}Error: apple-check: building the app for generic/platform=macOS printed \
             a warning\n"
        )
    );
}

#[test]
fn a_build_that_fails_with_a_warning_is_reported_as_failed() {
    let run = check(&[
        ("FAKE_WARN", "xcodebuild -quiet"),
        ("FAKE_FAIL", "xcodebuild -quiet"),
    ]);
    assert_eq!(
        run.standard_error(),
        "Error: apple-check: building the app for generic/platform=macOS failed (exit status: \
         7)\n"
    );
}

#[test]
fn a_build_for_the_device_that_prints_a_warning_stops_the_step() {
    let run = install(&[("FAKE_WARN", "xcodebuild -quiet")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-device: building the app for the device printed a warning\n",
            14
        )
    );
}

#[test]
fn a_mac_build_that_prints_a_warning_opens_no_app() {
    let run = open(&[("FAKE_WARN", "xcodebuild -quiet")]);
    assert_eq!(
        (run.standard_error().as_str(), run.steps().len()),
        (
            "Error: apple-mac: building the app for generic/platform=macOS printed a warning\n",
            13
        )
    );
}

#[test]
fn a_live_check_that_prints_a_warning_has_not_passed() {
    let run = live_with_daemon(&[("FAKE_WARN", "swift test")]);
    assert_eq!(
        run.standard_error(),
        "Error: apple-live: the check of the daemon printed a warning\n"
    );
}
