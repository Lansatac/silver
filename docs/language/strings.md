# Strings

A `String` is an immutable sequence of UTF-8 bytes. It's a distinct type, not an array, so `"a" == [97]` doesn't type-check. A string may contain a NUL byte.

## Literals

String literals are written `"..."` on one line. The escapes are `\n`, `\r`, `\t`, `\0`, `\"`, `\\`, `\{` and `\}`, and `\u{...}` with one to six hex digits naming a Unicode scalar value, which is written as its UTF-8 bytes: `"\u{1b}[31m"` starts with the escape character, and `"caf\u{e9}"` is `"café"`. A surrogate (`D800` to `DFFF`) or anything above `10FFFF` is an error, as is any other escape.

### Raw strings

A raw string is written `r"..."`, with the `r` right before the quote. Its text is exactly what's between the quotes: a backslash and a brace are ordinary characters, so there are no escapes and no holes.

```silver
re(r"[0-9]{3}")              // the pattern [0-9]{3}
re(r"\d+\.\d+")              // the pattern \d+\.\d+
val path = r"C:\Users\me"
```

For text that holds a `"`, put the same number of `#` after the `r` and after the closing quote: the string ends at the first `"` followed by that many `#`.

```silver
r#"say "hi""#                // say "hi"
r##"a "# isn't the end"##    // a "# isn't the end
```

A raw string ends on the line it starts, like any `"..."`. To put a value into one, join the strings: `re(r"^" ~ escape(name) ~ r"\d+")`.

### Multi-line strings

A multi-line string starts with `"""` at the end of a line and ends with `"""` on a line of its own. Its text is the lines between them. The whitespace before the closing `"""` is removed from the start of every line, so the text can be indented with the code around it:

```silver
def usage(): String {
    """
    Usage: tally [options] <file>
      -v    say what's being counted
    """
}
// usage() is "Usage: tally [options] <file>\n  -v    say what's being counted"
```

- The line break after the opening `"""` and the one before the closing `"""` aren't part of the text. For text that ends with a line break, leave an empty line before the closing `"""`.
- Every line that isn't blank has to start with exactly the closing line's whitespace, tabs and spaces alike, or it's an error. A blank line can be shorter, and is empty in the text.
- A line break in the source is `\n` in the text, whether the file uses `\n` or `\r\n`.
- Space at the end of a line is kept.
- Escapes and holes work as in `"..."`, and a hole stays on one line. A `"` needs no escape; `\"""` is three quotes rather than the end.

`r"""` is the raw form, with neither escapes nor holes, and takes `#` the same way (`r#"""` ... `"""#`) for text that holds `"""`:

```silver
val source = r"""
    def area(s: Shape): Float => 1.0
    interface Drawn { def draw(x: Self): Unit }
    test "area" { }

    """
```

## Interpolation

Every string interpolates. `{expr}` holds one expression, of any type.

```silver
val message = "{count} of {total} done"
```

`{}` is an error. A literal brace is `\{`. A lone `}` outside a hole is literal text. A hole may contain a nested string.

There's no format-specifier syntax. Formatting is done by functions: `"{round(x, 2)}"`.

## Operators

`~` concatenates two strings and `~=` appends to a `mutable val`, with the same behaviour and complexity as [arrays](arrays.md).

`<`, `<=`, `>` and `>=` compare by bytes, which is code point order for valid UTF-8. Locale-aware collation is left to libraries.

## Characters

A `Char` is one Unicode scalar value: any code point except a surrogate. It's a fixed size, whatever the character, while the same character takes one to four bytes inside a string.

```silver
val letter = 'é'
val smile = '\u{1f600}'
```

A character literal is written `'...'` and holds exactly one character, or one of the escapes `\n`, `\r`, `\t`, `\0`, `\'`, `\\` and `\u{...}`. A brace or a `"` needs no escape.

- `==`, `!=` and the ordering operators compare the values, and a literal can be a `match` pattern.
- A `Char` prints as its character, in `print`, in a hole and through `String(c)`.
- `Int(c)` and `UInt32(c)` give its value. A narrower integer type converts too, and panics when the value doesn't fit, as it does for a number. `toChar(n)` in `std.char` goes the other way and returns `Char?`, since not every number is a scalar value.
- There's no arithmetic on a `Char`, and `~` doesn't take one: write `s ~ String(c)` or use a hole.

A `Char` isn't always what a reader sees as one character. `"é"` can be one `Char` or two (a letter and a combining accent), and many emoji are several. Those units are grapheme clusters, which are left to libraries.

## Stepping through a string

A string is a range of `Char`, from either end.

```silver
next("café")          // Some(('c', "afé"))
next("")              // None
nextBack("café")      // Some(('é', "caf"))

for c in "café" {
    print(c)
}
```

`next` returns the first character and the rest of the string, which shares the original's bytes. `nextBack` returns the last character and the string before it, which is how [`reverse` and `last`](../stdlib/range.md#stepping-from-the-back) step a string from its end.

A string has no `length` and no indexing. No single unit is privileged for measuring, and no linear-time operation hides behind constant-time syntax. `bytes(s): [UInt8]` is the other view, in constant time, and it has both.

## Cutting a string

A string is taken apart by value, not by offset: no function takes a position and cuts a string there, so a piece always begins and ends between characters, and indexing can't be done naively, by bytes or by recounting from the start on every step. A String is still a range of characters, so a range function can count them: `"héllo".indexOf('l')` is `Some(2)`, and `enumerate()` numbers them. The count says where something is; cutting the string still goes by value. [`std.string`](../stdlib/string.md) has the functions that ask about a string, cut it and parse it, and [`std.char`](../stdlib/char.md) the questions about a character.

## Validity

Every `String` is valid UTF-8. A literal can't be anything else, and bytes that arrive from outside are checked where they enter:

- `decode(bytes)` returns `String?`, `None` when the bytes aren't UTF-8.
- `read()` reports input that isn't UTF-8 as an error.

## Conversions

`String(x)` formats a value of any type, as `print` would.

Operations that can fail return an option under their own names, and aren't spelled as conversions: `decode(bytes)` returns `String?`, `parseInt(s)` returns `Int?`, `parseFloat(s)` returns `Float?`, `parseBool(s)` returns `Bool?` (all three in [`std.string`](../stdlib/string.md)) and `toChar(n)` returns `Char?`.

## Input

`read()` returns the next line of input without its `\n` or `\r\n`, or `None` at the end of input. Its type is `String? ! NotUtf8 | InputFailed`, with the errors of [`IoError`](errors.md#ioerror).

```silver
def main(): Unit ! IoError {
    while val line = read()? {
        print("[{line}]")
    }
}
```

- A final line needs no ending, and an empty line is `Some("")`.
- A line that isn't UTF-8 is `NotUtf8`. It's consumed, so the next `read()` goes on after it.

`read()` is the short form of `read(stdin)`. [Standard streams](programs.md#standard-streams) has the rest: all of the input at once, a count of bytes, and input that isn't text.

## Open questions

None for strings themselves: see [`std.string`](../stdlib/string.md#open-questions) and [`std.char`](../stdlib/char.md#open-questions).

## Current implementation

- Everything above is available on both backends, except as listed here.
- [Raw strings](#raw-strings) and [multi-line strings](#multi-line-strings) are built, in both lexers (`syntax/lexer.d` and `compiler/syntax/lexer.ag`), which read each as it's described and agree on it. A raw string and a raw multi-line string are each one token, and a `"""` string is a token for its opening, one for each line's text, escape and hole, one for each line break and one for its closing, with the closing line's indentation already left out; the parser puts them together into the same `String` or interpolated string that `"..."` makes, so neither backend knows the forms exist and they work wherever a string does, in a constant too.
- A syntax error in one of them is `AG0001` like any other, with a message that says which rule broke: an unterminated raw string (it ends on its line) or multi-line string, a closing `"""` that isn't on a line of its own, and a line that doesn't start with the closing line's whitespace. The error covers the string from where it went wrong to its end, so what follows is read again from there.
- A `"""` (with its `r` and `#`s) opens a multi-line string only when nothing but spaces and tabs follow it on its line, and never inside a hole. Anywhere else it's read as the one-line string it would be without the rule: `r#"""#` is the text `"` and `r#"""x"#` is `""x`.
- A line whose indentation is as long as the closing line's but differs from it in tabs and spaces is told so, rather than that it lacks the indentation.
