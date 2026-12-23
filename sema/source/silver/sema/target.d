/// What the compiler knows about the platform a program is compiled for, and the intrinsics,
/// some of which depend on it.
module silver.sema.target;

import silver.ast : Builtin;

/// The platform a program is compiled for, as far as sema needs to know it.
struct Target
{
    /// The width of C's `long`.
    uint cLongBits;

    /// The platform the compiler is running on.
    static Target host()
    {
        version (Windows) return Target(32);
        else return Target(64);
    }
}

/// The operations an `intrinsic def` can name, each a member named as the function is, with a
/// trailing `_` where the name is a D keyword.
enum Intrinsic
{
    write,
    print,
    eprint,
    eprintl,
    readLine,
    readCount,
    writeStandard,
    flushStandard,
    readWhole,
    writeWhole,
    exists,
    exit,
    readEnvironment,
    length,
    panic,
    assert_,
    expect,
    panics,
    get,
    set,
    update,
    uncheckedChar,
    bytes,
    uncheckedString,
    hash,
    countOnes,
    /// Operations on `Float`s or `Float32`s whose result IEEE 754 fixes to the bit, which compiled code
    /// does with LLVM's own: `min` and `max` (IEEE's `minimum` and `maximum`) in `lang.ord`, the rest
    /// in `lang.math`.
    min,
    max,
    abs,
    copySign,
    sqrt,
    fma,
    floor,
    ceil,
    trunc,
    round,
    /// Lowering expands a call of it from the `DerivedOrder` sema worked out.
    derivedCompare,
    /// `lang.c`'s conversions between a String and a `CString`, each copying.
    toCString,
    fromCString,
    /// `lang.internal`'s count of the element assignments that copied their array.
    elementCopies,
    /// Not in the prelude: lowering calls it when `main` returns an error, to print it and exit.
    exitWithError,
    /// Not in the prelude either: the `[String]` lowering passes to a `main` that takes the arguments.
    programArguments,
}

/// Whether the compiler implements an `intrinsic type` named `name`.
bool isIntrinsicType(string name)
{
    return name == "Ref";
}

/// The intrinsic named `name`, or null if the compiler doesn't implement one.
const(Intrinsic)* intrinsicNamed(string name)
{
    import std.conv : to;
    import std.string : chomp;
    import std.traits : EnumMembers;

    static immutable all = [EnumMembers!Intrinsic];
    foreach (ref intrinsic; all)
    {
        if (intrinsic.to!string.chomp("_") == name) return &intrinsic;
    }
    return null;
}

/// The type an `intrinsic alias` named `name` stands for on `target`, or null if there's no such alias.
const(Builtin)* intrinsicAlias(string name, Target target)
{
    static immutable Builtin[2] longs = [Builtin.Int32, Builtin.Int64];
    static immutable Builtin[2] unsignedLongs = [Builtin.UInt32, Builtin.UInt64];
    auto wide = target.cLongBits == 64;
    switch (name)
    {
        case "CLong": return &longs[wide];
        case "CULong": return &unsignedLongs[wide];
        default: return null;
    }
}

@("intrinsics are found by their names, and only those")
unittest
{
    assert(*intrinsicNamed("length") == Intrinsic.length);
    assert(*intrinsicNamed("print") == Intrinsic.print);
    assert(*intrinsicNamed("assert") == Intrinsic.assert_);
    assert(intrinsicNamed("sin") is null);
}

@("C's long is the target's width")
unittest
{
    assert(*intrinsicAlias("CLong", Target(32)) == Builtin.Int32);
    assert(*intrinsicAlias("CULong", Target(64)) == Builtin.UInt64);
    assert(intrinsicAlias("CInt", Target(64)) is null);
}
