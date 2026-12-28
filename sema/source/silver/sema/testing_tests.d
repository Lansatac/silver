/// Tests of `test` declarations: where `expect` can be used, what `?` does in a test, and that a
/// program run for its tests needn't have a `main`.
module silver.sema.testing_tests;

version (unittest):

import silver.ast : DiagnosticCode;
import silver.sema.resolution_tests;
import silver.sema.target : Target;

/// `declarations`, as a program run for its tests.
private Analyzed tested(string declarations)
{
    return analyzed(declarations, null, Target.host, true);
}

@("a test is checked as a function returning Unit, and needs no main to run")
unittest
{
    tested("def double(x: Int): Int => x * 2\ntest \"doubles\" {\n    val x = double(2)\n    _ = x\n}\ntest \"short\" {\n    _ = double(1)\n}")
        .shouldHaveNoDiagnostics();
    tested("test \"a\" => undefined()").shouldReport(DiagnosticCode.UnknownName, At("undefined", 1));
    analyzed("test \"a\" => ()").shouldReport(DiagnosticCode.MissingMain, At("test", 1));
}

@("expect takes a Bool and optionally a String message, only in test code, and can only be called")
unittest
{
    tested("test \"a\" {\n    expect(1 < 2)\n    expect(true, \"m\")\n    (1 == 1).expect()\n"
        ~ "    val check = (n: Int) => expect(n > 0)\n    def nested(): Unit => expect(false)\n}").shouldHaveNoDiagnostics();
    tested("test \"a\" => expect(7)").shouldReport(DiagnosticCode.TypeMismatch, At("7", 1));
    tested("def check(): Unit => expect(true)").shouldReport(DiagnosticCode.ExpectOutsideTest, At("expect", 1));
    tested("def check(): Unit => true.expect()").shouldReport(DiagnosticCode.ExpectOutsideTest, At("true", 1));
    tested("test \"a\" {\n    val f: (Bool) -> Unit = expect\n}").shouldReport(DiagnosticCode.InvalidOperand, At("expect", 1));
}

@("panics takes work with no parameters and gives a String?, only in test code")
unittest
{
    tested("test \"a\" {\n    val message: String? = panics(() => 1 / 0)\n    val unit = panics((): Unit => panic(\"x\"))\n"
        ~ "    val check: (() -> Int) -> String? = panics\n    def nested(): String? => panics(() => ())\n}")
        .shouldHaveNoDiagnostics();
    tested("test \"a\" {\n    _ = panics(7)\n}").shouldReport(DiagnosticCode.TypeMismatch, At("7", 1));
    tested("def check(): String? => panics(() => 1)").shouldReport(DiagnosticCode.PanicsOutsideTest, At("panics", 1));
    tested("def check(): (() -> Int) -> String? => panics").shouldReport(DiagnosticCode.PanicsOutsideTest, At("panics", 1));
}

@("fails takes work with no parameters and gives its error as an option, only in test code")
unittest
{
    enum check = "type Bad(n: Int)\ndef check(n: Int): Int ! Bad => if n < 0 => fail Bad(n) else n\n";
    tested(check ~ "test \"a\" {\n    val error: Bad? = fails(() => check(-1)?)\n    expect(fails(() => check(-1)?) == Bad(-1))\n"
        ~ "    val f: (() -> Int ! Bad) -> Bad? = fails\n    def nested(): Bad? => fails(() => check(1)?)\n    expect(fails(() => 1) == None)\n}")
        .shouldHaveNoDiagnostics();
    tested(check ~ "def outside(): Bad? => fails(() => check(1)?)").shouldReport(DiagnosticCode.FailsOutsideTest, At("fails", 1));
    tested(check ~ "def outside(): (() -> Int ! Bad) -> Bad? => fails").shouldReport(DiagnosticCode.FailsOutsideTest, At("fails", 1));
}

@("? in a test's own body stops the test, and in a lambda or nested def it still returns from that")
unittest
{
    enum find = "def find(): Int? => None\n";
    tested(find ~ "test \"a\" {\n    val x = find()?\n    expect(x > 0)\n}").shouldHaveNoDiagnostics();
    tested(find ~ "test \"a\" {\n    val f = (): Int => find()?\n}").shouldReport(DiagnosticCode.InvalidPropagation, At("find", 2));
    tested(find ~ "test \"a\" {\n    def g(): Int => find()?\n}").shouldReport(DiagnosticCode.InvalidPropagation, At("find", 2));
    tested(find ~ "test \"a\" {\n    val f = () => find()?\n}").shouldHaveNoDiagnostics();
}

@("two tests in a module can't share a name")
unittest
{
    tested("test \"same\" => ()\ntest \"same\" => ()\ntest \"other\" => ()")
        .shouldReport(DiagnosticCode.DuplicateDeclaration, At("\"same\"", 2));
}
