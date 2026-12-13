//! `apple device`: the signed app on the one paired iPhone. The step
//! packages the binding, builds the app for the device, installs it with
//! `devicectl`, and launches it there.
//!
//! The device is the one that the environment variable `IRIS_DEVICE` names.
//! Without it, it is the one that a line `IRIS_DEVICE = <udid>` of the
//! signing file names. Without that, it is the one paired physical iPhone
//! that `devicectl` lists. The bundle identifier to launch is the one of the
//! signing file. Both identify the builder (`AGENTS.md` rule 9), so no
//! message of the step holds either. The output of `xcodebuild` and of
//! `devicectl` passes through.
//!
//! When the environment names a daemon (`handoff.rs`), the step hands it to
//! the app between the install and the launch, so the app that opens
//! connects with no one typing.

use std::path::Path;
use std::process::Command;
use std::{env, fs};

use anyhow::Context as _;
use serde_json::Value;

use super::handoff::{self, Handed};
use super::{child, ffi, signing};

/// The step's name in its messages.
const STEP: &str = "apple-device";

/// The app that a build for an iOS device leaves, from the root of the
/// workspace.
const APP: &str = "target/apple-xcode/Build/Products/Release-iphoneos/Iris.app";

/// Where the app looks for a handoff, from the root of its container.
const DESTINATION: &str = "Library/Application Support/handoff.json";

/// The identifiers of the paired physical iPhones in `list`, the JSON that
/// `devicectl list devices` writes. A device counts when its type is
/// `iPhone`, its reality is `physical`, its pairing state is `paired`, and
/// it has a udid: `devicectl` lists simulators and iPads as paired too.
fn physical_iphones(list: &Value) -> Vec<String> {
    list["result"]["devices"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|device| {
            device["hardwareProperties"]["deviceType"] == "iPhone"
                && device["hardwareProperties"]["reality"] == "physical"
                && device["connectionProperties"]["pairingState"] == "paired"
        })
        .filter_map(|device| device["hardwareProperties"]["udid"].as_str())
        .map(str::to_owned)
        .collect()
}

/// Whether `text` is one or more ASCII letters, digits, and hyphens: the
/// form of a device identifier, and of each part of a bundle identifier. A
/// comma would add a specifier to the destination of a build.
pub(super) fn is_identifier(text: &str) -> bool {
    !text.is_empty()
        && text
            .bytes()
            .all(|byte| byte.is_ascii_alphanumeric() || byte == b'-')
}

/// The device to install on: the one `named`, or the one device that `found`
/// gives. `found` is not called when a device is named.
///
/// It is an error when no device is named and `found` gives none or more
/// than one, and when the device has not the form of an identifier. The
/// error holds a count and no identifier.
fn chosen(
    named: Option<&str>,
    found: impl FnOnce() -> anyhow::Result<Vec<String>>,
) -> anyhow::Result<String> {
    if let Some(named) = named {
        anyhow::ensure!(
            is_identifier(named),
            "{STEP}: the device named is no device identifier"
        );
        return Ok(named.to_owned());
    }
    let found = found()?;
    let [device] = &found[..] else {
        anyhow::bail!(
            "{STEP}: {} paired iPhones; name one in IRIS_DEVICE",
            found.len()
        );
    };
    anyhow::ensure!(
        is_identifier(device),
        "{STEP}: the device found is no device identifier"
    );
    Ok(device.clone())
}

/// The paired physical iPhones that `devicectl` lists. It writes its list to
/// a file under `target/apple-device` of `root`, which is removed once read.
fn listed(root: &Path) -> anyhow::Result<Vec<String>> {
    let dir = root.join("target/apple-device");
    fs::create_dir_all(&dir).with_context(|| format!("{STEP}: creating {}", dir.display()))?;
    let file = dir.join("devices.json");
    let mut list = Command::new("xcrun");
    list.current_dir(root)
        .args(["devicectl", "list", "devices", "--quiet", "--json-output"])
        .arg(&file);
    let ran = child::finish(STEP, &mut list, "listing the devices");
    let read = fs::read(&file);
    if read.is_ok() {
        fs::remove_file(&file).with_context(|| format!("{STEP}: removing the list of devices"))?;
    }
    ran?;
    let bytes = read.with_context(|| format!("{STEP}: reading the list of devices"))?;
    let list: Value = serde_json::from_slice(&bytes)
        .with_context(|| format!("{STEP}: the list of devices is not JSON"))?;
    Ok(physical_iphones(&list))
}

/// Hands the daemon `handed` to the app with the bundle identifier `app` on
/// `device`. It writes the handoff under `target/apple-device` of `root`,
/// has `devicectl` copy it into Application Support in the container of the
/// app, and removes what it wrote, whether the copy was made or not.
fn hand(root: &Path, device: &str, app: &str, handed: &Handed) -> anyhow::Result<()> {
    let dir = root.join("target/apple-device");
    fs::create_dir_all(&dir).with_context(|| format!("{STEP}: creating {}", dir.display()))?;
    let file = dir.join("handoff.json");
    handed.write(STEP, &file)?;
    let mut copy = Command::new("xcrun");
    copy.current_dir(root)
        .args(["devicectl", "device", "copy", "to", "--device", device])
        .args(["--domain-type", "appDataContainer"])
        .args(["--domain-identifier", app, "--source"])
        .arg(&file)
        .args(["--destination", DESTINATION]);
    let copied = child::finish(STEP, &mut copy, "handing the daemon to the app");
    fs::remove_file(&file).with_context(|| format!("{STEP}: removing the handoff"))?;
    copied
}

/// Runs the step in the workspace at `root`.
pub fn run(root: &Path) -> anyhow::Result<()> {
    let signing = signing::text(STEP, root)?;
    let app = signing::bundle_identifier(STEP, &signing)?;
    let handed = handoff::from_environment(STEP)?;
    ffi::run(root)?;
    let named = env::var("IRIS_DEVICE").ok();
    let named = named
        .as_deref()
        .map(str::trim)
        .filter(|named| !named.is_empty())
        .or_else(|| signing::setting(&signing, "IRIS_DEVICE"));
    let device = chosen(named, || listed(root))?;
    child::finish(
        STEP,
        &mut child::xcodegen(root),
        "generating the Xcode project",
    )?;
    child::finish_without_warnings(
        STEP,
        &mut child::xcodebuild(root, &format!("platform=iOS,id={device}")),
        "building the app for the device",
    )?;
    let mut install = Command::new("xcrun");
    install
        .current_dir(root)
        .args(["devicectl", "device", "install", "app", "--device", &device])
        .arg(root.join(APP));
    child::finish(STEP, &mut install, "installing the app")?;
    match &handed {
        Some(handed) => {
            hand(root, &device, app, handed)?;
            println!("{STEP}: the daemon handed to the app");
        }
        None => println!("{STEP}: {}", handoff::NONE),
    }
    let mut launch = Command::new("xcrun");
    launch
        .current_dir(root)
        .args(["devicectl", "device", "process", "launch"])
        .args(["--terminate-existing", "--device", &device, app]);
    child::finish(STEP, &mut launch, "launching the app")?;
    println!("{STEP}: the app installed and launched");
    Ok(())
}

#[cfg(test)]
mod tests {
    use serde_json::json;

    use super::*;

    /// A device as `devicectl` lists it.
    fn device(kind: &str, reality: &str, pairing: &str, udid: &str) -> Value {
        json!({
            "connectionProperties": { "pairingState": pairing },
            "hardwareProperties": { "deviceType": kind, "reality": reality, "udid": udid },
        })
    }

    /// A list of `devices` as `devicectl` writes it.
    fn list(devices: &[Value]) -> Value {
        json!({ "result": { "devices": devices } })
    }

    /// The outcome of `chosen` as text.
    fn choice(named: Option<&str>, found: &[&str]) -> Result<String, String> {
        let found = found.iter().map(|&device| device.to_owned()).collect();
        chosen(named, || Ok(found)).map_err(|error| format!("{error:#}"))
    }

    #[test]
    fn a_paired_physical_iphone_is_found() {
        let list = list(&[device("iPhone", "physical", "paired", "DEVICE-1")]);
        assert_eq!(physical_iphones(&list), ["DEVICE-1"]);
    }

    #[test]
    fn each_paired_physical_iphone_is_found_in_order() {
        let list = list(&[
            device("iPhone", "physical", "paired", "DEVICE-1"),
            device("iPhone", "physical", "paired", "DEVICE-2"),
        ]);
        assert_eq!(physical_iphones(&list), ["DEVICE-1", "DEVICE-2"]);
    }

    #[test]
    fn a_simulator_is_left_out() {
        let list = list(&[device("iPhone", "simulated", "paired", "DEVICE-1")]);
        assert_eq!(physical_iphones(&list), [""; 0]);
    }

    #[test]
    fn an_ipad_is_left_out() {
        let list = list(&[device("iPad", "physical", "paired", "DEVICE-1")]);
        assert_eq!(physical_iphones(&list), [""; 0]);
    }

    #[test]
    fn an_unpaired_iphone_is_left_out() {
        let list = list(&[device("iPhone", "physical", "unpaired", "DEVICE-1")]);
        assert_eq!(physical_iphones(&list), [""; 0]);
    }

    #[test]
    fn a_device_with_no_udid_is_left_out() {
        let mut device = device("iPhone", "physical", "paired", "DEVICE-1");
        device["hardwareProperties"]
            .as_object_mut()
            .unwrap()
            .remove("udid");
        assert_eq!(physical_iphones(&list(&[device])), [""; 0]);
    }

    #[test]
    fn a_device_with_no_pairing_state_is_left_out() {
        let mut device = device("iPhone", "physical", "paired", "DEVICE-1");
        device
            .as_object_mut()
            .unwrap()
            .remove("connectionProperties");
        assert_eq!(physical_iphones(&list(&[device])), [""; 0]);
    }

    #[test]
    fn a_list_with_no_devices_gives_none() {
        assert_eq!(physical_iphones(&json!({ "result": {} })), [""; 0]);
    }

    #[test]
    fn an_identifier_is_made_of_letters_digits_or_hyphens() {
        assert!(is_identifier("00008101-000A0C123456001E"));
    }

    #[test]
    fn an_empty_text_is_no_identifier() {
        assert!(!is_identifier(""));
    }

    #[test]
    fn a_comma_is_no_part_of_an_identifier() {
        assert!(!is_identifier("DEVICE-1,name=Other"));
    }

    #[test]
    fn a_space_is_no_part_of_an_identifier() {
        assert!(!is_identifier("DEVICE 1"));
    }

    #[test]
    fn a_letter_outside_ascii_is_no_part_of_an_identifier() {
        assert!(!is_identifier("DEVICÉ-1"));
    }

    #[test]
    fn a_named_device_is_chosen_over_what_is_found() {
        assert_eq!(
            choice(Some("NAMED-1"), &["DEVICE-1"]),
            Ok("NAMED-1".to_owned())
        );
    }

    #[test]
    fn the_devices_are_not_listed_when_one_is_named() {
        let listed = || anyhow::bail!("the devices were listed");
        let device = chosen(Some("NAMED-1"), listed).map_err(|error| format!("{error:#}"));
        assert_eq!(device, Ok("NAMED-1".to_owned()));
    }

    #[test]
    fn one_device_found_is_chosen() {
        assert_eq!(choice(None, &["DEVICE-1"]), Ok("DEVICE-1".to_owned()));
    }

    #[test]
    fn no_device_found_is_refused_with_the_count() {
        assert_eq!(
            choice(None, &[]),
            Err("apple-device: 0 paired iPhones; name one in IRIS_DEVICE".to_owned())
        );
    }

    #[test]
    fn two_devices_found_are_refused_with_the_count() {
        assert_eq!(
            choice(None, &["DEVICE-1", "DEVICE-2"]),
            Err("apple-device: 2 paired iPhones; name one in IRIS_DEVICE".to_owned())
        );
    }

    #[test]
    fn a_named_device_that_is_no_identifier_is_refused_without_its_text() {
        assert_eq!(
            choice(Some("NAMED-1,name=Other"), &[]),
            Err("apple-device: the device named is no device identifier".to_owned())
        );
    }

    #[test]
    fn a_found_device_that_is_no_identifier_is_refused_without_its_text() {
        assert_eq!(
            choice(None, &["DEVICE 1"]),
            Err("apple-device: the device found is no device identifier".to_owned())
        );
    }

    #[test]
    fn a_list_that_fails_is_its_error() {
        let device = chosen(None, || anyhow::bail!("the list failed"));
        assert_eq!(
            device.map_err(|error| format!("{error:#}")),
            Err("the list failed".to_owned())
        );
    }
}
