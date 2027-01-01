/// Every code a diagnostic can have, in one place, for the compiler (`silver.ast`) and the front end
/// (`silver.frontend`) to share. This imports nothing of Silver's, which is what lets the front end,
/// a separate executable that imports none of the compiler's packages, take its codes from the same
/// series. A number is never reused, so a new code takes the next number nobody has (the largest
/// here plus one), and a number written twice anywhere in this file doesn't compile.
module silver.errorcodes;

import std.meta : AliasSeq;
import std.traits : EnumMembers;

/// A stable ID for each kind of diagnostic. The member name is for code; the value is
/// what users see, so it must never change once released, even if the member is renamed.
/// An error about a program or a project is `AG` and four digits, from one series that the
/// front end's codes (`silver/frontend`) are in too: a number says which error it is and nothing
/// about what found it, and the order of the numbers means nothing. A number is never reused.
/// AG0000 is the one that isn't an ordinary error: a failure of the compiler's own.
enum DiagnosticCode : string
{
    /// A failure of the compiler's own, whose message says whether it's a bug or something the
    /// compiler doesn't handle yet.
    CompilerFailure = "AG0000",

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
    // AG0034, a constant with no type written, went when a constant's type could be left out.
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
    /// A `conform` whose type is one of its type parameters, outside the interface's module.
    ConformsTypeParameter = "AG0047",
    /// An interface that requires itself, directly or through others.
    RequiresItself = "AG0048",
    /// A `when` bound on a name that isn't a type parameter its conformance declares.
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
    /// An argument or receiver marked `&` for a parameter that isn't `mutable`, or not marked for one that is.
    MutabilityMismatch = "AG0068",
    /// Two arguments of one call marked `&`, or two updates of one `with`, that reach the same place.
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
    /// An error list that repeats a type.
    InvalidErrorType = "AG0084",
    /// A lambda, or a function with its result type left out, that only fails, so nothing says what
    /// its value is.
    OnlyFails = "AG0085",
    /// `panics` outside a test.
    PanicsOutsideTest = "AG0086",
    /// `fails` outside a test.
    FailsOutsideTest = "AG0164",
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
    // AG0094, a value that could be an error or the success, went when a plain value became always the success.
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
    /// A program whose generic instances or types nest past the limit lowering has for them.
    InstanceNestingTooDeep = "AG0161",
    /// A conformance's type parameter that isn't in the conforming type and that no `when` bound decides.
    UndecidedConformParameter = "AG0162",
    /// A type found from a lambda's body, checked with its parameter types already fixed, that
    /// doesn't fit where it goes, so that only checking the body again with others would do.
    LambdaTypesStand = "AG0163",
    /// A `T ! E` written anywhere but as what a function returns.
    FailsOutsideResult = "AG0165",
    /// A call that can fail with nothing done about its error where it's made.
    UnhandledError = "AG0166",
    /// A function or lambda that can fail passed for one that can't.
    WorkCanFail = "AG0167",
    /// A `tail` before something that can't reuse the function's stack space: what isn't a call of a function
    /// written in Silver, a call whose result isn't what the function returns as it is, or one that changes
    /// something of the function's own.
    InvalidTailCall = "AG0168",

    // The members below have no number, because a panic prints with none (see `isPanic`). Their
    // values only tell them apart.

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
}

/// A stable ID for each kind of mistake in a package file. The value is what users see.
enum TomlCode : string
{
    NotUtf8 = "AG0109",
    /// A character that can't be where it is: a control character, a carriage return with no line
    /// feed, or one that starts no token.
    BadCharacter = "AG0110",
    UnterminatedString = "AG0111",
    BadEscape = "AG0112",
    Unexpected = "AG0113",
    BadKey = "AG0114",
    /// A bare word where a value should be that isn't one, as `name = geometry`.
    BadValue = "AG0115",
    BadInteger = "AG0116",
    /// Valid TOML that a package file doesn't need: floats, dates, times and multi-line strings.
    Unsupported = "AG0117",
    DuplicateKey = "AG0118",
    DuplicateTable = "AG0119",
    /// `[[name]]` where `name` is already something other than an array of tables.
    NotAnArrayOfTables = "AG0120",
    /// A dotted key or a header that goes through something it can't add keys to.
    NotATable = "AG0121",
    NestedTooDeeply = "AG0122",
}

/// A stable ID for each kind of mistake in what a package file says, after the TOML codes.
enum ProjectCode : string
{
    /// The file couldn't be read.
    Unreadable = "AG0123",
    UnknownField = "AG0124",
    WrongType = "AG0125",
    MissingField = "AG0126",
    BadName = "AG0127",
    /// A `source` or a described package's `path` that isn't under the directory it's taken from.
    OutsideDirectory = "AG0128",
    NotADirectory = "AG0129",
    /// Two packages of one file with one name, or a name listed twice.
    DuplicateName = "AG0130",
    /// Two `[[package]]` entries at one path.
    SamePath = "AG0131",
    /// A described package's directory, or a `source`, under a directory with a package file of its own
    /// below the file that names it, so that the other file's package would hold its files.
    UnderPackageFile = "AG0132",
    /// A name in `uses` that no `[[package]]` entry gives, and isn't the file's own package or the
    /// standard library.
    UnknownPackage = "AG0133",
    /// An entry with only a `path`, whose directory has no package file and is described by none above it.
    NoPackageThere = "AG0134",
    /// One package name reached at two directories.
    TwoDirectories = "AG0135",
    /// The standard library in `uses`.
    StandardLibraryListed = "AG0136",
    /// An entry with only a `path` that leads to a package this file describes itself.
    ListsOwnPackage = "AG0137",
    /// `uses` on a package that describes others and has no `source`, so no modules to use anything.
    UsesWithoutModules = "AG0138",
    /// An empty string where a directory goes.
    EmptyDirectory = "AG0139",
    /// No file named, and no package file at or above the working directory.
    NoProject = "AG0140",
    /// A directory given to `run` or `build` that's no described package's directory.
    NotAPackageDirectory = "AG0141",
    /// A package with a file of its own whose directory is inside, or holds, the directory of a package
    /// whose modules are its whole directory.
    InsidePackage = "AG0142",
    /// `--package`, `--uses` or `--project` given by hand inside a project.
    PackageOptionGiven = "AG0143",
    /// An entry with a `name`, `source` or `uses` whose directory has a package file of its own.
    DescribesItself = "AG0144",
    /// What isn't built of remote packages: `version`, and `test = true` on one.
    RemotePackage = "AG0145",
    /// `source` or `uses` on a remote entry.
    RemoteField = "AG0146",
    /// Two of `tag`, `branch` and `rev`, or an empty one.
    RemoteWant = "AG0147",
    /// A `rev` that isn't a full hash.
    ShortRev = "AG0148",
    /// A `git` of a kind silver doesn't fetch from.
    RemoteSource = "AG0149",
    /// A repository holding a symbolic link, or a path that can't be written the same everywhere.
    Unfetchable = "AG0150",
    /// A remote entry whose `name` isn't the name the package's own file gives it.
    NameMismatch = "AG0151",
    /// Two entries for one name that reach different commits or directories.
    RemoteConflict = "AG0152",
    /// git couldn't fetch, isn't there, or the cache can't be written.
    FetchFailed = "AG0153",
    /// A tree in the cache whose hash isn't the lock's.
    HashMismatch = "AG0154",
    /// A `path` entry of a remote package outside its repository.
    OutsideRepository = "AG0155",
    /// A mistake in what `silver.lock` says.
    BadLock = "AG0156",
    /// An absolute path in a `[native.<library>.<platform>]` table.
    AbsoluteNativePath = "AG0157",
    /// A file a `[native.<library>.<platform>]` table names for this platform that isn't there.
    NoNativeFile = "AG0158",
    /// A `[native]` table's library that `native library` can't name or an option can't carry: empty, or
    /// holding `=` or a NUL.
    BadNativeLibrary = "AG0159",
}

private alias AllCodes = AliasSeq!(DiagnosticCode, TomlCode, ProjectCode);

// Two members sharing a code, in one enum or between them, would make the code ambiguous, and
// `to!string` would silently name the first one.
private string duplicateCode()
{
    string[string] seen;
    foreach (Codes; AllCodes)
        foreach (name; __traits(allMembers, Codes))
        {
            immutable code = cast(string) __traits(getMember, Codes, name);
            immutable member = Codes.stringof ~ "." ~ name;
            if (auto earlier = code in seen)
            {
                return code ~ " is both " ~ *earlier ~ " and " ~ member;
            }
            seen[code] = member;
        }
    return "";
}

static assert(duplicateCode() == "", "A code is defined twice: " ~ duplicateCode());

@("every code is AG and four digits, except a panic's tag")
unittest
{
    import std.algorithm : all, startsWith;
    import std.ascii : isDigit;

    foreach (Codes; AllCodes)
        foreach (code; EnumMembers!Codes)
        {
            auto text = cast(string) code;
            assert(text.startsWith("panic.") || (text.length == 6 && text.startsWith("AG") && text[2 .. $].all!isDigit), text);
        }
}
