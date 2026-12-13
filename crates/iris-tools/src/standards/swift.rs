//! The checks of Swift. Of one file: the prose rules over its comments, the
//! rule of a test's name, and the rule of a preference suite's name. Of the
//! files of one test target: the rule that no two tests have one name. The
//! width of a line is left to `swift format`.

use std::collections::BTreeMap;
use std::path::Path;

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

/// The tests of `code`, a file with its comments and literals blanked: the
/// offset of the `func` of each, and its name. A test is the first function
/// after an attribute `@Test`, with arguments or without, whatever other
/// attributes stand between the two. A name written between backticks is
/// the text between them.
fn tests(code: &str) -> Vec<(usize, &str)> {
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
        let declared = rest[function + "func".len()..].trim_start();
        let name = match declared.strip_prefix('`') {
            Some(raw) => raw.split('`').next(),
            None => declared.split(|ch: char| !in_identifier(ch)).next(),
        };
        found.push((after + function, name.unwrap_or("")));
    }
    found
}

/// The tests whose names join two behaviours with `And` (`STANDARDS.md`
/// §8): the line of each and what to say of it. `code` is a file with its
/// comments and literals blanked, and [`tests`] finds its tests.
fn test_names(code: &str, starts: &[usize]) -> Vec<(usize, String)> {
    let mut found = Vec::new();
    for (at, name) in tests(code) {
        if joins_two(name) {
            let message =
                format!("`{name}`: `And` joins two behaviours; give each a test named for it");
            found.push((rust::line_at(starts, at), message));
        }
    }
    found
}

/// The test target of the file at `path`: the path through the directory
/// directly under the first directory `Tests` of the path, where a Swift
/// package keeps a test target. A file directly under `Tests`, a file under
/// no directory of that name, and a file that is no Swift are of no target.
fn test_target(path: &str) -> Option<&str> {
    let swift = Path::new(path)
        .extension()
        .is_some_and(|extension| extension == "swift");
    let mut parts = path.split('/');
    let mut at = 0;
    while let Some(part) = parts.next().filter(|_| swift) {
        at += part.len() + 1;
        if part == "Tests" {
            let target = parts.next()?;
            // A target is a directory: the file lies below it.
            parts.next()?;
            return path.get(..at + target.len());
        }
    }
    None
}

/// The tests that share a name with an earlier test of their test target
/// (`STANDARDS.md` §1), among `files`, each a path and its text. The name
/// of a test is its identifier alone: two tests whose names differ only in
/// parameters share one, and so do two tests of one name inside two types.
/// The rule reads no type: it can refuse two tests that `xcodebuild` tells
/// apart, and it passes no two tests of one name. Two targets may each hold
/// a test of one name.
///
/// A finding is at the later test, in the order of the paths and then of
/// the lines, and names the place of the first. `xcodebuild` runs two such
/// tests under one identifier. When the second starts while the first runs,
/// it loses its connection to the test process and reports success for the
/// part of the run that ended (`docs/research/15-apple-clients.md` §3.27).
pub fn duplicate_tests<'a>(files: impl IntoIterator<Item = (&'a str, &'a str)>) -> Vec<Finding> {
    let mut declared: Vec<(&str, &str, usize, String)> = Vec::new();
    for (path, source) in files {
        let Some(target) = test_target(path) else {
            continue;
        };
        let code = rust::only(source, &classify(source), Class::Code);
        let starts = rust::line_starts(source);
        for (at, name) in tests(&code) {
            if !name.is_empty() {
                let line = rust::line_at(&starts, at);
                declared.push((target, path, line, name.to_owned()));
            }
        }
    }
    declared.sort_unstable();
    let mut first: BTreeMap<(&str, &str), (&str, usize)> = BTreeMap::new();
    let mut findings = Vec::new();
    for (target, path, line, name) in &declared {
        let Some((earlier, at)) = first.get(&(*target, name.as_str())) else {
            first.insert((*target, name.as_str()), (*path, *line));
            continue;
        };
        let message = format!(
            "`{name}`: the test target holds a test of this name, whatever its parameters, at \
             `{earlier}:{at}`; xcodebuild runs both under one identifier, loses its connection \
             to the test process, and reports success for a part of the run \
             (`docs/research/15-apple-clients.md` §3.27)"
        );
        findings.push(Finding::new(Rule::DuplicateTestName, path, *line, message));
    }
    findings
}

/// The one name a preference suite may have, as the string literal that
/// code writes. A fixed name makes one preference domain for every run.
const SUITE: &str = "\"irisd-test\"";

/// The preference suites that code names by anything but the literal
/// [`SUITE`] (`STANDARDS.md` §1): the line of each and what to say of it. A
/// suite is named where the label `suiteName` is the first of a call or of
/// a declaration, white space and comments aside, as the initializer of
/// `UserDefaults` takes it. A declaration may give its parameter a second
/// name, which stands apart from the label and before the colon. `code` is
/// `source`, a file, with its comments and literals blanked, so a literal
/// that is the whole argument leaves the closing parenthesis first after the
/// colon.
fn preference_suites(source: &str, code: &str, starts: &[usize]) -> Vec<(usize, String)> {
    let label = "suiteName";
    let in_name = |ch: char| ch.is_alphanumeric() || ch == '_' || ch == '`';
    let mut found = Vec::new();
    for (at, _) in code.match_indices(label) {
        let first = code[..at].trim_end().ends_with('(');
        let rest = &code[at + label.len()..];
        let mut after = rest.trim_start();
        if after.len() < rest.len() {
            after = after.trim_start_matches(in_name).trim_start();
        }
        let Some(argument) = after.strip_prefix(':').filter(|_| first) else {
            continue;
        };
        let from = code.len() - argument.len();
        let fixed = argument
            .trim_start()
            .strip_prefix(')')
            .and_then(|rest| source.get(from..code.len() - rest.len() - 1))
            .is_some_and(|written| written.trim() == SUITE);
        if !fixed {
            let message = format!(
                "a preference suite named by anything but the literal `{SUITE}`: keep the \
                 values in memory (`MemoryValues`), since a suite named per run leaves a file \
                 and a descriptor of the preferences daemon at each run \
                 (`docs/research/15-apple-clients.md` §9.6)"
            );
            found.push((rust::line_at(starts, at), message));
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
    for (line, message) in preference_suites(source, &code, &starts) {
        findings.push(Finding::new(Rule::PreferenceSuite, file, line, message));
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

    /// The path and the line of each finding of the rule of one name in a
    /// test target, over `files`, each a path and its Swift.
    fn doubled(files: &[(&str, &str)]) -> Vec<(String, usize)> {
        duplicate_tests(files.iter().copied())
            .into_iter()
            .map(|finding| (finding.path, finding.line))
            .collect()
    }

    /// A file of the test target `T` of the package `p`, named `name`.
    fn of_target(name: &str) -> String {
        format!("p/Tests/T/{name}")
    }

    #[test]
    fn two_tests_of_one_name_in_two_files_of_a_target_are_refused() {
        let (first, second) = (of_target("A.swift"), of_target("B.swift"));
        let files = [
            (first.as_str(), "@Test func itWaits() {}\n"),
            (
                second.as_str(),
                "import Testing\n\n@Test func itWaits() {}\n",
            ),
        ];
        assert_eq!(
            duplicate_tests(files),
            [Finding::new(
                Rule::DuplicateTestName,
                "p/Tests/T/B.swift",
                3,
                "`itWaits`: the test target holds a test of this name, whatever its parameters, \
                 at `p/Tests/T/A.swift:1`; xcodebuild runs both under one identifier, loses its \
                 connection to the test process, and reports success for a part of the run \
                 (`docs/research/15-apple-clients.md` §3.27)"
            )]
        );
    }

    #[test]
    fn two_tests_of_one_name_in_one_file_are_refused() {
        let file = of_target("A.swift");
        let source = "@Test func itWaits() {}\n@Test func itWaits() async {}\n";
        assert_eq!(doubled(&[(&file, source)]), [(file.clone(), 2)]);
    }

    #[test]
    fn two_tests_whose_names_differ_only_in_parameters_are_refused() {
        let file = of_target("A.swift");
        let source = "@Test func itWaits() {}\n\
                      @Test(arguments: [1, 2]) func itWaits(seconds: Int) {}\n";
        assert_eq!(doubled(&[(&file, source)]), [(file.clone(), 2)]);
    }

    #[test]
    fn a_test_under_an_attribute_on_the_line_above_shares_its_name() {
        let file = of_target("A.swift");
        let source = "@Test func itWaits() {}\n@Test\nfunc itWaits() async {}\n";
        assert_eq!(doubled(&[(&file, source)]), [(file.clone(), 3)]);
    }

    #[test]
    fn a_test_with_another_attribute_after_its_own_shares_its_name() {
        let file = of_target("A.swift");
        let source = "@Test func itWaits() {}\n@Test @MainActor func itWaits() async {}\n";
        assert_eq!(doubled(&[(&file, source)]), [(file.clone(), 2)]);
    }

    #[test]
    fn a_test_with_another_attribute_before_its_own_shares_its_name() {
        let file = of_target("A.swift");
        let source = "@Test func itWaits() {}\n@MainActor @Test func itWaits() async {}\n";
        assert_eq!(doubled(&[(&file, source)]), [(file.clone(), 2)]);
    }

    #[test]
    fn a_test_named_between_backticks_shares_its_name() {
        let file = of_target("A.swift");
        let source = "@Test func `it waits`() {}\n@Test func `it waits`() async {}\n\
                      @Test func `it waits longer`() {}\n";
        assert_eq!(doubled(&[(&file, source)]), [(file.clone(), 2)]);
    }

    #[test]
    fn a_test_in_a_comment_shares_no_name() {
        let file = of_target("A.swift");
        let source = "@Test func itWaits() {}\n// @Test func itWaits() {}\n";
        assert_eq!(doubled(&[(&file, source)]), []);
    }

    #[test]
    fn a_test_in_a_string_shares_no_name() {
        let file = of_target("A.swift");
        let source = "@Test func itWaits() {}\nlet a = \"@Test func itWaits() {}\"\n";
        assert_eq!(doubled(&[(&file, source)]), []);
    }

    #[test]
    fn a_function_that_is_no_test_may_have_the_name_of_a_test() {
        let (first, second) = (of_target("A.swift"), of_target("B.swift"));
        let files = [
            (first.as_str(), "@Test func itWaits() {}\n"),
            (second.as_str(), "private func itWaits() {}\n"),
        ];
        assert_eq!(doubled(&files), []);
    }

    #[test]
    fn two_tests_of_two_names_pass() {
        let file = of_target("A.swift");
        let source = "@Test func itWaits() {}\n@Test func itWaitsLonger() {}\n";
        assert_eq!(doubled(&[(&file, source)]), []);
    }

    #[test]
    fn two_targets_may_each_hold_a_test_of_one_name() {
        let files = [
            ("p/Tests/T/A.swift", "@Test func itWaits() {}\n"),
            ("p/Tests/U/A.swift", "@Test func itWaits() {}\n"),
        ];
        assert_eq!(doubled(&files), []);
    }

    #[test]
    fn the_targets_of_one_name_of_two_packages_are_two_targets() {
        let files = [
            ("p/Tests/T/A.swift", "@Test func itWaits() {}\n"),
            ("q/Tests/T/A.swift", "@Test func itWaits() {}\n"),
        ];
        assert_eq!(doubled(&files), []);
    }

    #[test]
    fn a_file_in_a_directory_of_a_target_is_of_that_target() {
        let files = [
            ("p/Tests/T/A.swift", "@Test func itWaits() {}\n"),
            ("p/Tests/T/Live/B.swift", "@Test func itWaits() {}\n"),
        ];
        assert_eq!(doubled(&files), [("p/Tests/T/Live/B.swift".to_owned(), 1)]);
    }

    #[test]
    fn a_file_directly_under_the_tests_directory_is_of_no_target() {
        let files = [
            ("p/Tests/A.swift", "@Test func itWaits() {}\n"),
            ("p/Tests/B.swift", "@Test func itWaits() {}\n"),
        ];
        assert_eq!(doubled(&files), []);
    }

    #[test]
    fn a_file_under_no_tests_directory_is_of_no_target() {
        let files = [
            ("p/Sources/T/A.swift", "@Test func itWaits() {}\n"),
            ("p/Sources/T/B.swift", "@Test func itWaits() {}\n"),
        ];
        assert_eq!(doubled(&files), []);
    }

    #[test]
    fn a_file_that_is_no_swift_holds_no_test() {
        let files = [
            ("p/Tests/T/A.swift", "@Test func itWaits() {}\n"),
            ("p/Tests/T/B.md", "@Test func itWaits() {}\n"),
        ];
        assert_eq!(doubled(&files), []);
    }

    #[test]
    fn each_later_test_of_a_name_names_the_first_in_the_order_of_the_paths() {
        let files = [
            ("p/Tests/T/C.swift", "@Test func itWaits() {}\n"),
            ("p/Tests/T/B.swift", "\n@Test func itWaits() {}\n"),
            ("p/Tests/T/A.swift", "\n\n@Test func itWaits() {}\n"),
        ];
        let found: Vec<(String, bool)> = duplicate_tests(files)
            .into_iter()
            .map(|finding| {
                let first = finding.message.contains("at `p/Tests/T/A.swift:3`;");
                (finding.path, first)
            })
            .collect();
        assert_eq!(
            found,
            [
                ("p/Tests/T/B.swift".to_owned(), true),
                ("p/Tests/T/C.swift".to_owned(), true),
            ]
        );
    }

    #[test]
    fn two_tests_of_one_name_in_two_types_are_refused() {
        let file = of_target("A.swift");
        let source = "struct One {\n    @Test func itWaits() {}\n}\n\
                      struct Two {\n    @Test func itWaits() {}\n}\n";
        assert_eq!(doubled(&[(&file, source)]), [(file.clone(), 5)]);
    }

    /// What the rule of a preference suite says of a breach.
    const SUITE_MESSAGE: &str = "a preference suite named by anything but the literal \
        `\"irisd-test\"`: keep the values in memory (`MemoryValues`), since a suite named per \
        run leaves a file and a descriptor of the preferences daemon at each run \
        (`docs/research/15-apple-clients.md` §9.6)";

    #[test]
    fn a_suite_of_the_fixed_name_passes() {
        assert_eq!(
            rules("let a = UserDefaults(suiteName: \"irisd-test\")\n"),
            []
        );
    }

    #[test]
    fn a_suite_named_by_a_variable_is_refused() {
        let found = check("a.swift", "let a = UserDefaults(suiteName: name)\n", None);
        assert_eq!(
            found,
            [Finding::new(
                Rule::PreferenceSuite,
                "a.swift",
                1,
                SUITE_MESSAGE
            )]
        );
    }

    #[test]
    fn a_suite_named_with_an_interpolation_is_refused() {
        let source = "let a = UserDefaults(suiteName: \"irisd-test-\\(UUID())\")\n";
        assert_eq!(rules(source), [Rule::PreferenceSuite]);
    }

    #[test]
    fn a_suite_of_another_name_is_refused() {
        assert_eq!(
            rules("let a = UserDefaults(suiteName: \"other\")\n"),
            [Rule::PreferenceSuite]
        );
    }

    #[test]
    fn a_suite_whose_name_only_starts_with_the_fixed_name_is_refused() {
        assert_eq!(
            rules("let a = UserDefaults(suiteName: \"irisd-test-x\")\n"),
            [Rule::PreferenceSuite]
        );
    }

    #[test]
    fn a_suite_named_by_the_fixed_name_joined_to_another_is_refused() {
        let source = "let a = UserDefaults(suiteName: \"irisd-test\" + name)\n";
        assert_eq!(rules(source), [Rule::PreferenceSuite]);
    }

    #[test]
    fn a_suite_named_by_a_raw_string_is_refused() {
        let source = "let a = UserDefaults(suiteName: #\"irisd-test\"#)\n";
        assert_eq!(rules(source), [Rule::PreferenceSuite]);
    }

    #[test]
    fn a_suite_named_nil_is_refused() {
        assert_eq!(
            rules("let a = UserDefaults(suiteName: nil)\n"),
            [Rule::PreferenceSuite]
        );
    }

    #[test]
    fn a_suite_made_through_init_is_refused() {
        assert_eq!(
            rules("let a = UserDefaults.init(suiteName: name)\n"),
            [Rule::PreferenceSuite]
        );
    }

    #[test]
    fn a_suite_made_through_init_without_its_type_is_refused() {
        let source = "let a: UserDefaults? = .init(suiteName: name)\n";
        assert_eq!(rules(source), [Rule::PreferenceSuite]);
    }

    #[test]
    fn a_suite_of_the_fixed_name_made_through_init_passes() {
        let source = "let a: UserDefaults? = .init(suiteName: \"irisd-test\")\n";
        assert_eq!(rules(source), []);
    }

    #[test]
    fn a_reference_to_the_initializer_of_a_suite_is_refused() {
        let source = "let all = names.map(UserDefaults.init(suiteName:))\n";
        assert_eq!(rules(source), [Rule::PreferenceSuite]);
    }

    #[test]
    fn a_declaration_whose_first_label_is_that_of_a_suite_is_refused() {
        assert_eq!(
            rules("init(suiteName: String) {}\n"),
            [Rule::PreferenceSuite]
        );
    }

    #[test]
    fn a_declaration_with_a_second_name_after_the_label_of_a_suite_is_refused() {
        assert_eq!(
            rules("init(suiteName name: String) {}\n"),
            [Rule::PreferenceSuite]
        );
    }

    #[test]
    fn a_function_declared_with_a_second_name_after_the_label_of_a_suite_is_refused() {
        let source = "func store(\n    suiteName   name: String\n) -> UserDefaults? { nil }\n";
        let found = check("a.swift", source, None);
        let lines: Vec<(usize, Rule)> = found
            .iter()
            .map(|finding| (finding.line, finding.rule))
            .collect();
        assert_eq!(lines, [(2, Rule::PreferenceSuite)]);
    }

    #[test]
    fn a_declaration_whose_second_name_is_an_underscore_is_refused() {
        assert_eq!(
            rules("init(suiteName _: String) {}\n"),
            [Rule::PreferenceSuite]
        );
    }

    #[test]
    fn a_second_name_after_a_label_that_only_starts_with_that_of_a_suite_names_none() {
        assert_eq!(rules("init(suiteNames names: [String]) {}\n"), []);
    }

    #[test]
    fn a_second_name_after_a_label_that_is_not_the_first_names_none() {
        assert_eq!(rules("init(kind: Kind, suiteName name: String) {}\n"), []);
    }

    #[test]
    fn a_first_argument_of_the_name_of_the_label_without_a_colon_names_none() {
        assert_eq!(rules("let a = store(suiteName ?? other)\n"), []);
    }

    #[test]
    fn a_suite_named_after_a_line_break_is_refused() {
        let source = "let a = UserDefaults(\n    suiteName: name\n)\n";
        let found = check("a.swift", source, None);
        let lines: Vec<(usize, Rule)> = found
            .iter()
            .map(|finding| (finding.line, finding.rule))
            .collect();
        assert_eq!(lines, [(2, Rule::PreferenceSuite)]);
    }

    #[test]
    fn a_suite_of_the_fixed_name_after_a_line_break_passes() {
        let source = "let a = UserDefaults(\n    suiteName: \"irisd-test\"\n)\n";
        assert_eq!(rules(source), []);
    }

    #[test]
    fn a_suite_named_after_a_comment_is_refused() {
        let source = "let a = UserDefaults( /* one */ suiteName /* two */ : name)\n";
        assert_eq!(rules(source), [Rule::PreferenceSuite]);
    }

    #[test]
    fn a_suite_in_a_doc_comment_is_no_finding() {
        let source = "/// Never `UserDefaults(suiteName: name)`.\nlet a = 1\n";
        assert_eq!(rules(source), []);
    }

    #[test]
    fn a_suite_in_a_plain_comment_is_no_finding() {
        assert_eq!(rules("// let a = UserDefaults(suiteName: name)\n"), []);
    }

    #[test]
    fn a_suite_in_a_string_is_no_finding() {
        assert_eq!(rules("let a = \"UserDefaults(suiteName: name)\"\n"), []);
    }

    #[test]
    fn a_label_of_a_suite_that_is_not_the_first_names_none() {
        assert_eq!(rules("let a = store(kind, suiteName: name)\n"), []);
    }

    #[test]
    fn a_label_that_only_starts_with_the_label_of_a_suite_names_none() {
        assert_eq!(rules("let a = store(suiteNames: [name])\n"), []);
    }

    #[test]
    fn a_label_that_only_ends_with_the_label_of_a_suite_names_none() {
        assert_eq!(rules("let a = store(aSuiteName: name)\n"), []);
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
