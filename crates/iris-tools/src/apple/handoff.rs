//! The handoff of a daemon to the app: the file by which a build step gives
//! the app the origin of a daemon and its bearer, so that no one types them.
//! `docs/research/15-apple-clients.md` §4 decides it, and
//! `apple/IrisKit/Sources/IrisKit/Handoff.swift` reads the file.
//!
//! The environment names the daemon, as it does for the Linux viewer:
//! `IRISD_API` its origin and `IRISD_TOKEN` its bearer. A step hands over
//! both or neither. The bearer is in no argument of a command and in no
//! message. It goes from the environment into a file for its owner alone,
//! which the step that wrote it removes or the app does.

use std::fs::{self, OpenOptions};
use std::io::{self, Write as _};
use std::os::unix::fs::OpenOptionsExt as _;
use std::path::{Path, PathBuf};

use anyhow::Context as _;

/// What a step prints when the environment names no daemon to hand over.
pub(super) const NONE: &str = "no daemon handed to the app: IRISD_API and IRISD_TOKEN are not set";

/// The daemon that the environment of this process names, for the step
/// `step`, by the rules of [`handed`].
pub(super) fn from_environment(step: &str) -> anyhow::Result<Option<Handed>> {
    handed(step, |name| std::env::var(name).ok())
}

/// The origin of a daemon and its bearer, to hand to the app. It has no
/// `Debug`, so no message prints its bearer.
pub(super) struct Handed {
    /// The text of the origin, which the app parses.
    origin: String,
    /// The bearer.
    bearer: String,
}

/// The daemon that the variables `get` gives name, for the step `step`: the
/// values of `IRISD_API` and `IRISD_TOKEN` without the white space around
/// them. A variable that is absent or empty is not set, and with neither set
/// there is no daemon to hand over.
///
/// It is an error when one is set without the other. The error names both
/// variables and holds no value.
pub(super) fn handed(
    step: &str,
    get: impl Fn(&str) -> Option<String>,
) -> anyhow::Result<Option<Handed>> {
    let value = |name: &str| {
        get(name)
            .map(|value| value.trim().to_owned())
            .filter(|value| !value.is_empty())
    };
    let (set, unset) = match (value("IRISD_API"), value("IRISD_TOKEN")) {
        (Some(origin), Some(bearer)) => return Ok(Some(Handed { origin, bearer })),
        (None, None) => return Ok(None),
        (Some(_), None) => ("IRISD_API", "IRISD_TOKEN"),
        (None, Some(_)) => ("IRISD_TOKEN", "IRISD_API"),
    };
    anyhow::bail!(
        "{step}: {set} is set and {unset} is not; set both to hand the daemon to the app, or \
         neither"
    )
}

impl Handed {
    /// The text of the file: a JSON object with the texts `origin` and
    /// `bearer`.
    fn json(&self) -> String {
        serde_json::json!({ "origin": self.origin, "bearer": self.bearer }).to_string()
    }

    /// Writes the file at `path` for its owner alone, in place of one that is
    /// there. It writes the whole text beside `path`, under that name with
    /// `.part` after it, and moves that file into place. So a reader of
    /// `path` finds a whole handoff or none, and the Mac app reads the
    /// moment the file arrives. A part that cannot be moved is removed.
    ///
    /// The errors are those of the step `step`, and hold no value.
    pub(super) fn write(&self, step: &str, path: &Path) -> anyhow::Result<()> {
        let mut part = path.as_os_str().to_owned();
        part.push(".part");
        let part = PathBuf::from(part);
        match fs::remove_file(&part) {
            Err(error) if error.kind() != io::ErrorKind::NotFound => {
                return Err(error).with_context(|| format!("{step}: removing an earlier handoff"));
            }
            _ => {}
        }
        let mut file = OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(0o600)
            .open(&part)
            .with_context(|| format!("{step}: creating the handoff"))?;
        file.write_all(self.json().as_bytes())
            .with_context(|| format!("{step}: writing the handoff"))?;
        drop(file);
        let placed = fs::rename(&part, path);
        if placed.is_err() {
            fs::remove_file(&part).with_context(|| format!("{step}: removing the handoff"))?;
        }
        placed.with_context(|| format!("{step}: placing the handoff"))
    }
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::os::unix::fs::PermissionsExt as _;

    use serde_json::{Value, json};

    use super::*;

    /// The variables of a test: the origin and the bearer, each when given.
    fn variables(api: Option<&str>, token: Option<&str>) -> impl Fn(&str) -> Option<String> {
        let api = api.map(str::to_owned);
        let token = token.map(str::to_owned);
        move |name| match name {
            "IRISD_API" => api.clone(),
            "IRISD_TOKEN" => token.clone(),
            _ => None,
        }
    }

    /// What `handed` gives for the two variables: the JSON of the handoff as
    /// a value, nothing, or the text of the error.
    fn outcome(api: Option<&str>, token: Option<&str>) -> Result<Option<Value>, String> {
        handed("apple-test", variables(api, token))
            .map(|handed| handed.map(|handed| serde_json::from_str(&handed.json()).unwrap()))
            .map_err(|error| format!("{error:#}"))
    }

    /// The handoff of the origin `https://192.0.2.1:8443` and the bearer
    /// `sentinel-token`.
    fn daemon() -> Handed {
        handed(
            "apple-test",
            variables(Some("https://192.0.2.1:8443"), Some("sentinel-token")),
        )
        .unwrap()
        .unwrap()
    }

    #[test]
    fn both_variables_give_a_handoff_of_their_values() {
        assert_eq!(
            outcome(Some("https://192.0.2.1:8443"), Some("sentinel-token")),
            Ok(Some(
                json!({ "origin": "https://192.0.2.1:8443", "bearer": "sentinel-token" })
            ))
        );
    }

    #[test]
    fn the_white_space_around_a_value_is_dropped() {
        assert_eq!(
            outcome(Some(" https://192.0.2.1:8443\n"), Some("\tsentinel-token ")),
            Ok(Some(
                json!({ "origin": "https://192.0.2.1:8443", "bearer": "sentinel-token" })
            ))
        );
    }

    #[test]
    fn neither_variable_gives_no_handoff() {
        assert_eq!(outcome(None, None), Ok(None));
    }

    #[test]
    fn two_empty_variables_give_no_handoff() {
        assert_eq!(outcome(Some(""), Some(" ")), Ok(None));
    }

    #[test]
    fn an_origin_without_a_bearer_is_refused() {
        assert_eq!(
            outcome(Some("https://192.0.2.1:8443"), None),
            Err(
                "apple-test: IRISD_API is set and IRISD_TOKEN is not; set both to hand the \
                 daemon to the app, or neither"
                    .to_owned()
            )
        );
    }

    #[test]
    fn a_bearer_without_an_origin_is_refused() {
        assert_eq!(
            outcome(Some(" "), Some("sentinel-token")),
            Err(
                "apple-test: IRISD_TOKEN is set and IRISD_API is not; set both to hand the \
                 daemon to the app, or neither"
                    .to_owned()
            )
        );
    }

    #[test]
    fn a_quote_in_a_value_is_escaped() {
        assert_eq!(
            outcome(Some("a\"b\\c"), Some("sentinel-token")),
            Ok(Some(
                json!({ "origin": "a\"b\\c", "bearer": "sentinel-token" })
            ))
        );
    }

    #[test]
    fn the_file_holds_the_handoff() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("handoff.json");
        daemon().write("apple-test", &path).unwrap();
        let written: Value = serde_json::from_slice(&fs::read(path).unwrap()).unwrap();
        assert_eq!(
            written,
            json!({ "origin": "https://192.0.2.1:8443", "bearer": "sentinel-token" })
        );
    }

    #[test]
    fn the_file_is_readable_by_its_owner_alone() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("handoff.json");
        daemon().write("apple-test", &path).unwrap();
        let mode = fs::metadata(path).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }

    #[test]
    fn an_earlier_file_that_others_can_read_is_replaced_by_a_private_one() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("handoff.json");
        fs::write(&path, "earlier").unwrap();
        fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
        daemon().write("apple-test", &path).unwrap();
        let mode = fs::metadata(&path).unwrap().permissions().mode();
        assert_eq!(
            (
                mode & 0o777,
                fs::read_to_string(path).unwrap().contains("earlier")
            ),
            (0o600, false)
        );
    }

    #[test]
    fn a_file_that_cannot_be_replaced_is_an_error_of_the_step() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("handoff.json");
        fs::create_dir_all(path.join("inside")).unwrap();
        let error = daemon().write("apple-test", &path).unwrap_err();
        assert_eq!(
            format!("{error:#}").split(": ").take(2).collect::<Vec<_>>(),
            ["apple-test", "placing the handoff"]
        );
    }

    #[test]
    fn a_handoff_that_cannot_be_placed_leaves_no_part() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("handoff.json");
        fs::create_dir_all(path.join("inside")).unwrap();
        let _ = daemon().write("apple-test", &path);
        assert!(!dir.path().join("handoff.json.part").exists());
    }

    #[test]
    fn a_placed_handoff_leaves_no_part() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("handoff.json");
        daemon().write("apple-test", &path).unwrap();
        assert!(!dir.path().join("handoff.json.part").exists());
    }

    #[test]
    fn a_part_left_by_an_earlier_run_is_replaced_by_a_private_one() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("handoff.json");
        let part = dir.path().join("handoff.json.part");
        fs::write(&part, "earlier").unwrap();
        fs::set_permissions(&part, fs::Permissions::from_mode(0o644)).unwrap();
        daemon().write("apple-test", &path).unwrap();
        let mode = fs::metadata(&path).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }

    #[test]
    fn a_part_that_cannot_be_removed_is_an_error_of_the_step() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("handoff.json");
        fs::create_dir_all(dir.path().join("handoff.json.part/inside")).unwrap();
        let error = daemon().write("apple-test", &path).unwrap_err();
        assert_eq!(
            format!("{error:#}").split(": ").take(2).collect::<Vec<_>>(),
            ["apple-test", "removing an earlier handoff"]
        );
    }

    #[test]
    fn a_file_that_cannot_be_created_is_an_error_of_the_step() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("absent/handoff.json");
        let error = daemon().write("apple-test", &path).unwrap_err();
        assert_eq!(
            format!("{error:#}").split(": ").take(2).collect::<Vec<_>>(),
            ["apple-test", "creating the handoff"]
        );
    }

    #[test]
    fn an_error_of_the_file_holds_no_bearer() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("absent/handoff.json");
        let error = daemon().write("apple-test", &path).unwrap_err();
        assert!(!format!("{error:#}").contains("sentinel-token"));
    }
}
