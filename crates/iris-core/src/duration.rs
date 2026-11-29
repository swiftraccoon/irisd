//! A length of time as a person writes one on a command line: `90s`, `10m`,
//! `1h30m`. The example of [`parse_duration`] reads three.

use std::time::Duration;

use thiserror::Error;

/// Why a text is no duration. The text of each is the one a command line
/// shows. The example of [`parse_duration`] reads one.
#[derive(Clone, Debug, PartialEq, Eq, Error)]
pub enum InvalidDuration {
    /// The text is not a run of numbers that each carry a unit.
    #[error("a duration is a number and a unit, such as 90s or 1h30m")]
    Malformed,
    /// A unit that is none of the seven.
    #[error("unknown unit {unit:?} in a duration: use ns, us, ms, s, m, h, or d")]
    UnknownUnit {
        /// The unit as it was written.
        unit: String,
    },
    /// The duration passes what a [`Duration`] holds.
    #[error("the duration is too long")]
    TooLong,
}

/// Reads `text` as a duration: one number with its unit, or several that
/// add up, as in `1h30m`. A number is a run of digits, and its unit follows
/// it at once: `ns`, `us`, `ms`, `s`, `m` for minutes, `h`, or `d`. A space
/// may part two numbers with their units, and spaces around the text are
/// passed over. It is the reader of the duration arguments of `irisd` and of
/// `iris-replay`.
///
/// # Errors
///
/// - [`InvalidDuration::Malformed`] for an empty text, a number without a
///   unit, a unit without a number, a fraction, or a sign.
/// - [`InvalidDuration::UnknownUnit`] for a unit that is none of the seven.
/// - [`InvalidDuration::TooLong`] for a number or a sum that passes what a
///   [`Duration`] holds.
///
/// # Example
///
/// ```
/// use std::time::Duration;
///
/// use iris_core::duration::{InvalidDuration, parse_duration};
///
/// assert_eq!(parse_duration("90s"), Ok(Duration::from_secs(90)));
/// assert_eq!(parse_duration("1h30m"), Ok(Duration::from_mins(90)));
/// assert_eq!(parse_duration("10"), Err(InvalidDuration::Malformed));
/// ```
pub fn parse_duration(text: &str) -> Result<Duration, InvalidDuration> {
    let mut rest = text.trim_matches(' ');
    if rest.is_empty() {
        return Err(InvalidDuration::Malformed);
    }
    let mut total = Duration::ZERO;
    while !rest.is_empty() {
        let after = rest.trim_start_matches(|c: char| c.is_ascii_digit());
        let (number, after) = rest.split_at(rest.len() - after.len());
        let next = after.trim_start_matches(|c: char| c.is_ascii_alphabetic());
        let unit = &after[..after.len() - next.len()];
        if number.is_empty() || unit.is_empty() {
            return Err(InvalidDuration::Malformed);
        }
        let count: u64 = number.parse().map_err(|_| InvalidDuration::TooLong)?;
        let part = length(count, unit)?;
        total = total.checked_add(part).ok_or(InvalidDuration::TooLong)?;
        rest = next.trim_start_matches(' ');
    }
    Ok(total)
}

/// The length of `count` of `unit`.
fn length(count: u64, unit: &str) -> Result<Duration, InvalidDuration> {
    let seconds = |each: u64| {
        count
            .checked_mul(each)
            .map(Duration::from_secs)
            .ok_or(InvalidDuration::TooLong)
    };
    match unit {
        "ns" => Ok(Duration::from_nanos(count)),
        "us" => Ok(Duration::from_micros(count)),
        "ms" => Ok(Duration::from_millis(count)),
        "s" => seconds(1),
        "m" => seconds(60),
        "h" => seconds(3_600),
        "d" => seconds(86_400),
        _ => Err(InvalidDuration::UnknownUnit {
            unit: unit.to_owned(),
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The text of the refusal of `text`.
    fn refusal(text: &str) -> Option<String> {
        parse_duration(text)
            .err()
            .map(|refusal| refusal.to_string())
    }

    #[test]
    fn a_number_of_seconds_is_that_many_seconds() {
        assert_eq!(parse_duration("90s"), Ok(Duration::from_secs(90)));
    }

    #[test]
    fn no_seconds_is_no_time() {
        assert_eq!(parse_duration("0s"), Ok(Duration::ZERO));
    }

    #[test]
    fn each_unit_has_its_length() {
        let read = ["7ns", "7us", "7ms", "7s", "7m", "7h", "7d"].map(parse_duration);
        let lengths = [
            Duration::from_nanos(7),
            Duration::from_micros(7),
            Duration::from_millis(7),
            Duration::from_secs(7),
            Duration::from_mins(7),
            Duration::from_hours(7),
            Duration::from_hours(7 * 24),
        ];
        assert_eq!(read, lengths.map(Ok));
    }

    #[test]
    fn numbers_with_their_units_add_up() {
        assert_eq!(parse_duration("1h30m"), Ok(Duration::from_mins(90)));
    }

    #[test]
    fn a_space_may_part_two_numbers_with_their_units() {
        assert_eq!(parse_duration("1h 30m"), Ok(Duration::from_mins(90)));
    }

    #[test]
    fn spaces_around_a_duration_are_passed_over() {
        assert_eq!(parse_duration(" 10m "), Ok(Duration::from_mins(10)));
    }

    #[test]
    fn a_unit_may_come_twice() {
        assert_eq!(parse_duration("1s1s"), Ok(Duration::from_secs(2)));
    }

    #[test]
    fn an_empty_text_is_no_duration() {
        assert_eq!(
            refusal("").as_deref(),
            Some("a duration is a number and a unit, such as 90s or 1h30m")
        );
    }

    #[test]
    fn a_number_without_a_unit_is_no_duration() {
        assert_eq!(parse_duration("10"), Err(InvalidDuration::Malformed));
    }

    #[test]
    fn a_unit_without_a_number_is_no_duration() {
        assert_eq!(parse_duration("m"), Err(InvalidDuration::Malformed));
    }

    #[test]
    fn a_space_before_the_unit_of_a_number_is_refused() {
        assert_eq!(parse_duration("10 m"), Err(InvalidDuration::Malformed));
    }

    #[test]
    fn a_fraction_is_refused() {
        assert_eq!(parse_duration("1.5s"), Err(InvalidDuration::Malformed));
    }

    #[test]
    fn a_sign_is_refused() {
        assert_eq!(parse_duration("-1s"), Err(InvalidDuration::Malformed));
    }

    #[test]
    fn a_number_after_the_last_unit_is_refused() {
        assert_eq!(parse_duration("1h30"), Err(InvalidDuration::Malformed));
    }

    #[test]
    fn an_unknown_unit_is_named() {
        assert_eq!(
            refusal("10min").as_deref(),
            Some("unknown unit \"min\" in a duration: use ns, us, ms, s, m, h, or d")
        );
    }

    #[test]
    fn a_unit_in_capitals_is_unknown() {
        let unit = "M".to_owned();
        assert_eq!(
            parse_duration("10M"),
            Err(InvalidDuration::UnknownUnit { unit })
        );
    }

    #[test]
    fn the_longest_count_of_seconds_is_read() {
        let longest = format!("{}s", u64::MAX);
        assert_eq!(parse_duration(&longest), Ok(Duration::from_secs(u64::MAX)));
    }

    #[test]
    fn a_number_past_its_range_is_too_long() {
        assert_eq!(
            refusal("18446744073709551616s").as_deref(),
            Some("the duration is too long")
        );
    }

    #[test]
    fn a_count_of_days_past_the_range_of_seconds_is_too_long() {
        let days = format!("{}d", u64::MAX / 86_400 + 1);
        assert_eq!(parse_duration(&days), Err(InvalidDuration::TooLong));
    }

    #[test]
    fn the_longest_count_of_days_is_read() {
        let most = u64::MAX / 86_400;
        let days = format!("{most}d");
        assert_eq!(
            parse_duration(&days),
            Ok(Duration::from_secs(most * 86_400))
        );
    }

    #[test]
    fn a_sum_past_the_range_is_too_long() {
        let sum = format!("{}s1s", u64::MAX);
        assert_eq!(parse_duration(&sum), Err(InvalidDuration::TooLong));
    }
}
