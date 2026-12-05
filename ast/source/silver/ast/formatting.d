module silver.ast.formatting;

import silver.ast.diagnostic : Diagnostic, SourceMap;

/// "file(line,column): Severity CODE: message" when the file's text is known,
/// otherwise "file: Severity CODE: message", or just "Severity CODE: message" for a
/// diagnostic about the whole program, whose span has no file. A panic has no code.
string formatDiagnostic(const Diagnostic diagnostic, const SourceMap sources)
{
    import std.format : format;
    import silver.ast.errors : isPanic;

    auto what = isPanic(diagnostic.code)
        ? format("%s: %s", diagnostic.severity, diagnostic.message)
        : format("%s %s: %s", diagnostic.severity, cast(string) diagnostic.code, diagnostic.message);
    auto file = diagnostic.span.file;
    if (file.length == 0)
    {
        return what;
    }
    if (!sources.has(file))
    {
        return format("%s: %s", file, what);
    }
    auto location = sources.locate(diagnostic.span);
    return format("%s(%d,%d): %s", file, location.line, location.column, what);
}

@("formatDiagnostic gives the line, column and severity for a known file")
unittest
{
    import silver.ast.diagnostic : Severity;
    import silver.ast.errors : DiagnosticCode;
    import silver.ast.span : Span;

    auto sources = new SourceMap;
    sources.add("a.ag", "val a = 1\n    a = 2");
    assert(formatDiagnostic(Diagnostic(DiagnosticCode.UnknownName, Span("a.ag", 14, 15), "boom",
            Severity.Error), sources) == "a.ag(2,5): Error AG0020: boom");
    assert(formatDiagnostic(Diagnostic(DiagnosticCode.UnknownName, Span("a.ag", 0, 3), "unused",
            Severity.Warning), sources) == "a.ag(1,1): Warning AG0020: unused");
}

@("formatDiagnostic leaves out the position for an unknown file")
unittest
{
    import silver.ast.diagnostic : Severity;
    import silver.ast.errors : DiagnosticCode;
    import silver.ast.span : Span;

    auto sources = new SourceMap;
    assert(formatDiagnostic(Diagnostic(DiagnosticCode.ParseError, Span("b.ag", 0, 0), "boom",
            Severity.Error), sources) == "b.ag: Error AG0001: boom");
}

@("formatDiagnostic gives only the severity, code and message for a span without a file")
unittest
{
    import silver.ast.diagnostic : Severity;
    import silver.ast.errors : DiagnosticCode;
    import silver.ast.span : Span;

    auto sources = new SourceMap;
    assert(formatDiagnostic(Diagnostic(DiagnosticCode.MissingMain, Span.init, "no main",
            Severity.Error), sources) == "Error AG0026: no main");
}

@("formatDiagnostic gives a failure of the compiler's own the code AG0000, and a panic none")
unittest
{
    import silver.ast.diagnostic : Severity;
    import silver.ast.errors : DiagnosticCode;
    import silver.ast.span : Span;

    auto sources = new SourceMap;
    sources.add("a.ag", "val a = 1");
    assert(formatDiagnostic(Diagnostic(DiagnosticCode.CompilerFailure, Span("a.ag", 4, 5),
            "The compiler has a bug: no type for a", Severity.Error), sources)
        == "a.ag(1,5): Error AG0000: The compiler has a bug: no type for a");
    assert(formatDiagnostic(Diagnostic(DiagnosticCode.IndexOutOfRange, Span("a.ag", 4, 5), "Index is out of range",
            Severity.Error), sources) == "a.ag(1,5): Error: Index is out of range");
}
