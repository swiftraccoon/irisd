//! The checks of a Swift file: the prose rules over its comments, and the
//! rule of a test's name. The width of its lines is left to `swift format`.

use super::finding::{Finding, Rule};
use super::names::{self, Names, Shapes};
use super::prose;
use super::rust::{self, Class};

/// The number of `#` before the quote of the string literal that opens at
/// `at`, or nothing when none opens there. A plain string has none, and a
/// raw string has one or more.
fn string_hashes(bytes: &[u8], at: usize) -> Option<usize> {
    let hashes = bytes[at..].iter().take_while(|byte| **byte == b'#').count();
    (bytes.get(at + hashes) == Some(&b'"')).then_some(hashes)
}

/// The end of the interpolation whose parenthesis opens at `at`: past the
/// parenthesis that closes it, or the end of the file. A string inside it is
/// stepped over whole.
fn interpolation_end(bytes: &[u8], at: usize) -> usize {
    let mut depth = 0_usize;
    let mut at = at;
    while at < bytes.len() {
        if let Some(hashes) = string_hashes(bytes, at) {
            at = string_end(bytes, at, hashes);
            continue;
        }
        match bytes[at] {
            b'(' => depth += 1,
            b')' => depth -= 1,
            _ => {}
        }
        at += 1;
        if depth == 0 {
            return at;
        }
    }
    bytes.len()
}

/// The end of the string literal that opens at `at` with `hashes` `#` before
/// its quote. A string of one line ends at the quote that closes it, or with
/// its line when none does. A string that opens with three quotes ends at
/// three. The closing quotes are followed by as many `#` as opened the
/// string. A backslash followed by that many `#` escapes the byte after
/// them, or opens an interpolation when that byte is a parenthesis.
fn string_end(bytes: &[u8], at: usize, hashes: usize) -> usize {
    let quote = at + hashes;
    let quotes = if bytes[quote..].starts_with(b"\"\"\"") {
        3
    } else {
        1
    };
    let close: Vec<u8> = [vec![b'"'; quotes], vec![b'#'; hashes]].concat();
    let escape: Vec<u8> = [vec![b'\\'], vec![b'#'; hashes]].concat();
    let mut at = quote + quotes;
    while at < bytes.len() {
        let rest = &bytes[at..];
        if rest.starts_with(&close) {
            return at + close.len();
        }
        if quotes == 1 && rest[0] == b'\n' {
            return at;
        }
        if rest.starts_with(&escape) {
            let escaped = at + escape.len();
            at = if bytes.get(escaped) == Some(&b'(') {
                interpolation_end(bytes, escaped)
            } else {
                escaped + 1
            };
            continue;
        }
        at += 1;
    }
    bytes.len()
}

/// What each byte of the Swift file `source` belongs to. A comment runs
/// from `//` to the end of its line, or from `/*` to the `*/` that closes
/// it, and block comments nest. One that opens with `///` or `/**` and no
/// further `/` or `*` is documentation. A string literal holds its
/// interpolations. A regular expression literal is read as code.
pub fn classify(source: &str) -> Vec<Class> {
    let bytes = source.as_bytes();
    let mut classes = vec![Class::Code; bytes.len()];
    let mut at = 0;
    while at < bytes.len() {
        let rest = &bytes[at..];
        let (end, class) = if rest.starts_with(b"//") {
            let end = rest
                .iter()
                .position(|byte| *byte == b'\n')
                .map_or(bytes.len(), |length| at + length);
            let doc = rest.starts_with(b"///") && !rest.starts_with(b"////");
            (end, if doc { Class::Doc } else { Class::Comment })
        } else if rest.starts_with(b"/*") {
            let doc = rest.starts_with(b"/**")
                && !rest.starts_with(b"/***")
                && !rest.starts_with(b"/**/");
            let class = if doc { Class::Doc } else { Class::Comment };
            (rust::block_comment_end(bytes, at), class)
        } else if let Some(hashes) = string_hashes(bytes, at) {
            (string_end(bytes, at, hashes), Class::Literal)
        } else {
            at += 1;
            continue;
        };
        let end = end.min(bytes.len());
        classes[at..end].fill(class);
        at = end;
    }
    classes
}

/// Whether `name` holds `And` between two words: after a lowercase letter or
/// a digit, and before a capital. `anAndroidDevice` holds none.
fn joins_two(name: &str) -> bool {
    let bytes = name.as_bytes();
    name.match_indices("And").any(|(at, word)| {
        let before = at.checked_sub(1).map(|before| bytes[before]);
        let after = bytes.get(at + word.len());
        before.is_some_and(|byte| byte.is_ascii_lowercase() || byte.is_ascii_digit())
            && after.is_some_and(u8::is_ascii_uppercase)
    })
}

/// The tests whose names join two behaviours with `And` (`STANDARDS.md`
/// §8): the line of each and what to say of it. A test is the first function
/// after an attribute `@Test` in `code`, a file with its comments and
/// literals blanked.
fn test_names(code: &str, starts: &[usize]) -> Vec<(usize, String)> {
    let attribute = "@Test";
    let in_identifier = |ch: char| ch.is_alphanumeric() || ch == '_';
    let mut found = Vec::new();
    for (at, _) in code.match_indices(attribute) {
        let after = at + attribute.len();
        let rest = &code[after..];
        if rest.starts_with(in_identifier) {
            continue;
        }
        let Some(function) = rust::first_word(rest, "func") else {
            continue;
        };
        let name = rest[function + "func".len()..]
            .trim_start()
            .split(|ch: char| !in_identifier(ch))
            .next()
            .unwrap_or("");
        if joins_two(name) {
            let message =
                format!("`{name}`: `And` joins two behaviours; give each a test named for it");
            found.push((rust::line_at(starts, after + function), message));
        }
    }
    found
}

/// The findings in the Swift file `file`, whose contents are `source`. Its
/// comments are read under the prose rules as the comments of a Rust file
/// are, and its documentation comments under the rules of timeless words
/// and narration too. A code span in a comment that has the shape of a path
/// or a call is checked against `names`, the names of the tree's code, when
/// the tree was read. A name in upper camel case alone is not checked: it is
/// a type of Swift.
pub fn check(file: &str, source: &str, names: Option<&Names>) -> Vec<Finding> {
    let classes = classify(source);
    let code = rust::only(source, &classes, Class::Code);
    let docs = rust::only(source, &classes, Class::Doc);
    let starts = rust::line_starts(source);
    let mut findings = Vec::new();
    for (line, message) in test_names(&code, &starts) {
        findings.push(Finding::new(Rule::TestNameAnd, file, line, message));
    }
    let doc_blocks = rust::doc_blocks(&docs);
    for (line, rule, message) in rust::wording(&doc_blocks) {
        findings.push(Finding::new(rule, file, line, message));
    }
    for block in doc_blocks
        .iter()
        .chain(&rust::comment_blocks(source, &classes))
    {
        findings.extend(prose::findings(file, block));
        if let Some(names) = names {
            let shapes = Shapes::PathsAndCalls;
            findings.extend(names::findings(file, block, names, shapes));
        }
    }
    findings.sort();
    findings
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A sentence one word longer than the rule of sentence length takes.
    fn long() -> String {
        format!("{}end.", "word ".repeat(35))
    }

    /// The rules of the findings in the Swift `source`, read without the
    /// names of a tree.
    fn rules(source: &str) -> Vec<Rule> {
        check("a.swift", source, None)
            .into_iter()
            .map(|finding| finding.rule)
            .collect()
    }

    /// The names of a tree whose one Swift file is `swift`.
    fn tree(swift: &str) -> Names {
        Names::of([("apple/a.swift", swift)], &[])
    }

    /// The rules of the findings in the Swift `source`, read against the
    /// names of a tree whose one Swift file declares `probe`.
    fn named(source: &str) -> Vec<Rule> {
        let names = tree("func probe() {}\n");
        check("b.swift", source, Some(&names))
            .into_iter()
            .map(|finding| finding.rule)
            .collect()
    }

    #[test]
    fn a_long_sentence_in_a_doc_comment_is_refused() {
        assert_eq!(rules(&format!("/// {}\n", long())), [Rule::SentenceLength]);
    }

    #[test]
    fn a_long_sentence_in_a_plain_comment_is_refused() {
        assert_eq!(rules(&format!("// {}\n", long())), [Rule::SentenceLength]);
    }

    #[test]
    fn a_long_sentence_in_a_block_comment_is_refused() {
        assert_eq!(
            rules(&format!("/* {} */\n", long())),
            [Rule::SentenceLength]
        );
    }

    #[test]
    fn a_block_comment_goes_on_after_one_nested_in_it() {
        let source = format!("/* a /* b */ {} */\n", long());
        assert_eq!(rules(&source), [Rule::SentenceLength]);
    }

    #[test]
    fn a_long_sentence_in_a_string_is_no_prose() {
        assert_eq!(rules(&format!("let a = \"{}\"\n", long())), []);
    }

    #[test]
    fn a_multiline_string_is_no_comment() {
        let source = format!("let a = \"\"\"\n/// {}\n\"\"\"\n", long());
        assert_eq!(rules(&source), []);
    }

    #[test]
    fn a_quote_inside_a_multiline_string_ends_nothing() {
        let source = format!("let a = \"\"\"\na \" b\n// {}\n\"\"\"\n", long());
        assert_eq!(rules(&source), []);
    }

    #[test]
    fn slashes_inside_a_string_open_no_comment() {
        let source = format!("let a = \"https://nvr.example {}\"\n", long());
        assert_eq!(rules(&source), []);
    }

    #[test]
    fn a_comment_after_a_string_is_read() {
        let source = format!("let a = \"x\" // {}\n", long());
        assert_eq!(rules(&source), [Rule::SentenceLength]);
    }

    #[test]
    fn an_escaped_quote_ends_no_string() {
        let source = format!("let a = \"x \\\" // {}\"\n", long());
        assert_eq!(rules(&source), []);
    }

    #[test]
    fn an_escaped_backslash_escapes_no_quote() {
        let source = format!("let a = \"x \\\\\" // {}\n", long());
        assert_eq!(rules(&source), [Rule::SentenceLength]);
    }

    #[test]
    fn a_string_inside_an_interpolation_ends_no_string() {
        let source = format!("let a = \"x \\(f(\"y // {}\"))\"\n", long());
        assert_eq!(rules(&source), []);
    }

    #[test]
    fn a_parenthesis_inside_an_interpolation_ends_none() {
        let source = format!("let a = \"x \\(f((1)) + g(\"y // {}\"))\"\n", long());
        assert_eq!(rules(&source), []);
    }

    #[test]
    fn a_comment_after_a_string_with_an_interpolation_is_read() {
        let source = format!("let a = \"x \\(y)\" // {}\n", long());
        assert_eq!(rules(&source), [Rule::SentenceLength]);
    }

    #[test]
    fn a_comment_after_parentheses_nested_in_an_interpolation_is_read() {
        let source = format!("let a = \"x \\(f(1))\" // {}\n", long());
        assert_eq!(rules(&source), [Rule::SentenceLength]);
    }

    #[test]
    fn a_string_that_is_a_whole_interpolation_ends_no_string() {
        let source = format!("let a = \"x \\(\"y\") // {}\"\n", long());
        assert_eq!(rules(&source), []);
    }

    #[test]
    fn an_interpolation_that_the_file_ends_within_is_read() {
        assert_eq!(rules("let a = \"x \\(y"), []);
    }

    #[test]
    fn a_string_that_the_file_ends_within_is_read() {
        assert_eq!(rules("let a = \"x"), []);
    }

    #[test]
    fn a_hash_after_the_quote_of_a_raw_string_ends_nothing() {
        let source = format!("let a = #\"# // {}\"#\n", long());
        assert_eq!(rules(&source), []);
    }

    #[test]
    fn a_string_goes_on_after_its_interpolation() {
        let source = format!("let a = \"x \\(y) // {}\"\n", long());
        assert_eq!(rules(&source), []);
    }

    #[test]
    fn a_quote_inside_a_raw_string_ends_nothing() {
        let source = format!("let a = #\"x \" // {}\"#\n", long());
        assert_eq!(rules(&source), []);
    }

    #[test]
    fn a_raw_string_ends_at_its_quote_with_its_hashes() {
        let source = format!("let a = #\"x\"# // {}\n", long());
        assert_eq!(rules(&source), [Rule::SentenceLength]);
    }

    #[test]
    fn a_backslash_inside_a_raw_string_escapes_nothing() {
        let source = format!("let a = #\"x \\\"# // {}\n", long());
        assert_eq!(rules(&source), [Rule::SentenceLength]);
    }

    #[test]
    fn a_raw_string_takes_an_interpolation_after_its_hashes() {
        let source = format!("let a = #\"x \\#(f(\"y\"#)) // {}\"#\n", long());
        assert_eq!(rules(&source), []);
    }

    #[test]
    fn a_raw_multiline_string_ends_at_its_three_quotes_with_its_hashes() {
        let source = format!("let a = #\"\"\"\nx \"\"\" // {}\n\"\"\"#\n", long());
        assert_eq!(rules(&source), []);
    }

    #[test]
    fn a_string_that_its_line_does_not_close_ends_with_the_line() {
        let source = format!("let a = \"x\n// {}\n", long());
        assert_eq!(rules(&source), [Rule::SentenceLength]);
    }

    #[test]
    fn a_hash_that_opens_no_string_is_code() {
        let source = format!("#if DEBUG // {}\n#endif\n", long());
        assert_eq!(rules(&source), [Rule::SentenceLength]);
    }

    #[test]
    fn a_timeless_word_in_a_doc_comment_is_refused() {
        assert_eq!(rules("/// It currently waits.\n"), [Rule::Timeless]);
    }

    #[test]
    fn a_timeless_word_in_a_doc_block_is_refused() {
        assert_eq!(rules("/** It currently waits. */\n"), [Rule::Timeless]);
    }

    #[test]
    fn four_slashes_open_no_doc_comment() {
        assert_eq!(rules("//// It currently waits.\n"), []);
    }

    #[test]
    fn three_stars_open_no_doc_block() {
        assert_eq!(rules("/*** It currently waits. */\n"), []);
    }

    #[test]
    fn an_empty_block_comment_is_no_doc_block() {
        assert_eq!(rules("/**/ let currently = 1\n"), []);
    }

    #[test]
    fn a_test_named_for_two_behaviours_is_refused() {
        let found = check("a.swift", "@Test func aThingAndAnother() {}\n", None);
        assert_eq!(
            found,
            [Finding::new(
                Rule::TestNameAnd,
                "a.swift",
                1,
                "`aThingAndAnother`: `And` joins two behaviours; give each a test named for it"
            )]
        );
    }

    #[test]
    fn a_test_with_arguments_named_for_two_behaviours_is_refused() {
        let source = "@Test(arguments: [1, 2]) func aThingAndAnother(n: Int) {}\n";
        assert_eq!(rules(source), [Rule::TestNameAnd]);
    }

    #[test]
    fn a_finding_on_a_test_is_on_the_line_of_its_function() {
        let found = check("a.swift", "@Test\n@MainActor\nfunc oneAndTwo() {}\n", None);
        let lines: Vec<usize> = found.iter().map(|finding| finding.line).collect();
        assert_eq!(lines, [3]);
    }

    #[test]
    fn and_after_a_digit_joins_two_behaviours() {
        assert_eq!(
            rules("@Test func step1AndStep2() {}\n"),
            [Rule::TestNameAnd]
        );
    }

    #[test]
    fn and_inside_a_word_joins_nothing() {
        assert_eq!(rules("@Test func anAndroidDevice() {}\n"), []);
    }

    #[test]
    fn and_that_starts_a_name_joins_nothing() {
        assert_eq!(rules("@Test func AndThenItWaits() {}\n"), []);
    }

    #[test]
    fn and_that_ends_a_name_joins_nothing() {
        assert_eq!(rules("@Test func aThingAnd() {}\n"), []);
    }

    #[test]
    fn and_after_a_capital_joins_nothing() {
        assert_eq!(rules("@Test func aBAndC() {}\n"), []);
    }

    #[test]
    fn a_function_that_is_no_test_may_hold_and() {
        assert_eq!(rules("func aThingAndAnother() {}\n"), []);
    }

    #[test]
    fn an_attribute_that_only_starts_with_test_marks_no_test() {
        assert_eq!(rules("@TestCase func aThingAndAnother() {}\n"), []);
    }

    #[test]
    fn only_the_function_under_the_attribute_is_a_test() {
        let source = "@Test func a() {}\nfunc aThingAndAnother() {}\n";
        assert_eq!(rules(source), []);
    }

    #[test]
    fn a_test_attribute_inside_a_string_marks_no_test() {
        let source = "let a = \"@Test\"\nfunc aThingAndAnother() {}\n";
        assert_eq!(rules(source), []);
    }

    #[test]
    fn a_call_that_names_a_swift_function_passes() {
        assert_eq!(named("/// Calls `probe()` once.\n"), []);
    }

    #[test]
    fn a_call_that_names_nothing_is_refused() {
        assert_eq!(
            named("/// Calls `gone_call()` once.\n"),
            [Rule::UnknownName]
        );
    }

    #[test]
    fn a_call_in_a_plain_comment_that_names_nothing_is_refused() {
        assert_eq!(named("// Calls `gone_call()` once.\n"), [Rule::UnknownName]);
    }

    #[test]
    fn a_type_name_in_a_comment_passes() {
        assert_eq!(named("/// Holds a `Connection`.\n"), []);
    }

    #[test]
    fn a_name_in_a_swift_comment_is_not_held() {
        let names = tree("// probe\nlet a = 1\n");
        let found = check("b.swift", "/// Calls `probe()` once.\n", Some(&names));
        assert_eq!(found.len(), 1);
    }
}
