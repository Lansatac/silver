module silver.ast.errors;

/// A stable ID for each kind of diagnostic. The member name is for code; the value is
/// what users see, so it must never change once released, even if the member is renamed.
/// An error about a program or a project is `AG` and four digits, from one series that the
/// front end's codes (`silver/frontend`) are in too: a number says which error it is and nothing
/// about what found it. The numbers are in the order the errors were first written, which means
/// nothing. A number is never reused.
enum DiagnosticCode : string
{
    ParseError = "AG0001",

    ModuleNotFound = "AG0002",
    MissingModuleDeclaration = "AG0003",
    ModuleDeclarationMismatch = "AG0004",
    /// A module named as part of `lang` that isn't the compiler's own file of that name.
    NotInLang = "AG0005",
    /// An import, in a module of `lang`, of a module outside it.
    LangImportsOutside = "AG0006",
    /// A companion test file, `name.test.ag`, started from as a program, or with no `name.ag`.
    CompanionStarted = "AG0007",
    /// Something in a companion test file that only its module can have.
    NotInCompanion = "AG0008",
    /// A conformance in a module that's in the program only because a companion test file reaches it.
    TestOnlyConformance = "AG0009",
    /// A file that exists and can't be read as text.
    UnreadableFile = "AG0010",
    /// An import of a module in a package that the importing module's package doesn't list.
    ImportOutsideUses = "AG0011",
    /// A package that lists a program among what it uses.
    UsesProgram = "AG0012",
    /// Packages whose lists of what they use form a cycle.
    PackageCycle = "AG0013",
    /// A description of the packages that can't be followed, as a list naming an unknown package.
    InvalidPackages = "AG0014",
    /// A package asked for its program that has none: no module of it or of the packages it describes declares `main`.
    NoProgram = "AG0015",
    /// A package asked for its program that holds more than one, between itself and the packages it describes.
    SeveralPrograms = "AG0016",
    /// A package asked for its program that has more than one module declaring `main`.
    SeveralMains = "AG0017",
    /// One `native library` name given different files by the packages of two modules of one program.
    NativeFilesDisagree = "AG0018",

    DuplicateDeclaration = "AG0019",
    UnknownName = "AG0020",
    AmbiguousName = "AG0021",
    UnknownModuleMember = "AG0022",
    ModuleIsNotAValue = "AG0023",
    UnknownType = "AG0024",
    DuplicateParameter = "AG0025",
    MissingMain = "AG0026",
    MainInvalidDefinition = "AG0027",
    AssignToImmutable = "AG0028",
    InvalidAssignmentTarget = "AG0029",
    MultipleMains = "AG0030",
    ShadowedDeclaration = "AG0031",
    TypeEmptyParens = "AG0032",
    DuplicateField = "AG0033",
    MissingConstantType = "AG0034",
    InvalidConstantType = "AG0035",
    JumpOutsideLoop = "AG0036",
    CapturedMutable = "AG0037",
    PrivateMember = "AG0038",
    PrivateTypeExposed = "AG0039",
    RecursiveAlias = "AG0040",
    AliasIsNotAValue = "AG0041",
    IntrinsicOutsideLang = "AG0042",
    /// An `intrinsic def` or `intrinsic alias` the compiler doesn't implement.
    UnknownIntrinsic = "AG0043",
    /// An interface named where a type is wanted.
    InterfaceIsNotAType = "AG0044",
    /// A type named where a bound wants an interface.
    NotAnInterface = "AG0045",
    /// A cycle of forward imports that never settles on what a module passes on by a name.
    ForwardCycle = "AG0046",
    /// A `conform` whose type is one of the type parameters it introduces.
    ConformsTypeParameter = "AG0047",
    /// An interface that requires itself, directly or through others.
    RequiresItself = "AG0048",
    /// A `when` bound on a name that isn't a type parameter its conformance introduces.
    UnknownWhenParameter = "AG0049",
    /// An `if type` on a type that isn't a type parameter of the function it's in.
    TestsNonParameter = "AG0050",
    /// A function in a companion test file named like one of its module's own.
    CompanionOverload = "AG0051",
    /// A name bound by an `is` that isn't an operand of the `&&` chain at the top of an `if` or
    /// `while` condition, where nothing could use it.
    BindingOutsideCondition = "AG0052",

    TypeMismatch = "AG0053",
    NotCallable = "AG0054",
    WrongArgumentCount = "AG0055",
    InvalidOperand = "AG0056",
    UnknownMember = "AG0057",
    LiteralOutOfRange = "AG0058",
    NonConstantInitializer = "AG0059",
    ConstantCycle = "AG0060",
    ConstantEvaluationFailed = "AG0061",
    UntypedNone = "AG0062",
    InvalidPropagation = "AG0063",
    UntypedEmptyArray = "AG0064",
    /// Syntax with a decided future that sema can't give a meaning to yet.
    NotSupportedYet = "AG0065",
    UnusedValue = "AG0066",
    PatternMismatch = "AG0067",
    /// An argument written `mutable` for a parameter that isn't, or not written so for one that is.
    MutabilityMismatch = "AG0068",
    /// Two `mutable` arguments of one call, or two updates of one `with`, that reach the same place.
    OverlappingWrites = "AG0069",
    MutableNativeParameter = "AG0070",
    InvalidSumMember = "AG0071",
    NonExhaustiveMatch = "AG0072",
    UnreachableArm = "AG0073",
    UntypedLambdaParameter = "AG0074",
    UninhabitedType = "AG0075",
    /// A type in a native's signature that has no C equivalent.
    InvalidNativeType = "AG0076",
    /// Type arguments that don't fit what they're given to: too many or too few, or any at all.
    WrongTypeArgumentCount = "AG0077",
    CannotInferTypeArgument = "AG0078",
    /// Something generic code can't do with a value whose type mentions a type parameter.
    OpaqueTypeParameter = "AG0079",
    /// A call or function value that none of the functions of its name fits.
    NoMatchingOverload = "AG0080",
    /// A call or function value that more than one function of its name fits equally well.
    AmbiguousOverload = "AG0081",
    /// Two functions of one name in a module that a call couldn't tell apart.
    DuplicateOverload = "AG0082",
    /// `expect` outside a test.
    ExpectOutsideTest = "AG0083",
    /// An error list that repeats a type or lists one that can't be an error.
    InvalidErrorType = "AG0084",
    /// `Ok(x)` or `Error(e)` where nothing says which error union it is.
    UntypedErrorUnion = "AG0085",
    /// `panics` outside a test.
    PanicsOutsideTest = "AG0086",
    /// A bound where there can't be one, or an interface declared in a way the language doesn't allow.
    InvalidBound = "AG0087",
    /// A type argument that doesn't satisfy a bound, or a result or value whose type doesn't
    /// satisfy the interface written for it.
    UnsatisfiedBound = "AG0088",
    /// A search for a conformance that keeps needing a larger one.
    BoundSearchTooDeep = "AG0089",
    /// A result type that's worked out from a body which needs it already.
    RecursiveResultType = "AG0090",
    /// A lambda written as an operand of `==` or `!=`, or in a value one builds, which can't be
    /// equal to the other side.
    LambdaInComparison = "AG0091",
    /// A generic type or function that needs itself at ever larger type arguments, so it would
    /// need endlessly many instances.
    PolymorphicRecursion = "AG0092",
    /// A constructor pattern of a generic type without type arguments, on a value that can be
    /// more than one instance of it.
    AmbiguousInstance = "AG0093",
    /// A value where an error union is expected that is one of its errors and could also become
    /// its success, so it has to be written as `Error(...)` or `Ok(...)`.
    ErrorOrSuccess = "AG0094",
    /// A conformance for which a function of the interface isn't found, or doesn't return what it has to.
    UnmetConformance = "AG0095",
    /// A conformance to an interface that requires another the type has no conformance to.
    MissingRequiredConformance = "AG0096",
    /// Two conformances that could apply to the same type and interface.
    OverlappingConformance = "AG0097",
    /// An `opEquals`, `opHash` or `opString` that isn't its type's module's, hasn't the shape, or is
    /// an `opEquals` without an `opHash` or the reverse.
    InvalidTypeFunction = "AG0098",
    /// A dictionary literal with the same constant written as two of its keys.
    RepeatedKey = "AG0099",
    /// An arithmetic or bitwise operator function whose parameters are all built-in numbers, which the
    /// operator does itself.
    InvalidOperatorFunction = "AG0100",
    /// Two natives that bind one C symbol with signatures C passes differently.
    NativeSymbolMismatch = "AG0101",
    /// Things that have to share a type, as the arguments for one type parameter do, when two
    /// types would do and neither fits the other.
    NoSharedType = "AG0102",
    /// The value of a compound assignment through a path that writes the local the path starts at.
    CompoundValueWritesPlace = "AG0103",
    /// `n == None` or `n != None` where `n` isn't an option, so it's always false or always true.
    ComparedWithNone = "AG0104",
    /// A name in an alternative of a pattern, as in `Circle(r) | Square(r)`.
    AlternativeBinding = "AG0105",
    /// An `is` whose pattern every value of its type matches, so it tests nothing.
    PatternCannotFail = "AG0106",
    /// An argument that reads a place before a later argument of the same call changes it.
    ReadBeforeChange = "AG0107",

    /// A native function, in a program that's interpreted, that can't be found to call.
    MissingNativeBinding = "AG0108",
    /// A `native def` or `intrinsic def` inside a function or a block, where only the top level can have one.
    NativeNotTopLevel = "AG0160",

    // The members below have no number, because they aren't errors in a program or a project:
    // a panic prints with none, and a failure of the compiler's own says which of the two kinds
    // it is (see `kindOf`). Their values only tell them apart.

    /// A runtime failure nothing has classified yet.
    RuntimeError = "panic.unclassified",
    DivisionByZero = "panic.division-by-zero",
    InvalidConversion = "panic.invalid-conversion",
    IntegerOverflow = "panic.integer-overflow",
    InvalidShift = "panic.invalid-shift",
    IndexOutOfRange = "panic.index-out-of-range",
    /// The program called `panic`.
    ExplicitPanic = "panic.explicit",
    StackOverflow = "panic.stack-overflow",
    /// A `Ref` used from inside its own `update`.
    RefInUpdate = "panic.ref-in-update",
    /// The program needed more memory than there is.
    OutOfMemory = "panic.out-of-memory",

    /// A broken invariant in the compiler.
    CompilerBug = "compiler.bug",
    /// A construct that lowering to Core, or a backend running Core, doesn't handle yet.
    NotHandledYet = "compiler.not-handled-yet",
    /// Generic instances whose type arguments keep growing, as polymorphic recursion makes.
    InstanceNestingTooDeep = "compiler.instance-nesting-too-deep",
}

/// What a diagnostic is, which decides how it's shown.
enum DiagnosticKind
{
    /// An error about a program or a project, shown with its `AG` code.
    reported,
    /// A program failing while it runs, shown with no code.
    panic,
    /// A failure of the compiler's own that's a bug in it.
    compilerBug,
    /// A failure of the compiler's own, for something it doesn't handle yet.
    notHandledYet,
}

DiagnosticKind kindOf(DiagnosticCode code) pure nothrow @safe @nogc
{
    with (DiagnosticCode) switch (code)
    {
        case RuntimeError, DivisionByZero, InvalidConversion, IntegerOverflow, InvalidShift,
            IndexOutOfRange, ExplicitPanic, StackOverflow, RefInUpdate, OutOfMemory:
            return DiagnosticKind.panic;
        case CompilerBug:
            return DiagnosticKind.compilerBug;
        case NotHandledYet, InstanceNestingTooDeep:
            return DiagnosticKind.notHandledYet;
        default:
            return DiagnosticKind.reported;
    }
}

@("every code that is reported is AG and four digits, and no other is")
unittest
{
    import std.algorithm : all, startsWith;
    import std.ascii : isDigit;
    import std.traits : EnumMembers;

    foreach (code; EnumMembers!DiagnosticCode)
    {
        auto text = cast(string) code;
        immutable numbered = text.length == 6 && text.startsWith("AG") && text[2 .. $].all!isDigit;
        assert(numbered == (kindOf(code) == DiagnosticKind.reported), text);
    }
}

// Two members sharing a code would make the code ambiguous, and `to!string` would
// silently name the first one.
static assert({
    import std.algorithm : canFind;
    import std.traits : EnumMembers;

    string[] seen;
    foreach (code; EnumMembers!DiagnosticCode)
    {
        if (seen.canFind(cast(string) code))
        {
            return false;
        }
        seen ~= code;
    }
    return true;
}(), "Two DiagnosticCode members share a code");
