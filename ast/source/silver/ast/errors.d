module silver.ast.errors;

public import silver.errorcodes : DiagnosticCode;

/// Whether `code` is a program failing while it runs, which is shown with no code.
bool isPanic(DiagnosticCode code) pure nothrow @safe @nogc
{
    with (DiagnosticCode) switch (code)
    {
        case RuntimeError, DivisionByZero, InvalidConversion, IntegerOverflow, InvalidShift,
            IndexOutOfRange, ExplicitPanic, StackOverflow, RefInUpdate, OutOfMemory:
            return true;
        default:
            return false;
    }
}

@("every code that isn't a panic is AG and four digits, and no panic is")
unittest
{
    import std.algorithm : all, startsWith;
    import std.ascii : isDigit;
    import std.traits : EnumMembers;

    foreach (code; EnumMembers!DiagnosticCode)
    {
        auto text = cast(string) code;
        immutable numbered = text.length == 6 && text.startsWith("AG") && text[2 .. $].all!isDigit;
        assert(numbered == !isPanic(code), text);
    }
}
