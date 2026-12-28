/// Tests of errors: the lists of them, what a function that can fail returns and fails with, the
/// operators that take a call's error, and what's rejected.
module silver.sema.error_tests;

version (unittest):

import silver.ast : DiagnosticCode;
import silver.sema.check_tests : shouldDeclareType, shouldHaveType, shouldPromoteTo;
import silver.sema.resolution_tests;

private enum declarations = `
type Negative
type Overflow
type Empty
type ParseError = Blank | BadDigit(at: Int)
type Missing(key: String)
type ConfigError = :ParseError | :Missing
def parse(text: String): Int ! ParseError => 1
def factorial(n: Int): Int ! Negative | Overflow => 1
def lookup(key: String): String? => None
`;

private Analyzed analyzedErrors(string body, string functions = "")
{
    return analyzed(declarations ~ functions ~ "def main(): Unit {\n" ~ body ~ "\n}");
}

/// `functions` beside the declarations, in a program that does nothing.
private Analyzed analyzedFunctions(string functions)
{
    return analyzed(declarations ~ functions ~ "\ndef main(): Unit => ()");
}

@("a function that can fail returns a value of its type, and fails with one of its errors")
unittest
{
    auto a = analyzedErrors("val j = (c: Bool) => if c => 1 else fail Empty", `def a(): Int ! Empty => 1
def c(): Int ! Empty => fail Empty
def d(): UInt8 ! Empty => 255
def e(): Int ! ParseError | Missing => fail Missing("k")
def f(): Int ! ConfigError => fail Missing("k")
def g(): Int ! ParseError | Missing => fail Blank
def h(): Int? ! Empty => None
def i(): [Int] ! Empty => []
`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("(c: Bool) => if c => 1 else fail Empty", "(Bool) -> Int ! Empty");
    analyzedFunctions("def x(): UInt8 ! Empty => 300").shouldReport(DiagnosticCode.LiteralOutOfRange, At("300", 1));
    analyzedFunctions("def x(): Int ! Empty => fail Negative").shouldReport(DiagnosticCode.TypeMismatch, At("Negative", 3));
    analyzedFunctions(`def x(): Int ! Empty => "a"`).shouldReport(DiagnosticCode.TypeMismatch, At(`"a"`, 1));
    analyzedFunctions("def x(): Int ! Empty => Empty").shouldReport(DiagnosticCode.TypeMismatch, At("Empty", 3));
    analyzedFunctions(`def x(): Int ! ParseError => fail Missing("k")`)
        .shouldReport(DiagnosticCode.TypeMismatch, At(`Missing("k")`, 1));
}

@("an error list names declared types, each once, in any order")
unittest
{
    auto a = analyzedFunctions(`def x(): Int ! Negative | Overflow => factorial(1)?
def y(): Int ! Overflow | Negative => x()?`);
    a.shouldHaveNoDiagnostics();
    analyzed("type A\ndef f(): Int ! A | A => 1\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.InvalidErrorType, At("A", 3));
    analyzed("def f(): Int ! Typo => 1\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.UnknownType, At("Typo", 1));
    analyzed("def f(): Int ! Never => 1\ndef g(): Int => f()\ndef h(): Int ! Never | Int => fail f()\ndef main(): Unit => ()")
        .shouldHaveNoDiagnostics();
}

@("`?` widens the errors where each of them is listed, or a member of a listed sum")
unittest
{
    analyzedFunctions(`def a(): Int ! Negative | Overflow | Missing => factorial(1)?
def b(): Int ! ConfigError => parse("1")?
def c(): Int ! ParseError | Missing => parse("1")?
def d(): Int ! Blank => fail Blank
def e(): Int ! ParseError => d()?
def f(): Int ! ParseError | Negative => d()?`).shouldHaveNoDiagnostics();
    analyzedFunctions("def a(): Int ! Negative => factorial(1)?")
        .shouldReport(DiagnosticCode.InvalidPropagation, At("factorial(1)?", 1));
    analyzedFunctions(`def a(): Int ! Blank | BadDigit => parse("1")?`)
        .shouldReport(DiagnosticCode.InvalidPropagation, At(`parse("1")?`, 1));
    analyzedFunctions(`def a(): String ! ParseError => parse("1")?`)
        .shouldReport(DiagnosticCode.TypeMismatch, At(`parse("1")?`, 1));
}

@("postfix ? passes an error on to a function whose errors take it, and never to an option")
unittest
{
    analyzed(declarations ~ `def a(): Int ! ParseError | Missing => parse("1")? + 1
def b(): Int ! ConfigError => parse("1")?
def c(): Unit ! Negative | Overflow | Empty {
    _ = factorial(1)?
}
def main(): Unit => ()`).shouldHaveNoDiagnostics();
    analyzed(declarations ~ "def a(): Int ! Missing => parse(\"1\")?\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.InvalidPropagation, At(`parse("1")?`, 1));
    analyzed(declarations ~ "def a(): Int => parse(\"1\")?\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.InvalidPropagation, At(`parse("1")?`, 1));
    analyzed(declarations ~ "def a(): Int? => parse(\"1\")?\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.InvalidPropagation, At(`parse("1")?`, 1));
    analyzed(declarations ~ "def a(): String ! Missing => lookup(\"k\")?\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.InvalidPropagation, At(`lookup("k")?`, 1));
    analyzed(declarations ~ "def a(): String ! Missing => lookup(\"k\") ?? fail Missing(\"k\")\n"
        ~ "def b(): Int? => parse(\"1\") ?? { return None }\ndef main(): Unit => ()").shouldHaveNoDiagnostics();
}

@("a lambda's return type is inferred from its ?s, listing the errors they pass on")
unittest
{
    auto a = analyzedErrors(`val f = (t: String) => parse(t)? * 2
    val g = (n: Int) => if n > 0 => factorial(n)? else fail Negative
    val h = (t: String) => { val x = parse(t)?
        val y = parse(t)?
        x + y }`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType("(t: String) => parse(t)? * 2", "(String) -> Int ! ParseError");
    a.shouldHaveType("(n: Int) => if n > 0 => factorial(n)? else fail Negative", "(Int) -> Int ! Negative | Overflow");
    auto both = analyzedErrors(`val f = (t: String) => parse(t)? + factorial(1)?`);
    both.shouldHaveNoDiagnostics();
    both.shouldHaveType("(t: String) => parse(t)? + factorial(1)?", "(String) -> Int ! Negative | Overflow | ParseError");
    analyzedErrors(`val f = (k: String) => {
        val s = lookup(k)?
        parse(s)?
    }`)
        .shouldReport(DiagnosticCode.InvalidPropagation, At("lookup(k)?", 1));
    analyzedErrors(`val f = (k: String): Int ! ParseError | Negative => parse(k)? + factorial(1)? `)
        .shouldReport(DiagnosticCode.InvalidPropagation, At("factorial(1)?", 1));
}

@("branches with different errors list them together, when their values are the same type")
unittest
{
    auto a = analyzedErrors(`val both = (c: Bool) => if c => parse("1")? else factorial(1)?
    val bare = (c: Bool) => if c => parse("1")? else fail Negative`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("both", 1), "(Bool) -> Int ! Negative | Overflow | ParseError");
    a.shouldDeclareType(At("bare", 1), "(Bool) -> Int ! Negative | ParseError");
    analyzedErrors(`val wider = (c: Bool) => if c => lookup("k") ?? None else parse("1")!`)
        .shouldReport(DiagnosticCode.TypeMismatch, At(`lookup("k") ?? None`, 1));
}

@("a call that can fail can't be left unused, though _ drops it")
unittest
{
    analyzedErrors(`parse("1")`).shouldReport(DiagnosticCode.UnusedValue, At(`parse("1")`, 1));
    analyzedErrors(`if true {
        parse("1")
    }`).shouldReport(DiagnosticCode.UnusedValue, At(`parse("1")`, 1));
    analyzed(declarations ~ "def f(): Unit => parse(\"1\")\ndef main(): Unit => ()")
        .shouldReport(DiagnosticCode.UnusedValue, At(`parse("1")`, 1));
    analyzedErrors(`_ = parse("1")`).shouldHaveNoDiagnostics();
}

@("postfix ! takes the value of a call that can fail or an option")
unittest
{
    auto a = analyzedErrors(`val number = parse("1")!
    val text = lookup("k")!`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("number", 1), "Int");
    a.shouldDeclareType(At("text", 2), "String");
    analyzedErrors("val x = 1!").shouldReport(DiagnosticCode.InvalidOperand, At("1!", 1));
}

@("?? and if val take a call that can fail as they do an option, and while val refuses one")
unittest
{
    auto a = analyzedErrors(`val a = parse("1") ?? 0
    val b = parse("1") ?? None
    val c = if val n = parse("1") => n else 0`);
    a.shouldHaveNoDiagnostics();
    a.shouldHaveType(`parse("1") ?? 0`, "Int");
    a.shouldHaveType(`parse("1") ?? None`, "Int?");
    analyzedErrors(`while val n = parse("1") { }`).shouldReport(DiagnosticCode.UnhandledError, At(`parse("1")`, 1));
}

@("catch reaches through a sum the error list names, and must cover the errors")
unittest
{
    enum read = "def read(): Int ! ParseError | Missing => 1\n";
    analyzedErrors(`val a = factorial(1) catch {
        Negative => 0
        Overflow => 1
    }
    val b = read() catch {
        Blank => 0
        BadDigit(at) => at
        Missing(key) => 2
    }
    val c = read() catch {
        e: ParseError => 1
        m: Missing => 2
    }`, read).shouldHaveNoDiagnostics();
    analyzedErrors(`val a = factorial(1) catch {
        Negative => 0
    }`).shouldReport(DiagnosticCode.NonExhaustiveMatch, At("factorial(1)", 1));
    analyzedErrors(`val b = read() catch {
        Blank => 0
        Missing(key) => 2
    }`, read).shouldReport(DiagnosticCode.NonExhaustiveMatch, At("read()", 2));
    analyzedErrors(`val b = read() catch {
        e: ParseError => 0
        Blank => 1
        Missing(key) => 2
    }`, read).shouldReport(DiagnosticCode.UnreachableArm, At("Blank", 2));
    analyzedErrors(`val a = factorial(1) catch {
        Missing(k) => 0
        _ => 1
    }`).shouldReport(DiagnosticCode.PatternMismatch, At("Missing(k)", 1));
}

@("main may return Unit ! E")
unittest
{
    analyzed("type Missing\ndef main(): Unit ! Missing => ()").shouldHaveNoDiagnostics();
    analyzed("type Missing\ndef main(): Int ! Missing => 1")
        .shouldReport(DiagnosticCode.MainInvalidDefinition, At("main", 1));
}

@("a generic function binds the value and the errors of what it's given to call")
unittest
{
    auto a = analyzedErrors(`val unwrapped = valueOr(() => parse("1")?, 0)
    val reason = errorOf(() => factorial(1)?)
    val named = errorOf(() => parse("1")? + factorial(1)?)`, `def valueOr<T, E>(work: () -> T ! E, fallback: T): T => work() ?? fallback
def errorOf<T, E>(work: () -> T ! E): E? {
    _ = work() catch { e => return Some(e) }
    None
}
`);
    a.shouldHaveNoDiagnostics();
    a.shouldDeclareType(At("unwrapped", 1), "Int");
    a.shouldDeclareType(At("reason", 1), "(Negative | Overflow)?");
    a.shouldDeclareType(At("named", 1), "(Negative | Overflow | ParseError)?");
}

@("a plain value is the success, also where it's one of the errors")
unittest
{
    auto a = analyzedErrors("val same = () => echo()?", `type H2 = :Missing | :Int
def a(): H2 ! Missing => Missing("k")
def b(): H2 ! Missing => fail Missing("k")
def c(m: Missing): Missing ! ConfigError => m
def echo(): String ! String => "zero"
`);
    a.shouldHaveNoDiagnostics();
    a.shouldPromoteTo("Missing(\"k\")", 1, "H2");
    a.shouldDeclareType(At("same", 1), "() -> String ! String");
    analyzedFunctions("def a(m: Missing): Int ! Missing => m").shouldReport(DiagnosticCode.TypeMismatch, At("m", 2));
}

@("an error list can't list a type beside a sum that holds it, in either order, through an alias or in a sum's member")
unittest
{
    auto sums = "type Bad(n: Int)
type Empty
type ParseError = :Bad | :Empty
";
    analyzed(sums ~ "def f(): Int ! ParseError | Bad => 1
def main(): Unit => ()")
        .shouldReport(DiagnosticCode.InvalidErrorType, At("Bad", 3));
    analyzed(sums ~ "def f(): Int ! Bad | ParseError => 1
def main(): Unit => ()")
        .shouldReport(DiagnosticCode.InvalidErrorType, At("ParseError", 2));
    analyzed("type Bad(n: Int)
type Empty
alias F = () -> Int ! ParseError | Bad
type ParseError = :Bad | :Empty
def main(): Unit => ()")
        .shouldReport(DiagnosticCode.InvalidErrorType, At("Bad", 2));
    analyzed("type Bad(n: Int)
type Empty
type W = :String | :(() -> Int ! ParseError | Bad)
type ParseError = :Bad | :Empty
def main(): Unit => ()")
        .shouldReport(DiagnosticCode.InvalidErrorType, At("Bad", 2));
    analyzed(sums ~ "def f(): Int ! Empty | Bad => 1
def main(): Unit => ()").shouldHaveNoDiagnostics();
}

@("type checking a generic sum with an error list member that names the sum ends")
unittest
{
    // A list's named members are known without substituting the members that aren't named types,
    // so a list at an instance doesn't ask the instance's members again.
    analyzed(`type Bad(n: Int)
type Other(s: String)
type Box<E> = :Bad | :(() -> Int ! Box<E> | Other)
def pick<E, F>(c: Bool, x: () -> Int ! E, y: () -> Int ! F): Int ! E | F => if c => x()? else y()?
def a(): Int ! Box<Int> => fail Bad(1)
def b(): Int ! Bad => fail Bad(2)
def c(): Int ! Box<Int> => pick(true, a, b)?
def main(): Unit {
    val v: Box<Int> = Bad(1)
    print(v)
}`).shouldHaveNoDiagnostics();
}

@("type checking a generic sum with a named member whose type argument lists the sum ends")
unittest
{
    // The member is recorded as one of the sum's direct members, and substituting it at an instance
    // rebuilds its list, which asks the instance's direct members again.
    analyzed(`type Bad(n: Int)
type Other
type Holder<T>(v: T)
type Box<E> = :Bad | :Holder<() -> Int ! Box<E> | Other>
def main(): Unit {
    val b: Box<Int> = Bad(1)
    print(b)
}`).shouldHaveNoDiagnostics();
}

@("a list in a sum's member's type argument knows the members of a sum whose own member has a list in its type argument, in either order")
unittest
{
    auto outer = "type Outer = :String | :Holder<() -> Int ! Inner | Holder<() -> Int ! Bad>>\n";
    auto inner = "type Inner = :Empty | :Holder<() -> Int ! Bad>\n";
    auto types = "type Bad(n: Int)\ntype Empty\ntype Holder<T>(v: T)\n";
    analyzed(types ~ outer ~ inner ~ "def main(): Unit => ()")
        .shouldReport(DiagnosticCode.InvalidErrorType, At("Holder", 3));
    analyzed(types ~ inner ~ outer ~ "def main(): Unit => ()")
        .shouldReport(DiagnosticCode.InvalidErrorType, At("Holder", 4));
    analyzed(types ~ "alias Inner = () -> Int ! Box | Holder<() -> Int ! Bad>\ntype Box = :Empty | :H\nalias H = Holder<() -> Int ! Bad>\n"
        ~ "def main(): Unit => ()")
        .shouldReport(DiagnosticCode.InvalidErrorType, At("Holder", 2));
}

@("type checking a sum that names one of its own members in a list in that member's type argument ends")
unittest
{
    // Asking whether Holder<Int> is a member of Box<Int> substitutes the member's type argument,
    // which builds the same list again.
    analyzed(`type Bad(n: Int)
type Holder<T>(v: T)
type Box<E> = :Bad | :Holder<() -> Int ! Holder<E> | Box<E>>
def f(): Int ! Holder<Int> | Box<Int> => 1
def main(): Unit {
    val b: Box<Int> = Bad(1)
    print(b)
}`).shouldHaveNoDiagnostics();
}

@("type checking a sum that names ever larger instances of itself in a list in a member's type argument ends")
unittest
{
    // Asking whether Holder<Int> is a member of Box<Int> substitutes the member's type argument,
    // whose list asks the same of Box<Box<Int>>, and so on.
    analyzed(`type Bad(n: Int)
type Holder<T>(v: T)
type Box<E> = :Bad | :Holder<() -> Int ! Box<Box<E>> | Holder<E>>
def f(): Int ! Holder<Int> | Box<Int> => 1
def main(): Unit => ()`).shouldReport(DiagnosticCode.PolymorphicRecursion, At("Box", 1));
}
