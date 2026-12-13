//! `apple signing`: the signing settings of the Apple viewer, written once to
//! a file that git ignores.
//!
//! Every build of the app is signed with the team of the builder's Apple
//! Development identity. The team and the bundle identifier of the app
//! identify the builder, so they live in `apple/Signing.local.xcconfig`,
//! which the tracked settings file includes and git ignores (`AGENTS.md`
//! rule 9). The step reads the team from the certificates of that identity
//! and draws a bundle identifier that names no one. It prints neither, and
//! it passes on no output of a child that holds a certificate's subject.

use std::fs;
use std::io::{self, Write};
use std::path::Path;
use std::process::{Command, Stdio};

use anyhow::Context as _;

use super::files;

/// The step's name in its messages.
const STEP: &str = "apple-signing";

/// The signing file of the app, from the root of the workspace. Git ignores
/// it, and this step writes it.
pub(super) const SIGNING: &str = "apple/Signing.local.xcconfig";

/// What a step that needs the signing file says when the file is absent:
/// how to write it.
pub(super) const ABSENT: &str = "run just apple-signing first (apple/README.md)";

/// The first line of a certificate in a PEM bundle.
const BEGIN: &str = "-----BEGIN CERTIFICATE-----";

/// The last line of a certificate in a PEM bundle.
const END: &str = "-----END CERTIFICATE-----";

/// The certificates of `pems`, a bundle of PEM certificates, each from its
/// first armour line to the line break after its last.
fn certificates(pems: &str) -> Vec<&str> {
    let mut found = Vec::new();
    let mut rest = pems;
    while let Some(start) = rest.find(BEGIN) {
        let Some(length) = rest[start..].find(END) else {
            break;
        };
        let end = start + length + END.len();
        let end = end + usize::from(rest[end..].starts_with('\n'));
        found.push(&rest[start..end]);
        rest = &rest[end..];
    }
    found
}

/// The team that `subject` names, a subject as `openssl x509 -nameopt
/// RFC2253` prints it: the value of its organizational unit, when that is
/// ten characters of capital letters and digits. A comma after a backslash
/// is part of a value.
fn team(subject: &str) -> Option<&str> {
    let names = subject.strip_prefix("subject=").unwrap_or(subject);
    let mut start = 0;
    let mut escaped = false;
    let mut parts = Vec::new();
    for (at, ch) in names.char_indices() {
        if ch == ',' && !escaped {
            parts.push(&names[start..at]);
            start = at + 1;
        }
        escaped = ch == '\\' && !escaped;
    }
    parts.push(&names[start..]);
    parts
        .into_iter()
        .filter_map(|part| part.trim().strip_prefix("OU="))
        .find(|unit| {
            unit.len() == 10
                && unit
                    .bytes()
                    .all(|byte| byte.is_ascii_uppercase() || byte.is_ascii_digit())
        })
}

/// What the signing file says for `team` and the `suffix` of the bundle
/// identifier: automatic signing, the team, and the identifier.
fn settings(team: &str, suffix: &str) -> String {
    format!(
        "CODE_SIGN_STYLE = Automatic\nDEVELOPMENT_TEAM = {team}\n\
         PRODUCT_BUNDLE_IDENTIFIER = app.viewer.v{suffix}\n"
    )
}

/// Writes the signing file under `root` when it is absent, for the one team
/// that the subjects `subjects` gives name, with `suffix` as the suffix of
/// the bundle identifier. It prints one line to `out`, which holds neither
/// value. A file that is there stays as it is, and the subjects are not
/// read. The file is created for its owner alone.
///
/// It is an error when the subjects name no team or more than one: the error
/// gives the count and names no team.
fn write(
    root: &Path,
    subjects: impl FnOnce() -> anyhow::Result<Vec<String>>,
    suffix: &str,
    out: &mut impl Write,
) -> anyhow::Result<()> {
    let path = root.join(SIGNING);
    if path.exists() {
        writeln!(out, "{STEP}: {SIGNING} is there, and stays as it is")?;
        return Ok(());
    }
    let subjects = subjects()?;
    let mut teams: Vec<&str> = subjects
        .iter()
        .filter_map(|subject| team(subject))
        .collect();
    teams.sort_unstable();
    teams.dedup();
    let [team] = teams[..] else {
        anyhow::bail!(
            "{STEP}: the Apple Development certificates name {} teams; write {SIGNING} by hand \
             (apple/README.md)",
            teams.len()
        );
    };
    let mut file =
        files::create_private(&path).with_context(|| format!("{STEP}: creating {SIGNING}"))?;
    file.write_all(settings(team, suffix).as_bytes())
        .with_context(|| format!("{STEP}: writing {SIGNING}"))?;
    writeln!(out, "{STEP}: wrote {SIGNING}")?;
    Ok(())
}

/// The subject of each Apple Development certificate of the keychains of this
/// Mac. `security` lists the certificates, and `openssl` reads the subject of
/// each from its standard input. Neither child's output is passed on.
fn subjects() -> anyhow::Result<Vec<String>> {
    let listed = Command::new("security")
        .args(["find-certificate", "-a", "-c", "Apple Development", "-p"])
        .stderr(Stdio::null())
        .output()
        .with_context(|| format!("{STEP}: listing the certificates: security did not start"))?;
    anyhow::ensure!(
        listed.status.success(),
        "{STEP}: listing the certificates failed ({})",
        listed.status
    );
    let bundle = String::from_utf8_lossy(&listed.stdout);
    let mut subjects = Vec::new();
    for certificate in certificates(&bundle) {
        let mut reader = Command::new("openssl")
            .args(["x509", "-noout", "-subject", "-nameopt", "RFC2253"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .with_context(|| format!("{STEP}: reading a certificate: openssl did not start"))?;
        if let Some(mut input) = reader.stdin.take() {
            input
                .write_all(certificate.as_bytes())
                .with_context(|| format!("{STEP}: handing a certificate to openssl"))?;
        }
        let read = reader
            .wait_with_output()
            .with_context(|| format!("{STEP}: waiting for openssl"))?;
        anyhow::ensure!(
            read.status.success(),
            "{STEP}: reading a certificate failed ({})",
            read.status
        );
        subjects.push(String::from_utf8_lossy(&read.stdout).trim().to_owned());
    }
    Ok(subjects)
}

/// The text of the signing file of the workspace at `root`, for the step
/// `step`. It is an error of that step when the file is absent, which says
/// how to write it, and when it cannot be read.
pub(super) fn text(step: &str, root: &Path) -> anyhow::Result<String> {
    match fs::read_to_string(root.join(SIGNING)) {
        Ok(signing) => Ok(signing),
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            anyhow::bail!("{step}: {ABSENT}")
        }
        Err(error) => Err(error).with_context(|| format!("{step}: reading {SIGNING}")),
    }
}

/// The value of the setting `name` in `signing`, the text of a settings
/// file: what follows the first `=` of the line whose text before it is
/// `name`, without the white space around either. A setting with no value
/// is none.
pub(super) fn setting<'a>(signing: &'a str, name: &str) -> Option<&'a str> {
    signing
        .lines()
        .filter_map(|line| line.split_once('='))
        .find(|(key, _)| key.trim() == name)
        .map(|(_, value)| value.trim())
        .filter(|value| !value.is_empty())
}

/// The bundle identifier of the app that `signing` sets, the text of the
/// signing file. It is an error of the step `step` when it sets none.
pub(super) fn bundle_identifier<'a>(step: &str, signing: &'a str) -> anyhow::Result<&'a str> {
    setting(signing, "PRODUCT_BUNDLE_IDENTIFIER")
        .with_context(|| format!("{step}: {SIGNING} sets no PRODUCT_BUNDLE_IDENTIFIER"))
}

/// Sixteen hexadecimal digits drawn from the random source of the system.
fn random_suffix() -> anyhow::Result<String> {
    let mut bytes = [0_u8; 8];
    getrandom::fill(&mut bytes).with_context(|| format!("{STEP}: drawing the identifier"))?;
    Ok(hex::encode(bytes))
}

/// Runs the step in the workspace at `root`.
pub fn run(root: &Path) -> anyhow::Result<()> {
    write(root, subjects, &random_suffix()?, &mut io::stdout())
}

#[cfg(test)]
mod tests {
    use std::os::unix::fs::PermissionsExt as _;

    use super::*;

    /// A certificate as PEM, with `body` between its armour lines.
    fn pem(body: &str) -> String {
        format!("-----BEGIN CERTIFICATE-----\n{body}\n-----END CERTIFICATE-----\n")
    }

    /// The subject of a development certificate whose organizational unit is
    /// `unit`.
    fn subject(unit: &str) -> String {
        format!("subject=C=US,O=An Owner,OU={unit},CN=Apple Development: An Owner (A1B2C3D4E5)")
    }

    /// A workspace with the directory the signing file goes in.
    fn workspace() -> tempfile::TempDir {
        let dir = tempfile::tempdir().unwrap();
        fs::create_dir(dir.path().join("apple")).unwrap();
        dir
    }

    /// What `write` leaves in a workspace whose certificates have `subjects`:
    /// its result as text, what it printed, and the signing file.
    fn written(subjects: &[String]) -> (Result<(), String>, String, Option<String>) {
        let dir = workspace();
        let mut out = Vec::new();
        let result = write(
            dir.path(),
            || Ok(subjects.to_vec()),
            "0123456789abcdef",
            &mut out,
        );
        let file = fs::read_to_string(dir.path().join("apple/Signing.local.xcconfig")).ok();
        (
            result.map_err(|error| format!("{error:#}")),
            String::from_utf8(out).unwrap(),
            file,
        )
    }

    #[test]
    fn a_bundle_of_three_certificates_gives_three() {
        let bundle = [pem("a"), pem("b"), pem("c")].concat();
        assert_eq!(certificates(&bundle), [pem("a"), pem("b"), pem("c")]);
    }

    #[test]
    fn an_empty_bundle_gives_no_certificate() {
        assert_eq!(certificates(""), [""; 0]);
    }

    #[test]
    fn text_outside_the_armour_is_no_part_of_a_certificate() {
        let bundle = format!("keychain: one\n{}attributes: two\n", pem("a"));
        assert_eq!(certificates(&bundle), [pem("a")]);
    }

    #[test]
    fn a_subject_gives_its_unit_of_ten_characters() {
        assert_eq!(team(&subject("SENTINEL10")), Some("SENTINEL10"));
    }

    #[test]
    fn a_subject_without_a_unit_gives_no_team() {
        assert_eq!(team("subject=C=US,O=An Owner,CN=Apple Development"), None);
    }

    #[test]
    fn a_unit_of_nine_characters_is_no_team() {
        assert_eq!(team(&subject("SENTINEL1")), None);
    }

    #[test]
    fn a_unit_of_eleven_characters_is_no_team() {
        assert_eq!(team(&subject("SENTINEL101")), None);
    }

    #[test]
    fn a_unit_with_a_lowercase_letter_is_no_team() {
        assert_eq!(team(&subject("sENTINEL10")), None);
    }

    #[test]
    fn a_comma_escaped_in_a_name_parts_nothing() {
        let subject = "subject=O=Owner\\,OU=NOTATEAM10,OU=SENTINEL10,C=US";
        assert_eq!(team(subject), Some("SENTINEL10"));
    }

    #[test]
    fn a_comma_after_an_escaped_backslash_parts_the_names() {
        let subject = "subject=O=Owner\\\\,OU=SENTINEL10,C=US";
        assert_eq!(team(subject), Some("SENTINEL10"));
    }

    #[test]
    fn a_unit_at_the_end_of_a_subject_is_read() {
        assert_eq!(team("subject=C=US,OU=SENTINEL10"), Some("SENTINEL10"));
    }

    #[test]
    fn a_name_that_ends_in_ou_is_no_unit() {
        assert_eq!(team("subject=C=US,FOU=SENTINEL10"), None);
    }

    #[test]
    fn the_settings_are_the_three_lines_of_automatic_signing() {
        assert_eq!(
            settings("SENTINEL10", "0123456789abcdef"),
            "CODE_SIGN_STYLE = Automatic\nDEVELOPMENT_TEAM = SENTINEL10\n\
             PRODUCT_BUNDLE_IDENTIFIER = app.viewer.v0123456789abcdef\n"
        );
    }

    #[test]
    fn the_file_holds_the_settings_of_the_one_team() {
        let (_, _, file) = written(&[subject("SENTINEL10")]);
        assert_eq!(file, Some(settings("SENTINEL10", "0123456789abcdef")));
    }

    #[test]
    fn two_certificates_of_one_team_name_one_team() {
        let (result, _, _) = written(&[subject("SENTINEL10"), subject("SENTINEL10")]);
        assert_eq!(result, Ok(()));
    }

    #[test]
    fn a_written_file_is_reported_by_its_path_alone() {
        let (_, printed, _) = written(&[subject("SENTINEL10")]);
        assert_eq!(
            printed,
            "apple-signing: wrote apple/Signing.local.xcconfig\n"
        );
    }

    #[test]
    fn the_file_is_readable_by_its_owner_alone() {
        let dir = workspace();
        write(
            dir.path(),
            || Ok(vec![subject("SENTINEL10")]),
            "0123456789abcdef",
            &mut Vec::new(),
        )
        .unwrap();
        let file = dir.path().join("apple/Signing.local.xcconfig");
        let mode = fs::metadata(file).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }

    #[test]
    fn a_file_that_is_there_stays_as_it_is() {
        let dir = workspace();
        let file = dir.path().join("apple/Signing.local.xcconfig");
        fs::write(&file, "by hand\n").unwrap();
        write(
            dir.path(),
            || Ok(vec![subject("SENTINEL10")]),
            "0123456789abcdef",
            &mut Vec::new(),
        )
        .unwrap();
        assert_eq!(fs::read_to_string(file).unwrap(), "by hand\n");
    }

    #[test]
    fn a_file_that_is_there_is_reported() {
        let dir = workspace();
        fs::write(dir.path().join("apple/Signing.local.xcconfig"), "by hand\n").unwrap();
        let mut out = Vec::new();
        write(dir.path(), || Ok(Vec::new()), "0123456789abcdef", &mut out).unwrap();
        assert_eq!(
            String::from_utf8(out).unwrap(),
            "apple-signing: apple/Signing.local.xcconfig is there, and stays as it is\n"
        );
    }

    #[test]
    fn the_certificates_are_not_read_when_the_file_is_there() {
        let dir = workspace();
        fs::write(dir.path().join("apple/Signing.local.xcconfig"), "by hand\n").unwrap();
        let read = || anyhow::bail!("the certificates were read");
        let result = write(dir.path(), read, "0123456789abcdef", &mut Vec::new());
        assert_eq!(result.map_err(|error| format!("{error:#}")), Ok(()));
    }

    #[test]
    fn a_second_team_stops_the_tool_with_the_count() {
        let (result, _, _) = written(&[subject("SENTINEL10"), subject("SENTINEL20")]);
        assert_eq!(
            result,
            Err(
                "apple-signing: the Apple Development certificates name 2 teams; write \
                 apple/Signing.local.xcconfig by hand (apple/README.md)"
                    .to_owned()
            )
        );
    }

    #[test]
    fn no_team_stops_the_tool_with_the_count() {
        let (result, _, _) = written(&[]);
        assert_eq!(
            result,
            Err(
                "apple-signing: the Apple Development certificates name 0 teams; write \
                 apple/Signing.local.xcconfig by hand (apple/README.md)"
                    .to_owned()
            )
        );
    }

    #[test]
    fn a_tool_that_stops_writes_no_file() {
        let (_, _, file) = written(&[subject("SENTINEL10"), subject("SENTINEL20")]);
        assert_eq!(file, None);
    }

    #[test]
    fn no_message_holds_the_team() {
        let (_, printed, _) = written(&[subject("SENTINEL10")]);
        assert!(!printed.contains("SENTINEL10"));
    }

    #[test]
    fn a_refusal_holds_no_team() {
        let (result, _, _) = written(&[subject("SENTINEL10"), subject("SENTINEL20")]);
        assert!(!result.unwrap_err().contains("SENTINEL"));
    }
    #[test]
    fn a_setting_is_read_with_spaces_around_its_sign() {
        assert_eq!(
            setting("A = 1\nIRIS_DEVICE  =  DEVICE-1  \n", "IRIS_DEVICE"),
            Some("DEVICE-1")
        );
    }

    #[test]
    fn a_setting_is_read_without_spaces() {
        assert_eq!(
            setting("IRIS_DEVICE=DEVICE-1", "IRIS_DEVICE"),
            Some("DEVICE-1")
        );
    }

    #[test]
    fn a_setting_that_is_absent_is_none() {
        assert_eq!(setting("A = 1\n", "IRIS_DEVICE"), None);
    }

    #[test]
    fn a_name_that_starts_another_name_is_not_that_setting() {
        assert_eq!(setting("IRIS_DEVICE_OTHER = 1\n", "IRIS_DEVICE"), None);
    }

    #[test]
    fn a_name_that_ends_another_name_is_not_that_setting() {
        assert_eq!(setting("MY_IRIS_DEVICE = 1\n", "IRIS_DEVICE"), None);
    }

    #[test]
    fn a_setting_in_a_comment_is_not_read() {
        assert_eq!(setting("// IRIS_DEVICE = DEVICE-1\n", "IRIS_DEVICE"), None);
    }

    #[test]
    fn a_setting_with_no_value_is_none() {
        assert_eq!(setting("IRIS_DEVICE =\n", "IRIS_DEVICE"), None);
    }

    #[test]
    fn a_value_keeps_a_later_sign() {
        assert_eq!(setting("A = b=c\n", "A"), Some("b=c"));
    }
}
