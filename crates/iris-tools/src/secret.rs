//! Camera passwords taken from an environment variable, never from the
//! command line, where process listings and shell history would expose them.

use std::env::{self, VarError};
use std::fmt;

/// A password read from the environment variable named on the command line.
/// Its `Debug` form never shows the value.
#[derive(Clone)]
pub struct Password(String);

impl Password {
    /// The password itself.
    pub fn expose(&self) -> &str {
        &self.0
    }
}

impl fmt::Debug for Password {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("Password(<redacted>)")
    }
}

/// The clap value parser for `--password-env VAR`: reads the password from
/// the variable `VAR`, failing with an error that names it.
pub fn password_from_env(name: &str) -> Result<Password, String> {
    password_checked(name, env::var(name))
}

/// The password of the environment variable `name` from `read`, or an error
/// that names the variable and never shows its value.
fn password_checked(name: &str, read: Result<String, VarError>) -> Result<Password, String> {
    match read {
        Ok(value) if !value.is_empty() => Ok(Password(value)),
        Ok(_) => Err(format!("password environment variable {name} is empty")),
        Err(VarError::NotPresent) => Err(format!(
            "password environment variable {name} is not set; export it first, for \
             example with `read -rs {name} && export {name}`"
        )),
        Err(VarError::NotUnicode(_)) => Err(format!(
            "password environment variable {name} is not valid UTF-8"
        )),
    }
}

/// The value of the environment variable `name`, for a value that may be a
/// secret: an error names the variable and never shows its value.
pub fn from_env(name: &str) -> Result<String, String> {
    checked(name, env::var(name))
}

/// The value of the environment variable `name` from `read`, or an error that
/// names the variable and never shows its value.
fn checked(name: &str, read: Result<String, VarError>) -> Result<String, String> {
    match read {
        Ok(value) => Ok(value),
        Err(VarError::NotPresent) => Err(format!("environment variable {name} is not set")),
        Err(VarError::NotUnicode(_)) => {
            Err(format!("environment variable {name} is not valid UTF-8"))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn debug_shows_only_a_redaction() {
        let password = Password("s3cret".to_owned());
        assert_eq!(format!("{password:?}"), "Password(<redacted>)");
    }

    #[test]
    fn reads_the_named_variable() {
        // The test process inherits PATH; setting a variable in-process needs `unsafe`.
        let expected = env::var("PATH").expect("tests run with PATH set");
        assert_eq!(password_from_env("PATH").unwrap().expose(), expected);
    }

    #[test]
    fn a_missing_variable_is_named_in_the_error() {
        let missing = password_from_env("IRIS_TOOLS_TEST_UNSET_PASSWORD_8F3A").unwrap_err();
        assert!(
            missing.contains("IRIS_TOOLS_TEST_UNSET_PASSWORD_8F3A") && missing.contains("not set"),
            "{missing}"
        );
    }

    #[test]
    fn a_variable_that_is_not_utf8_is_named_without_its_value() {
        use std::ffi::OsString;
        use std::os::unix::ffi::OsStringExt as _;

        let bytes = b"sentinel-token\xff".to_vec();
        let read = Err(VarError::NotUnicode(OsString::from_vec(bytes)));
        let error = checked("IRIS_TOOLS_TEST_BEARER_8F3A", read).unwrap_err();
        assert!(error.contains("IRIS_TOOLS_TEST_BEARER_8F3A"), "{error}");
        assert!(error.contains("not valid UTF-8"), "{error}");
        assert!(!error.contains("sentinel-token"), "{error}");
    }

    #[test]
    fn a_variable_that_is_not_set_is_named() {
        let error = checked(
            "IRIS_TOOLS_TEST_UNSET_VALUE_8F3A",
            Err(VarError::NotPresent),
        )
        .unwrap_err();
        assert_eq!(
            error,
            "environment variable IRIS_TOOLS_TEST_UNSET_VALUE_8F3A is not set"
        );
    }

    #[test]
    fn a_value_is_returned_as_it_is() {
        let value = checked("IRIS_TOOLS_TEST_VALUE_8F3A", Ok(String::new())).unwrap();
        assert_eq!(value, "");
    }

    #[test]
    fn an_empty_password_is_refused() {
        let error =
            password_checked("IRIS_TOOLS_TEST_PASSWORD_8F3A", Ok(String::new())).unwrap_err();
        assert_eq!(
            error,
            "password environment variable IRIS_TOOLS_TEST_PASSWORD_8F3A is empty"
        );
    }

    #[test]
    fn a_password_is_given_as_it_is() {
        let password = password_checked(
            "IRIS_TOOLS_TEST_PASSWORD_8F3A",
            Ok("sentinel-password".to_owned()),
        )
        .unwrap();
        assert_eq!(password.expose(), "sentinel-password");
    }

    #[test]
    fn a_password_that_is_not_set_says_how_to_export_it() {
        let error = password_checked("IRIS_TOOLS_TEST_PASSWORD_8F3A", Err(VarError::NotPresent))
            .unwrap_err();
        assert!(
            error.contains("IRIS_TOOLS_TEST_PASSWORD_8F3A is not set"),
            "{error}"
        );
        assert!(
            error.contains(
                "read -rs IRIS_TOOLS_TEST_PASSWORD_8F3A && export \
                 IRIS_TOOLS_TEST_PASSWORD_8F3A"
            ),
            "{error}"
        );
    }

    #[test]
    fn a_password_that_is_not_utf8_is_named_without_its_value() {
        use std::ffi::OsString;
        use std::os::unix::ffi::OsStringExt as _;

        let bytes = b"sentinel-password\xff".to_vec();
        let read = Err(VarError::NotUnicode(OsString::from_vec(bytes)));
        let error = password_checked("IRIS_TOOLS_TEST_PASSWORD_8F3A", read).unwrap_err();
        assert!(error.contains("IRIS_TOOLS_TEST_PASSWORD_8F3A"), "{error}");
        assert!(error.contains("not valid UTF-8"), "{error}");
        assert!(!error.contains("sentinel-password"), "{error}");
    }
}
