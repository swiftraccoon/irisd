//! The environment names the daemon: `IRISD_API` its origin and
//! `IRISD_TOKEN` its bearer. Neither is an argument of a command and neither
//! is printed.

/// The variables that name the daemon, each with what to do when it is
/// missing, in the order they are asked for.
pub(crate) const VARIABLES: [(&str, &str); 2] = [
    ("IRISD_API", "export the daemon's origin as IRISD_API"),
    ("IRISD_TOKEN", "export the bearer as IRISD_TOKEN"),
];

/// What to do about the first variable of [`VARIABLES`] that is not
/// `present`, or nothing when each is.
pub(crate) fn missing(present: impl Fn(&str) -> bool) -> Option<&'static str> {
    VARIABLES
        .iter()
        .find(|(name, _)| !present(name))
        .map(|(_, advice)| *advice)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nothing_is_missing_when_both_variables_are_present() {
        assert_eq!(missing(|_| true), None);
    }

    #[test]
    fn the_origin_is_named_first_when_both_are_missing() {
        assert_eq!(
            missing(|_| false),
            Some("export the daemon's origin as IRISD_API")
        );
    }

    #[test]
    fn the_origin_is_named_when_it_alone_is_missing() {
        assert_eq!(
            missing(|name| name == "IRISD_TOKEN"),
            Some("export the daemon's origin as IRISD_API")
        );
    }

    #[test]
    fn the_bearer_is_named_when_the_origin_is_present() {
        assert_eq!(
            missing(|name| name == "IRISD_API"),
            Some("export the bearer as IRISD_TOKEN")
        );
    }
}
