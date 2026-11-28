/// Writes conformance/tests/shared-type-properties.ag and its .expected: the properties that
/// docs/language/types.md gives expressions with no type of their own, over calls of generic
/// functions, as cases found by asking the compiler which of them type:
///
///     rdmd conformance/tools/shared_type_suite.d <silverc>
///
/// - Wrapping: where `val v: X = e` types, so do `id(e)`, `id(id(e))`, `(e)` and `{ e }` in its
///   place, with the same value, and likewise for `val v = e`.
/// - Order: `two(a, b)` types exactly when `two(b, a)` does, with the same two values.
/// - An expected type never refuses what fits by itself: where `val t = e` and then `val v: X = t`
///   type, so does `val v: X = e`.
///
/// A case that breaks one is listed and nothing is written. The generated program compiles only
/// while the cases still type, and prints any whose values differ.
///
/// Every case is also checked, and the generated program run, with the parts that hold a lambda
/// asked for their own types first (`SILVER_LAMBDA_PARTS_FIRST`) rather than last, as the
/// compiler does: an order of trying that mustn't change a type, a value or a diagnostic. A case
/// that it changes is listed and nothing is written.
module shared_type_suite;

import std.algorithm : canFind, map;
import std.array : array, join, replace;
import std.conv : to;
import std.file : mkdirRecurse, tempDir, write;
import std.format : format;
import std.path : buildNormalizedPath, buildPath, dirName;
import std.process : execute;
import std.regex : matchAll, regex;
import std.stdio : stderr, writeln;

immutable declarations = `type W = :Int | :String

def id<T>(x: T): T => x
def two<T>(a: T, b: T): [T] => [a, b]
def opt<T>(x: T, fallback: T?): T? => Some(x)
def head<T>(xs: [T]): T? => if xs.length() > 0 => Some(xs[0]) else None
def pick<T>(x: T, xs: [T]): [T] => [x] ~ xs
def ap<T>(x: T, f: (T) -> T): T => f(x)
def folded<T, A>(xs: [T], seed: A, f: (A, T) -> A): A => xs.fold(seed, f)
def lookup(x: Int): Int? => if x > 1 => Some(x) else None
`;

/// What every case can name.
immutable locals = ["val n = 5", "val o: Int? = Some(6)", "val small: UInt8 = 7", "val half = 2.5", "val ints = [1, 2]"];

immutable expressions = [
    "1", "2.5", "None", "n", "o", "small", "Some(1)", "Some(n)", "[1, 2]", "[]",
    "id(1)", "id(n)", "id(o)", "id(None)", "id(Some(1))", "id([1, 2])", `id(Error("x"))`,
    "opt(1, None)", "opt(n, None)", "opt(small, Some(1))", "head(ints)", "head([1, 2])",
    "two(1, 2)", "two(n, n)", "two(n, 1)", "two(1, 2.5)", "two(n, None)", "two(n, o)", "two(Some(1), None)",
    "pick(1, [2])", "pick(1.5, [2])", "pick(n, ints)", "pick(o, [n])",
    "ap(1, y => y + 1)", "ap(n, y => y + 1)",
    "folded(ints, 0, (a, x) => a + x)", "folded(ints, 0, (a, x) => lookup(x))",
    "id(opt(1, None))", "two(opt(1, None), n)", "head(two(n, n))",
    "two(ap(1, y => y + 1), 2.5)", "two(ap(1, y => y + 1), None)", "two(ap(n, y => y), o)", "pick(ap(1, y => y), [2.5])",
];

immutable types = [
    "Int", "UInt8", "Float", "Int?", "UInt8?", "(Int?)?", "W", "W?", "Int ! String", "Int? ! String",
    "[Int]", "[UInt8]", "[Float]", "[Int?]", "[Int]?", "[Int?]?",
];

immutable wrappers = ["id(%s)", "id(id(%s))", "(%s)", "{ %s }"];

immutable arguments = [
    "1", "2.5", "None", "n", "o", "small", "half", "Some(1)", "Some(n)", "id(1)", "id(n)", "id(None)",
    "opt(1, None)", "opt(n, None)", "head(ints)", "ap(1, y => y + 1)", "ap(2.5, y => y)", "ap(Some(1), y => y)",
    "ap(small, y => y)",
];

/// What the compiler said, where asking the parts that hold a lambda first differs from asking
/// them last.
string[] reordered;

/// Runs `silverc` on `path` both ways, noting a difference in `reordered`, and gives the usual run.
auto bothOrders(string silverc, string path, string what)
{
    auto run = execute([silverc, path]);
    auto other = execute([silverc, path], ["SILVER_LAMBDA_PARTS_FIRST": "1"]);
    if (other.status != run.status || other.output != run.output)
    {
        reordered ~= format("%s, asking the parts that hold a lambda last:\n%s\nand first:\n%s", what, run.output, other.output);
    }
    return run;
}

/// Whether each of `bodies` types, each as the body of a function of its own, by one run of the
/// compiler: a body is on one line, so an error's line says whose it is.
bool[] typed(string silverc, string[] bodies)
{
    auto source = declarations ~ "\n";
    auto head = source.count('\n') + 1;
    foreach (i, body; bodies) source ~= format("def case%s(): Unit { %s; %s }\n", i, locals.join("; "), body);
    source ~= "def main(): Unit {}\n";
    auto directory = buildPath(tempDir, "silver-shared-type-suite");
    mkdirRecurse(directory);
    auto path = buildPath(directory, "cases.ag");
    write(path, source);
    auto run = bothOrders(silverc, path, format("the cases from `%s`", bodies.length > 0 ? bodies[0] : ""));
    auto fine = new bool[bodies.length];
    fine[] = true;
    foreach (found; run.output.matchAll(regex(`\((\d+),\d+\): Error`)))
    {
        auto line = found[1].to!size_t;
        if (line < head || line >= head + bodies.length) throw new Exception("An error outside the cases:\n" ~ run.output);
        fine[line - head] = false;
    }
    if (run.status != 0 && !fine.canFind(false)) throw new Exception("The compiler failed:\n" ~ run.output);
    return fine;
}

/// `text` inside a Silver string literal.
string label(string text) => text.replace(`"`, `\"`).replace("{", `\{`).replace("}", `\}`);

size_t count(string text, char c)
{
    size_t n;
    foreach (ch; text) if (ch == c) n++;
    return n;
}

int main(string[] args)
{
    if (args.length != 2)
    {
        stderr.writeln("usage: rdmd conformance/tools/shared_type_suite.d <silverc>");
        return 2;
    }
    auto silverc = args[1];
    string[] broken;
    string[] wrapping, alone, order, never;

    // Wrapping, where a type is expected.
    string[] bodies;
    foreach (type; types) foreach (e; expressions) bodies ~= format("val v: %s = %s", type, e);
    auto bases = typed(silverc, bodies);
    string[] wrapped;
    foreach (i, body; bodies)
    {
        if (!bases[i]) continue;
        auto type = types[i / expressions.length], e = expressions[i % expressions.length];
        foreach (wrapper; wrappers) wrapped ~= format("val v: %s = %s", type, format(wrapper, e));
    }
    auto holds = typed(silverc, wrapped);
    size_t at;
    foreach (i, body; bodies)
    {
        if (!bases[i]) continue;
        auto type = types[i / expressions.length], e = expressions[i % expressions.length];
        foreach (wrapper; wrappers)
        {
            auto inside = format(wrapper, e);
            if (!holds[at++]) broken ~= format("wrapping: `val v: %s = %s` types and `val v: %s = %s` doesn't", type, e, type, inside);
            else wrapping ~= format("{ val v: %s = %s; val w: %s = %s; checked = checked + same(\"%s as %s\", \"{v}\", \"{w}\") }",
                type, e, type, inside, label(inside), type);
        }
    }

    // Wrapping, with nothing expected.
    bodies = expressions.map!(e => format("val v = %s", e)).array;
    bases = typed(silverc, bodies);
    wrapped = null;
    foreach (i, e; expressions)
    {
        if (bases[i]) foreach (wrapper; wrappers) wrapped ~= format("val v = %s", format(wrapper, e));
    }
    holds = typed(silverc, wrapped);
    at = 0;
    foreach (i, e; expressions)
    {
        if (!bases[i]) continue;
        foreach (wrapper; wrappers)
        {
            auto inside = format(wrapper, e);
            if (!holds[at++]) broken ~= format("wrapping: `val v = %s` types and `val v = %s` doesn't", e, inside);
            else alone ~= format("{ val v = %s; val w = %s; checked = checked + same(\"%s\", \"{v}\", \"{w}\") }",
                e, inside, label(inside));
        }
    }

    // Order.
    bodies = null;
    foreach (i, a; arguments) foreach (b; arguments[i + 1 .. $]) bodies ~= [format("val v = two(%s, %s)", a, b), format("val v = two(%s, %s)", b, a)];
    holds = typed(silverc, bodies);
    at = 0;
    foreach (i, a; arguments) foreach (b; arguments[i + 1 .. $])
    {
        auto forward = holds[at++], backward = holds[at++];
        if (forward != backward) broken ~= format("order: `two(%s, %s)` %s and `two(%s, %s)` %s", a, b,
            forward ? "types" : "doesn't type", b, a, backward ? "types" : "doesn't");
        else if (forward) order ~= format("{ val v = two(%s, %s); val w = two(%s, %s); checked = checked + same(\"two(%s, %s)\", \"{v[0]} {v[1]}\", \"{w[1]} {w[0]}\") }",
            a, b, b, a, a, b);
    }

    // An expected type never refuses what fits by itself.
    bodies = null;
    foreach (type; types) foreach (e; expressions) bodies ~= format("val t = %s; val v: %s = t", e, type);
    bases = typed(silverc, bodies);
    string[] direct;
    foreach (i, body; bodies)
    {
        if (bases[i]) direct ~= format("val v: %s = %s", types[i / expressions.length], expressions[i % expressions.length]);
    }
    holds = typed(silverc, direct);
    foreach (i, body; direct)
    {
        if (!holds[i]) broken ~= format("never refuses: `%s` doesn't type, and it does by way of `val t`", body);
        else never ~= format("{ %s; checked = checked + 1 }", body);
    }

    if (broken.length == 0 && reordered.length == 0)
    {
        // The generated program's values, both ways.
        auto path = buildPath(tempDir, "silver-shared-type-suite", "generated.ag");
        write(path, generated(wrapping, alone, order, never));
        bothOrders(silverc, path, "the generated program");
    }
    if (reordered.length > 0)
    {
        foreach (line; reordered) stderr.writeln(line);
        stderr.writefln("%s runs differ with the parts that hold a lambda asked first; nothing was written", reordered.length);
        return 1;
    }
    if (broken.length > 0)
    {
        foreach (line; broken) stderr.writeln(line);
        stderr.writefln("%s cases break a property; nothing was written", broken.length);
        return 1;
    }

    auto tests = buildNormalizedPath(dirName(__FILE_FULL_PATH__), "..", "tests");
    write(buildPath(tests, "shared-type-properties.ag"), generated(wrapping, alone, order, never));
    write(buildPath(tests, "shared-type-properties.expected", ), format(
        "wrapped where a type is expected: %s\nwrapped with nothing expected: %s\nin either order: %s\n"
        ~ "fits where a type is expected as it does by itself: %s\n", wrapping.length, alone.length, order.length, never.length));
    writeln(format("%s wrapped where a type is expected, %s with nothing expected, %s in either order, %s that fit by themselves",
        wrapping.length, alone.length, order.length, never.length));
    return 0;
}

/// The program that checks the cases' values.
string generated(string[] wrapping, string[] alone, string[] order, string[] never)
{
    auto source = "// Generated by conformance/tools/shared_type_suite.d, which says what each part checks. Don't edit it:\n"
        ~ "// change the cases there and run it again.\n" ~ declarations ~ `
def same(what: String, value: String, wrapped: String): Int {
    if value != wrapped { printl("{what}: {value}, but {wrapped}") }
    1
}
`;
    string[] calls;
    void part(string name, string title, string[] checks)
    {
        // A function for every forty, so none is too long to read an error in.
        foreach (chunk; 0 .. (checks.length + 39) / 40)
        {
            auto from = chunk * 40, to = from + 40 > checks.length ? checks.length : from + 40;
            source ~= format("\ndef %s%s(): Int {\n    %s\n    mutable val checked = 0\n    %s\n    checked\n}\n", name, chunk,
                locals.join("\n    "), checks[from .. to].join("\n    "));
            calls ~= format("%s%s()", name, chunk);
        }
        source ~= format("\ndef %s(): Unit {\n    printl(\"%s: {%s}\")\n}\n", name, title,
            calls.length == 0 ? "0" : calls.join(" + "));
        calls = null;
    }
    part("wrapping", "wrapped where a type is expected", wrapping);
    part("alone", "wrapped with nothing expected", alone);
    part("order", "in either order", order);
    part("never", "fits where a type is expected as it does by itself", never);
    source ~= "\ndef main(): Unit {\n    wrapping()\n    alone()\n    order()\n    never()\n}\n";
    return source;
}
