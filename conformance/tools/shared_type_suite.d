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
///   type, so does `val v: X = e`, unless `e` holds a lambda that leaves a parameter's type
///   unwritten, which refuses no type that parameter takes: `val v: W = ap(1, y => y + 1)` is an
///   error.
/// - A form is its call: `[a, b]` types exactly when `two(a, b)` does, with the same value, and
///   likewise `if c => a else b` against `choose(c, a, b)`, and so does a lambda's `return a`,
///   in a statement before its value `b` or in an arm of the `if` that's its value, beside `b`
///   or beside `return b`; `["k": a, "j": b]` against `dict2("k", a, "j", b)` and `(a, b)`
///   against `tuple2(a, b)`, and `a == b` against `eqb(a, b)`, with nothing expected and where a
///   type is.
///
/// A case that breaks one is listed and nothing is written. The generated program compiles only
/// while the cases still type, and prints any whose values differ.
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
def chk<T>(x: T, f: (T) -> Bool): T => x
def choose<T>(c: Bool, a: T, b: T): T => if c => a else b
def dict2<K, V>(k1: K, v1: V, k2: K, v2: V): [K: V] => [k1: v1, k2: v2]
def tuple2<A, B>(a: A, b: B): (A, B) => (a, b)
def eqb<T>(a: T, b: T): Bool => a == b
`;

/// Whether `code` holds a lambda that leaves a parameter's type unwritten.
bool untypedLambda(string code)
{
    return !code.matchAll(regex(`(\(|, )[a-z]\w* =>|\([a-z]\w*, [a-z]\w*\) =>`)).empty;
}

/// What every case can name.
immutable locals = ["val n = 5", "val o: Int? = Some(6)", "val small: UInt8 = 7", "val half = 2.5", "val ints = [1, 2]",
    "val yes = n > 0", "val no = n < 0"];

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
    `two(ap(n, y => y), Error("x"))`, "two([ap(1, y => y)], [2.5])", "two(ap(1, y => y), id(2.5))",
    "chk(1, y => y > 0)", "chk(n, y => true)", "two(chk(1, y => y > 0), 2.5)", "two(chk(1, y => true), chk(2.5, z => true))",
    "two(chk(n, y => y > 0), None)", "two(chk(o, y => true), n)", "pick(chk(1, y => true), [2.5])",
    `two(chk(n, y => true), Error("x"))`, "two(chk(1, y => (y ?? 0) > 0), o)",
    "[1, 2.5]", "[n, None]", "[n, Some(1)]", "[small, 1]", `[n, Error("x")]`, "[[1], [2.5]]", "[ap(1, y => y), 2.5]",
    "if yes => 1 else 2.5", "if yes => n else None", "if yes => None else 1", `if yes => n else Error("x")`,
    "if yes => opt(1, None) else n", "if yes => chk(1, y => y > 0) else 2.5", "{ val k = n; if yes => k else None }",
    "Some(None)", "Some(id(1))", "(() => { if yes { return 1 }; 2.5 })()", "(() => { if yes { return None }; n })()",
];

immutable types = [
    "Int", "UInt8", "Float", "Int?", "UInt8?", "(Int?)?", "W", "W?", "Int ! String", "Int? ! String",
    "[Int]", "[UInt8]", "[Float]", "[Int?]", "[Int]?", "[Int?]?",
];

immutable wrappers = ["id(%s)", "id(id(%s))", "(%s)", "{ %s }", "if yes => %1$s else %1$s"];

/// A form and the call it's typed as, each of two parts, and the types each is tried against.
struct Form
{
    string name, form, call;
    string[] types;

    /// Whether the pair isn't tried: `==` refuses a bare `None` beside a value, which `eqb` takes.
    bool leavesOut(string a, string b) const => name == "equality" && (a == "None" || b == "None");
}

immutable forms = [
    Form("array", "[%s, %s]", "two(%s, %s)", ["[Int?]", "[Float]", "[UInt8]", "[Int? ! String]"]),
    Form("arms", "if yes => %s else %s", "choose(yes, %s, %s)", ["Int?", "Float", "UInt8", "(Int?)?", "Int ! String"]),
    Form("returns", "(() => { if yes { return %s }; %s })()", "choose(yes, %s, %s)", []),
    Form("a return in an arm", "(() => { if yes { return %s } else { %s } })()", "choose(yes, %s, %s)", []),
    Form("returns in both arms", "(() => { if yes { return %s } else { return %s } })()", "choose(yes, %s, %s)", []),
    Form("dictionary", `["k": %s, "j": %s]`, `dict2("k", %s, "j", %s)`, ["[String: Float]", "[String: Int?]"]),
    Form("tuple", "(%s, %s)", "tuple2(%s, %s)", ["(Int?, Float)", "(UInt8, Int?)"]),
    Form("equality", "%s == %s", "eqb(%s, %s)", []),
];

/// What the parts of a form are tried as, beside `arguments`.
immutable others = [`Error("x")`, "[1]", "[2.5]", "(1, 2.5)", "(2.5, 3)"];

immutable arguments = [
    "1", "2.5", "None", "n", "o", "small", "half", "Some(1)", "Some(n)", "id(1)", "id(n)", "id(None)",
    "opt(1, None)", "opt(n, None)", "head(ints)", "ap(1, y => y + 1)", "ap(2.5, y => y)", "ap(Some(1), y => y)",
    "ap(small, y => y)", "chk(1, y => y > 0)", "chk(2.5, y => y > 0.0)", "chk(small, y => true)", "chk(Some(1), y => true)",
    "chk(o, y => (y ?? 0) > 0)",
];

/// Whether each of `bodies` types, each as the body of a function of its own, by one run of the
/// compiler: a body is on one line, so an error's line says whose it is.
bool[] typed(string silverc, string[] bodies)
{
    // A few at a time, so no one program is too long to check.
    enum most = 1500;
    if (bodies.length > most) return typed(silverc, bodies[0 .. most]) ~ typed(silverc, bodies[most .. $]);
    auto source = declarations ~ "\n";
    auto head = source.count('\n') + 1;
    foreach (i, body; bodies) source ~= format("def case%s(): Unit { %s; %s }\n", i, locals.join("; "), body);
    source ~= "def main(): Unit {}\n";
    auto directory = buildPath(tempDir, "silver-shared-type-suite");
    mkdirRecurse(directory);
    auto path = buildPath(directory, "cases.ag");
    write(path, source);
    auto run = execute([silverc, path]);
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
    string[] wrapping, alone, order, never, formed;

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

    // Order, in an array and between arms.
    bodies = null;
    foreach (i, a; arguments) foreach (b; arguments[i + 1 .. $])
    {
        bodies ~= [format("val v = [%s, %s]", a, b), format("val v = [%s, %s]", b, a),
            format("val v = if yes => %s else %s", a, b), format("val v = if no => %s else %s", b, a)];
    }
    holds = typed(silverc, bodies);
    at = 0;
    foreach (i, a; arguments) foreach (b; arguments[i + 1 .. $])
    {
        auto forward = holds[at++], backward = holds[at++];
        if (forward != backward) broken ~= format("order: `[%s, %s]` %s and `[%s, %s]` %s", a, b,
            forward ? "types" : "doesn't type", b, a, backward ? "types" : "doesn't");
        else if (forward) order ~= format("{ val v = [%s, %s]; val w = [%s, %s]; checked = checked + same(\"[%s, %s]\", \"{v[0]} {v[1]}\", \"{w[1]} {w[0]}\") }",
            a, b, b, a, label(a), label(b));
        forward = holds[at++], backward = holds[at++];
        if (forward != backward) broken ~= format("order: `if yes => %s else %s` %s and with the arms the other way it %s", a, b,
            forward ? "types" : "doesn't type", backward ? "types" : "doesn't");
        else if (forward) order ~= format("{ val v = if yes => %s else %s; val w = if no => %s else %s; checked = checked + same(\"if yes => %s else %s\", \"{v}\", \"{w}\") }",
            a, b, b, a, label(a), label(b));
    }

    // A form is its call.
    auto parts = arguments ~ others;
    bodies = null;
    foreach (f; forms) foreach (type; "" ~ f.types) foreach (i, a; parts) foreach (b; parts[i + 1 .. $])
    {
        if (f.leavesOut(a, b)) continue;
        auto binding = type.length == 0 ? "val v" : "val v: " ~ type;
        bodies ~= [format("%s = %s", binding, format(f.call, a, b)), format("%s = %s", binding, format(f.form, a, b))];
    }
    holds = typed(silverc, bodies);
    at = 0;
    foreach (f; forms) foreach (type; "" ~ f.types) foreach (i, a; parts) foreach (j, b; parts[i + 1 .. $])
    {
        if (f.leavesOut(a, b)) continue;
        auto binding = type.length == 0 ? "" : ": " ~ type;
        auto call = format(f.call, a, b), form = format(f.form, a, b);
        auto asCall = holds[at++], asForm = holds[at++];
        if (asCall != asForm) broken ~= format("a form is its call: `val v%s = %s` %s and `val v%s = %s` %s", binding, call,
            asCall ? "types" : "doesn't type", binding, form, asForm ? "types" : "doesn't");
        // Every pair with nothing expected is in the program, and a few of those where a type is.
        else if (asCall && (type.length == 0 || i < 6 && j < 6))
            formed ~= format("{ val v%s = %s; val w%s = %s; checked = checked + same(\"%s%s\", \"{v}\", \"{w}\") }",
                binding, call, binding, form, label(form), type.length == 0 ? "" : " as " ~ type);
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
        if (!holds[i] && !untypedLambda(body)) broken ~= format("never refuses: `%s` doesn't type, and it does by way of `val t`", body);
        else if (holds[i]) never ~= format("{ %s; checked = checked + 1 }", body);
    }

    if (broken.length > 0)
    {
        foreach (line; broken) stderr.writeln(line);
        stderr.writefln("%s cases break a property; nothing was written", broken.length);
        return 1;
    }

    auto tests = buildNormalizedPath(dirName(__FILE_FULL_PATH__), "..", "tests");
    write(buildPath(tests, "shared-type-properties.ag"), generated(wrapping, alone, order, never, formed));
    write(buildPath(tests, "shared-type-properties.expected", ), format(
        "wrapped where a type is expected: %s\nwrapped with nothing expected: %s\nin either order: %s\n"
        ~ "fits where a type is expected as it does by itself: %s\na form as its call: %s\n", wrapping.length, alone.length,
        order.length, never.length, formed.length));
    writeln(format("%s wrapped where a type is expected, %s with nothing expected, %s in either order, %s that fit by themselves, "
        ~ "%s forms as their calls", wrapping.length, alone.length, order.length, never.length, formed.length));
    return 0;
}

/// The program that checks the cases' values.
string generated(string[] wrapping, string[] alone, string[] order, string[] never, string[] formed)
{
    auto source = "// Generated by conformance/tools/shared_type_suite.d, which says what each part checks. Don't edit it:\n"
        ~ "// change the cases there and run it again.\nimport range_support\n\n" ~ declarations ~ `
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
    part("formed", "a form as its call", formed);
    source ~= "\ndef main(): Unit {\n    wrapping()\n    alone()\n    order()\n    never()\n    formed()\n}\n";
    return source;
}
