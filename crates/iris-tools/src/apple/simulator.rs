//! The tests of the Swift package in an iOS simulator, a part of `apple
//! check`. `xcodebuild` builds the package for the simulator and runs its
//! tests there, which `swift test` cannot do.
//!
//! The step picks the simulator itself, so no machine needs a setting: an
//! iPhone of the newest iOS runtime that `simctl` lists, a booted one before
//! any other. It boots none, shuts none down, and erases none: `xcodebuild`
//! boots the one it is given.
//!
//! The exit status of `xcodebuild` is not enough. When it loses its
//! connection to the test process it starts the process again for the tests
//! that had not ended, and can then report success for a part of the run
//! (`docs/research/15-apple-clients.md` §3.27). So the step keeps the output
//! in a log and reads it for the two lines such a run leaves, and it asks
//! the result bundle for its summary.
//!
//! It reads the log for a warning of the compiler too. Its rule is narrower
//! than that of the steps that pass the output of a build on, in `child.rs`,
//! which take any line that holds the word and its colon. A tool of the
//! build writes that word to this log whatever the tree holds. So here a
//! warning counts only after a place in a source file, a line and a column,
//! as the compiler writes one.

use std::fs::{self, File};
use std::path::Path;
use std::process::{Command, Stdio};

use anyhow::Context as _;
use serde_json::Value;

use super::child::PACKAGE;
use super::device::is_identifier;
use super::files;

/// The step this is a part of, in its messages.
const STEP: &str = "apple-check";

/// What the step tests, in its messages.
const WHAT: &str = "the tests of the package in an iOS simulator";

/// The scheme that `xcodebuild` makes for the package, which holds every
/// test target of it.
const SCHEME: &str = "IrisKit-Package";

/// Where `xcodebuild` builds the package, from the root of the workspace.
const DERIVED: &str = "target/apple-xcode-package";

/// Where the step keeps the output of `xcodebuild`, from the root of the
/// workspace.
const LOG: &str = "target/apple-simulator/xcodebuild.log";

/// Where `xcodebuild` writes its result bundle, from the root of the
/// workspace.
const BUNDLE: &str = "target/apple-simulator/tests.xcresult";

/// What a run that lost its test process leaves in its output: `xcodebuild`
/// says that it starts the process again, or asks whether the error is a
/// bug. Either line marks a run whose report can cover a part of the tests.
const RESTARTS: [&str; 2] = [
    "Restarting after unexpected exit",
    "If you believe this error represents a bug",
];

/// The version of the iOS runtime that `key` names, a key of the list of
/// `simctl`: `[27, 2]` for `com.apple.CoreSimulator.SimRuntime.iOS-27-2`.
/// A key may name a device after the version, which is no part of it. A
/// runtime of another platform has no such version.
fn ios_version(key: &str) -> Option<Vec<u64>> {
    let mut parts = key.rsplit('.').next()?.split('-');
    if parts.next() != Some("iOS") {
        return None;
    }
    let numbers: Vec<u64> = parts.map_while(|part| part.parse().ok()).collect();
    (!numbers.is_empty()).then_some(numbers)
}

/// Whether `device`, an entry of the list of `simctl`, is an iPhone that is
/// available: its device type names an iPhone, and the entry does not say
/// that it is not available.
fn is_iphone(device: &Value) -> bool {
    let kind = device["deviceTypeIdentifier"].as_str().unwrap_or("");
    let iphone = kind
        .rsplit('.')
        .next()
        .is_some_and(|kind| kind.starts_with("iPhone"));
    iphone && device["isAvailable"] != false
}

/// The identifier of the simulator to test in, from `list`, the JSON that
/// `simctl list devices available --json` prints: an iPhone of the newest
/// iOS runtime that holds one. A booted iPhone is taken before any other,
/// and otherwise the first, runtimes of one version in the order of their
/// keys and the iPhones of each as listed. An iPad, a simulator of another
/// platform, and a simulator marked as not available are passed over.
///
/// It is an error when the list holds no such iPhone, and when the one
/// chosen has not the form of an identifier. Neither error holds an
/// identifier.
fn chosen(list: &Value) -> anyhow::Result<String> {
    let mut runtimes: Vec<(Vec<u64>, &str, Vec<&Value>)> = list["devices"]
        .as_object()
        .into_iter()
        .flatten()
        .filter_map(|(key, devices)| {
            let iphones: Vec<&Value> = devices
                .as_array()?
                .iter()
                .filter(|device| is_iphone(device))
                .collect();
            (!iphones.is_empty()).then_some((ios_version(key)?, key.as_str(), iphones))
        })
        .collect();
    runtimes.sort_by(|a, b| (&a.0, a.1).cmp(&(&b.0, b.1)));
    let newest = runtimes.last().map(|(version, _, _)| version.clone());
    let iphones: Vec<&Value> = runtimes
        .iter()
        .filter(|(version, _, _)| Some(version) == newest.as_ref())
        .flat_map(|(_, _, iphones)| iphones.iter().copied())
        .collect();
    let booted = iphones.iter().find(|iphone| iphone["state"] == "Booted");
    let Some(iphone) = booted.or(iphones.first()) else {
        anyhow::bail!(
            "{STEP}: simctl lists no iPhone simulator; install an iOS simulator runtime \
             (xcodebuild -downloadPlatform iOS)"
        );
    };
    // A comma in the identifier would add a specifier to the destination.
    let Some(udid) = iphone["udid"].as_str().filter(|udid| is_identifier(udid)) else {
        anyhow::bail!("{STEP}: the simulator found has no identifier of the known form");
    };
    Ok(udid.to_owned())
}

/// Whether `line`, a line of the output of a build, holds a warning of the
/// compiler: `warning:` after a place in a file, a line and a column. A
/// build tool that writes the word with no place warns of no source.
fn holds_compiler_warning(line: &str) -> bool {
    let number = |part: Option<&str>| {
        part.is_some_and(|part| !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit()))
    };
    line.match_indices(": warning:").any(|(at, _)| {
        let mut place = line[..at].rsplit(':');
        number(place.next()) && number(place.next())
    })
}

/// What the summary of a result bundle says of a run.
#[derive(Debug, PartialEq, Eq)]
struct Summary {
    /// The verdict: `Passed` for a run in which no test failed.
    result: String,
    /// How many tests the bundle counts, the skipped among them.
    total: u64,
    /// How many passed.
    passed: u64,
    /// How many failed.
    failed: u64,
    /// How many were skipped.
    skipped: u64,
}

/// The summary in `json`, what `xcresulttool get test-results summary`
/// prints, or nothing when it lacks a key the step relies on: `result`,
/// `totalTestCount`, `passedTests`, `failedTests`, and `skippedTests`.
fn summary(json: &Value) -> Option<Summary> {
    Some(Summary {
        result: json["result"].as_str()?.to_owned(),
        total: json["totalTestCount"].as_u64()?,
        passed: json["passedTests"].as_u64()?,
        failed: json["failedTests"].as_u64()?,
        skipped: json["skippedTests"].as_u64()?,
    })
}

/// What is wrong with a run, each fault a clause, and none for a run that
/// passed. `failure` is how `xcodebuild` ended when it did not end with
/// success, `log` is its output, and `summary` is the summary of its result
/// bundle, when the bundle gave one.
///
/// A run passed when `xcodebuild` ended with success and its output holds
/// no line of [`RESTARTS`] and no warning of the compiler. Its summary then
/// says `Passed` with no failed test, and counts at least one test.
fn faults(failure: Option<&str>, log: &str, summary: Option<&Summary>) -> Vec<String> {
    let mut faults = Vec::new();
    if let Some(failure) = failure {
        faults.push(format!("xcodebuild failed ({failure})"));
    }
    if let Some(mark) = RESTARTS.iter().find(|mark| log.contains(**mark)) {
        faults.push(format!(
            "its output holds {mark:?}: xcodebuild lost the test process, and its report can \
             cover a part of the run"
        ));
    }
    if log.lines().any(holds_compiler_warning) {
        faults.push("the build printed a warning of the compiler".to_owned());
    }
    match summary {
        None => faults.push("the result bundle gave no summary".to_owned()),
        Some(Summary {
            result,
            total,
            failed,
            ..
        }) if result != "Passed" || *failed != 0 => faults.push(format!(
            "the result bundle says {result}, with {failed} failed tests of {total}"
        )),
        Some(Summary { total: 0, .. }) => {
            faults.push("the result bundle counts no test".to_owned());
        }
        Some(_) => {}
    }
    faults
}

/// The list of the simulators that are available, as `simctl` prints it in
/// the workspace at `root`.
fn listed(root: &Path) -> anyhow::Result<Value> {
    let output = Command::new("xcrun")
        .current_dir(root)
        .args(["simctl", "list", "devices", "available", "--json"])
        .stderr(Stdio::inherit())
        .output()
        .with_context(|| format!("{STEP}: listing the simulators: the command did not start"))?;
    anyhow::ensure!(
        output.status.success(),
        "{STEP}: listing the simulators failed ({})",
        output.status
    );
    serde_json::from_slice(&output.stdout)
        .with_context(|| format!("{STEP}: the list of simulators is not JSON"))
}

/// The summary of the result bundle at `bundle`, as `xcresulttool` gives it
/// in the workspace at `root`, or nothing when there is no bundle, the
/// command fails, or what it prints is no summary.
fn summary_of(root: &Path, bundle: &Path) -> Option<Summary> {
    if !bundle.exists() {
        return None;
    }
    let output = Command::new("xcrun")
        .current_dir(root)
        .args(["xcresulttool", "get", "test-results", "summary", "--path"])
        .arg(bundle)
        .stderr(Stdio::inherit())
        .output()
        .ok()
        .filter(|output| output.status.success())?;
    summary(&serde_json::from_slice(&output.stdout).ok()?)
}

/// Runs the tests of the package of the workspace at `root` in an iOS
/// simulator, and prints one line with their counts when the run passed.
/// It removes the result bundle of an earlier run first, since `xcodebuild`
/// writes over none.
pub fn run(root: &Path) -> anyhow::Result<()> {
    let simulator = chosen(&listed(root)?)?;
    let (log, bundle) = (root.join(LOG), root.join(BUNDLE));
    let dir = log.parent().unwrap_or(root);
    fs::create_dir_all(dir).with_context(|| format!("{STEP}: creating {}", dir.display()))?;
    files::unless_absent(fs::remove_dir_all(&bundle))
        .with_context(|| format!("{STEP}: removing an earlier bundle"))?;
    let output = File::create(&log).with_context(|| format!("{STEP}: creating the log"))?;
    let errors = output
        .try_clone()
        .with_context(|| format!("{STEP}: creating the log"))?;
    let status = Command::new("xcodebuild")
        .current_dir(root.join(PACKAGE))
        .args(["test", "-scheme", SCHEME, "-destination"])
        .arg(format!("platform=iOS Simulator,id={simulator}"))
        .arg("-derivedDataPath")
        .arg(root.join(DERIVED))
        .arg("-resultBundlePath")
        .arg(&bundle)
        .stdout(output)
        .stderr(errors)
        .status()
        .with_context(|| format!("{STEP}: {WHAT}: the command did not start"))?;
    let printed = fs::read(&log).with_context(|| format!("{STEP}: reading the log"))?;
    let failure = (!status.success()).then(|| status.to_string());
    let summary = summary_of(root, &bundle);
    let faults = faults(
        failure.as_deref(),
        &String::from_utf8_lossy(&printed),
        summary.as_ref(),
    );
    anyhow::ensure!(
        faults.is_empty(),
        "{STEP}: {WHAT}: {}; see the log {} and the result bundle {}",
        faults.join("; "),
        log.display(),
        bundle.display()
    );
    if let Some(Summary {
        passed, skipped, ..
    }) = summary
    {
        println!(
            "{STEP}: {passed} tests of the package passed in an iOS simulator, {skipped} skipped"
        );
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    /// The key of the list for the iOS runtime of `version`, as `27-2`.
    fn ios(version: &str) -> String {
        format!("com.apple.CoreSimulator.SimRuntime.iOS-{version}")
    }

    /// An entry of the list: a simulator of the device type `kind` with the
    /// identifier `udid`, in `state`.
    fn device(kind: &str, udid: &str, state: &str) -> Value {
        json!({
            "deviceTypeIdentifier": format!("com.apple.CoreSimulator.SimDeviceType.{kind}"),
            "isAvailable": true,
            "name": "A name",
            "state": state,
            "udid": udid,
        })
    }

    /// A shut down iPhone with the identifier `udid`.
    fn iphone(udid: &str) -> Value {
        device("iPhone-18-Pro", udid, "Shutdown")
    }

    /// What `chosen` gives for `list`: the identifier, or the text of the
    /// error.
    fn chosen_of(list: &Value) -> Result<String, String> {
        chosen(list).map_err(|error| error.to_string())
    }

    #[test]
    fn the_first_iphone_of_the_one_runtime_is_chosen() {
        let list = json!({ "devices": { ios("27-2"): [iphone("SIM-1"), iphone("SIM-2")] } });
        assert_eq!(chosen_of(&list), Ok("SIM-1".to_owned()));
    }

    #[test]
    fn a_booted_iphone_is_chosen_before_the_first() {
        let booted = device("iPhone-17", "SIM-2", "Booted");
        let list = json!({ "devices": { ios("27-2"): [iphone("SIM-1"), booted] } });
        assert_eq!(chosen_of(&list), Ok("SIM-2".to_owned()));
    }

    #[test]
    fn the_first_of_two_booted_iphones_is_chosen() {
        let first = device("iPhone-17", "SIM-2", "Booted");
        let second = device("iPhone-17e", "SIM-3", "Booted");
        let list = json!({ "devices": { ios("27-2"): [iphone("SIM-1"), first, second] } });
        assert_eq!(chosen_of(&list), Ok("SIM-2".to_owned()));
    }

    #[test]
    fn the_newest_runtime_wins_over_a_booted_iphone_of_an_older_one() {
        let booted = device("iPhone-17", "SIM-1", "Booted");
        let list = json!({
            "devices": { ios("26-4"): [booted], ios("27-2"): [iphone("SIM-2")] }
        });
        assert_eq!(chosen_of(&list), Ok("SIM-2".to_owned()));
    }

    #[test]
    fn versions_are_compared_as_numbers() {
        let list = json!({
            "devices": { ios("9-3"): [iphone("SIM-1")], ios("27-2"): [iphone("SIM-2")] }
        });
        assert_eq!(chosen_of(&list), Ok("SIM-2".to_owned()));
    }

    #[test]
    fn a_later_minor_version_is_newer() {
        let list = json!({
            "devices": { ios("27-10"): [iphone("SIM-1")], ios("27-2"): [iphone("SIM-2")] }
        });
        assert_eq!(chosen_of(&list), Ok("SIM-1".to_owned()));
    }

    #[test]
    fn an_ipad_is_passed_over() {
        let ipad = device("iPad-Air-11-inch-M4", "SIM-1", "Booted");
        let list = json!({ "devices": { ios("27-2"): [ipad, iphone("SIM-2")] } });
        assert_eq!(chosen_of(&list), Ok("SIM-2".to_owned()));
    }

    #[test]
    fn a_watch_is_passed_over() {
        let watch = device("Apple-Watch-Series-12-46mm", "SIM-1", "Booted");
        let list = json!({
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.watchOS-28-0": [watch],
                ios("27-2"): [iphone("SIM-2")],
            }
        });
        assert_eq!(chosen_of(&list), Ok("SIM-2".to_owned()));
    }

    #[test]
    fn an_iphone_under_a_runtime_of_another_platform_is_passed_over() {
        let list = json!({
            "devices": {
                "com.apple.CoreSimulator.SimRuntime.watchOS-28-0": [iphone("SIM-1")],
                ios("27-2"): [iphone("SIM-2")],
            }
        });
        assert_eq!(chosen_of(&list), Ok("SIM-2".to_owned()));
    }

    #[test]
    fn a_newer_runtime_without_an_iphone_is_passed_over() {
        let ipad = device("iPad-A16", "SIM-1", "Shutdown");
        let list = json!({
            "devices": { ios("27-2"): [iphone("SIM-2")], ios("28-0"): [ipad] }
        });
        assert_eq!(chosen_of(&list), Ok("SIM-2".to_owned()));
    }

    #[test]
    fn an_iphone_that_is_not_available_is_passed_over() {
        let mut gone = iphone("SIM-1");
        gone["isAvailable"] = json!(false);
        let list = json!({ "devices": { ios("27-2"): [gone, iphone("SIM-2")] } });
        assert_eq!(chosen_of(&list), Ok("SIM-2".to_owned()));
    }

    #[test]
    fn a_runtime_named_for_a_device_counts_as_its_version() {
        let key = format!("{}-iPhone19-4", ios("27-2"));
        let list = json!({ "devices": { ios("26-4"): [iphone("SIM-1")], key: [iphone("SIM-2")] } });
        assert_eq!(chosen_of(&list), Ok("SIM-2".to_owned()));
    }

    #[test]
    fn runtimes_of_one_version_are_read_in_the_order_of_their_keys() {
        let key = format!("{}-iPhone19-4", ios("27-2"));
        let list = json!({ "devices": { key: [iphone("SIM-1")], ios("27-2"): [iphone("SIM-2")] } });
        assert_eq!(chosen_of(&list), Ok("SIM-2".to_owned()));
    }

    #[test]
    fn a_booted_iphone_of_a_second_runtime_of_the_newest_version_is_chosen() {
        let key = format!("{}-iPhone19-4", ios("27-2"));
        let booted = device("iPhone-Duo", "SIM-1", "Booted");
        let list = json!({ "devices": { key: [booted], ios("27-2"): [iphone("SIM-2")] } });
        assert_eq!(chosen_of(&list), Ok("SIM-1".to_owned()));
    }

    #[test]
    fn a_list_without_an_iphone_says_to_install_a_runtime() {
        let ipad = device("iPad-A16", "SIM-1", "Shutdown");
        let list = json!({ "devices": { ios("27-2"): [ipad] } });
        assert_eq!(
            chosen_of(&list),
            Err(
                "apple-check: simctl lists no iPhone simulator; install an iOS simulator \
                 runtime (xcodebuild -downloadPlatform iOS)"
                    .to_owned()
            )
        );
    }

    #[test]
    fn an_empty_list_says_to_install_a_runtime() {
        let error = chosen_of(&json!({})).unwrap_err();
        assert!(
            error.ends_with("(xcodebuild -downloadPlatform iOS)"),
            "{error}"
        );
    }

    #[test]
    fn an_identifier_that_would_add_to_the_destination_is_refused_without_its_text() {
        let list = json!({ "devices": { ios("27-2"): [iphone("SIM-1,arch=x86_64")] } });
        assert_eq!(
            chosen_of(&list),
            Err("apple-check: the simulator found has no identifier of the known form".to_owned())
        );
    }

    #[test]
    fn the_version_of_an_ios_runtime_is_its_numbers() {
        assert_eq!(ios_version(&ios("27-2")), Some(vec![27, 2]));
    }

    #[test]
    fn a_runtime_of_another_platform_has_no_ios_version() {
        assert_eq!(
            ios_version("com.apple.CoreSimulator.SimRuntime.tvOS-27-2"),
            None
        );
    }

    #[test]
    fn a_runtime_without_a_number_has_no_ios_version() {
        assert_eq!(
            ios_version("com.apple.CoreSimulator.SimRuntime.iOS-beta"),
            None
        );
    }

    #[test]
    fn a_warning_at_a_place_in_a_source_is_of_the_compiler() {
        assert!(holds_compiler_warning(
            "/work/Tests/IrisKitTests/A.swift:7:3: warning: a value is never read"
        ));
    }

    #[test]
    fn a_warning_of_a_build_tool_without_a_place_is_not_of_the_compiler() {
        assert!(!holds_compiler_warning(
            "2026-12-11 23:48:15.464 appintentsmetadataprocessor[16028:2858188] warning: \
             Metadata extraction skipped, no AppIntents.framework dependency found"
        ));
    }

    #[test]
    fn a_warning_after_a_line_without_a_column_is_not_of_the_compiler() {
        assert!(!holds_compiler_warning(
            "ld:7: warning: a duplicate library"
        ));
    }

    #[test]
    fn a_line_without_the_word_holds_no_warning_of_the_compiler() {
        assert!(!holds_compiler_warning(
            "Test aWarningIsShown() passed at A.swift:7:3"
        ));
    }

    /// A summary that says `result` and counts `failed` failed tests among
    /// `total`.
    fn counted(result: &str, total: u64, failed: u64) -> Summary {
        Summary {
            result: result.to_owned(),
            total,
            passed: total - failed,
            failed,
            skipped: 0,
        }
    }

    #[test]
    fn a_summary_is_read_from_its_five_keys() {
        let json = json!({
            "result": "Passed",
            "totalTestCount": 9,
            "passedTests": 7,
            "failedTests": 0,
            "skippedTests": 2,
            "expectedFailures": 0,
        });
        assert_eq!(
            summary(&json),
            Some(Summary {
                result: "Passed".to_owned(),
                total: 9,
                passed: 7,
                failed: 0,
                skipped: 2,
            })
        );
    }

    #[test]
    fn a_summary_without_its_total_is_none() {
        let json = json!({
            "result": "Passed",
            "passedTests": 7,
            "failedTests": 0,
            "skippedTests": 2,
        });
        assert_eq!(summary(&json), None);
    }

    #[test]
    fn a_summary_whose_count_is_no_number_is_none() {
        let json = json!({
            "result": "Passed",
            "totalTestCount": "9",
            "passedTests": 7,
            "failedTests": 0,
            "skippedTests": 2,
        });
        assert_eq!(summary(&json), None);
    }

    #[test]
    fn a_run_that_passed_has_no_fault() {
        let passed = counted("Passed", 4, 0);
        assert_eq!(
            faults(None, "Test run with 4 tests passed\n", Some(&passed)),
            [""; 0]
        );
    }

    #[test]
    fn a_run_that_ended_without_success_has_that_fault() {
        let passed = counted("Passed", 4, 0);
        assert_eq!(
            faults(Some("exit status: 65"), "", Some(&passed)),
            ["xcodebuild failed (exit status: 65)"]
        );
    }

    #[test]
    fn a_run_that_started_its_test_process_again_has_that_fault() {
        let passed = counted("Passed", 4, 0);
        let log = "Testing started\nRestarting after unexpected exit, crash, or test timeout; \
                   summary will include totals from previous launches.\n";
        assert_eq!(
            faults(None, log, Some(&passed)),
            [
                "its output holds \"Restarting after unexpected exit\": xcodebuild lost the \
                 test process, and its report can cover a part of the run"
            ]
        );
    }

    #[test]
    fn a_run_that_asks_whether_its_error_is_a_bug_has_that_fault() {
        let passed = counted("Passed", 4, 0);
        let log = "*** If you believe this error represents a bug, please attach the result \
                   bundle\n";
        assert_eq!(
            faults(None, log, Some(&passed)),
            [
                "its output holds \"If you believe this error represents a bug\": xcodebuild \
                 lost the test process, and its report can cover a part of the run"
            ]
        );
    }

    #[test]
    fn a_run_with_both_lines_of_a_lost_process_has_one_fault_of_it() {
        let passed = counted("Passed", 4, 0);
        let log = "Restarting after unexpected exit, crash, or test timeout\n\
                   *** If you believe this error represents a bug\n";
        assert_eq!(faults(None, log, Some(&passed)).len(), 1);
    }

    #[test]
    fn a_run_that_printed_a_warning_of_the_compiler_has_that_fault() {
        let passed = counted("Passed", 4, 0);
        let log = "compiling\n/work/A.swift:7:3: warning: a value is never read\n";
        assert_eq!(
            faults(None, log, Some(&passed)),
            ["the build printed a warning of the compiler"]
        );
    }

    #[test]
    fn a_run_without_a_summary_has_that_fault() {
        assert_eq!(
            faults(None, "", None),
            ["the result bundle gave no summary"]
        );
    }

    #[test]
    fn a_summary_that_does_not_say_passed_is_a_fault() {
        let failed = counted("Failed", 4, 2);
        assert_eq!(
            faults(None, "", Some(&failed)),
            ["the result bundle says Failed, with 2 failed tests of 4"]
        );
    }

    #[test]
    fn a_summary_that_says_passed_with_a_failed_test_is_a_fault() {
        let failed = counted("Passed", 4, 1);
        assert_eq!(
            faults(None, "", Some(&failed)),
            ["the result bundle says Passed, with 1 failed tests of 4"]
        );
    }

    #[test]
    fn a_summary_that_counts_no_test_is_a_fault() {
        let empty = counted("Passed", 0, 0);
        assert_eq!(
            faults(None, "", Some(&empty)),
            ["the result bundle counts no test"]
        );
    }

    #[test]
    fn every_fault_of_a_run_is_given() {
        let failed = counted("Failed", 4, 2);
        let log = "Restarting after unexpected exit, crash, or test timeout\n";
        assert_eq!(faults(Some("exit status: 65"), log, Some(&failed)).len(), 3);
    }
}
