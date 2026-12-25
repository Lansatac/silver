# std.regex

Searching text for a pattern, cutting it at matches and replacing them. A pattern is compiled once into a `Regex`, and every search with it takes time in proportion to the text it reads, whatever the pattern.

```silver
import std.regex

def main(): Unit ! RegexError {
    val date = regex("(?<y>[0-9]+)-(?<m>[0-9]+)-(?<d>[0-9]+)")?

    print("due 2026-12-05".contains(date))          // true
    print("2026-12-05".matches(date))               // true: the whole text
    if val m = "due 2026-12-05 noon".find(date) {
        print(m.text)                               // 2026-12-05
        print(m.before)                             // due
        print(m["y"])                               // Some(2026)
    }
    val words = regex(r"[a-z]+")?
    print("one two  three".findAll(words).map(m => m.text).array())   // [one, two, three]
    print("a1b22c".split(regex("[0-9]+")?))         // [a, b, c]
    print("x=1, y=2".replace(regex("(.)=(.)")?, m => "{m[2]!}={m[1]!}"))   // 1=x, 2=y
}
```

A pattern is a `String`, so in a plain `"..."` Silver's own escapes and holes apply first: `regex("[0-9]{3}")` is the pattern `[0-9]3`, since `{3}` is a hole, and a backslash for the pattern is written `\\`. Write a pattern as a [raw string](../language/strings.md#raw-strings), which has neither: `regex(r"[0-9]{3}")` is `[0-9]{3}`, and `r"\d+\.\d+"` is `\d+\.\d+`. A pattern that holds a `"` takes `#`s, `r#"say "hi""#`, and one that spans lines, with the `x` flag so that it can carry comments, can be a [multi-line string](../language/strings.md#multi-line-strings).

## Compiling a pattern

`regex(pattern): Regex ! RegexError` compiles a pattern. `RegexError(message, column)` says what's wrong and where, with the column counted in characters from 1, and prints as `5: unclosed group`.

- A `Regex` is a value like any other: it can be copied, compared and kept, and prints as its pattern. Two are equal when their patterns are.
- A pattern too large once compiled is an error, as are a counted repetition above 1000 and groups nested more than 512 deep.
- `escape(text)` is a pattern that matches `text` and nothing else: `escape("1+1")` is `1\+1`. It's for a pattern without `x`, since it leaves white space as it is, which `x` would ignore.

## Patterns

The syntax is the common Perl-style one, as Go, RE2 and Rust's regex write it.

| | |
| --- | --- |
| `a`, `é` | That character. A character that means something below is matched as itself after a `\`: `\.`, `\*`, `\\` |
| `.` | Any character but `\n`; any character at all under `s` |
| `[abc]`, `[a-z]`, `[^a-z]` | One character in the class, or not in it. `]`, `\`, `^` and `-` are written with a `\` where they'd mean something |
| `\d`, `\w`, `\s` | A digit `0`–`9`; a word character `0`–`9`, `A`–`Z`, `a`–`z`, `_`; white space, as [`isWhitespace`](char.md) means it. They can be used inside a class |
| `\D`, `\W`, `\S` | Any character the lower-case form doesn't match |
| `\n`, `\r`, `\t`, `\0`, `\u{e9}` | A character by its escape, as in a Silver string |
| `xy`, `x\|y` | `x` then `y`; `x` or else `y` |
| `x*`, `x+`, `x?` | Zero or more, one or more, zero or one |
| `x{n}`, `x{n,}`, `x{n,m}` | Exactly `n`, at least `n`, from `n` to `m` |
| `x*?`, `x+?`, `x??`, `x{n,m}?` | The same, preferring fewer |
| `(x)` | A group, numbered from 1 by its opening parenthesis |
| `(?<name>x)` | A group with a name, numbered too |
| `(?:x)` | A group that captures nothing |
| `^`, `$` | The start and end of the text; of a line too under `m` |
| `\A`, `\z` | The start and end of the text, under any flags |
| `\b`, `\B` | A word boundary, by `\w`, and anywhere that isn't one |
| `(?ims)`, `(?i-s:x)` | Flags, from here to the end of the group, or for `x` alone |

The flags are `i` (case doesn't matter), `m` (`^` and `$` match at lines), `s` (`.` matches `\n`) and `x` (white space in the pattern is ignored and `#` starts a comment, except in a class or after a `\`). They're only written in the pattern: `regex` takes no options.

A `\` before a letter or digit with no meaning above is an error, and so is a `{` that doesn't start a repetition. Backreferences (`\1`, `\k<name>`), lookaround (`(?=x)`, `(?!x)`, `(?<=x)`, `(?<!x)`), atomic groups (`(?>x)`) and possessive repetition (`x*+`) are errors.

- A `\` before a character with no meaning that isn't a letter or digit is that character when it's ASCII punctuation or a space, and an error otherwise.
- A `]` first in a class, after any `^`, is the character, so `[]a]` is `]` or `a`. A `-` first or last in a class, or after a range, is the character too. A `[:` in a class is an error, kept for classes such as `[:alpha:]`; a `[` on its own is the character.
- A repetition straight after another is an error, as `a**` or `a{2}{3}`: write a group around the first, as `(?:a*)*`. Only `?` can follow one, to prefer fewer.

## Characters

A pattern matches characters, never part of one. `.` and a class each take one whole `Char`, so every match begins and ends between characters and every piece the library returns is a whole `String`.

```silver
"é".matches(regex(".")!)              // true: one Char, two bytes
"e\u{301}".matches(regex("é")!)       // false: two Chars, a letter and a combining accent
"e\u{301}".matches(regex("..")!)      // true
```

Characters compare by value, as `==` on strings does, with no normalization: `é` written as one character and as two are different text, here as everywhere. `.` is one character, which isn't always what a reader sees as one.

Under `i`, a letter matches its other case. That's Unicode's simple case folding, so `(?i)é` matches `É` and `(?i)k` matches `K` and the Kelvin sign.

## Which match

A search finds the match that starts first in the text. Of the matches starting there, it takes the one the pattern prefers: the left side of `|` before the right, and as many repetitions as fit before fewer, or as few before more for the `?` forms.

```silver
"abc".find(regex("a|ab")!)!.text     // a
"abc".find(regex("ab|a")!)!.text     // ab
"aaa".find(regex("a+?")!)!.text      // a
```

This is the rule Perl and backtracking engines follow, so a match starts and ends where it would there, with three exceptions. A repetition whose body can match nothing doesn't stop at the first empty time through: it goes on to the body's other choices, so `(?:a|b??)*` finds `ab` in `ab` where Perl finds `a`. A group in a repetition whose last time through matched nothing can hold the text of an earlier time, as `a(\s*)+` on `a\n` gives `\n` for the group where Perl gives `""`. And `$` without `m` is only the end of the text, never before a final `\n`.

## Asking and finding

- `contains(text, re)` is whether `re` matches anywhere in `text`, and `matches(text, re)` whether it matches the whole of it.
- `find(text, re): Match?` is the first match.
- `findAll(text, re)` is a [range](../language/ranges.md) of every match, left to right, none overlapping. After a match the next search starts where it ended, and an empty match there isn't one: it starts one character later. So `"axb".findAll(regex("x*")!)` gives `""` before the `a`, `"x"`, and `""` at the end, and `"axb".replace(regex("x*")!, "-")` is `"-a-b-"`.

## A match

A `Match` is text, never a position, as everywhere a string is [cut](../language/strings.md#cutting-a-string):

- `m.text` is what matched; `m.before` is the text before it, and `m.after` the text after it, so `m.before ~ m.text ~ m.after` is the text searched. Each shares the searched text's bytes.
- `m[n]` is group `n`'s text and `m[name]` the named group's, each a `String?`: `None` when the group took no part in the match. `m[0]` is `Some(m.text)`. In a repetition, a group holds the text of the last repetition it took part in.
- A group number or name the pattern doesn't have panics, as an index out of range does: it's a property of the pattern, not of the text.

Searching `m.after` again searches new text: `^` and `\b` see its start as the start of a text, and nothing of what came before. `findAll` doesn't, since it goes on through the one text.

Where a match is in its text is found from `before`: its line is one more than the `\n`s in `m.before`.

## Cutting and replacing

- `splitOnce(text, re): (String, String)?` is the text before the first match and the text after it, or `None` when there is none.
- `split(text, re): [String]` is the pieces between matches. It agrees with [`std.string`'s `split`](string.md) wherever the pattern matches only a fixed string: `split(text, regex(escape(s))!)` is `split(text, s)` for every `s`. So an empty match at the start or the end of the text makes no piece, and `"aé".split(regex("")!)` is `["a", "é"]`.
- `replace(text, re, replacement)` replaces every match and `replaceFirst(text, re, replacement)` the first. `replacement` is a `String`, put in as it is, or a function `(Match) -> String`. When the function can fail, so can the call, and the first error ends it. There's no template language: `$1` is a dollar sign and a one, and a group goes in through a function and a hole, `m => "{m[1]!}"`.

`std.string` has `replace` and `replaceFirst` for a fixed string too.

## Open questions

- An engine that also takes backreferences and lookaround, chosen for each pattern so that one without them still runs in linear time, and a way for a program that takes patterns from outside to refuse them. Until then they're errors.
- A `Regex` as a [constant](../language/compile-time.md), so it's compiled while the program is and a bad pattern is a compile error. Nothing in `std.regex` needs to change for it.
- A pattern given as a value parameter, compiled into code of its own rather than tables.
- Unicode classes (`\p{Letter}`), grapheme clusters (`\X`), and Unicode `\d` and `\w`, which need Unicode's tables.
- A group as a `Match`, with its own `before` and `after`, for cutting around a group.
- A search that goes on from a match, with what came before it in view.
- Matching an array of bytes, for data that isn't text.
- Group names and the number of groups, asked of a `Regex`.

## Current implementation

- Everything above is built, in plain Silver in `stdlib/std/regex.ag`, with its tests in `regex.test.ag`, except that `(?i)` folds only the ASCII letters: `(?i)é` doesn't match `É` yet, nor `(?i)k` the Kelvin sign. What a `Regex` and a `Match` hold is declared in `std.internal.regex`, since a public type's fields have to be public types.
- `regex` parses the pattern into a tree and compiles the tree to a program over the text's UTF-8 bytes, each set of characters becoming the byte ranges that encode it. A pattern too large is one that compiles to more than 100,000 instructions.
- A Pike VM runs the program: every way the pattern could be matching is a thread at one of its instructions, and the threads step through the text together, so a search reads each byte once, with at most one thread for each instruction. There's no faster engine yet, such as a scan for a literal or a DFA: compiled with `-O`, finding every `[0-9]+-[0-9]+` in a megabyte of text takes about 140 ms. A search makes thread lists the size of the program, once for a whole `split` or `replace`, but once for each match of `findAll`, whose range is a value that can't keep them, so `findAll` with a large pattern and many matches is slower than it need be.
- The tests are written by hand, and `stdlib/tests/regex_suite.ag` holds the library to the test data of Rust's regex, generated as the JSON and TOML suites are from theirs: 735 of its 1,207 cases (the rest use syntax or an API std.regex doesn't have, counted by reason in the file), 13 of which differ on purpose (ASCII-only `\d`, `\w` and `\b`, `(?i)` folding ASCII only, Unicode `\s`, a repetition above 1000) and are tests that they still do.
