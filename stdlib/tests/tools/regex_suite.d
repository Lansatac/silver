/// Writes stdlib/tests/regex_suite.ag from the test data of Rust's regex
/// (github.com/rust-lang/regex, its testdata/ directory):
///
///     rdmd stdlib/tests/tools/regex_suite.d <regex checkout>
///
/// Each case is a pattern and a haystack with the matches Rust finds, as byte spans, and the
/// generated test writes them as the text before, of and after each match and each group's text
/// (None for a group that took no part). A case with `compiles = false` must be refused by
/// `regex`. What std.regex has no way to say is left out and counted by reason in the file's
/// header: `skip` below decides, from the case alone. `departures` lists the cases that run and
/// differ on purpose, with why; each is written as a test that they still differ.
module regex_suite;

import std.algorithm : canFind, endsWith, map, sort, startsWith;
import std.array : appender, array, join, split;
import std.conv : to;
import std.format : format;
import std.stdio : stderr;
import std.string : indexOf, strip;
import std.uni : isAlpha;
import suites;

/// Cases that run and differ from Rust on purpose, by their name (the file's, a slash, the case's),
/// with the reason.
immutable string[string] departures;

shared static this()
{
    immutable ascii = `\d, \w and \b are ASCII only, since Unicode's tables aren't built yet`;
    immutable folding = "(?i) folds only the ASCII letters until Unicode's case folding is built";
    string[string] d;
    foreach (name; ["anchored/word-boundary-unicode-01", "no-unicode/word-unicode", "no-unicode/decimal-unicode",
        "unicode/wb-100", "unicode/wb-300", "unicode/perl1", "unicode/perl4", "word-boundary/unicode3", "word-boundary/unicode4"])
        d[name] = ascii;
    foreach (name; ["no-unicode/case3", "unicode/literal4"]) d[name] = folding;
    d["regex-lite/perl-class-space"] = `\s is Unicode white space, as isWhitespace has it, in every mode`;
    d["expensive/regression-many-repeat-no-stack-overflow"] = "a counted repetition above 1000 is an error";
    departures = cast(immutable) d;
}

// ---- A reader for the TOML these files use ----

struct Val
{
    enum Kind { str, integer, boolean, array, table }
    Kind kind;
    string text;
    long number;
    Val[] items;
    Val[string] fields;
}

struct Reader
{
    string s;
    size_t i;

    void skipSpace(bool newlines)
    {
        while (i < s.length)
        {
            if (s[i] == ' ' || s[i] == '\t' || s[i] == '\r' || (newlines && s[i] == '\n')) i++;
            else if (newlines && s[i] == '#') while (i < s.length && s[i] != '\n') i++;
            else break;
        }
    }

    bool lookingAt(string t) => s[i .. $].startsWith(t);

    Val value()
    {
        Val v;
        if (lookingAt(`'''`) || lookingAt(`"""`))
        {
            immutable q = s[i .. i + 3];
            i += 3;
            if (s[i] == '\n') i++;
            auto start = i;
            while (!lookingAt(q)) i++;
            v.kind = Val.Kind.str;
            v.text = q[0] == '\'' ? s[start .. i] : basic(s[start .. i]);
            i += 3;
        }
        else if (s[i] == '\'')
        {
            auto start = ++i;
            while (s[i] != '\'') i++;
            v.kind = Val.Kind.str;
            v.text = s[start .. i++];
        }
        else if (s[i] == '"')
        {
            auto start = ++i;
            while (s[i] != '"')
            {
                if (s[i] == '\\') i++;
                i++;
            }
            v.kind = Val.Kind.str;
            v.text = basic(s[start .. i++]);
        }
        else if (s[i] == '[')
        {
            i++;
            v.kind = Val.Kind.array;
            for (;;)
            {
                skipSpace(true);
                if (s[i] == ']') { i++; break; }
                v.items ~= value();
                skipSpace(true);
                if (s[i] == ',') i++;
            }
        }
        else if (s[i] == '{')
        {
            i++;
            v.kind = Val.Kind.table;
            for (;;)
            {
                skipSpace(true);
                if (s[i] == '}') { i++; break; }
                auto key = ident();
                skipSpace(false);
                assert(s[i] == '=');
                i++;
                skipSpace(false);
                v.fields[key] = value();
                skipSpace(true);
                if (s[i] == ',') i++;
            }
        }
        else if (lookingAt("true") || lookingAt("false"))
        {
            v.kind = Val.Kind.boolean;
            v.number = lookingAt("true");
            i += v.number ? 4 : 5;
        }
        else
        {
            auto start = i;
            while (i < s.length && (s[i] == '-' || s[i] == '_' || (s[i] >= '0' && s[i] <= '9'))) i++;
            v.kind = Val.Kind.integer;
            v.number = s[start .. i].to!long;
        }
        return v;
    }

    string ident()
    {
        auto start = i;
        while (i < s.length && (s[i] == '-' || s[i] == '_' || (s[i] >= '0' && s[i] <= '9') || (s[i] >= 'a' && s[i] <= 'z') || (s[i] >= 'A' && s[i] <= 'Z'))) i++;
        return s[start .. i];
    }
}

/// A TOML basic string's escapes.
string basic(string t)
{
    auto out_ = appender!string;
    for (size_t i = 0; i < t.length; i++)
    {
        if (t[i] != '\\') { out_ ~= t[i]; continue; }
        i++;
        switch (t[i])
        {
            case 'n': out_ ~= '\n'; break;
            case 't': out_ ~= '\t'; break;
            case 'r': out_ ~= '\r'; break;
            case 'b': out_ ~= '\b'; break;
            case 'f': out_ ~= '\f'; break;
            case '"': out_ ~= '"'; break;
            case '\\': out_ ~= '\\'; break;
            case 'u': out_ ~= to!string(cast(dchar) t[i + 1 .. i + 5].to!uint(16)); i += 4; break;
            case 'U': out_ ~= to!string(cast(dchar) t[i + 1 .. i + 9].to!uint(16)); i += 8; break;
            case '\n':
                while (i + 1 < t.length && (t[i + 1] == ' ' || t[i + 1] == '\t' || t[i + 1] == '\n')) i++;
                break;
            default: throw new Exception("TOML escape \\" ~ t[i]);
        }
    }
    return out_[];
}

struct Case
{
    string file;
    string name;
    Val[string] fields;
}

Case[] readCases(string file, string text)
{
    Case[] cases;
    auto r = Reader(text);
    for (;;)
    {
        r.skipSpace(true);
        if (r.i >= text.length) break;
        if (r.lookingAt("[[test]]"))
        {
            r.i += 8;
            cases ~= Case(file);
            continue;
        }
        auto key = r.ident();
        r.skipSpace(false);
        assert(key.length && r.s[r.i] == '=', "unexpected " ~ r.s[r.i .. r.i + 20]);
        r.i++;
        r.skipSpace(false);
        cases[$ - 1].fields[key] = r.value();
    }
    foreach (ref c; cases) c.name = c.fields["name"].text;
    return cases;
}

// ---- Deciding what a case needs ----

/// The haystack of a case with `unescape = true`, as bytes.
immutable(ubyte)[] unescaped(string t)
{
    ubyte[] out_;
    for (size_t i = 0; i < t.length; i++)
    {
        if (t[i] != '\\') { out_ ~= cast(ubyte) t[i]; continue; }
        i++;
        switch (t[i])
        {
            case 'n': out_ ~= '\n'; break;
            case 't': out_ ~= '\t'; break;
            case 'r': out_ ~= '\r'; break;
            case '\\': out_ ~= '\\'; break;
            case '\'': out_ ~= '\''; break;
            case '"': out_ ~= '"'; break;
            case 'x': out_ ~= cast(ubyte) t[i + 1 .. i + 3].to!uint(16); i += 2; break;
            default: throw new Exception("unescape \\" ~ t[i]);
        }
    }
    return cast(immutable) out_;
}

bool ascii(const(char)[] t)
{
    foreach (c; t) if (c >= 0x80) return false;
    return true;
}

/// POSIX classes as the ranges that write them in a class.
immutable string[string] posix;

shared static this()
{
    posix = [
        "alpha": "a-zA-Z", "digit": "0-9", "alnum": "0-9A-Za-z", "upper": "A-Z", "lower": "a-z",
        "word": "0-9A-Za-z_", "space": `\t\n\u{b}\u{c}\r `, "blank": `\t `, "punct": `!-/:-@\[-\u{60}{-~`,
        "xdigit": "0-9A-Fa-f", "cntrl": `\u{0}-\u{1f}\u{7f}`, "print": ` -~`, "graph": `!-~`, "ascii": `\u{0}-\u{7f}`,
    ];
}

/// The pattern as std.regex writes it, or null with `reason` set when it can't be written.
string rewrite(string p, bool unicode, bool asciiText, ref string reason)
{
    bool byteMode = !unicode;
    bool swap;
    auto out_ = appender!string;
    bool inClass;
    size_t i = 0;
    while (i < p.length)
    {
        immutable c = p[i];
        if (c == '\\')
        {
            if (i + 1 >= p.length) { out_ ~= c; i++; continue; }
            immutable n = p[i + 1];
            if (n == 'x')
            {
                string digits;
                size_t used;
                if (i + 2 < p.length && p[i + 2] == '{')
                {
                    auto close = p.indexOf('}', i);
                    digits = p[i + 3 .. close];
                    used = close + 1 - i;
                }
                else
                {
                    digits = p[i + 2 .. i + 4];
                    used = 4;
                }
                immutable value = digits.strip.to!uint(16);
                if (byteMode && value >= 0x80) { reason = "byte escapes"; return null; }
                out_ ~= format!`\u{%x}`(value);
                i += used;
                continue;
            }
            if (n == 'a') { out_ ~= `\u{7}`; i += 2; continue; }
            if (n == 'f') { out_ ~= `\u{c}`; i += 2; continue; }
            if (n == 'v') { out_ ~= `\u{b}`; i += 2; continue; }
            if (n == 'p' || n == 'P') { reason = `\p classes`; return null; }
            if (n == 'X' || n == 'Q' || n == 'C') { reason = "syntax std.regex doesn't have"; return null; }
            if ((n == 'b' || n == 'B') && i + 2 < p.length && p[i + 2] == '{') { reason = `\b{...} boundaries`; return null; }
            if (n == '<' || n == '>') { reason = `\< and \> boundaries`; return null; }
            out_ ~= c;
            out_ ~= n;
            i += 2;
            continue;
        }
        if (inClass)
        {
            if (c == '[')
            {
                if (i + 1 < p.length && p[i + 1] == ':')
                {
                    auto close = p.indexOf(":]", i + 2);
                    auto ranges = close < 0 ? null : p[i + 2 .. close] in posix;
                    if (ranges is null) { reason = "POSIX classes"; return null; }
                    out_ ~= *ranges;
                    i = close + 2;
                    continue;
                }
                if (i + 1 < p.length && (p[i + 1] == '[' || p[i + 1] == '^' || p[i + 1] == '\\')) { reason = "class set operations"; return null; }
            }
            if ((c == '&' || c == '~') && i + 1 < p.length && p[i + 1] == c) { reason = "class set operations"; return null; }
            if (c == '-' && i + 1 < p.length && p[i + 1] == '-') { reason = "class set operations"; return null; }
            if (c == ']') inClass = false;
            out_ ~= c;
            i++;
            continue;
        }
        if (c == '[' && p[i .. $].startsWith("[[:^"))
        {
            auto close = p.indexOf(":]]", i);
            auto ranges = close < 0 ? null : p[i + 4 .. close] in posix;
            if (ranges is null) { reason = "POSIX classes"; return null; }
            out_ ~= "[^" ~ *ranges ~ "]";
            i = close + 3;
            continue;
        }
        if (c == '[')
        {
            inClass = true;
            out_ ~= c;
            i++;
            if (i < p.length && p[i] == '^') { out_ ~= '^'; i++; }
            if (i < p.length && p[i] == ']') { out_ ~= `\]`; i++; }
            continue;
        }
        if (c == '(' && p[i .. $].startsWith("(?P<"))
        {
            out_ ~= "(?<";
            i += 4;
            continue;
        }
        if (c == '(' && p[i .. $].startsWith("(?P=")) { reason = "named backreferences"; return null; }
        if (c == '(' && i + 1 < p.length && p[i + 1] == '?')
        {
            size_t j = i + 2;
            while (j < p.length && (isAlpha(p[j]) || p[j] == '-')) j++;
            immutable flags = p[i + 2 .. j];
            if (j < p.length && (p[j] == ')' || p[j] == ':') && flags.length)
            {
                if (flags.canFind('R')) { reason = "flag R (CRLF mode)"; return null; }
                if (p[j] == ':' && flags.canFind('U')) { reason = "flag U on a group"; return null; }
                string on, off;
                bool negative;
                foreach (f; flags)
                {
                    if (f == '-') { negative = true; continue; }
                    if (!"imsxuU".canFind(f)) { reason = "unknown flags"; return null; }
                    if (f == 'U') { swap = !negative; continue; }
                    if (f == 'u')
                    {
                        if (negative) byteMode = true;
                        if (negative && !asciiText) { reason = "byte mode on non-ASCII text"; return null; }
                        continue;
                    }
                    (negative ? off : on) ~= f;
                }
                immutable kept = on ~ (off.length ? "-" ~ off : "");
                if (kept.length) out_ ~= "(?" ~ kept ~ p[j];
                else if (p[j] == ':') out_ ~= "(?:";
                i = j + 1;
                continue;
            }
        }
        if (swap && (c == '*' || c == '+' || c == '?' || c == '{') && !(c == '?' && i > 0 && p[i - 1] == '('))
        {
            size_t end = i + 1;
            if (c == '{')
            {
                auto close = p.indexOf('}', i);
                if (close < 0) { out_ ~= c; i++; continue; }
                end = close + 1;
            }
            out_ ~= p[i .. end];
            if (end < p.length && p[end] == '?') end++;
            else out_ ~= '?';
            i = end;
            continue;
        }
        out_ ~= c;
        i++;
    }
    return out_[];
}

string spanText(const(ubyte)[] hay, long a, long b) => cast(string) hay[a .. b].idup;

string maybeText(const(ubyte)[] hay, Val span)
{
    if (span.items.length == 0) return "None";
    return "Some(" ~ silverString(spanText(hay, span.items[0].number, span.items[1].number)) ~ ")";
}

int main(string[] args)
{
    if (args.length != 2)
    {
        stderr.writeln("usage: rdmd stdlib/tests/tools/regex_suite.d <regex checkout>");
        return 2;
    }
    auto c = committed(args[1]);
    string[] paths;
    foreach (path, _; c.files)
        if (path.startsWith("testdata/") && path.endsWith(".toml")) paths ~= path;
    paths.sort();

    size_t[string] skipped;
    size_t total, written, departed;
    string[] body_;
    bool[string] seen;
    foreach (path; paths)
    {
        auto file = path["testdata/".length .. $ - ".toml".length];
        foreach (kase; readCases(file, cast(string) c.files[path]))
        {
            total++;
            auto f = kase.fields;
            string reason;
            T opt(T)(string key, T dflt)
            {
                auto p = key in f;
                if (p is null) return dflt;
                static if (is(T == bool)) return p.number != 0;
                else static if (is(T == string)) return p.text;
                else return dflt;
            }
            immutable searchKind = opt("search-kind", "leftmost");
            immutable matchKind = opt("match-kind", "leftmost-first");
            immutable unicode = opt("unicode", true);
            immutable utf8Mode = opt("utf8", true);
            immutable compiles = opt("compiles", true);
            immutable anchored = opt("anchored", false);
            immutable limit = ("match-limit" in f) !is null;
            immutable unescape = opt("unescape", false);
            if (f["regex"].kind == Val.Kind.array) reason = "regex sets";
            else if (searchKind != "leftmost") reason = "search-kind " ~ searchKind;
            else if (matchKind != "leftmost-first") reason = "match-kind " ~ matchKind;
            else if ("bounds" in f) reason = "bounds";
            else if ("line-terminator" in f) reason = "line-terminator";
            if (reason)
            {
                skipped[reason]++;
                continue;
            }
            immutable(ubyte)[] hay = unescape ? unescaped(f["haystack"].text) : cast(immutable(ubyte)[]) f["haystack"].text;
            auto pattern = f["regex"].text;
            if (utf8(hay) is null) reason = "haystack that isn't UTF-8";
            else if ((!utf8Mode || !unicode) && (!ascii(cast(string) hay) || !ascii(pattern))) reason = "byte mode on non-ASCII text";
            string rewritten;
            if (!reason) rewritten = rewrite(pattern, unicode && utf8Mode, ascii(cast(string) hay) && ascii(pattern), reason);
            if (reason)
            {
                skipped[reason]++;
                continue;
            }
            if (opt("case-insensitive", false)) rewritten = "(?i)" ~ rewritten;
            auto matches = f["matches"].items;
            if (limit && matches.length > 1) matches = matches[0 .. 1];
            if (anchored && compiles)
            {
                if (matches.length > 1)
                {
                    skipped["anchored with more than one match"]++;
                    continue;
                }
                rewritten = `\A(?:` ~ rewritten ~ ")";
            }

            auto name = file ~ "/" ~ kase.name;
            if (name in seen)
            {
                size_t n = 2;
                while (name ~ "-" ~ n.to!string in seen) n++;
                name ~= "-" ~ n.to!string;
            }
            seen[name] = true;

            string expression;
            if (!compiles)
            {
                expression = "refuses(" ~ silverString(rewritten) ~ ")";
            }
            else
            {
                string[] spans, groups;
                bool anyGroups;
                foreach (m; matches)
                {
                    // A match is [start, end], or the list of its groups' spans, the first the match's.
                    bool withGroups = m.items.length > 0 && m.items[0].kind == Val.Kind.array;
                    auto whole = withGroups ? m.items[0] : m;
                    immutable s = whole.items[0].number;
                    immutable e = whole.items[1].number;
                    spans ~= "[" ~ [silverString(spanText(hay, 0, s)), silverString(spanText(hay, s, e)), silverString(spanText(hay, e, hay.length))].join(", ") ~ "]";
                    if (withGroups)
                    {
                        anyGroups = true;
                        groups ~= "[" ~ m.items.map!(g => maybeText(hay, g)).join(", ") ~ "]";
                    }
                    else groups ~= "[]";
                }
                expression = "found(" ~ silverString(rewritten) ~ ", " ~ silverString(cast(string) hay) ~ ", ["
                    ~ spans.join(", ") ~ "], [" ~ (anyGroups ? groups.join(", ") : "") ~ "], " ~ (limit ? "true" : "false") ~ ")";
            }
            auto departure = name in departures;
            if (departure) departed++;
            body_ ~= `test "` ~ name ~ `" {`;
            if (departure) body_ ~= "    // Departs from Rust: " ~ *departure;
            body_ ~= "    expect(" ~ (departure ? "!" : "") ~ expression ~ ")";
            body_ ~= "}";
            body_ ~= "";
            written++;
        }
    }
    string[] out_ = [
        "// Generated by regex_suite.d from Rust's regex at " ~ c.commit ~ ", its testdata/. Don't edit it by hand.",
        "//",
        "// " ~ total.to!string ~ " cases: " ~ written.to!string ~ " here, " ~ departed.to!string ~ " of which differ on purpose and are tests that they still do.",
        "// Left out, by reason:",
    ];
    string[] reasons = skipped.keys;
    reasons.sort!((a, b) => skipped[a] != skipped[b] ? skipped[a] > skipped[b] : a < b);
    foreach (r; reasons) out_ ~= "//   " ~ skipped[r].to!string ~ " " ~ r;
    out_ ~= "//";
    out_ ~= licenseComment(c.files["LICENSE-MIT"]);
    out_ ~= helpers.split('\n');
    out_ ~= body_;
    writeSuite(__FILE_FULL_PATH__, "regex_suite.ag", out_, written);
    return 0;
}

immutable helpers = q"SILVER

import std.regex
import std.range
import std.string

// What a search finds: each match's text before, of and after, in `spans`, and when `groups` isn't
// empty, every group's text. With `first`, only the first match is looked at.
def found(pattern: String, haystack: String, spans: [[String]], groups: [[String?]], first: Bool): Bool {
    match regex(pattern) {
        Ok(re) => compare(re, haystack, spans, groups, first)
        Error(_) => false
    }
}

def compare(re: Regex, haystack: String, spans: [[String]], groups: [[String?]], first: Bool): Bool {
    val all: [Match] = if first => (if val m = haystack.find(re) => [m] else []) else haystack.findAll(re).array()
    if length(all) != length(spans) {
        return false
    }
    for i in 0..length(all) {
        val m = all[i]
        if [m.before, m.text, m.after] != spans[i] {
            return false
        }
        if length(groups) > 0 && m.groups.texts != groups[i] {
            return false
        }
    }
    true
}

def refuses(pattern: String): Bool => match regex(pattern) {
    Ok(_) => false
    Error(_) => true
}
SILVER";
