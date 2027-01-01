module silver.sema.check;

import std.algorithm;
import std.array;
import std.conv;
import std.range : iota, repeat;
import std.sumtype;
import std.math : isInfinity;
import std.string;


import silver.ast;
import std.traits : EnumMembers;
import silver.sema.abi : CallDescription, Convention, crossesAlike, cTypeOf, describeCall;
import silver.sema.constant_eval;
import silver.sema.coverage;
import silver.sema.declare;
import silver.sema.floatliteral : float32Of, floatOfInteger;
import silver.sema.hooks : checkTypeHooks;
import silver.sema.recursion;
import silver.sema.type;
import silver.sema.resolve;
import silver.sema.stack : stackNearlyFull;
import silver.sema.table : journal, SideTable;
import silver.sema.typing;

// Type checking for Silver programs.

/// Where a body is written: the module whose functions a call there sees, and the module-level
/// function it's in, if any, whose own bounds supply functions to a conformance search too. A
/// lambda's or nested `def`'s body has the site of the body around it.
private struct Site
{
    string module_;
    Id!FunctionDecl function_;
    /// Whether that function is test code: a test, or any function of a companion test file.
    bool inTest;
    /// The nested `def`s around this whose result types are being worked out, innermost first.
    Unsettled* unsettled;
}

/// A nested `def` whose result type is being worked out from its body.
private struct Unsettled
{
    Id!VarDecl self;
    /// Its result type as written.
    Span written;
    Unsettled* outer;
    /// Whether its body used it, which is reported once.
    bool usedItself;
}

/// Where the checker is inside a function body. Passed by value, so a nested body (a lambda)
/// gets its own copy and the enclosing one is untouched when it returns.
private struct BodyContext
{
    Site site;
    /// What `return` checks against: the innermost enclosing function's return type, without
    /// the errors it can fail with.
    Type returnType;
    /// What that function can fail with, or `Type.init` when it can't or that isn't known.
    Type errors;
    /// Whether this is in the body of a loop, so `break` and `continue` have one to act on.
    bool inLoop;
    /// Collects what the body returns when `returnType` is still to be inferred, or null.
    InferredReturn* inferred;
    /// Whether this is a test's own body, where `?` stops the test instead of returning.
    bool testBody;
    /// Set when a `return` or a postfix `?` is checked here, for a block to learn whether its
    /// statements have one, or null.
    bool* leaves;
    /// Whether the type expected of the expression being typed only says what its type arguments
    /// are, as for the operand of `!` and `?`, which isn't converted to it. It's for that
    /// expression alone, not its parts.
    bool toward;
    /// With `toward`, what a call can fail with as far as `?` says, or `Type.init`.
    Type towardErrors;
    /// The body of the function or lambda around this.
    Id!Expr body;
    /// Set when a `return` or a postfix `?` here doesn't fit what its lambda is being asked to
    /// return, for a block to learn that of its statements, whose problems don't fail a check by
    /// themselves, or null.
    bool* refused;
    /// The name of the function around this when it returns `Unit` because a block follows its
    /// parameters with no result type, for errors to say what to write; otherwise null.
    string leftOut;
}

/// A use of a generic function from a body, with the witnesses checking found for it. `name` is what it's
/// written with, or invalid when syntax means it. One that builds a generic type has no `func`. A use that's
/// typed again, as a `return`'s value is once what its body returns is known, is noted each time.
private struct Reference
{
    Site site;
    Span span;
    Id!FunctionDecl func;
    Type[] typeArgs;
    Witness[] witnesses;
    Id!Expr name;
}

/// What a lambda with no known return type was found to return.
private struct InferredReturn
{
    const(Expr)[] values;
    Type[] types;
    /// Each postfix `?`, which returns `None`.
    Span[] nones;
    /// What each `fail` fails with and each postfix `?` on a call passes on, and where it is.
    Type[] errors;
    Span[] errorSpans;
}

/// A parameter for work that can't fail: the name its function is called by, the function when
/// it's a module's, and the first argument of the call, made at `site`.
private struct Passed
{
    string name;
    Id!FunctionDecl func;
    Id!Expr first;
    Site site;
}

/// A call that can fail, returning `type`, with nothing done about it, and whether its value is
/// `dropped` too.
private struct Unhandled
{
    Type type;
    bool dropped;
}

/// What a body can fail with, or `Type.init`, and whether that's `open`, left to the body itself.
private struct BodyEnd
{
    Type errors;
    bool open;
}

/// Where working out a result type from its function's body has got to.
private enum ResultState { waiting, working, settled }

/// A type written with floors, each an interface name standing for the type a value has there.
private struct Floored
{
    Type written;
    const(TypeParam)[] floors;
    /// What has the type, to start a message with: "`f` returns", "`xs` is".
    string subject;
}


private final class TypeChecker
{
    this(const Resolution resolutions, Collector collector, NodeIds ids)
    {
        _types = new TypeTable();
        _typing.types = _types;
        _collector = collector;
        _resolutions = resolutions;
        _ids = ids;
        _declarer = new Declarer(_types, &_typing, resolutions, collector);
        foreach (test; resolutions.tests.byKey) _testsByBranch[resolutions.tests[test].branch] = test;
    }

    private TypeTable _types;
    /// The type parameters of the functions that forms are typed as, by what their parts are called.
    private TypeParam[string] _formParams;
    /// A typing of a lambda whose result is left to its body, and what that was found to be.
    private struct Inferred
    {
        Id!Expr lambda;
        size_t typing;
        bool optional;
        bool apart;
    }
    /// What that typing found, and what it reported, which is reported again in its place.
    private struct InferredResult
    {
        Type type;
        Diagnostic[] problems;
    }
    private InferredResult[Inferred] _inferredResults;
    /// The calls that can fail with nothing done about it, each typed as what it gives when it
    /// doesn't, for `reportUnhandled`.
    private SideTable!(Id!Expr, Unhandled) _unhandled;
    /// The parameter each function or lambda is passed for, a lambda also by its body.
    private Passed[Id!Expr] _passed;
    /// How each function's and lambda's body can fail, by the body.
    private BodyEnd[Id!Expr] _ends;
    /// Whether each expression is a lambda or has one among its parts, as far as that's been asked.
    private bool[Id!Expr] _holdsLambda;

    private bool holdsLambda(const Expr expr)
    {
        if (!expr.id.isValid) return holdsLambdaIn(expr);
        if (auto known = expr.id in _holdsLambda) return *known;
        return _holdsLambda[expr.id] = holdsLambdaIn(expr);
    }
    private Collector _collector;
    /// Whether a pattern of the match being checked names a type that name resolution couldn't,
    /// which it reported before checking began.
    private bool _unresolvedPattern;
    private const Resolution _resolutions;
    /// What checking produces, built up in place.
    private Typing _typing;
    private Declarer _declarer;
    /// Every number literal. A literal's type can change after it's first seen, as it adapts
    /// to where it's used, so ranges are checked once all the bodies have been.
    private const(Expr)[] _numberLiterals;
    private bool[Id!Expr] _negatedLiterals;
    /// The companion test files, by the names their modules have in the program.
    private bool[string] _companions;
    /// Constants whose initializer already has an error, which evaluating would only repeat.
    private bool[Id!ConstDecl] _unevaluable;
    /// The module of each constant with no type written.
    private string[Id!ConstDecl] _untypedConstants;
    /// Those whose type has been started on.
    private bool[Id!ConstDecl] _constantsStarted;
    /// The functions bounds supply that an earlier bound of the same function supplies already,
    /// by the earlier one.
    private Id!FunctionDecl[Id!FunctionDecl] _repeatedBounds;
    /// The overloads reported for taking the same parameters as one declared before them.
    private SideTable!(SymbolId, bool) _sameAsEarlier;
    /// What `exportedFunctions` has worked out, by name and then module.
    private const(Id!FunctionDecl)[][string][string] _exported;
    /// How many elements `placePath` has named, so each is a place of its own.
    private size_t _elementPlaces;
    /// Each function whose result type is worked out from its body that has been started on.
    private ResultState[Id!FunctionDecl] _resultStates;
    /// Those found to need their own result type while it was being worked out.
    private bool[Id!FunctionDecl] _recursiveResults;
    /// How far finding each conformance's functions has got.
    private ResultState[Entry] _conformanceStates;
    /// Every conformance, in the order declared.
    private Entry[] _entries;
    /// Those reported as needing themselves to find their functions.
    private bool[Entry] _cycledConformances;
    /// Whether a hint about a missing `conform` line is being worked out, which doesn't look for another.
    private bool _hinting;
    /// How many trials, which drop what they find wrong, the checker is inside. In one, a lambda's
    /// body isn't looked at, and what only it would decide is left open.
    private size_t _trials;
    /// How many attempts that may be taken back the checker is inside.
    private size_t _trying;
    /// What was found by work that an attempt set off but isn't part of it, as checking another
    /// function's body to learn its result is, held until no attempt can take it back.
    private Found _aside;
    /// What working out a result or constant type before any body reported, until checking reaches it.
    private Diagnostic[][SymbolId] _heldBack;
    /// The blocks whose statements have been typed, which is done once however often the block's
    /// value is tried, each by what its statements read from around them.
    private Around[Id!Expr] _statementsTyped;
    /// The `open` of the block whose statements are being typed.
    private Seen[]* _openRead;
    /// What was reported typing each block's statements as `_statementsTyped` has them.
    private Diagnostic[][Id!Expr] _statementProblems;
    /// The problems of the blocks whose statements were typed for what's being checked, which
    /// stand with it: an attempt that's taken back takes them back, though they never fail it,
    /// and when no attempt is open they're reported. So a lambda body's statements are reported
    /// as typed under the candidate that stands, and not under one that was tried and refused.
    private Diagnostic[][] _standing;
    /// The statements' problems that have been reported, each once.
    private bool[Diagnostic] _statementsReported;
    /// How many `apart`s are holding what's reported for the attempt that set them off.
    private size_t _apartDepth;
    /// The typings of the lambdas being checked, innermost last: a lambda has a new one whenever
    /// its parameters aren't the types they were, or the lambda around it has a new one, which
    /// the statements in its body depend on.
    private size_t[] _lambdaTypings;
    /// For each of those, which working out of its result from its body this is, or 0 when its
    /// result is given: each one collects the body's `return`s anew.
    private size_t[] _resultsWorkedOut;
    private size_t _resultWorkedOutCount;
    private size_t[Id!Expr] _lambdaTyping;
    private size_t[Id!Expr] _lambdaAround;
    private size_t _lambdaTypingCount;
    /// What statements typed once, inside an attempt, added to what a lambda returns, which taking
    /// the attempt back keeps.
    private Returned[] _returned;
    /// Whether each expression has a type of its own, as far as that's been asked.
    private bool[Id!Expr] _ownTypes;
    /// How many tests, attempts that are always taken back, the checker is inside. In one, what
    /// checking an expression found is remembered, and found again without checking it.
    private size_t _testing;
    /// What checking each expression against each type found, as far as it's been remembered.
    private Remembered[][Asked] _remembered;
    /// The checks being remembered, innermost last, each collecting what it reads from around it.
    private Reading*[] _reading;
    /// Whether a bound of its function gives each type parameter, as far as that's been asked.
    private bool[Id!TypeParam] _givenByBound;
    /// The type each lambda parameter had the last time its lambda was typed.
    private Type[Id!Param] _lambdaParams;
    /// The parameter types each lambda that doesn't write them all has had its body checked with,
    /// which stand whatever becomes of the attempt that checked it, except while what a body's
    /// `return`s share is being found, by themselves and against each candidate.
    private Type[][Id!Expr] _lambdaStands;
    /// The lambdas in `_lambdaStands`, in the order they were added.
    private Id!Expr[] _standsAdded;
    /// Whether each expression's type with nothing expected comes from a lambda's body, as far
    /// as that's been asked.
    private bool[Id!Expr] _decidedByBody;
    /// How many times a trial has left a type to a lambda's body, which it doesn't look in.
    private size_t _leftToLambdas;
    /// What looking a goal on types with no type parameters up found, by the goal.
    private Conformance[Looked] _lookups;
    /// The goals whose conformance's `when` bounds are being looked up, outermost first.
    private Goal[] _asking;
    /// What a `for` asks the element type of its `Range` to be.
    private TypeParam _loopElement;
    private TypeParam _loopRange;
    /// The `if type`s whose true branch is being checked, innermost last, by the `if`.
    private Id!Expr[] _activeTests;
    /// Each `if type`, by its true branch.
    private Id!Expr[Id!Expr] _testsByBranch;
    /// Every use of something generic, for `rejectGrowingCalls` and `rejectUnsaidCalls`.
    private Reference[] _references;
    /// For the type parameters a search makes up.
    private NodeIds _ids;

    Typing checkProgram(const Program program)
    {
        auto programModules = program.sortedModules;
        foreach (mod; programModules)
        {
            if (mod.companionOf !is null) _companions[mod.name] = true;
        }

        // phase 1: all declared types; phase 2: all signatures; phase 3: all bodies
        foreach (mod; programModules)
        {
            foreach (decl; mod.declarations)
            {
                decl.kind.match!(
                    (const TypeDecl t) {
                        _typing.nominalTypes[t.id] = _types.nominal(t.id, t.name, t.typeParams.map!(p => _declarer.parameterType(p)).array);
                    },
                    (_) {},
                );
            }
        }
        qualifyShadowedLibraryTypes(program.prelude);
        _types.writeAsDictionary(_declarer.dictionaryDecl());

        // Before anything that can build an error list, which leaves a member out beside the sum that
        // holds it, and so needs to know each sum's members: first which declarations they are, then
        // their type arguments, which can have lists in them.
        foreach (pass; 0 .. 2)
        {
            foreach (mod; programModules)
            {
                foreach (decl; mod.declarations)
                {
                    decl.kind.match!(
                        (const TypeDecl t) {
                            if (t.members.length == 0) return;
                            if (pass == 0) _declarer.declareNamedMembers(t);
                            else _declarer.declareMemberArguments(t);
                        },
                        (_) {},
                    );
                }
            }
        }

        // Before anything that can name one, and even if nothing does, so a bad target is reported.
        foreach (mod; programModules)
        {
            foreach (decl; mod.declarations)
            {
                decl.kind.match!(
                    (const AliasDecl a) { _declarer.aliasType(a.id); },
                    (_) {},
                );
            }
        }

        foreach (mod; programModules)
        {
            foreach (decl; mod.declarations)
            {
                decl.kind.match!(
                    (const FunctionDecl f) {
                        _declarer.declareSignature(f);
                    },
                    (const TypeDecl decl) {
                        _declarer.declareConstructor(decl);
                    },
                    (const ConstDecl c) {
                        declareConstant(c, mod.name);
                    },
                    (const InterfaceDecl i) {
                        _declarer.declareInterface(i);
                    },
                    (const AliasDecl _) {},
                    (const ImportStmt _) {},
                    (const ConformDecl _) {},
                );
            }
        }

        // After every type's fields and members, which a shared field's type is looked through for.
        foreach (mod; programModules)
        {
            foreach (decl; mod.declarations)
            {
                decl.kind.match!(
                    (const TypeDecl t) { if (t.members.length > 0) declareSharedFields(t); },
                    (_) {},
                );
            }
        }

        // After every interface's functions have their signatures, which a bound's functions take.
        foreach (mod; programModules)
        {
            foreach (decl; mod.declarations)
            {
                decl.kind.match!(
                    (const FunctionDecl f) {
                        declareBounds(f);
                    },
                    (const TypeDecl t) {
                        if (!t.inheritsParams) rejectBounds(t.typeParams,
                            "A type's parameter can't have a bound yet; put the bound on the functions that need it");
                    },
                    (const ConformDecl c) {
                        rejectBounds(c.typeParams,
                            "A conformance's type parameter takes its bounds in `when`, as `conform<T> Box<T>: Json when T: Json`");
                        auto holder = _resolutions.conformances[c.id];
                        _declarer.declareBounds(_resolutions.typeParamsOf(holder));
                        _declarer.declareBoundFunctions(holder);
                        rejectImpossibleBounds(_resolutions.typeParamsOf(holder));
                    },
                    (_) {},
                );
            }
        }

        // After every bound is declared, and before anything that can look a bound up among them.
        declareConformances(programModules);
        checkTypeHooks(programModules, _typing, _resolutions, _collector);

        foreach (mod; programModules)
        {
            checkOverloads(mod, mod.companionOf is null ? null : program.modules[mod.companionOf]);
            checkForwardedOverloads(mod.name);
            checkListedOverloads(mod.name);
        }
        checkNativeSymbols(programModules, program);

        // After every overload is checked, which finding a conformance's functions
        // can need, and before any body. One that's needed first is found from there.
        foreach (entry; _entries) findConformance(entry);
        checkConformances();
        settleInOrder(programModules);

        foreach (mod; programModules)
        {
            foreach (decl; mod.declarations)
            {
                decl.kind.match!(
                    (const FunctionDecl f) {
                        checkFunction(f);
                    },
                    (const ConstDecl c) {
                        checkConstant(c, mod.name);
                    },
                    (const TypeDecl t) {
                        checkMarkerValues(t, mod.name);
                    },
                    (const AliasDecl _) {},
                    (const InterfaceDecl _) {},
                    (const ImportStmt _) {},
                    (const ConformDecl _) {},
                );
            }
        }

        _declarer.checkInhabited(programModules);
        _declarer.rejectGrowingTypes(programModules);
        rejectGrowingCalls();
        rejectUnsaidCalls();

        // A literal is seen each time it's typed, and one typed only by an attempt has no type.
        bool[Id!Expr] rangeChecked;
        foreach (literal; _numberLiterals)
        {
            if (literal.id in rangeChecked || literal.id !in _typing.exprTypes) continue;
            rangeChecked[literal.id] = true;
            checkLiteralRange(literal);
        }

        // Last, because an integer literal's type isn't final until everything's been checked.
        foreach (call; _typing.failing.byKey) _typing.exprTypes[call] = _typing.failing[call];
        _typing.constants = evaluateConstants(programModules, _types, _typing, _resolutions, _unevaluable,
            _negatedLiterals, _collector, _typing.markerValues);

        return _typing;
    }

    /// Reports each generic function that needs an instance of itself at ever larger type
    /// arguments: by calling itself or through other functions, and the witnesses their uses and
    /// loops find.
    private void rejectGrowingCalls()
    {
        Use!(Id!FunctionDecl)[] uses;
        void add(Id!FunctionDecl from, Id!FunctionDecl to, const(Type)[] args, Span span)
        {
            // What's already an error has been reported.
            if (!to.isValid || args.length == 0 || args.any!(a => _types.mentionsError(a))) return;
            uses ~= Use!(Id!FunctionDecl)(from, to, args, span);
        }
        void addWitnesses(Id!FunctionDecl from, const(Witness)[] witnesses, Span span)
        {
            foreach (w; witnesses)
            {
                add(from, w.func, w.typeArgs, span);
                addWitnesses(from, w.witnesses, span);
            }
        }
        bool generic(Id!FunctionDecl f) => f.isValid && isGenericFunction(f);
        foreach (reference; _references)
        {
            auto from = reference.site.function_;
            if (!generic(from)) continue;
            add(from, reference.func, reference.typeArgs, reference.span);
            addWitnesses(from, reference.witnesses, reference.span);
        }

        const(TypeParam)[] paramsOf(Id!FunctionDecl f) => _resolutions.typeParamsOf(f);
        string name(Id!FunctionDecl f) => _resolutions.declarations.functions[f].name;
        for (auto cycle = growingCycle(uses, &paramsOf, _types); cycle !is null; cycle = growingCycle(uses, &paramsOf, _types))
        {
            _collector.reportError(DiagnosticCode.PolymorphicRecursion, cycle[0].span,
                "`%s` can't be instantiated, as it would need endlessly many instances, each needing a larger one: %-(%s, then %), and so on"
                    .format(name(cycle[0].from), instancesAround(cycle, &paramsOf, _types, &describeInstance)));
            uses = uses.filter!(u => !cycle.canFind!(c => c.from == u.from)).array;
        }
    }

    /// Reports each name of something generic whose type arguments aren't all known, going by how it was last
    /// typed, when nothing else has been reported: a call in a program with no errors has none unknown.
    private void rejectUnsaidCalls()
    {
        if (_collector.diagnostics.any!(d => d.severity == Severity.Error)) return;
        bool[Id!Expr] seen;
        foreach (reference; _references)
        {
            if (!reference.name.isValid || reference.name in seen) continue;
            seen[reference.name] = true;
            auto k = _typing.typeArguments[reference.name].countUntil!(a => _types.mentionsError(a));
            if (k < 0) continue;
            auto params = reference.func.isValid ? _resolutions.typeParamsOf(reference.func) : null;
            _collector.reportError(DiagnosticCode.CannotInferTypeArgument, reference.span,
                "Nothing here says what %s; write the type arguments"
                    .format(k < params.length ? "`%s` is".format(params[k].name) : "its type arguments are"));
        }
    }

    /// `first<Int>`; and a parameter whose type is
    /// an interface name is shown by what it's given, as in `primes with r a Skipped<R>`.
    private string describeInstance(Id!FunctionDecl f, const(Type)[] args)
    {
        auto func = _resolutions.declarations.functions[f];
        auto declared = func.typeParams.length;
        auto shown = args[0 .. declared].map!(a => _types.describe(a)).array;
        auto text = "`%s%s`".format(func.name, shown.length > 0 ? "<%-(%s, %)>".format(shown) : "");
        string[] given;
        foreach (k, param; _resolutions.hiddenParams.get(f, null))
        {
            auto arg = args[declared + k];
            if (_types[arg].match!((const TypeParamData p) => p.param == param.id, _ => false)) continue;
            auto written = func.params.find!(p => _resolutions.sugarParams.get(p.type.id, Id!TypeParam.init) == param.id);
            if (written.empty) continue;
            given ~= "`%s` %s".format(written.front.name, withArticle(_types.describe(arg)));
        }
        return given.length > 0 ? "%s with %-(%s and %)".format(text, given) : text;
    }

    /// The lists checking adds to as it goes.
    private struct Found
    {
        Diagnostic[] diagnostics;
        Reference[] references;
    }

    /// What a block's statements read from around them: the typing of the lambdas they're in,
    /// and, when there's a `return` or a postfix `?` among them, what that's checked against, or
    /// which working out of the result it's collected for.
    private struct Around
    {
        size_t typing;
        bool leaves;
        Type returnType;
        size_t workedOut;
        Type errors;
        /// Whether a `return` among them didn't fit what its lambda was being asked to return.
        bool refused;
        /// The locals they read that a trial had left without a type, as an `if val` of a call
        /// whose lambda it didn't look in does.
        Seen[] open;

        bool holds(const Around now) const
        {
            return typing == now.typing && (!leaves || returnType == now.returnType && errors == now.errors && workedOut == now.workedOut);
        }
    }

    /// What was added to the returns a lambda's body collects.
    private struct Returned
    {
        InferredReturn* into;
        InferredReturn added;
    }

    /// What checking an expression against a type gave it: the type it has there, whether it or a
    /// part of its value was promoted to be that, a number literal that isn't its default type
    /// included, and whether a literal of its value holds no value of the type it became.
    private struct Fitted
    {
        Type type;
        bool promoted;
        bool misfit;

        /// This, counting `part`, a part of its value.
        Fitted and(const Fitted part) const => Fitted(type, promoted || part.promoted, misfit || part.misfit);
    }

    /// Where an attempt began, which is everything `takeBack` needs to undo it.
    private struct Begun
    {
        size_t written, diagnostics, references, kept, standing;
        bool recording;
        InferredReturn* returns;
        InferredReturn returned;
    }

    /// Begins an attempt: checking that `takeBack` undoes entirely, or `keep` lets stand.
    private Begun beginAttempt(BodyContext ctx)
    {
        auto begun = Begun(journal.changes.length, _collector.diagnostics.length, _references.length, _returned.length,
            _standing.length, journal.recording, ctx.inferred);
        if (ctx.inferred !is null) begun.returned = *ctx.inferred;
        journal.recording = true;
        _trying++;
        return begun;
    }

    /// Whether anything has been reported as wrong since `begun`.
    private bool failed(const Begun begun)
    {
        return _collector.diagnostics[begun.diagnostics .. $].any!(d => d.severity == Severity.Error);
    }

    private void takeBack(Begun begun)
    {
        journal.rollBack(begun.written);
        _collector.dropAfter(begun.diagnostics);
        _standing.length = begun.standing;
        _standing.assumeSafeAppend();
        _references.length = begun.references;
        _references.assumeSafeAppend();
        if (begun.returns !is null)
        {
            *begun.returns = begun.returned;
            foreach (kept; _returned[begun.kept .. $])
            {
                if (kept.into !is begun.returns) continue;
                begun.returns.values ~= kept.added.values;
                begun.returns.types ~= kept.added.types;
                begun.returns.nones ~= kept.added.nones;
                begun.returns.errors ~= kept.added.errors;
                begun.returns.errorSpans ~= kept.added.errorSpans;
            }
        }
        endAttempt(begun);
    }

    private void keep(Begun begun)
    {
        // With nothing around it to take them back, what it wrote stands.
        if (!begun.recording)
        {
            journal.changes.length = begun.written;
            journal.changes.assumeSafeAppend();
        }
        endAttempt(begun);
    }

    private void endAttempt(Begun begun)
    {
        journal.recording = begun.recording;
        _trying--;
        if (_trying > 0) return;
        foreach (diagnostic; _aside.diagnostics) _collector.report(diagnostic);
        _references ~= _aside.references;
        _aside = Found.init;
        _returned = null;
        foreach (problems; _standing) reportStatements(problems);
        _standing = null;
    }

    /// Reports `problems`, found typing a block's statements, as standing: now when no attempt
    /// is open, and otherwise when the attempts around them are all let stand.
    private void standStatements(Diagnostic[] problems)
    {
        if (problems.length == 0) return;
        if (_trying > 0) _standing ~= problems;
        else reportStatements(problems);
    }

    private void reportStatements(const(Diagnostic)[] problems)
    {
        foreach (problem; problems)
        {
            if (problem in _statementsReported) continue;
            // What an `apart` holds is reported only if what set it off stands.
            if (_apartDepth == 0) _statementsReported[problem] = true;
            _collector.report(cast() problem);
        }
    }

    /// Does `work`, which an attempt has set off but which stands whatever becomes of the attempt.
    private void apart(scope void delegate() work)
    {
        if (_trying == 0) return work();
        auto trying = _trying, trials = _trials, recording = journal.recording, aside = _aside, returned = _returned;
        auto testing = _testing, reading = _reading, standing = _standing;
        auto diagnostics = _collector.diagnostics.length, references = _references.length;
        _standing = null;
        _apartDepth++;
        _trying = 0;
        _trials = 0;
        _testing = 0;
        _reading = null;
        _aside = Found.init;
        _returned = null;
        journal.recording = false;
        work();
        aside.diagnostics ~= _collector.dropAfter(diagnostics);
        aside.references ~= _references[references .. $];
        _references.length = references;
        _references.assumeSafeAppend();
        _trying = trying;
        _trials = trials;
        _testing = testing;
        _reading = reading;
        _aside = aside;
        _returned = returned;
        _standing = standing;
        _apartDepth--;
        journal.recording = recording;
    }

    /// A check of an expression: against `expected`, or with nothing expected, in a trial or not.
    /// `open` is for a lambda whose parameters are `expected`'s and whose result is left to its
    /// body: 1, or more by how `typeLambda` finds it. For another it's typed toward `expected`.
    private struct Asked
    {
        Id!Expr expr;
        Type expected;
        bool trial;
        ubyte open;
        /// Which of an operator's rows, counted from 1, a test tried it as.
        ubyte row;
    }

    /// The type a check read a local as having.
    private struct Seen
    {
        SymbolId symbol;
        Type type;
    }

    /// What a check that's being remembered has read from around its expression: the locals
    /// declared outside it, and whether a `return` or postfix `?` in it read where it returns to.
    private struct Reading
    {
        Seen[] seen;
        bool leaves;
        /// How many diagnostics have been looked at for an error, and how many attempts it began
        /// inside: an error in an attempt begun inside it is taken back, unless the attempt
        /// passes, which it then doesn't.
        size_t looked, trying;
        /// Whether an error has been reported in it, and what it had read by then. Everything
        /// a check does before its first error depends only on what it read before it, so a
        /// check that fails fails again while those are as they were.
        bool erred;
        Seen[] beforeError;
        /// What the lambda whose result is being worked out returned when it began.
        InferredReturn returnedBefore;
        /// How many of `_standing` there were when it began.
        size_t standing;
        /// How many times a trial had left a type to a lambda's body when it began.
        size_t leftBefore;
    }

    /// Notes in `reading` whether an error has been reported since it began.
    private void noteErrors(Reading* reading)
    {
        if (reading.erred || _trying != reading.trying) return;
        if (reading.looked > _collector.diagnostics.length) reading.looked = _collector.diagnostics.length;
        foreach (d; _collector.diagnostics[reading.looked .. $])
        {
            if (d.severity != Severity.Error) continue;
            reading.erred = true;
            reading.beforeError = reading.seen.dup;
            break;
        }
        reading.looked = _collector.diagnostics.length;
    }

    /// What a check found, with what it read from around its expression, which has to be as it
    /// was for the check to find the same again.
    private struct Remembered
    {
        Fitted fitted;
        bool failed;
        /// Whether the expression was accepted as what it is with nothing expected.
        bool own;
        Diagnostic[] problems;
        /// The problems of the blocks whose statements stood with it.
        Diagnostic[][] standing;
        Seen[] seen;
        bool leaves;
        Type returnType, errors;
        size_t workedOut;
        /// What its `return`s and `?`s added to what the lambda returns, while its result is
        /// being worked out.
        InferredReturn returned;
        /// The type and the promotion recorded for the expression itself, which what's around
        /// it may read, and for a call that can fail, what it returns.
        Type type, promotion, failing;
        /// Whether it left a type to a lambda's body, as a trial does.
        bool leftToLambda;
    }

    /// What a test found.
    private struct Tried
    {
        Fitted fitted;
        bool failed;
        /// Whether all that was wrong is that a lambda's body would have to be checked again
        /// with other parameter types.
        bool onlyStands;
        /// Whether all that was wrong is that something in it needs a type from where it goes.
        bool onlyUntyped;
    }

    private size_t resultWorkedOut(BodyContext ctx)
    {
        return ctx.inferred is null || _resultsWorkedOut.length == 0 ? 0 : _resultsWorkedOut[$ - 1];
    }

    /// What's remembered of the check `asked`, when everything it read is as it was.
    private const(Remembered)* recall(Asked asked, BodyContext ctx)
    {
        auto entries = asked in _remembered;
        if (entries is null) return null;
        foreach (ref entry; *entries)
        {
            if (entry.leaves && (entry.returnType != ctx.returnType || entry.errors != ctx.errors || entry.workedOut != resultWorkedOut(ctx))) continue;
            if (!entry.seen.all!(s => _typing.symbolTypes.get(s.symbol, Type.init) == s.type)) continue;
            if (entry.leftToLambda) _leftToLambdas++;
            return &entry;
        }
        return null;
    }

    /// Notes that `symbol` was read as `type`, for the check being remembered. Only a local in a
    /// lambda can be another type the next time: its parameters, and what's declared from them.
    /// So can one a trial leaves without a type.
    private void noteRead(SymbolId symbol, Type type)
    {
        auto open = _types.mentionsError(type);
        if (!open && (_reading.length == 0 || _lambdaTypings.length == 0)) return;
        if (!symbol.match!((const Id!Param _) => true, (const Id!VarDecl _) => true, _ => false)) return;
        if (open && _openRead !is null) *_openRead ~= Seen(symbol, type);
        if (_reading.length == 0) return;
        auto reading = _reading[$ - 1];
        noteErrors(reading);
        if (!reading.seen.canFind!(s => s.symbol == symbol)) reading.seen ~= Seen(symbol, type);
    }

    private bool declaredIn(SymbolId symbol, Span span)
    {
        auto at = symbol.match!(
            (const Id!Param p) {
                auto param = p in _resolutions.declarations.params;
                return param is null ? Span.init : (*param).nameSpan;
            },
            (const Id!VarDecl v) {
                auto local = v in _resolutions.declarations.locals;
                return local is null ? Span.init : (*local).nameSpan;
            },
            _ => Span.init,
        );
        return at.file == span.file && at.start >= span.start && at.end <= span.end;
    }

    /// What `found` read is read by the check around it too. When it had an error, what it read
    /// before that is `beforeError`, which the check around it read before the error too.
    private void readAround(const(Seen)[] seen, bool leaves, BodyContext ctx, const(Seen)[] beforeError = null, bool erred = false)
    {
        if (_reading.length > 0)
        {
            auto around = _reading[$ - 1];
            void read(const(Seen)[] these)
            {
                foreach (one; these)
                {
                    if (!around.seen.canFind!(s => s.symbol == one.symbol)) around.seen ~= one;
                }
            }
            if (erred && _trying > around.trying)
            {
                // It failed in an attempt begun inside the check around, which is taken back, so
                // all that check can learn is that it failed.
                read(beforeError);
            }
            else
            {
                if (erred && !around.erred && _trying == around.trying)
                {
                    read(beforeError);
                    around.erred = true;
                    around.beforeError = around.seen.dup;
                    around.looked = _collector.diagnostics.length;
                }
                else noteErrors(around);
                read(seen);
            }
        }
        if (leaves && ctx.leaves !is null) *ctx.leaves = true;
    }

    /// Remembers that the check `asked` of `expr` found `found`, having read `reading`.
    private void remember(Asked asked, const Expr expr, BodyContext ctx, const Reading reading, Remembered found)
    {
        found.seen = (found.failed && reading.erred ? reading.beforeError : reading.seen).dup;
        found.standing = _standing[min(reading.standing, _standing.length) .. $].dup;
        found.leaves = reading.leaves;
        found.leftToLambda = _leftToLambdas > reading.leftBefore;
        found.returnType = ctx.returnType;
        found.errors = ctx.errors;
        found.workedOut = resultWorkedOut(ctx);
        if (ctx.inferred !is null) found.returned = addedSince(*ctx.inferred, reading.returnedBefore);
        found.type = _typing.exprTypes.get(expr.id, Type.init);
        found.promotion = _typing.promotions.get(expr.id, Type.init);
        found.failing = _typing.failing.get(expr.id, Type.init);
        _remembered.require(asked) ~= found;
    }

    /// Ends `reading`, the innermost: what `expr` declares itself isn't read from around it.
    private void endReading(ref Reading reading, const Expr expr, BodyContext ctx)
    {
        noteErrors(&reading);
        _reading.length--;
        _reading.assumeSafeAppend();
        reading.seen = reading.seen.filter!(s => !declaredIn(s.symbol, expr.span)).array;
        reading.beforeError = reading.beforeError.filter!(s => !declaredIn(s.symbol, expr.span)).array;
        readAround(reading.seen, reading.leaves, ctx, reading.beforeError, reading.erred);
    }

    /// Does `work`, the check `asked` of `expr`, and remembers what it found.
    private Fitted remembering(Asked asked, const Expr expr, BodyContext ctx, scope Fitted delegate(BodyContext) work)
    {
        auto reported = _collector.diagnostics.length;
        Reading reading;
        reading.looked = reported;
        reading.standing = _standing.length;
        reading.leftBefore = _leftToLambdas;
        reading.trying = _trying;
        if (ctx.inferred !is null) reading.returnedBefore = *ctx.inferred;
        _reading ~= &reading;
        auto inside = ctx;
        inside.leaves = &reading.leaves;
        auto fitted = work(inside);
        auto problems = _collector.diagnostics[reported .. $].dup;
        endReading(reading, expr, ctx);
        remember(asked, expr, ctx, reading,
            Remembered(fitted, problems.any!(d => d.severity == Severity.Error), false, problems));
        return fitted;
    }

    /// What `now` holds that `before`, what it held earlier, didn't.
    private static InferredReturn addedSince(const InferredReturn now, const InferredReturn before)
    {
        return InferredReturn(now.values[before.values.length .. $], now.types[before.types.length .. $].dup,
            now.nones[before.nones.length .. $].dup, now.errors[before.errors.length .. $].dup,
            now.errorSpans[before.errorSpans.length .. $].dup);
    }

    /// Adds to `into` what `added` holds that it doesn't yet: a check found again returns what it
    /// returned, though what it once added may have been taken back with an attempt around it.
    private static void addReturned(InferredReturn* into, const InferredReturn added)
    {
        foreach (i, value; added.values)
        {
            if (into.values.canFind!(v => v.id == value.id)) continue;
            into.values ~= value;
            into.types ~= added.types[i];
        }
        foreach (none; added.nones) if (!into.nones.canFind(none)) into.nones ~= none;
        foreach (i, error; added.errors)
        {
            if (into.errorSpans.canFind(added.errorSpans[i])) continue;
            into.errors ~= error;
            into.errorSpans ~= added.errorSpans[i];
        }
    }

    /// What the check `known` found of `expr`, without doing it again: its problems are reported,
    /// what it read is read and what it returned is returned, but of what it recorded, only the
    /// expression's own type is.
    private Fitted again(const Remembered known, const Expr expr, BodyContext ctx)
    {
        // What it read before its first error is read before that error is reported again.
        readAround(known.seen, known.leaves, ctx);
        if (ctx.inferred !is null) addReturned(ctx.inferred, known.returned);
        foreach (problem; known.problems) _collector.report(cast() problem);
        foreach (problems; known.standing) standStatements(cast(Diagnostic[]) problems);
        if (known.type != Type.init) _typing.exprTypes[expr.id] = known.type;
        if (known.failing != Type.init) _typing.failing[expr.id] = known.failing;
        if (known.promotion != Type.init) _typing.promotions[expr.id] = known.promotion;
        else if (expr.id in _typing.promotions) _typing.promotions.remove(expr.id);
        return known.fitted;
    }

    /// Tests the check `asked`, which `work` does: in an attempt that's taken back, unless what
    /// it would find is remembered.
    private Tried tried(Asked asked, BodyContext ctx, scope Fitted delegate() work)
    {
        static Tried found(Fitted fitted, bool failed, const(Diagnostic)[] problems)
        {
            bool only(const(DiagnosticCode)[] codes...)
            {
                auto errors = problems.filter!(d => d.severity == Severity.Error);
                return !fitted.misfit && !errors.empty && errors.all!(d => codes.canFind(d.code));
            }
            with (DiagnosticCode) return Tried(fitted, failed || fitted.misfit, only(LambdaTypesStand),
                only(UntypedNone, UntypedEmptyArray, CannotInferTypeArgument));
        }
        if (auto known = recall(asked, ctx))
        {
            readAround(known.seen, known.leaves, ctx);
            return found(known.fitted, known.failed, known.problems);
        }
        auto begun = beginAttempt(ctx);
        _testing++;
        auto fitted = work();
        _testing--;
        auto tried = found(fitted, failed(begun), _collector.diagnostics[begun.diagnostics .. $]);
        takeBack(begun);
        return tried;
    }

    /// What `work` does in a trial: a test in which a lambda's body isn't looked at.
    private T asTrial(T)(scope T delegate() work)
    {
        _trials++;
        _testing++;
        scope (exit)
        {
            _trials--;
            _testing--;
        }
        return work();
    }

    /// Notes a use of the generic `func` from `site`, for `rejectGrowingCalls` and `rejectUnsaidCalls`. For a
    /// constructor or a marker, `func` isn't valid.
    private void noteUse(Site site, Span span, Id!FunctionDecl func, const(Type)[] typeArgs, const(Witness)[] witnesses,
        Id!Expr name = Id!Expr.init)
    {
        if (func.isValid ? !isGenericFunction(func) : typeArgs.length == 0) return;
        site.unsettled = null;
        _references ~= Reference(site, span, func, cast(Type[]) typeArgs, cast(Witness[]) witnesses, name);
    }

    /// Notes a use of something generic by the name `g` is written with. `sum` says it's what builds its sum.
    private void noteNamed(Site site, const Generic g, bool sum, const(Witness)[] witnesses)
    {
        noteUse(site, g.span, sum ? Id!FunctionDecl.init : g.func, _typing.typeArguments[g.name], witnesses, g.name);
    }

    /// Notes a function that syntax uses, as `noteUse` does.
    private void noteSyntaxUse(Site site, Span span, const SyntaxUse use)
    {
        if (use.use.found) noteUse(site, span, use.use.func, use.use.typeArgs, use.use.witnesses);
    }

    /// Reports a constant whose type isn't one a constant can have, which uses then don't report
    /// again. One with no type written has its type worked out when it's first needed.
    private void declareConstant(const ConstDecl constant, string moduleName)
    {
        if (constant.type is null) _untypedConstants[constant.id] = moduleName;
        auto type = constant.type is null ? _types.error : constantType(_declarer.resolveType(*constant.type), constant.type.span);
        _typing.symbolTypes[SymbolId(constant.id)] = type;
    }

    /// `type`, or `error` once it's reported at `span` for not being a type a constant can have.
    private Type constantType(Type type, Span span)
    {
        bool[Type] visiting;
        auto offending = nonConstantPart(type, visiting);
        if (offending == Type.init) return type;
        auto inside = offending == type ? "" : ", which holds `%s`".format(_types.describe(offending));
        _collector.reportError(DiagnosticCode.InvalidConstantType, span,
            "A top-level constant can't be `%s`%s; it can be a Bool, a number, a String, Unit, or a product, sum, tuple or option of those"
                .format(_types.describe(type), inside));
        return _types.error;
    }

    /// Works out the type of `c`, a constant with no type written, from its initializer, checking
    /// it, if that hasn't been started. Whatever needs its type asks for this first, so the order
    /// constants and functions are checked in doesn't matter. One reached again while its type is
    /// being worked out is in a cycle, which evaluating constants reports, and is an error until then.
    private void settleConstant(Id!ConstDecl c)
    {
        auto moduleName = c in _untypedConstants;
        if (moduleName is null || c in _constantsStarted) return;
        _constantsStarted[c] = true;
        apart(() {
            auto constant = _resolutions.declarations.constants[c];
            if (stackNearlyFull())
            {
                _collector.reportError(DiagnosticCode.CompilerFailure, constant.nameSpan, tooDeep("`%s`'s type".format(constant.name)));
                _unevaluable[c] = true;
                return;
            }
            auto reported = _collector.diagnostics.length;
            auto type = _types.error;
            if (requireConstantExpr(constant.value))
            {
                type = _declarer.requireTyped(synthesize(constant.value, BodyContext(Site(*moduleName), _types.error)),
                    constant.value.span);
                requireConstantParts(constant.value);
            }
            if (type != _types.error) type = constantType(type, constant.nameSpan);
            auto hidden = constant.isPrivate ? null : privateTypeIn(type);
            if (hidden !is null)
            {
                _collector.reportError(DiagnosticCode.PrivateTypeExposed, constant.nameSpan,
                    ("`%s` is private, so it can't appear in a public constant's type, and `%s` is `%s`; "
                        ~ "make `%s` private or `%s` public").format(hidden, constant.name, _types.describe(type), constant.name, hidden));
            }
            _typing.symbolTypes[SymbolId(c)] = type;
            // One that's an error only for being in a cycle is left for evaluating to report.
            if (_collector.diagnostics.length > reported) _unevaluable[c] = true;
        });
    }

    /// The part of `type` that keeps it from being a constant's type, `type` itself or one inside
    /// it, or `Type.init` if there's none. `visiting` are the declared types already being looked
    /// through, which a type that holds itself reaches again.
    private Type nonConstantPart(Type type, ref bool[Type] visiting)
    {
        if (type in visiting) return Type.init;
        Type within(const(Type)[] parts)
        {
            foreach (part; parts)
            {
                auto found = nonConstantPart(part, visiting);
                if (found != Type.init) return found;
            }
            return Type.init;
        }
        return _types[type].match!(
            (const Primitive p) => p.kind == Primitive.Kind.Never ? type : Type.init,
            // Already reported.
            (const ErrorType _) => Type.init,
            (const OptionData option) => nonConstantPart(option.inner, visiting),
            (const TupleData tuple) => within(tuple.elements),
            (const NominalData nominal) {
                if (_declarer.isIntrinsic(nominal.decl) || _declarer.isHandle(nominal.decl) || isDictionary(type)) return type;
                visiting[type] = true;
                auto members = _declarer.membersOf(type);
                if (members.length > 0) return within(members);
                return within(_declarer.fieldsOf(type).map!(f => f.type).array);
            },
            _ => type,
        );
    }

    /// What the bounds of `func`'s type parameters name, and the functions they supply inside it.
    /// Reports two bounds of one of `params` to the same interface that differ only in arguments
    /// the interface's results alone mention: a type has one conformance to an interface, which
    /// says what those are, so no type could meet both.
    private void rejectImpossibleBounds(const(TypeParam)[] params)
    {
        foreach (param; params) rejectImpossibleBounds(param.name, param.span, _typing.bounds.get(param.id, null));
    }

    /// Reports, at `span`, a pair of `bounds` on the type parameter `name` that no type satisfies,
    /// the later of them from `from` on.
    private void rejectImpossibleBounds(string name, Span span, const(Bound)[] bounds, size_t from = 0)
    {
        foreach (j, later; bounds)
        {
            if (!later.valid || j < from) continue;
            foreach (earlier; bounds[0 .. j])
            {
                if (!earlier.valid || earlier.decl != later.decl || earlier.args == later.args) continue;
                if (argumentParameters(later.decl).any!(i => earlier.args[i] != later.args[i])) continue;
                if (from > 0)
                {
                    // A test asks for less than the bounds already say, not something else.
                    _collector.reportError(DiagnosticCode.InvalidBound, span,
                        "`%s` is already %s, so it can't also be %s: a type has one conformance to `%s`, and the bounds already say which"
                            .format(name, withArticle(_declarer.describe(earlier)), withArticle(_declarer.describe(later)),
                                _resolutions.declarations.interfaces[later.decl].name));
                    return;
                }
                _collector.reportError(DiagnosticCode.InvalidBound, span,
                    "`%s` can't be both %s and %s: a type has one conformance to `%s`, which says what %s"
                        .format(name, withArticle(_declarer.describe(earlier)), withArticle(_declarer.describe(later)),
                            _resolutions.declarations.interfaces[later.decl].name,
                            resultOnlyParameters(later.decl).map!(i => "`" ~ _resolutions.declarations.interfaces[later.decl]
                                .typeParams[i].name ~ "`").join(" and ") ~ (resultOnlyParameters(later.decl).length == 1 ? " is" : " are")));
                return;
            }
        }
    }

    private void declareBounds(const FunctionDecl func)
    {
        if (func.kind != FunctionKind.ordinary)
        {
            rejectBounds(func.typeParams, "An intrinsic's type parameter can't have a bound");
            return;
        }
        _declarer.declareBounds(_resolutions.typeParamsOf(func.id));
        _declarer.declareBounds(_resolutions.resultFloors.get(func.id, null));
        _declarer.declareBoundFunctions(func.id);
        rejectImpossibleBounds(_resolutions.typeParamsOf(func.id));
        // Two bounds that declare the same function supply one function.
        Id!FunctionDecl[] distinct;
        foreach (supplied; _resolutions.boundFunctions.get(func.id, null))
        {
            auto same = distinct.find!(d => _resolutions.declarations.functions[d].name == _resolutions.declarations.functions[supplied].name
                && _typing.symbolTypes[SymbolId(d)] == _typing.symbolTypes[SymbolId(supplied)]);
            if (same.empty) distinct ~= supplied;
            else _repeatedBounds[supplied] = same.front;
        }
    }

    private void rejectBounds(const(TypeParam)[] params, string message)
    {
        foreach (param; params)
        {
            if (param.bounds.length > 0) _collector.reportError(DiagnosticCode.InvalidBound, param.bounds[0].span, message);
        }
    }

    /// `candidates` without the functions a bound supplies that another bound supplies already,
    /// and without those a nearer function of the same parameters hides.
    private const(Candidates) distinct(const Candidates candidates)
    {
        // Nested defs hide every other function, and no bound supplies one.
        if (candidates.nested.length > 0) return candidates;
        auto unhidden = unshadowed(candidates);
        if (_repeatedBounds.length == 0 || !unhidden.groups.joiner.any!(f => (f in _repeatedBounds) !is null)) return unhidden;
        Candidates kept;
        foreach (group; unhidden.groups) kept.groups ~= group.filter!(f => f !in _repeatedBounds).array.dup;
        kept.sources = unhidden.sources.dup;
        kept.exporters = unhidden.exporters.dup;
        kept.scopeModule = unhidden.scopeModule;
        return kept;
    }

    /// `candidates` without what a nearer function hides: in each group, what its module doesn't
    /// give, and among a scope's imports, what one at a nearer level does with the same parameters.
    private const(Candidates) unshadowed(const Candidates candidates)
    {
        auto all = candidates.groups.joiner;
        if (all.empty) return candidates;
        if (candidates.exporters.all!(e => e.length == 0) && candidates.scopeModule.length == 0) return uncovered(cast(Candidates) candidates);
        auto name = _resolutions.declarations.functions[all.front].name;
        const(Id!FunctionDecl)[] inScope = candidates.scopeModule.length > 0 ? scopeFunctions(candidates.scopeModule, name) : null;
        Candidates kept;
        foreach (i, group; candidates.groups)
        {
            auto exporter = i < candidates.exporters.length ? candidates.exporters[i] : null;
            const(Id!FunctionDecl)[] exported = exporter.length > 0 ? exportedFunctions(exporter, name) : null;
            kept.groups ~= group.filter!(f => (exporter.length == 0 || exported.canFind(f))
                && (i == 0 || inScope is null || inScope.canFind(f))).array.dup;
        }
        kept.sources = candidates.sources.dup;
        kept.exporters = candidates.exporters.dup;
        kept.scopeModule = candidates.scopeModule;
        return uncovered(kept);
    }

    /// `candidates` without each imported group that brings nothing another does, so imports that
    /// lead to the same functions count once, and without empty ones. It comes after what imports
    /// hide is left out, so a module hiding a function can't take another import's place.
    private static Candidates uncovered(Candidates candidates)
    {
        auto groups = candidates.groups;
        bool covered(size_t i)
        {
            if (groups[i].length == 0) return true;
            foreach (j, other; groups[1 .. $])
            {
                if (j + 1 == i || !groups[i].all!(f => other.canFind(f))) continue;
                if (groups[i].length < other.length || j + 1 < i) return true;
            }
            return false;
        }
        auto kept = iota(1, groups.length).filter!(i => !covered(i)).array;
        Candidates result;
        result.groups = [groups[0]] ~ kept.map!(i => groups[i]).array;
        string at(const string[] names, size_t i) => i < names.length ? names[i] : null;
        result.sources = [at(candidates.sources, 0)] ~ kept.map!(i => at(candidates.sources, i)).array;
        result.exporters = [at(candidates.exporters, 0)] ~ kept.map!(i => at(candidates.exporters, i)).array;
        result.scopeModule = candidates.scopeModule;
        return result;
    }

    /// A function a module reaches, at how near it is: 0 for its own, 1 through an import or
    /// forward that lists its name, 2 through one that brings every name.
    private static struct Leveled
    {
        Id!FunctionDecl func;
        int level;
    }

    /// The functions named `name` that importing `m` brings: its own public ones and those it
    /// forwards, without any a nearer one of the same parameters hides.
    private const(Id!FunctionDecl)[] exportedFunctions(string m, string name)
    {
        auto byModule = name in _exported;
        if (byModule is null)
        {
            _exported[name] = exportTable(name);
            byModule = name in _exported;
        }
        return (*byModule).get(m, null);
    }

    /// What every module exports as functions named `name`. Each round works out every module's
    /// from what the last round gave, so the order modules are checked in never changes it.
    private const(Id!FunctionDecl)[][string] exportTable(string name)
    {
        auto modules = _resolutions.moduleScopes.keys.sort.array;
        const(Id!FunctionDecl)[][string] current;
        foreach (m; modules) current[m] = _resolutions.publicFunctions(m, name);
        foreach (_; 0 .. modules.length + 2)
        {
            const(Id!FunctionDecl)[][string] next;
            foreach (m; modules)
            {
                auto entries = _resolutions.publicFunctions(m, name).map!(f => Leveled(f, 0)).array;
                foreach (forward; _resolutions.forwardImports.get(m, null))
                {
                    if (forward.names.length > 0 && !forward.names.canFind(name)) continue;
                    foreach (f; current.get(forward.target, null)) entries ~= Leveled(f, forward.names.length > 0 ? 1 : 2);
                }
                next[m] = nearest(entries);
            }
            if (modules.all!(m => sameSet(next[m], current[m]))) return next;
            current = next;
        }
        assert(false, "forwards with no cycle settle");
    }

    private static bool sameSet(const(Id!FunctionDecl)[] a, const(Id!FunctionDecl)[] b)
    {
        return a.length == b.length && a.all!(f => b.canFind(f));
    }

    /// The functions named `name` that a plain name finds in `m`, apart from those of its bounds:
    /// its own, then what each import brings, without any a nearer one of the same parameters hides.
    private const(Id!FunctionDecl)[] scopeFunctions(string m, string name)
    {
        auto entries = _resolutions.moduleScopes[m].functionsNamed(name).map!(f => Leveled(f, 0)).array;
        foreach (access; _resolutions.moduleScopes[m].imports)
        {
            auto level = access.names.canFind(name) ? 1 : access.everyName ? 2 : 0;
            if (level == 0) continue;
            foreach (f; exportedFunctions(access.name, name)) entries ~= Leveled(f, level);
        }
        return nearest(entries);
    }

    /// The functions of `entries`, each at the nearest level it's found at, without those that a
    /// function at a nearer level hides by taking the same parameters.
    private Id!FunctionDecl[] nearest(Leveled[] entries)
    {
        Leveled[] each;
        foreach (entry; entries)
        {
            auto at = each.countUntil!(e => e.func == entry.func);
            if (at < 0) each ~= entry;
            else if (entry.level < each[at].level) each[at].level = entry.level;
        }
        return each.filter!(e => !each.any!(n => n.level < e.level && sameOverload(n.func, e.func)))
            .map!(e => e.func).array;
    }

    /// Whether `a` and `b` couldn't be overloads in one module.
    private bool sameOverload(Id!FunctionDecl a, Id!FunctionDecl b)
    {
        return sameParameters(a, b);
    }

    /// Declares the shared fields of the sum `decl`, if it has them, for it and each of its
    /// markers, and reports a member that can't provide them, or values on a member of a sum without them.
    private void declareSharedFields(const TypeDecl decl)
    {
        if (decl.sharedFields.length == 0)
        {
            // Resolution reported `()`.
            if (decl.emptyParens) return;
            foreach (member; decl.members)
            {
                if (!member.hasValues) continue;
                _collector.reportError(DiagnosticCode.InvalidSumMember, member.type.span,
                    "`%s` is given values, but `%s` has no shared fields for them; declare them after its name, as `type %s(name: Type) = ...`"
                        .format(printTypeExpr(member.type), decl.name, decl.name));
            }
            return;
        }
        if (decl.typeParams.length > 0)
        {
            _collector.reportError(DiagnosticCode.NotSupportedYet, decl.nameSpan, "A sum with shared fields can't be generic yet");
            return;
        }

        auto sum = _typing.nominalTypes[decl.id];
        FieldInfo[] fields;
        foreach (field; decl.sharedFields)
        {
            auto type = _declarer.resolveType(field.type);
            bool[Type] visiting;
            auto offending = nonConstantPart(type, visiting);
            bool[Type] looked;
            if (offending != Type.init)
            {
                auto inside = offending == type ? "" : ", which holds `%s`".format(_types.describe(offending));
                _collector.reportError(DiagnosticCode.InvalidConstantType, field.type.span,
                    ("A shared field can't be `%s`%s, since a marker gives it a constant; it can be a Bool, a number, a String, "
                        ~ "Unit, or a product, sum, tuple or option of those").format(_types.describe(type), inside));
                type = _types.error;
            }
            else if (holdsSum(type, sum, looked))
            {
                _collector.reportError(DiagnosticCode.InvalidConstantType, field.type.span,
                    "A shared field of `%s` can't hold `%s` or one of its members yet".format(decl.name, decl.name));
                type = _types.error;
            }
            fields ~= FieldInfo(field.name, type);
        }
        _typing.sharedFields[decl.id] = fields;

        auto names = fields.map!(f => f.name).join(", ");
        SharedProvider[] providers;
        foreach (member; decl.members)
        {
            auto marker = memberDecl(member);
            auto provision = Provision.none;
            string problem;
            if (member.hasValues && member.values.length != fields.length)
            {
                _collector.reportError(DiagnosticCode.WrongArgumentCount, member.type.span,
                    "`%s` gives %s value%s, but `%s` has %s shared field%s: %s".format(printTypeExpr(member.type),
                        member.values.length, member.values.length == 1 ? "" : "s", decl.name, fields.length,
                        fields.length == 1 ? "" : "s", names));
            }
            else if (!member.hasValues && member.owned && marker.isValid && isMarkerDecl(marker))
            {
                problem = "`%1$s` needs a value for each of `%2$s`'s shared fields, as `%1$s(%3$s)`"
                    .format(printTypeExpr(member.type), decl.name, names);
            }
            else if (!member.hasValues)
            {
                auto type = _declarer.memberTypeOf(member);
                // A member that isn't one is reported already.
                if (type is null) continue;
                if (isProduct(*type))
                {
                    size_t[] own;
                    if (ownSharedFields(decl, member, *type, fields, own)) providers ~= SharedProvider(Provision.ownFields, own);
                    else providers ~= SharedProvider(Provision.none);
                    continue;
                }
                problem = ("A member of `%s` is a marker with its values, as `Name(%s)`, or a product with fields of those "
                    ~ "names and types, since `%s` has shared fields; `%s` is neither")
                    .format(decl.name, names, decl.name, printTypeExpr(member.type));
            }
            if (problem !is null) _collector.reportError(DiagnosticCode.InvalidSumMember, member.type.span, problem);
            if (marker.isValid && member.hasValues)
            {
                provision = Provision.markerValues;
                _typing.markerSums[marker] = decl.id;
            }
            if (_declarer.memberTypeOf(member) !is null) providers ~= SharedProvider(provision);
        }
        _typing.sharedProviders[decl.id] = providers;
    }

    /// Whether `type` is a product: a declared type with fields, or with empty parentheses.
    private bool isProduct(Type type)
    {
        return _types[type].match!(
            (const NominalData nominal) {
                auto declared = _resolutions.declarations.types[nominal.decl];
                return (declared.fields.length > 0 || declared.emptyParens) && declared.members.length == 0
                    && !declared.native && !declared.intrinsic;
            },
            _ => false,
        );
    }

    /// Finds, for each of the sum `decl`'s shared `fields`, the index of the field of that name in
    /// `type`, the product `member` is, in `own`; reports those it lacks or has at another type,
    /// and is false if there was one.
    private bool ownSharedFields(const TypeDecl decl, const SumMember member, Type type, const(FieldInfo)[] fields,
        out size_t[] own)
    {
        auto have = _declarer.fieldsOf(type);
        auto valid = true;
        string[] missing;
        foreach (field; fields)
        {
            auto index = have.countUntil!(f => f.name == field.name);
            if (index < 0)
            {
                missing ~= "`%s: %s`".format(field.name, _types.describe(field.type));
                valid = false;
                continue;
            }
            own ~= index;
            if (field.type == _types.error || have[index].type == _types.error)
            {
                valid = false;
            }
            else if (have[index].type != field.type)
            {
                _collector.reportError(DiagnosticCode.TypeMismatch, member.type.span,
                    "`%s`'s field `%s` is `%s`, but `%s`'s shared field `%s` is `%s`".format(_types.describe(type),
                        field.name, _types.describe(have[index].type), decl.name, field.name, _types.describe(field.type)));
                valid = false;
            }
        }
        if (missing.length > 0)
        {
            _collector.reportError(DiagnosticCode.InvalidSumMember, member.type.span,
                "`%s` is a member of `%s`, so it needs the shared field%s %-(%s, %) of its own".format(
                    _types.describe(type), decl.name, missing.length == 1 ? "" : "s", missing));
        }
        return valid;
    }

    /// The declaration a sum member names, or an invalid ID if it doesn't name one.
    private Id!TypeDecl memberDecl(const SumMember member)
    {
        auto symbol = member.type.id in _resolutions.typeResolutions;
        if (symbol is null) return Id!TypeDecl.init;
        return (*symbol).match!((const Id!TypeDecl t) => t, _ => Id!TypeDecl.init);
    }

    /// Whether `decl` is a marker: a type with no fields, members or parentheses.
    private bool isMarkerDecl(Id!TypeDecl decl)
    {
        auto declared = _resolutions.declarations.types[decl];
        return declared.fields.length == 0 && !declared.emptyParens && declared.members.length == 0
            && !declared.native && !declared.intrinsic;
    }

    /// Whether `type` is the sum `sum`, one of its members, or holds one. `visiting` are the
    /// declared types already being looked through.
    private bool holdsSum(Type type, Type sum, ref bool[Type] visiting)
    {
        if (type in visiting) return false;
        bool any(const(Type)[] parts)
        {
            foreach (part; parts)
            {
                if (holdsSum(part, sum, visiting)) return true;
            }
            return false;
        }
        return _types[type].match!(
            (const OptionData option) => holdsSum(option.inner, sum, visiting),
            (const TupleData tuple) => any(tuple.elements),
            (const NominalData nominal) {
                if (type == sum || _declarer.membersOf(sum).canFind(type)) return true;
                visiting[type] = true;
                auto members = _declarer.membersOf(type);
                return members.length > 0 ? any(members) : any(_declarer.fieldsOf(type).map!(f => f.type).array);
            },
            _ => false,
        );
    }

    /// Checks the values each marker of the sum `decl` gives its shared fields, as a constant's
    /// initializer is checked.
    private void checkMarkerValues(const TypeDecl decl, string moduleName)
    {
        auto fields = decl.id in _typing.sharedFields;
        if (fields is null) return;
        foreach (member; decl.members)
        {
            auto marker = memberDecl(member);
            if (!member.hasValues || member.values.length != fields.length || !marker.isValid) continue;
            auto reported = _collector.diagnostics.length;
            auto valid = true;
            foreach (i, value; member.values)
            {
                if ((*fields)[i].type == _types.error)
                {
                    valid = false;
                    continue;
                }
                if (!requireConstantExpr(value)) continue;
                check(value, (*fields)[i].type, BodyContext(Site(moduleName), _types.error));
                requireConstantParts(value);
            }
            if (valid && _collector.diagnostics.length == reported) _typing.markerValueExprs[marker] = member.values;
        }
    }

    /// The shared fields a value of `type` has: its own when it's a sum with them, and its sum's
    /// when it's a member that provides them.
    private const(FieldInfo)[] sharedFieldsOf(Type type)
    {
        return _types[type].match!(
            (const NominalData nominal) {
                if (auto sum = nominal.decl in _typing.markerSums) return _typing.sharedFields[*sum];
                return _typing.sharedFields.get(nominal.decl, null);
            },
            _ => null,
        );
    }

    private void checkConstant(const ConstDecl constant, string moduleName)
    {
        releaseHeldBack(SymbolId(constant.id));
        if (constant.type is null) return settleConstant(constant.id);
        auto type = _typing.symbolTypes[SymbolId(constant.id)];
        auto reported = _collector.diagnostics.length;
        if (type != _types.error && requireConstantExpr(constant.value))
        {
            // A constant expression can't contain a `return`, so nothing reads the return type.
            check(constant.value, type, BodyContext(Site(moduleName), _types.error));
            requireConstantParts(constant.value);
        }
        if (type == _types.error || _collector.diagnostics.length > reported)
        {
            _unevaluable[constant.id] = true;
        }
    }

    /// Reports the first part of `expr` that a constant can't be built from, if there is one.
    private bool requireConstantExpr(const Expr expr)
    {
        bool all(const(Expr)[] parts) => parts.all!(p => requireConstantExpr(p));
        if (isCall(expr)) return constantCall(expr, callArgs(expr));
        return expr.kind.match!(
            (const BoolLiteral _) => true,
            (const IntLiteral _) => true,
            (const FloatLiteral _) => true,
            (const StringLiteral _) => true,
            (const CharLiteral _) => true,
            (const InterpolatedString interpolated) => all(interpolated.parts),
            (const UnitLiteral _) => true,
            (const NoneLiteral _) => true,
            (const SomeExpr some) => requireConstantExpr(*some.value),
            (const TupleLiteral tuple) => all(tuple.elements),
            (const UnaryExpr unary) => requireConstantExpr(*unary.operand),
            (const BinaryExpr binary) => requireConstantExpr(*binary.left) && requireConstantExpr(*binary.right),
            (const Identifier _) => requireConstantName(expr),
            (const IsExpr _) => reportNonConstant(expr, "A top-level constant can't test a value with `is`"),
            (const MemberAccess access) => expr.id in _resolutions.resolutions || isModulePath(expr) || isModulePath(*access.object)
                ? requireConstantName(expr) : requireFieldOfConstant(*access.object),
            (_) => reportNonConstant(expr),
        );
    }

    /// Reports the call `expr` in a constant unless it constructs a value of `args`.
    private bool constantCall(const Expr expr, const Expr[] args)
    {
        return expr.id in _resolutions.constructions ? args.all!(a => requireConstantExpr(a))
            : expr.id in _resolutions.conversions
            ? reportNonConstant(expr, "A top-level constant can't convert a value; a literal takes the type it's written for without one")
            : reportNonConstant(expr, "A top-level constant can't call a function, only a type's constructor");
    }

    /// Reports `object`, whose field a constant reads, unless it's a constant's name or a field of one.
    private bool requireFieldOfConstant(const Expr object)
    {
        bool named()
        {
            auto symbol = object.id in _resolutions.resolutions;
            // Name resolution reports an unknown name.
            if (symbol is null) return isModulePath(object) || reportNonConstant(object);
            return (*symbol).match!(
                (const Id!ConstDecl _) => true,
                // A marker's shared field, which types report if it isn't one.
                (const Id!TypeDecl _) => true,
                _ => reportFieldOfNonConstant(object),
            );
        }
        return object.kind.match!(
            (const Identifier _) => named(),
            (const MemberAccess access) => object.id in _resolutions.resolutions || isModulePath(*access.object)
                ? named() : requireFieldOfConstant(*access.object),
            (_) => reportFieldOfNonConstant(object),
        );
    }

    private bool reportFieldOfNonConstant(const Expr object)
    {
        return reportNonConstant(object,
            "A top-level constant can read a field only of another constant, as `origin.x`, of a field of one, or of a marker, as `Earth.mass`");
    }

    /// Reports what a checked constant `expr` can't contain though it's built of the right parts:
    /// an operator that calls an operator function, an operator or a string interpolation on a value
    /// that isn't a scalar, and a member that isn't a field.
    private void requireConstantParts(const Expr expr)
    {
        if (expr.id in _typing.operators)
        {
            _collector.reportError(DiagnosticCode.NonConstantInitializer, expr.span,
                "This operator calls an operator function, and a top-level constant can't call a function");
            return;
        }
        bool scalar(const Expr operand, string what)
        {
            auto type = _typing.exprTypes.get(operand.id, _types.error);
            if (_types[type].match!((const Primitive _) => true, (const ErrorType _) => true, _ => false)) return true;
            _collector.reportError(DiagnosticCode.NonConstantInitializer, operand.span,
                "%s in a top-level constant takes a Bool, a number, a String or Unit, not `%s`".format(what, _types.describe(type)));
            return false;
        }
        void recurse(ref const Expr part)
        {
            requireConstantParts(part);
        }
        // The callee names the constructor.
        if (isCall(expr))
        {
            foreach (ref arg; callArgs(expr)) recurse(arg);
            return;
        }
        expr.kind.match!(
            (const InterpolatedString _) => eachChild(expr, (ref const Expr part) {
                scalar(part, "String interpolation");
                recurse(part);
            }),
            (const UnaryExpr _) => eachChild(expr, (ref const Expr operand) {
                scalar(operand, "An operator");
                recurse(operand);
            }),
            (const BinaryExpr binary) {
                if (scalar(*binary.left, "An operator")) scalar(*binary.right, "An operator");
                eachChild(expr, &recurse);
            },
            (const MemberAccess access) {
                if (expr.id in _resolutions.resolutions || isModulePath(*access.object)) return;
                if (expr.id in _typing.fieldIndexes || expr.id in _typing.sharedFieldReads) return recurse(*access.object);
                // Types have reported a member that isn't there.
                if (_typing.exprTypes.get(expr.id, _types.error) != _types.error) reportNonConstant(expr);
            },
            (_) => eachChild(expr, &recurse),
        );
    }

    private bool requireConstantName(const Expr name)
    {
        if (auto symbol = name.id in _resolutions.resolutions)
        {
            return (*symbol).match!(
                (const Id!ConstDecl _) => true,
                // A marker is its one value, and any other type's name is its constructor, which
                // types refuse.
                (const Id!TypeDecl _) => true,
                // Name resolution reports a module used as a value.
                (const Id!Module _) => true,
                (_) => reportNonConstant(name),
            );
        }
        // Name resolution reports an unknown name, but a member of a value is left to types.
        return isModulePath(name) || reportNonConstant(name);
    }

    private bool reportNonConstant(const Expr expr,
        string why = "A top-level constant can only be built from literals, operators, constructors and other constants")
    {
        _collector.reportError(DiagnosticCode.NonConstantInitializer, expr.span, why);
        return false;
    }

    /// The one place a number literal is reported that holds no value of the type it ended up with.
    private void checkLiteralRange(const Expr expr)
    {
        auto type = _typing.exprTypes[expr.id];
        auto why = expr.kind.match!(
            (const IntLiteral literal) => outOfRange(literal, (expr.id in _negatedLiterals) !is null, type),
            (const FloatLiteral literal) => outOfRange(literal, type),
            (_) => assert(0, "only number literals are recorded"),
        );
        if (why !is null) _collector.reportError(DiagnosticCode.LiteralOutOfRange, expr.span, why);
    }

    private void checkFunction(const FunctionDecl func)
    {
        _remembered = null;
        releaseHeldBack(SymbolId(func.id));
        if (func.id in _resolutions.resultFloors)
        {
            settleResult(func.id);
        }
        else if (func.body !is null)
        {
            auto returnType = _types[_typing.symbolTypes[SymbolId(func.id)]].match!(
                (const FunctionData fd)=>fd.ret,
                (_)=>_types.error
                );
            checkBody(*func.body, returnType, siteOf(func.id), func.testName !is null, func.returnType is null ? func.name : null);
        }
        if (func.body is null) return;
        if (_unhandled.length > 0) reportUnhandled(*func.body);
        rejectReadsBeforeChanges(*func.body);
        checkTailCalls(*func.body, signatureOf(_typing.symbolTypes[SymbolId(func.id)]).ret);
    }

    /// Checks each `tail` in `body`, a function's or lambda's that returns `returns`. Run once the body is
    /// typed, since what's called, and for a lambda what it returns, is known only then.
    private void checkTailCalls(const Expr body, Type returns)
    {
        void visit(ref const Expr expr)
        {
            auto lambda = expr.kind.match!((ref const Lambda l) => l.body, _ => null);
            if (lambda !is null)
            {
                auto type = _typing.exprTypes.get(expr.id, _types.error);
                if (_types.isFunction(type)) checkTailCalls(*lambda, signatureOf(type).ret);
                return;
            }
            expr.kind.match!(
                (ref const ReturnExpr ret) {
                    if (ret.tail) checkTailCall(*ret.value, returns);
                },
                (_) {},
            );
            eachChild(expr, &visit);
        }
        visit(body);
    }

    /// Reports `operand`, what `tail` is written before, when it can't be made with nothing left for the
    /// function, which returns `returns`, to do after it. One with an error of its own is left at that.
    private void checkTailCall(const Expr operand, Type returns)
    {
        void report(Span span, string message)
        {
            _collector.reportError(DiagnosticCode.InvalidTailCall, span, message);
        }

        auto passesOn = false;
        const(Expr)* call = &operand;
        if (auto marked = operand.kind.match!((ref const PropagateExpr p) => p.operand, _ => null))
        {
            call = marked;
            passesOn = true;
        }
        if (!isCall(*call))
        {
            return report(operand.span, "`tail` goes before a call, which takes the function's place; write `return` for any other value");
        }
        auto type = _typing.exprTypes.get(call.id, _types.error);
        if (type == _types.error || _types.mentionsError(type) || _types.mentionsError(returns)) return;
        if (call.id in _resolutions.constructions)
        {
            return report(call.span, "`tail` goes before a call of a function, and this constructs a value; write `return`");
        }
        if (call.id in _resolutions.conversions)
        {
            return report(call.span, "`tail` goes before a call of a function, and this converts a value; write `return`");
        }
        if (call.id in _typing.safeCalls)
        {
            return report(call.span, "`?.` makes this call only when there's a value, and wraps what it gives, so it isn't a tail call; write `return`");
        }
        if (call.id in _typing.fallbacks)
        {
            return report(call.span, "This means `x = f(x)`, which assigns what the call gives, so it isn't a tail call");
        }
        auto chosen = call.id in _typing.methodCallees;
        auto callee = chosen !is null ? chosen : calleeOf(call.id);
        if (callee !is null)
        {
            auto decl = _resolutions.declarations.functions[*callee];
            if (decl.kind == FunctionKind.native || decl.kind == FunctionKind.intrinsic)
            {
                return report(call.span, "`%s` isn't written in Silver, so `tail` can't call it; write `return`".format(decl.name));
            }
        }

        // One that can fail with nothing done about it is an error of its own, as is one that gives a type the
        // function can't return.
        auto failing = call.id in _typing.failing;
        if (!passesOn && failing !is null) return;
        if (failing is null && !_types.isErrorUnion(returns) && !isAssignable(type, returns)) return;
        if (passesOn && failing is null)
        {
            return report(operand.span, "`?` takes the value out of the option once the call is done, so it isn't a tail call; write `tail` before the call alone, or `return`");
        }
        auto gives = failing is null ? type : *failing;
        if (gives != returns)
        {
            return report(operand.span, "`tail` needs a call that gives exactly what the function returns, `%s`, and this gives `%s`; write `return`"
                .format(_types.describe(returns), _types.describe(gives)));
        }

        bool withCallee;
        string name;
        auto made = asMade(*call, withCallee, name);
        foreach (i, ref arg; made.args)
        {
            if (!made.isMarked(i)) continue;
            auto symbol = arg.kind.match!((ref const Identifier _) => arg.id in _resolutions.resolutions, _ => null);
            if (symbol !is null && (*symbol).match!((const Id!Param _) => true, _ => false)) continue;
            report(arg.span, "A `tail` call can change only a whole `mutable` parameter: this function's own variables are gone once the call starts; write `return`");
        }
    }

    /// Reports each call in `body`, a function's or lambda's, that can fail with nothing done about it.
    private void reportUnhandled(const Expr body)
    {
        auto end = _ends.get(body.id, BodyEnd.init);
        bool passes(Type reason) => end.open && (body.id in _passed) is null || end.errors != Type.init && errorFits(reason, end.errors);
        void visit(ref const Expr expr)
        {
            auto lambda = expr.kind.match!((ref const Lambda l) => l.body, _ => null);
            if (lambda !is null) return reportUnhandled(*lambda);
            auto call = expr.id in _unhandled;
            if (call !is null && !_types.mentionsError(call.type)) reportUnhandled(expr.span, *call, passes(_types.errorOf(call.type)));
            eachChild(expr, &visit);
        }
        visit(body);
    }

    /// Reports `call`, at `span`, with what can be done about it there: `?` only where the function
    /// around it `passes` its error on.
    private void reportUnhandled(Span span, const Unhandled call, bool passes)
    {
        auto value = _types.successOf(call.type);
        string[] ways;
        if (passes) ways ~= "pass it on with `?`";
        ways ~= "handle it with `catch`";
        if (!call.dropped && value != _types.unit && value != _types.never) ways ~= "give a value in its place with `??`";
        ways ~= "assert that it worked with `!`";
        if (call.dropped) ways ~= "drop it with `_ = ...`";
        auto offered = "%-(%s, %), or %s".format(ways[0 .. $ - 1], ways[$ - 1]);
        if (call.dropped) _collector.reportError(DiagnosticCode.UnusedValue, span,
            "This `%s` could be an error, which would be lost here; %s".format(_types.describe(call.type), offered));
        else _collector.reportError(DiagnosticCode.UnhandledError, span,
            "This can fail with `%s`, and nothing here is done about the error; %s"
                .format(_types.describe(_types.errorOf(call.type)), offered));
    }

    /// Works out the result type of `f` from its body, checking the body, when it's written with
    /// floors and that hasn't been done. Whatever needs the result of a function it has chosen asks
    /// for this first, so the order functions are checked in doesn't matter. A function reached
    /// again while it's being worked out depends on itself: it's reported and its result is an
    /// error from then on. Without `required`, one being worked out is left as it is, for a
    /// candidate that may not be the one used.
    private void settleResult(Id!FunctionDecl f, bool required = true)
    {
        auto floors = f in _resolutions.resultFloors;
        if (floors is null) return;
        auto state = _resultStates.get(f, ResultState.waiting);
        if (state == ResultState.settled || state == ResultState.working && (!required || f in _recursiveResults)) return;
        apart(() => workOutResult(f, *floors));
    }

    /// Reports what working out `symbol`'s type before any body reported.
    private void releaseHeldBack(SymbolId symbol)
    {
        if (auto held = symbol in _heldBack)
        {
            foreach (diagnostic; *held) _collector.report(diagnostic);
            _heldBack.remove(symbol);
        }
    }

    /// What's reported when working out `what` would nest too deeply in others being worked out.
    private static string tooDeep(string what)
    {
        return ("The compiler doesn't handle this yet: working out %s needs more other result or constant types "
            ~ "worked out first, each inside the last, than its stack has room for; write it out").format(what);
    }

    /// Works out, before any body is checked, each result type and constant type that's worked out
    /// from a body or an initializer, after those it names, so that one seldom needs another
    /// worked out inside it and a long chain of them doesn't nest. One in a cycle of two or more,
    /// or that names one that is, is left to where it's first needed, which decides where the cycle
    /// is reported; one that names only itself is reported at itself whoever needs it first. What
    /// working one out reports is held back until checking reaches it, to keep the source's order.
    private void settleInOrder(R)(R modules)
    {
        SymbolId[] nodes;
        foreach (mod; modules)
        {
            foreach (decl; mod.declarations)
            {
                decl.kind.match!(
                    (const FunctionDecl f) { if (f.id in _resolutions.resultFloors) nodes ~= SymbolId(f.id); },
                    (const ConstDecl c) { if (c.type is null) nodes ~= SymbolId(c.id); },
                    (_) {},
                );
            }
        }
        bool isNode(SymbolId s) => s.match!(
            (const Id!FunctionDecl f) => (f in _resolutions.resultFloors) !is null,
            (const Id!ConstDecl c) => (c in _untypedConstants) !is null,
            _ => false);
        SymbolId[] usesOf(SymbolId s) => s.match!(
            (const Id!FunctionDecl f) => _resolutions.functionUses.get(f, null),
            (const Id!ConstDecl c) => _resolutions.constantUses.get(c, null),
            _ => null).filter!(u => isNode(u)).map!(u => cast() u).array;

        // Tarjan's strongly connected components, with a stack of its own, which finds each
        // component after every one it names.
        struct Frame { SymbolId node; SymbolId[] uses; size_t next; }
        size_t[SymbolId] index, low;
        bool[SymbolId] onStack, tainted;
        SymbolId[] stack;
        Frame[] frames;
        size_t counter;
        void enter(SymbolId n)
        {
            index[n] = low[n] = counter++;
            stack ~= n;
            onStack[n] = true;
            frames ~= Frame(n, usesOf(n), 0);
        }
        foreach (root; nodes)
        {
            if (root in index) continue;
            enter(root);
            while (frames.length > 0)
            {
                auto frame = &frames[$ - 1];
                if (frame.next < frame.uses.length)
                {
                    auto use = frame.uses[frame.next++];
                    if (use !in index) enter(use);
                    else if (onStack.get(use, false)) low[frame.node] = min(low[frame.node], index[use]);
                    continue;
                }
                auto node = frame.node;
                frames.length--;
                if (frames.length > 0) low[frames[$ - 1].node] = min(low[frames[$ - 1].node], low[node]);
                if (low[node] != index[node]) continue;
                SymbolId[] component;
                do
                {
                    component ~= stack[$ - 1];
                    onStack[stack[$ - 1]] = false;
                    stack.length--;
                }
                while (component[$ - 1] != node);
                auto bad = component.length > 1 || component.any!(m => usesOf(m).any!(u => tainted.get(u, false)));
                foreach (m; component) tainted[m] = bad;
                if (bad) continue;
                auto reported = _collector.diagnostics.length;
                node.match!(
                    (const Id!FunctionDecl f) => settleResult(f),
                    (const Id!ConstDecl c) => settleConstant(c),
                    (_) {},
                );
                if (_collector.diagnostics.length > reported) _heldBack[node] = _collector.dropAfter(reported).dup;
            }
        }
    }

    private void workOutResult(Id!FunctionDecl f, const(TypeParam)[] floors)
    {
        auto func = _resolutions.declarations.functions[f];
        auto signature = signatureOf(f);
        final switch (_resultStates.get(f, ResultState.waiting))
        {
            case ResultState.settled:
                return;
            case ResultState.working:
                _recursiveResults[f] = true;
                auto message = "The type `%s` returns is worked out from its body, which uses `%s` before that's known; "
                    .format(func.name, func.name);
                if (func.returnType is null)
                {
                    _collector.reportError(DiagnosticCode.RecursiveResultType, func.nameSpan,
                        message ~ "write the type it returns after its parameters");
                }
                else
                {
                    _collector.reportError(DiagnosticCode.RecursiveResultType, func.returnType.span,
                        message ~ "write the type it returns in place of `%s`".format(printTypeExpr(*func.returnType)));
                }
                _typing.symbolTypes[SymbolId(f)] = _types.function_(signature.params, _types.error, signature.mutables);
                return;
            case ResultState.waiting:
                break;
        }
        if (stackNearlyFull())
        {
            _collector.reportError(DiagnosticCode.CompilerFailure, func.nameSpan, tooDeep("`%s`'s result type".format(func.name)));
            _typing.symbolTypes[SymbolId(f)] = _types.function_(signature.params, _types.error, signature.mutables);
            _resultStates[f] = ResultState.settled;
            return;
        }
        _resultStates[f] = ResultState.working;
        auto result = inferReturn(*func.body, siteOf(f), false,
            Floored(signature.ret, floors, "`%s` returns".format(func.name)), func.returnType is null ? func.name : null);
        if (f in _recursiveResults) result = _types.error;
        _typing.symbolTypes[SymbolId(f)] = _types.function_(signature.params, result, signature.mutables);
        _resultStates[f] = ResultState.settled;
        // Resolution has reported one that's written.
        auto written = privateTypeIn(signature.ret) !is null || floors.any!(floor => _typing.bounds.get(floor.id, null)
            .any!(bound => bound.args.any!(a => privateTypeIn(a) !is null)));
        auto hidden = func.isPrivate || written ? null : privateTypeIn(result);
        if (hidden !is null)
        {
            _collector.reportError(DiagnosticCode.PrivateTypeExposed, func.returnType is null ? func.nameSpan : func.returnType.span,
                ("`%s` is private, so it can't appear in a public function's signature, and `%s` returns `%s`; "
                    ~ "make `%s` private or `%s` public").format(hidden, func.name, _types.describe(result), func.name, hidden));
        }
    }

    /// The name of a private declared type that `type` is or holds, or null.
    private string privateTypeIn(Type type)
    {
        string first(const(Type)[] types)
        {
            foreach (t; types)
            {
                if (auto found = privateTypeIn(t)) return found;
            }
            return null;
        }
        return _types[type].match!(
            (const NominalData n) {
                auto decl = _resolutions.declarations.types[n.decl];
                return decl.isPrivate ? decl.name : first(n.args);
            },
            (const OptionData o) => privateTypeIn(o.inner),
            (const ErrorUnionData u) => first([u.success, u.error]),
            (const ErrorListData l) => first(l.members),
            (const ArrayData a) => privateTypeIn(a.element),
            (const FunctionData f) => first(f.params ~ f.ret),
            (const TupleData t) => first(t.elements),
            _ => null,
        );
    }

    /// The type `floored.written` stands for once each of its floors is the type that `actual`,
    /// the type of the value at `span`, has there, or `error` after reporting a floor that
    /// `actual` doesn't give a type or gives one that doesn't satisfy its interfaces. A floor
    /// before another may say what the other is, as `Range<Range<Int>>` does.
    private Type settleFloors(const Floored floored, Type actual, Site site, Span span, const(Expr)[] values)
    {
        if (actual == _types.error || _types.mentionsError(floored.written)) return _types.error;
        auto untyped = isBareLiteralType(actual);
        Substitution found;
        bindParams(floored.written, actual, floored.floors, found);
        foreach (floor; floored.floors)
        {
            auto type = floor.id in found;
            if (type is null || untyped)
            {
                auto whole = floored.floors.length == 1 && _types.isParameter(floored.written)
                    ? "" : " in `%s`".format(_types.describe(floored.written));
                _collector.reportError(DiagnosticCode.TypeMismatch, span, actual == _types.never
                    ? "%s nothing, so nothing says what type `%s` stands for; write the type out".format(floored.subject, floor.name)
                    : "%s `%s`, which doesn't say what type `%s` stands for%s%s".format(floored.subject,
                        _types.describe(actual), floor.name, whole, untyped ? "; write the type out"
                            : literalHint(values, [floored.written])));
                return _types.error;
            }
            foreach (declared; _typing.bounds.get(floor.id, null))
            {
                if (!declared.valid) continue;
                auto goal = Goal(declared.decl, *type, declared.args.map!(a => _types.substitute(a, found)).array);
                if (_types.mentionsError(goal.self) || goal.args.any!(a => _types.mentionsError(a))) continue;
                auto conformance = lookUp(goal, floored.floors, found, site, 0);
                if (conformance.holds) continue;
                auto wanted = Bound(goal.decl, goal.args.map!(a => _types.substitute(a, found)).array);
                auto whole = *type == actual ? "" : " in `%s`".format(_types.describe(actual));
                _collector.reportError(conformance.tooDeep ? DiagnosticCode.BoundSearchTooDeep : DiagnosticCode.UnsatisfiedBound,
                    floor.span, "%s `%s`%s, which isn't %s: %s%s".format(floored.subject, _types.describe(*type), whole,
                        withArticle(_declarer.describe(wanted)), conformance.failure is null
                            ? "more than one function could say what its type arguments are" : conformance.failure,
                        literalHint(values, wanted.args)));
                return _types.error;
            }
        }
        auto settled = _types.substitute(floored.written, found);
        if (!isAssignable(actual, settled))
        {
            _collector.reportError(DiagnosticCode.TypeMismatch, span, "%s `%s`, where `%s` is written%s".format(floored.subject,
                _types.describe(actual), _types.describe(floored.written), literalHint(values, [floored.written])));
            return _types.error;
        }
        return settled;
    }

    /// What an error about `values` beside a floor adds when a literal in them could be why:
    /// nothing is passed down beside a floor, so a literal there has its default type, whatever
    /// number the types in `wanted` ask for.
    private string literalHint(const(Expr)[] values, const(Type)[] wanted)
    {
        bool adapts(const Expr value) => isIntLiteral(value) || value.kind.match!(
            (const ArrayLiteral literal) => literal.elements.any!(e => adapts(e)),
            (const TupleLiteral literal) => literal.elements.any!(e => adapts(e)),
            (const SomeExpr some) => adapts(*some.value),
            (const BlockExpr block) => block.value !is null && adapts(*block.value),
            _ => false,
        );
        bool otherNumber(Type type) => (isNumeric(type) && type != _types.int_) || _types[type].match!(
            (const NominalData n) => n.args.any!(a => otherNumber(a)),
            (const OptionData o) => otherNumber(o.inner),
            (const ArrayData a) => otherNumber(a.element),
            (const TupleData t) => t.elements.any!(e => otherNumber(e)),
            _ => false,
        );
        return values.any!(v => adapts(v)) && wanted.any!(t => otherNumber(t))
            ? "\n    a literal beside an interface name has its default type, so an integer literal is an `Int` here; "
                ~ "write it as the type that's meant, as in `1.0` or `Float(1)`"
            : "";
    }

    private static string withArticle(string name)
    {
        return ("AEIOU".canFind(name[0]) ? "an `" : "a `") ~ name ~ "`";
    }

    /// Declares what the bounds of `floors` name, once.
    private void declareFloors(const(TypeParam)[] floors)
    {
        if (floors.length > 0 && floors[0].id !in _typing.bounds) _declarer.declareBounds(floors);
    }

    /// Where the body of the module-level function `func` looks for conformances.
    private Site siteOf(Id!FunctionDecl func)
    {
        auto module_ = _resolutions.declarations.functionModules[func];
        return Site(module_, func,
            _resolutions.declarations.functions[func].testName !is null || (module_ in _companions) !is null);
    }

    /// The function type of `lambda`, checking its body. `expected` supplies what it leaves out.
    /// `optional` says the return it's expected to have is an option whose type isn't known yet, so
    /// an inferred return that isn't one is promoted to one. `apart` is as for `inferReturn`.
    private Type typeLambda(const Expr expr, const Lambda lambda, const(FunctionData)* expected, Site site, bool optional = false,
        bool apart = false)
    {
        if (_trials > 0) return lambdaShape(expr, lambda, expected);
        auto wrongCount = expected !is null && expected.params.length != lambda.params.length;
        if (wrongCount)
        {
            _collector.reportError(DiagnosticCode.TypeMismatch, expr.span,
                "This lambda has %s parameters, where %s are expected".format(lambda.params.length, expected.params.length));
            expected = null;
        }

        Type[] params;
        bool[] mutables;
        auto outer = _lambdaTypings.length == 0 ? 0 : _lambdaTypings[$ - 1];
        auto retyped = expr.id !in _lambdaTyping || _lambdaAround.get(expr.id, 0) != outer;
        _lambdaAround[expr.id] = outer;
        foreach (i, param; lambda.params)
        {
            auto type = _types.error;
            if (param.annotated)
            {
                type = _declarer.resolveType(param.type);
            }
            else if (expected !is null)
            {
                type = expected.params[i];
            }
            else if (!wrongCount)
            {
                _collector.reportError(DiagnosticCode.UntypedLambdaParameter, param.nameSpan, param.takenApart
                    ? "Nothing here says what type this parameter is; write a type on each of its parts, or on the whole "
                        ~ "of it, as in `((a, b): (Int, String)) => ...`"
                    : "Nothing here says what type `%s` is; write `%s: Type`".format(param.name, param.name));
            }
            _typing.symbolTypes[SymbolId(param.id)] = type;
            auto last = param.id in _lambdaParams;
            if (last is null || *last != type) retyped = true;
            _lambdaParams[param.id] = type;
            params ~= type;
            mutables ~= param.mutable;
        }
        if (!wrongCount && !standsAs(expr, lambda, params))
        {
            _typing.exprTypes[expr.id] = _types.error;
            return _types.error;
        }

        // A nested `def` with a block and no result type returns `Unit`.
        auto unitLeftOut = lambda.returnType is null && lambda.blockBody;
        Type ret = lambda.returnType !is null ? _declarer.resolveResult(*lambda.returnType)
            : unitLeftOut ? _types.unit : expected !is null ? expected.ret : Type.init;
        if (retyped) _lambdaTyping[expr.id] = ++_lambdaTypingCount;
        _lambdaTypings ~= _lambdaTyping[expr.id];
        scope (exit) _lambdaTypings.length--;
        _resultsWorkedOut ~= ret == Type.init || expr.id in _resolutions.lambdaFloors ? ++_resultWorkedOutCount : 0;
        scope (exit) _resultsWorkedOut.length--;
        if (auto floors = expr.id in _resolutions.lambdaFloors)
        {
            declareFloors(*floors);
            auto self = Unsettled(lambda.self, lambda.returnType.span, site.unsettled);
            auto inside = site;
            if (lambda.self.isValid) inside.unsettled = &self;
            ret = inferReturn(*lambda.body, inside, false, Floored(ret, *floors, "This function returns"));
            if (self.usedItself) ret = _types.error;
        }
        else if (ret == Type.init)
        {
            // What it was found to return is remembered where the typing stands and no check
            // around it is being remembered: a statement that holds it is typed again for each
            // type the lambda around it is asked to return, none of which changes this.
            auto key = Inferred(expr.id, _lambdaTyping[expr.id], optional, apart);
            auto standing = _trying == 0 && _reading.length == 0;
            auto known = key in _inferredResults;
            if (standing && known !is null)
            {
                ret = known.type;
                foreach (problem; known.problems) _collector.report(problem);
            }
            else
            {
                auto reported = _collector.diagnostics.length;
                // A nested `def` whose body uses it before its result is known needs it written.
                auto self = Unsettled(lambda.self, lambda.self.isValid ? _resolutions.declarations.locals[lambda.self].nameSpan
                    : Span.init, site.unsettled);
                auto inside = site;
                if (lambda.self.isValid) inside.unsettled = &self;
                ret = inferReturn(*lambda.body, inside, optional, Floored.init, lambda.self.isValid ? lambda.name : null, apart);
                if (self.usedItself) ret = _types.error;
                if (standing) _inferredResults[key] = InferredResult(ret, _collector.diagnostics[reported .. $].dup);
            }
        }
        else
        {
            if (lambda.self.isValid) _typing.symbolTypes[SymbolId(lambda.self)] = _types.function_(params, ret, mutables);
            checkBody(*lambda.body, ret, site, false, unitLeftOut ? lambda.name : null);
        }

        auto failed = wrongCount || ret == _types.error || params.canFind(_types.error);
        auto type = failed ? _types.error : _types.function_(params, ret, mutables);
        _typing.exprTypes[expr.id] = type;
        return type;
    }

    /// Whether `lambda`'s body can be checked with `params`, its parameter types here: a body is
    /// checked with one set of them (docs/language/types.md, "A shared type"), the first it's
    /// checked with that a parameter's type was found for. Otherwise that's reported, asking for
    /// a type to be written, and its parameters keep the types it was checked with.
    private bool standsAs(const Expr expr, const Lambda lambda, const(Type)[] params)
    {
        if (lambda.params.all!(p => p.annotated) || params.canFind(_types.error)) return true;
        auto standing = expr.id in _lambdaStands;
        if (standing is null)
        {
            _lambdaStands[expr.id] = params.dup;
            _standsAdded ~= expr.id;
            return true;
        }
        if (*standing == params) return true;
        foreach (i, param; lambda.params) _typing.symbolTypes[SymbolId(param.id)] = _lambdaParams[param.id] = (*standing)[i];
        auto i = lambda.params.length.iota.countUntil!(k => (*standing)[k] != params[k]);
        auto param = lambda.params[i];
        _collector.reportError(DiagnosticCode.LambdaTypesStand, param.nameSpan,
            ("This lambda's body was checked with `%s` as `%s`, and here it would have to be `%s`; a lambda's body is "
                ~ "checked once, so write the type it takes, as `%s: %s`, or the type arguments of the call it's passed to")
                .format(param.name, _types.describe((*standing)[i]), _types.describe(params[i]), param.name,
                    _types.describe(params[i])));
        return false;
    }

    /// A lambda in a trial, where its body isn't looked at: it has to take as many parameters as
    /// are expected, each annotated as the type expected of it, and its result is the one
    /// written, or else whatever is expected, or open.
    private Type lambdaShape(const Expr expr, const Lambda lambda, const(FunctionData)* expected)
    {
        if (expected !is null && expected.params.length != lambda.params.length)
        {
            _collector.reportError(DiagnosticCode.TypeMismatch, expr.span,
                "This lambda has %s parameters, where %s are expected".format(lambda.params.length, expected.params.length));
            return _types.error;
        }
        Type[] params;
        bool[] mutables;
        foreach (i, param; lambda.params)
        {
            auto type = param.annotated ? quietlyResolved(param.type) : expected !is null ? expected.params[i] : Type.init;
            if (type == Type.init)
            {
                _collector.reportError(DiagnosticCode.UntypedLambdaParameter, param.nameSpan,
                    "Nothing here says what type `%s` is; write `%s: Type`".format(param.name, param.name));
                return _types.error;
            }
            params ~= type;
            mutables ~= param.mutable;
        }
        auto written = lambda.returnType !is null && (expr.id in _resolutions.lambdaFloors) is null;
        auto ret = written ? quietly(() => _declarer.resolveResult(*lambda.returnType))
            : expected !is null && expected.ret != Type.init ? expected.ret : _types.error;
        if (ret == _types.error) _leftToLambdas++;
        return _types.function_(params, ret, mutables);
    }

    /// What a function with `body` returns: the type everything it can return shares, each promoted
    /// to it as needed, with the errors its `fail`s and `?`s give together. Its value and its
    /// `return`s are the parts of a `choose<T>(a: T, b: T): T`, with a postfix `?` on an option
    /// counting as a bare `None`. With `optional`, that type is an option, so a body that returns
    /// `(a, b)` returns `(a, b)?`. With `floored`, it's the type written there, with its floors as
    /// what the body returns. `named` is the function's name when it's a `def` whose result type is
    /// left out. With `apart`, errors are found though the values have no type by themselves, which
    /// is reported: the type is then a `T ! E` with `error` for its `T`.
    private Type inferReturn(const Expr body, Site site, bool optional = false, Floored floored = Floored.init,
        string named = null, bool apart = false)
    {
        InferredReturn inferred;
        auto floors = floored.floors.length > 0;
        auto whole = floored.written;
        auto ctx = BodyContext(site, _types.error);
        ctx.inferred = &inferred;
        ctx.body = body.id;
        if (floors && _types.isErrorUnion(whole))
        {
            ctx.errors = _types.errorOf(whole);
            floored.written = _types.successOf(whole);
        }
        _ends[body.id] = BodyEnd(ctx.errors, ctx.errors == Type.init && !floors);

        // What the `return`s are by themselves and what it fails with is known once the body
        // has been typed with nothing expected, which is how its own part in this is found too.
        InferredReturn seen;
        if (leavesIn(body))
        {
            // The lambdas in it are checked as its parts would be with nothing expected, which
            // may not be how they stand once the type they share is found.
            forgettingStands(() => tried(Asked(body.id, Type.init, false), ctx, () {
                auto found = Fitted(synthesize(body, ctx));
                seen = inferred;
                return found;
            }));
        }
        const(Expr)[] parts = [body];
        Type[] typed = [Type.init];
        bool[] offers = [false];
        foreach (i, value; seen.values)
        {
            if (seen.types[i] == _types.never || _types.mentionsError(seen.types[i])) continue;
            parts ~= placeholder(value.span);
            typed ~= seen.types[i];
            offers ~= !hasOwnType(value);
        }
        if (seen.nones.length > 0 && ctx.errors == Type.init)
        {
            parts ~= placeholder(seen.nones[0]);
            typed ~= _types.none;
            offers ~= false;
        }

        if (ctx.errors == Type.init && seen.errors.length > 0 && (floors || seen.nones.length > 0))
        {
            // Reported for the body as it's typed by itself, which is all that's then known of it.
            auto reported = _collector.diagnostics.length;
            synthesize(body, ctx);
            if (_collector.diagnostics.length > reported) return _types.error;
            if (floors)
            {
                auto passed = _types.describe(seen.errors[0]);
                _collector.reportError(DiagnosticCode.InvalidPropagation, seen.errorSpans[0],
                    "The function fails with `%s` here, so write what it can fail with after the result type, as in `%s ! %s`"
                        .format(passed, _types.describe(whole), passed));
            }
            else
            {
                _collector.reportError(DiagnosticCode.InvalidPropagation, seen.nones[0],
                    "This `?` returns `None`, where another one here passes on an error; write %s".format(
                        named is null ? "the lambda's return type" : "`%s`'s result type".format(named)));
            }
            return _types.error;
        }

        auto param = formParam("Return values");
        auto type = _declarer.parameterType(param);
        auto form = Form(parts, type.repeat(parts.length).array, type, [param], typed, offers, true, floors);
        form.untyped = floors ? null : named;
        auto joined = formed(Id!Expr.init, body.span, form, Type.init, ctx);
        auto errors = ctx.errors != Type.init ? ctx.errors
            : seen.errors.fold!((a, b) => a == Type.init ? b : mergedErrors(a, b))(Type.init);
        // One that's a failing call with nothing done about it can go on to be anything.
        if ((body ~ seen.values).any!(v => unhandledIn(v).length > 0)) joined = _types.error;
        if (joined == _types.error) return apart && errors != Type.init ? _types.errorUnion(joined, errors) : joined;
        if (joined == _types.never && errors != Type.init)
        {
            _collector.reportError(floors ? DiagnosticCode.TypeMismatch : DiagnosticCode.OnlyFails, body.span, floors
                ? "%s only errors, so nothing gives the type `%s` stands for; write the type out"
                    .format(floored.subject, floored.floors[0].name)
                : named is null ? "Nothing this lambda returns says what its value is; write its return type"
                : "Nothing `%s` returns says what its value is; write its result type".format(named));
            return apart ? _types.errorUnion(_types.error, errors) : _types.error;
        }
        if (ctx.errors != Type.init && seen.nones.length > 0)
        {
            _collector.reportError(DiagnosticCode.InvalidPropagation, seen.nones[0],
                "`?` would return `None`, but this function returns `%s`, so it needs a reason; write `?? fail ...`"
                    .format(_types.describe(whole)));
            return _types.error;
        }

        const(Expr)[] values = body ~ seen.values;
        if (floors) joined = settleFloors(floored, joined, site, body.span, values);
        else if (optional && joined != _types.never && !_types.isOption(joined)) joined = _declarer.optionOf(joined, body.span);
        if (joined == _types.error) return joined;
        promoteParts(values, joined);
        return errors == Type.init ? joined : _types.errorUnion(joined, errors);
    }

    /// Does `work`, after which the parameter types the lambdas it checks first were checked with
    /// don't stand.
    private T forgettingStands(T)(scope T delegate() work)
    {
        auto added = _standsAdded.length;
        scope (exit)
        {
            foreach (lambda; _standsAdded[added .. $]) _lambdaStands.remove(lambda);
            _standsAdded.length = added;
            _standsAdded.assumeSafeAppend();
        }
        return work();
    }

    /// Promotes each of `parts`, which are typed, to `type`, the one they were found to share.
    private void promoteParts(const(Expr)[] parts, Type type)
    {
        foreach (part; parts)
        {
            auto own = _typing.exprTypes.get(part.id, _types.error);
            if (own != _types.never && own != type && !_types.mentionsError(own) && isAssignable(own, type)) coerce(part, own, type);
        }
    }

    /// Checks a function or lambda body in a fresh context, against its return type. `leftOut` is
    /// as for `BodyContext`.
    private void checkBody(const Expr body, Type returnType, Site site, bool testBody = false, string leftOut = null)
    {
        auto ctx = BodyContext(site, returnType);
        ctx.testBody = testBody;
        ctx.leftOut = leftOut;
        ctx.body = body.id;
        if (_types.isErrorUnion(returnType))
        {
            ctx.returnType = _types.successOf(returnType);
            ctx.errors = _types.errorOf(returnType);
        }
        // A lambda whose result was left to its body is checked against what that was found to be.
        _ends.require(body.id, BodyEnd(ctx.errors, testBody)).errors = ctx.errors;
        if (returnType == _types.unit)
        {
            checkDiscarded(body, ctx);
        }
        else
        {
            check(body, ctx.returnType, ctx);
        }
    }

    /// Checks an expression whose value lands where Unit is expected: a Unit function's body, a
    /// `while` body, an `if` without an `else`, a statement in the middle of a block. Each leaf is held to the unused-value rule, through
    /// blocks and `if` and `match` arms, which need no common type.
    private Type checkDiscarded(const Expr expr, BodyContext ctx)
    {
        Type dropped(Type type) => type == _types.never ? type : _types.unit;

        auto type = expr.kind.match!(
            (const BlockExpr block) {
                checkBlockStatements(expr.id, block.statements, ctx);
                return block.value is null ? valuelessBlockType(block) : dropped(checkDiscarded(*block.value, ctx));
            },
            (const IfExpr if_) {
                if (if_.falseBody is null) return synthesizeIf(if_, expr.span, ctx);
                checkIfHead(if_, ctx);
                auto thenType = trueBranch(if_, () => checkDiscarded(*if_.trueBody, ctx));
                auto elseType = checkDiscarded(*if_.falseBody, ctx);
                return thenType == _types.never && elseType == _types.never ? _types.never : _types.unit;
            },
            (const MatchExpr match_) {
                checkMatchHead(match_, expr.span, ctx);
                return checkDiscardedArms(match_.arms, ctx);
            },
            (const CatchExpr catch_) {
                auto value = checkCatchHead(catch_, expr.span, ctx);
                reportDropped(*catch_.value, value, ctx);
                auto arms = checkDiscardedArms(catch_.arms, ctx);
                return value == _types.never ? arms : _types.unit;
            },
            (_) {
                auto type = synthesize(expr, ctx);
                reportDropped(expr, type, ctx);
                return type;
            },
        );
        if (type != _types.error && unfinishedPart(expr)) type = _types.never;
        _typing.exprTypes[expr.id] = type;
        return type;
    }

    /// Reports a value dropped without being used, but for `Unit`, `Never` and the `Unit?` of a
    /// `?.` call. Of a call that can fail, it's its error that would be lost.
    private void reportDropped(const Expr expr, Type type, BodyContext ctx)
    {
        // `givesUnit` knows one `?.` node, so a whole `if`, `match`, `catch` or block is split into its leaves first.
        assert(!expr.kind.match!((const IfExpr _) => true, (const MatchExpr _) => true, (const CatchExpr _) => true,
            (const BlockExpr _) => true, _ => false));
        // What went wrong in it is already reported.
        if (_types.mentionsError(type)) return;
        if (auto failing = expr.id in _unhandled) _unhandled[expr.id] = Unhandled(failing.type, true);
        else if (type != _types.unit && type != _types.never
            && !(_types.isOption(type) && givesUnit(expr)))
        {
            _collector.reportError(DiagnosticCode.UnusedValue, expr.span,
                "This value of type `%s` is unused; bind it with `val`, or drop it with `_ = ...`%s"
                    .format(_types.describe(type), inPlaceHint(expr, type, ctx)));
        }
    }

    /// For an unused value of `type` from the call `expr` whose first argument is a place of that
    /// type, what to write to change it, when `x&.f(...)` with that place as `x` would give `()`.
    private string inPlaceHint(const Expr expr, Type type, BodyContext ctx)
    {
        return expr.kind.match!(
            (const MethodCall call) {
                if (call.receiverMarked || (expr.id in _typing.receiverPassed) is null) return null;
                auto path = writtenPath(*call.receiver);
                if (path is null || !changeableAs(*call.receiver, type)) return null;
                auto lookup = distinct(_resolutions.methodLookups[expr.id]);
                if (!markedGivesUnit(*call.callee, call.name, call.typeArgs, call.receiverFirst.firstMarkedAs(true), lookup, ctx))
                {
                    return null;
                }
                return "; to change `%1$s`, write `%1$s&.%2$s(%3$s)`".format(path, call.name, call.args.length > 0 ? "..." : "");
            },
            (const CallExpr call) {
                if (call.args.length == 0 || call.isMarked(0)) return null;
                auto path = writtenPath(call.args[0]);
                if (path is null || !changeableAs(call.args[0], type) || hasField(type, spelling(*call.callee))) return null;
                auto lookup = methodLookupOf(*call.callee);
                if (lookup.count == 0) return null;
                auto marked = call.firstMarkedAs(true);
                if (!markedGivesUnit(*call.callee, spelling(*call.callee), typeArgsOf(*call.callee), marked, lookup, ctx)) return null;
                return "; to change `%1$s`, write `%1$s&.%2$s(%3$s)`"
                    .format(path, spelling(*call.callee), call.args.length > 1 ? "..." : "");
            },
            _ => null,
        );
    }

    /// The functions `x.f(...)` would find, where `f` is the plain name `name` a call names: those
    /// it finds, when they're module-level functions, since a method call looks `f` up as a plain
    /// name is looked up but finds no nested `def`. None for anything else.
    private const(Candidates) methodLookupOf(const Expr name)
    {
        if (!name.kind.match!((const Identifier _) => true, _ => false)) return Candidates.init;
        if (auto overloads = name.id in _resolutions.overloads)
        {
            auto found = distinct(*overloads);
            return found.nested.length > 0 ? Candidates.init : found;
        }
        auto symbol = name.id in _resolutions.resolutions;
        if (symbol is null) return Candidates.init;
        auto func = (*symbol).match!((const Id!FunctionDecl f) => cast() f, _ => Id!FunctionDecl.init);
        return func.isValid ? const Candidates([[func]]) : Candidates.init;
    }

    /// Whether `marked`, the method call of `name` through `callee` with its receiver first and
    /// marked `&`, would give `()`: as `x = f(x, args)`, or by calling a function that changes `x`
    /// and gives `()`. It's chosen among `lookup` as such a call would be, and taken back.
    private bool markedGivesUnit(const Expr callee, string name, const(TypeExpr)[] typeArgs, const CallExpr marked,
        const Candidates lookup, BodyContext ctx)
    {
        auto begun = beginAttempt(ctx);
        scope (exit) takeBack(begun);
        auto typed = new Type[marked.args.length];
        typed[0] = _typing.exprTypes.get(marked.args[0].id, _types.error);
        auto chosen = chosenOn(callee, name, typeArgs, marked, typed, lookup, ctx);
        if (chosen.unchosen) return false;
        // Not when an argument writes `x`'s local, which the marked call is rejected for.
        if (writesFallbackPlace(marked.firstUnmarked, name)) return false;
        return chosen.first == Misfit.markedReceiver
            || chosen.first == Misfit.none && signatureOf(chosen.type).ret == _types.unit;
    }

    /// Whether `place` is a place a call can change that holds a `type`.
    private bool changeableAs(const Expr place, Type type)
    {
        auto held = place.id in _typing.exprTypes;
        auto root = placeRoot(place);
        // A lambda's copy of a mutable can't be changed.
        if (root is null || (root.id in _resolutions.capturedMutableUses) !is null) return false;
        return held !is null && *held == type && isMutablePlace(place);
    }

    private void checkStmt(const Stmt stmt, BodyContext ctx)
    {
        stmt.kind.match!(
            (const VarDecl var) => checkBinding(var, var.value, ctx),
            (const PatternDecl decl) => checkPattern(decl.pattern, decl.value, ctx),
            (const AssignStmt assign) {
                if (assign.target.kind.match!((const TupleLiteral _) => true, _ => false))
                {
                    checkTupleAssign(assign.target, assign.value, ctx);
                    return;
                }
                checkAssign(assign, ctx);
            },
            // Only a block's last expression is its value, so anything else here was dropped by
            // mistake, as with `val y = x` and `-1` from a `- 1` that started a line. An `if` or
            // `match` is held to the rule arm by arm, as at the end of a Unit block.
            (const ExprStmt expr) { checkDiscarded(expr.expr, ctx); },
            // A nested `def` lowers to a VarDecl, and name resolution reports a nested native or intrinsic.
            (const FunctionDecl _) {},
        );
    }

    private Type synthesizeReturn(const ReturnExpr ret, BodyContext ctx)
    {
        if (ctx.leaves !is null) *ctx.leaves = true;
        if (ctx.inferred is null)
        {
            auto begun = _collector.diagnostics.length;
            scope (exit) refuseSince(begun, ctx);
            if (ctx.leftOut is null) check(*ret.value, ctx.returnType, ctx);
            else
            {
                auto type = synthesize(*ret.value, ctx);
                if (type != _types.unit && type != _types.never && type != _types.error)
                {
                    _collector.reportError(DiagnosticCode.TypeMismatch, ret.value.span,
                        "`%s` has a block and no result type, so it returns `Unit`; %s".format(ctx.leftOut,
                            toReturn(ctx, type)));
                }
            }
            return _types.never;
        }
        // It's one of the parts the result is found from: typed by itself while what the parts
        // are is being found, and checked against a type when the body is.
        if (ctx.returnType == _types.error)
        {
            // By itself it only offers its type: what's wrong with it is reported where it's
            // checked against the type the parts share, so in a test, as the body's arms are
            // tried, it refuses none of their candidates.
            auto reported = _collector.diagnostics.length;
            auto type = synthesize(*ret.value, ctx);
            if (_testing > 0 && _collector.diagnostics[reported .. $].any!(d => d.severity == Severity.Error))
            {
                _collector.dropAfter(reported);
                type = _types.error;
            }
            ctx.inferred.values ~= *ret.value;
            ctx.inferred.types ~= type;
            return _types.never;
        }
        auto begun = _collector.diagnostics.length;
        check(*ret.value, ctx.returnType, ctx);
        refuseSince(begun, ctx);
        return _types.never;
    }

    /// Notes in `ctx.refused` whether an error was reported since `begun`.
    private void refuseSince(size_t begun, BodyContext ctx)
    {
        if (ctx.refused !is null && _collector.diagnostics[begun .. $].any!(d => d.severity == Severity.Error)) *ctx.refused = true;
    }

    /// What an error says to make the function around `ctx` return `type`.
    private string toReturn(BodyContext ctx, Type type)
    {
        return ctx.leftOut is null ? "it could return `%s`".format(_types.describe(type))
            : "write `: %s` after `%s`'s parameters".format(_types.describe(type), ctx.leftOut);
    }

    /// `fail e`, whose error is one the function can fail with.
    private Type synthesizeFail(const FailExpr fail, Span span, BodyContext ctx)
    {
        if (ctx.leaves !is null) *ctx.leaves = true;
        auto begun = _collector.diagnostics.length;
        scope (exit) refuseSince(begun, ctx);
        if (ctx.errors != Type.init)
        {
            check(*fail.error, ctx.errors, ctx);
            return _types.never;
        }
        auto reason = _declarer.requireTyped(synthesize(*fail.error, ctx), fail.error.span);
        if (!_types.mentionsError(reason) && reason != _types.never) failsWith(reason, span, ctx, ctx.testBody
            ? "A test can't return the error `%s`; `panic` stops it with a message".format(_types.describe(reason)) : null);
        return _types.never;
    }

    /// Notes that the function around `ctx` fails with `reason` at `span`, or reports that it
    /// can't: with `refusal`, if there is one.
    private void failsWith(Type reason, Span span, BodyContext ctx, string refusal = null)
    {
        auto described = _types.describe(reason);
        if (ctx.inferred !is null)
        {
            if (ctx.errors == Type.init || errorFits(reason, ctx.errors))
            {
                ctx.inferred.errors ~= reason;
                ctx.inferred.errorSpans ~= span;
                return;
            }
        }
        else if (ctx.errors == Type.init && ctx.returnType == _types.error) return;
        if (refusal !is null && ctx.body !in _passed)
        {
            _collector.reportError(DiagnosticCode.InvalidPropagation, span, refusal);
        }
        else if (ctx.errors != Type.init)
        {
            if (errorFits(reason, ctx.errors)) return;
            _collector.reportError(DiagnosticCode.InvalidPropagation, span,
                "This passes on `%s`, which this function's errors, `%s`, don't include"
                    .format(described, _types.describe(ctx.errors)));
        }
        else if (auto passed = ctx.body in _passed)
        {
            _collector.reportError(DiagnosticCode.WorkCanFail, span, "This lambda can fail with `%s`, and %s".format(described,
                takesWhatCannotFail(*passed)));
        }
        else
        {
            _collector.reportError(DiagnosticCode.InvalidPropagation, span,
                "This fails with `%s`, but this function returns `%s`, which can't; %s".format(described,
                    _types.describe(ctx.returnType), toReturn(ctx, _types.errorUnion(ctx.returnType, reason))));
        }
    }

    /// Whether `symbol` is a function with a parameter for work that can fail.
    private bool takesFailing(const(SymbolId)* symbol)
    {
        auto type = symbol is null ? null : *symbol in _typing.symbolTypes;
        return type !is null && _types.isFunction(*type) && signatureOf(*type).params
            .any!(p => takesFailing(p));
    }

    /// Whether a parameter of type `declared` is for work that can fail.
    private bool takesFailing(Type declared)
    {
        return _types.isFunction(declared) && _types.isErrorUnion(signatureOf(declared).ret);
    }

    /// What an error says of the parameter that work which can fail was `passed` for, and what to
    /// do instead: a function beside the one it's a parameter of, whose name adds `All`, takes work
    /// that can fail, as `mapAll` does beside `map`.
    private string takesWhatCannotFail(Passed passed)
    {
        auto name = passed.name;
        auto home = passed.func.isValid ? _resolutions.declarations.functionModules.get(passed.func, null) : null;
        auto all = home is null ? null : home in _resolutions.moduleScopes;
        auto instead = all !is null && takesFailing((*all).resolveLocal(name ~ "All"))
            ? "`%sAll` takes work that can fail and fails with it, a `for` can use `?` in its body, or ".format(name)
            : rangeItem(_typing.exprTypes.get(passed.first, _types.error), passed.site) != Type.init ? "a `for` can use `?` in its body, or " : "";
        return "`%s` takes work that can't; %shandle the error inside with `catch`, `??` or `!`".format(name, instead);
    }

    /// `val binding = value`, or a binding in a pattern given its part of a tuple literal.
    private void checkBinding(const VarDecl binding, const Expr value, BodyContext ctx)
    {
        if (binding.type is null)
        {
            // A discard keeps no value, so a `None` or `[]` needs no type to be dropped.
            auto type = synthesize(value, ctx);
            // What's kept of a call with nothing done about its error has no type to go wrong with.
            _typing.symbolTypes[SymbolId(binding.id)] = binding.name == discardName ? type
                : value.id in _unhandled ? _types.error : _declarer.requireTyped(type, value.span);
        }
        else
        {
            auto type = _declarer.resolveType(*binding.type);
            check(value, type, ctx);
            // One annotated `T ! E`, which is reported, was to keep the error.
            if (binding.type.kind.match!((const ErrorUnionType _) => true, _ => false) && value.id in _unhandled) _unhandled.remove(value.id);
            _typing.symbolTypes[SymbolId(binding.id)] = type;
        }
    }

    /// Checks a block's statements, after reporting its nested `def`s that can't be told apart from
    /// one of their name declared before them, as `checkOverloads` does a module's functions before
    /// any body, so a call in a body never finds a duplicate that hasn't been reported.
    /// Types the statements of `block`, once: nothing is expected of them, so however often the
    /// block's value is tried, in an attempt or after one that failed, they stand as first typed.
    private void checkBlockStatements(Id!Expr block, const(Stmt)[] statements, BodyContext ctx)
    {
        if (statements.length == 0) return;
        auto around = Around(_lambdaTypings.length == 0 ? 0 : _lambdaTypings[$ - 1], false, ctx.returnType,
            ctx.inferred is null || _resultsWorkedOut.length == 0 ? 0 : _resultsWorkedOut[$ - 1], ctx.errors);
        // A `return` or `?` among them that doesn't fit fails the check around the block, where one is
        // being tried, though what's reported of statements otherwise never does.
        void refuse(bool refused)
        {
            if (!refused) return;
            if (ctx.refused !is null) *ctx.refused = true;
            if (_trying > 0) foreach (problem; _statementProblems.get(block, null)) _collector.report(problem);
        }
        if (auto typed = block in _statementsTyped)
        {
            if (typed.holds(around) && typed.open.all!(s => _typing.symbolTypes.get(s.symbol, Type.init) == s.type))
            {
                if (_openRead !is null) *_openRead ~= typed.open;
                standStatements(_statementProblems.get(block, null));
                if (typed.leaves && ctx.leaves !is null) *ctx.leaves = true;
                return refuse(typed.refused);
            }
        }
        auto inside = ctx;
        inside.leaves = &around.leaves;
        inside.refused = &around.refused;
        auto openAround = _openRead;
        _openRead = &around.open;
        scope (exit)
        {
            _openRead = openAround;
            if (openAround !is null) *openAround ~= around.open;
            _statementsTyped[block] = around;
            if (around.leaves && ctx.leaves !is null) *ctx.leaves = true;
            refuse(around.refused);
        }
        // What's reported is kept for the block, and stands only as the check that typed it does.
        auto asideBefore = _aside.diagnostics.length;
        void typeThem()
        {
            auto reported = _collector.diagnostics.length;
            apart(() => checkStatements(statements, inside));
            Diagnostic[] problems;
            if (_trying == 0)
            {
                problems = _collector.diagnostics[reported .. $].dup;
                if (_apartDepth == 0) foreach (problem; problems) _statementsReported[problem] = true;
            }
            else
            {
                problems = _aside.diagnostics[asideBefore .. $].dup;
                _aside.diagnostics.length = asideBefore;
                _aside.diagnostics.assumeSafeAppend();
                standStatements(problems);
            }
            _statementProblems[block] = problems;
        }
        if (_trying == 0 || ctx.inferred is null) return typeThem();
        auto before = *ctx.inferred;
        typeThem();
        auto after = *ctx.inferred;
        auto added = InferredReturn(after.values[before.values.length .. $], after.types[before.types.length .. $],
            after.nones[before.nones.length .. $], after.errors[before.errors.length .. $],
            after.errorSpans[before.errorSpans.length .. $]);
        if (added.values.length + added.nones.length + added.errors.length > 0) _returned ~= Returned(ctx.inferred, added);
    }

    private void checkStatements(const(Stmt)[] statements, BodyContext ctx)
    {
        foreach (stmt; statements) stmt.kind.match!((ref const VarDecl binding) => reportDuplicateNestedDef(binding), (_) {});
        foreach (stmt; statements) checkStmt(stmt, ctx);
    }

    private void reportDuplicateNestedDef(const VarDecl binding)
    {
        auto earlier = binding.id in _resolutions.earlierLocalOverloads;
        if (earlier is null) return;
        // A parameter type that's wrong is reported where it's checked.
        bool typed(Id!VarDecl local) => !signatureOf(Candidate(local)).params.any!(p => _types.mentionsError(p));
        if (!typed(binding.id)) return;
        foreach (other; *earlier)
        {
            if (!typed(other) || !sameParameters(Candidate(other), Candidate(binding.id))) continue;
            _collector.reportError(DiagnosticCode.DuplicateOverload, binding.nameSpan,
                sameParametersProblem(Candidate(other), binding.name).format(binding.name));
            _sameAsEarlier[SymbolId(binding.id)] = true;
            return;
        }
    }

    /// `val pattern = value`. A tuple literal of the pattern's size is taken apart element by
    /// element, each as its own `val`. Any other value is checked against the pattern's type when
    /// every binding has one, so literals in it still adapt, and synthesized otherwise.
    private void checkPattern(const Pattern pattern, const Expr value, BodyContext ctx)
    {
        if (auto literal = elementwise(pattern, value))
        {
            auto parts = pattern.kind.match!(
                (const TuplePattern tuple) => tuple.elements,
                (_) => assert(0, "only a tuple pattern goes element by element"),
            );
            Type[] types;
            foreach (i, element; literal.elements)
            {
                checkPattern(parts[i], element, ctx);
                types ~= _typing.promotions.get(element.id, _typing.exprTypes.get(element.id, _types.error));
            }
            // Never built, so only recorded for completeness; a dropped `None` leaves it untyped.
            _typing.exprTypes[value.id] = types.any!(t => isBareLiteralType(t))
                ? _types.error : _declarer.tupleOf(types);
            return;
        }

        pattern.kind.match!(
            (const VarDecl binding) => checkBinding(binding, value, ctx),
            (const TuplePattern _) {
                auto expected = annotatedType(pattern);
                if (expected == Type.init)
                {
                    bindPattern(pattern, _declarer.requireTyped(synthesize(value, ctx), value.span));
                }
                else
                {
                    check(value, expected, ctx);
                    bindPattern(pattern, expected);
                }
            },
            (_) { assert(0, "the grammar only allows names and tuples in a `val`"); },
        );
    }

    /// The type of what `pattern` takes apart, or `Type.init` if a binding in it has no annotation.
    /// Each annotated binding is given its type on the way.
    private Type annotatedType(const Pattern pattern)
    {
        return pattern.kind.match!(
            (const VarDecl binding) {
                if (binding.type is null) return Type.init;
                auto type = _declarer.resolveType(*binding.type);
                _typing.symbolTypes[SymbolId(binding.id)] = type;
                return type;
            },
            (const TuplePattern tuple) {
                // Every element, so each annotation is resolved once whatever comes after it.
                auto types = tuple.elements.map!(e => annotatedType(e)).array;
                return types.canFind(Type.init) ? Type.init : _declarer.tupleOf(types);
            },
            (_) => assert(0, "the grammar only allows names and tuples in a `val`"),
        );
    }

    /// Gives each binding in `pattern` its part of a `type` value. An annotated binding already has
    /// its type, which the part has to be exactly, since a value doesn't convert.
    private void bindPattern(const Pattern pattern, Type type)
    {
        auto unknown = type == _types.error || type == _types.never;
        pattern.kind.match!(
            (const VarDecl binding) {
                if (binding.type is null)
                {
                    _typing.symbolTypes[SymbolId(binding.id)] = type;
                    return;
                }
                auto annotated = _typing.symbolTypes[SymbolId(binding.id)];
                if (type != annotated && !unknown && annotated != _types.error)
                {
                    _collector.reportError(DiagnosticCode.TypeMismatch, binding.type.span,
                        "This part of the value is `%s`, which doesn't convert to `%s`"
                            .format(_types.describe(type), _types.describe(annotated)));
                }
            },
            (const TuplePattern tuple) {
                auto count = tuple.elements.length;
                const(Type)[] parts;
                if (_types.isTuple(type) && _types.tupleElements(type).length == count)
                {
                    parts = _types.tupleElements(type);
                }
                else
                {
                    if (!unknown)
                    {
                        _collector.reportError(DiagnosticCode.PatternMismatch, pattern.span, _types.isTuple(type)
                            ? "This pattern takes apart %s values, but `%s` has %s"
                                .format(count, _types.describe(type), _types.tupleElements(type).length)
                            : "This pattern takes apart a tuple, but the value is `%s`".format(_types.describe(type)));
                    }
                    parts = (type == _types.never ? _types.never : _types.error).repeat(count).array;
                }
                foreach (i, element; tuple.elements)
                {
                    bindPattern(element, parts[i]);
                }
            },
            (_) { assert(0, "the grammar only allows names and tuples in a `val`"); },
        );
    }

    private void requireLoop(string keyword, Span span, BodyContext ctx)
    {
        if (ctx.inLoop) return;
        _collector.reportError(DiagnosticCode.JumpOutsideLoop, span,
            "`%s` needs to be in the body of a loop".format(keyword));
    }

    /// Reports `target` unless it's a mutable binding or a chain of fields rooted at one, or, when
    /// assigned to, of fields and elements. `use` is what's being done to it, for the message:
    /// "assigned to", or "passed as `mutable`".
    private bool checkAssignable(const Expr target, string use = "assigned to")
    {
        return target.kind.match!(
            (const Identifier _) => checkBindingMutable(target, use),
            (const MemberAccess access) {
                if (target.id !in _typing.sharedFieldReads) return checkAssignable(*access.object, use);
                _collector.reportError(DiagnosticCode.InvalidAssignmentTarget, target.span,
                    "`%s` is a shared field of `%s`, whose values belong to its members, so it can't be %s"
                        .format(access.member, _types.describe(_typing.exprTypes[access.object.id]), use));
                return false;
            },
            (const IndexExpr index) {
                auto arraySlice = asRange(index.index) !is null
                    && _types.isArray(_typing.exprTypes.get(index.object.id, _types.error));
                if (use == "assigned to" && !arraySlice) return checkAssignable(*index.object, use);
                _collector.reportError(DiagnosticCode.InvalidAssignmentTarget, target.span, use == "assigned to"
                    ? "A slice can't be assigned to; assign its elements, as `xs[i] = v`"
                    : "An element can't be %s; pass the whole value, or copy the element into a `mutable val`".format(use));
                return false;
            },
            (_) => reportInvalidAssignment(target, use),
        );
    }

    private bool checkBindingMutable(const Expr name, string use)
    {
        auto symbol = name.id in _resolutions.resolutions;
        // A package prefix like `std` in `std.math.pow = f` has no resolution of its own.
        if (symbol is null) return reportInvalidAssignment(name, use);
        if (name.id in _resolutions.capturedMutableUses && isMutablePlace(name))
        {
            _collector.reportError(DiagnosticCode.CapturedMutable, name.span,
                "`%s` is mutable, and a lambda or nested `def` holds only a copy of its value, so it can't be %s there; keep state a lambda changes in a `Ref`"
                    .format(name.kind.match!((const Identifier i) => i.name, _ => ""), use));
            return false;
        }
        return (*symbol).match!(
            (const Id!VarDecl local) {
                auto decl = _resolutions.declarations.locals[local];
                if (decl.mutable) return true;
                _collector.reportError(DiagnosticCode.AssignToImmutable, name.span,
                    "`%s` is not mutable and cannot be %s; declare it with `mutable val`".format(decl.name, use));
                return false;
            },
            (const Id!Param param) {
                auto decl = _resolutions.declarations.params[param];
                if (decl.mutable) return true;
                _collector.reportError(DiagnosticCode.AssignToImmutable, name.span,
                    "`%s` is a parameter, which is not mutable and cannot be %s; declare it `mutable %s`"
                        .format(decl.name, use, decl.name));
                return false;
            },
            (_) => reportInvalidAssignment(name, use),
        );
    }

    private bool reportInvalidAssignment(const Expr target, string use)
    {
        _collector.reportError(DiagnosticCode.InvalidAssignmentTarget, target.span, use == "assigned to"
            ? "Only a `mutable val`, a `mutable` parameter, or a field or element of one, can be assigned to"
            : "Only a `mutable val`, a `mutable` parameter or one of their fields can be %s".format(use));
        return false;
    }

    /// The `v` of `x op= v`, whose `x` was already reported, so reading it again isn't.
    private void checkCompoundOperand(const Expr value, BodyContext ctx)
    {
        _typing.exprTypes[value.id] = _types.error;
        value.kind.match!(
            (const BinaryExpr binary) {
                _typing.exprTypes[binary.left.id] = _types.error;
                checkArgument(*binary.right, _types.error, ctx);
            },
            (_) {},
        );
    }

    /// `target = value`, where the target is a place. An element of anything but an array is
    /// written with `opIndexAssign`, and so is each such element the place is inside, from the
    /// inside out, so `grid[y][x] = v` is `grid = opIndexAssign(grid, y, opIndexAssign(grid[y], x, v))`.
    private void checkAssign(const AssignStmt assign, BodyContext ctx)
    {
        auto target = assign.target;
        auto type = targetType(target, ctx);
        auto assignable = type != _types.error && checkAssignable(target);
        auto written = true;
        if (type == Type.init) written = writeIndexed(target, &assign.value, Type.init, false, ctx);
        else if (type == _types.error && assign.compound) checkCompoundOperand(assign.value, ctx);
        else check(assign.value, type, ctx);
        auto read = assign.compound ? assign.value.kind.match!((const BinaryExpr b) => b.left,
            _ => assert(0, "a compound assignment is an operator's")) : &target;
        if (refusesPlace(*read, !assignable || !written, ctx)) written = false;
        if (assign.compound) refuseFailingOperator(assign, !written, ctx);
        if (assignable && written) writeAround(target, ctx);
        if (assign.compound && written) checkCompoundIndices(target, assign.value);
        if (assign.compound && assignable) checkCompoundWrites(assign);
    }

    /// Reports an operator that can fail in `x op= v`, which nothing can be done about there, unless
    /// the assignment is wrong already.
    private void refuseFailingOperator(const AssignStmt assign, bool wrong, BodyContext ctx)
    {
        auto failing = assign.value.id in _unhandled;
        if (failing is null) return;
        auto reason = _types.errorOf(failing.type);
        _unhandled.remove(assign.value.id);
        if (wrong) return;
        auto op = assign.value.kind.match!((ref const BinaryExpr binary) => cast(string) binary.op, (ref const _) => assert(0, "a compound assignment is an operator's"));
        auto path = writtenPath(assign.target);
        reportNoPlace(assign.target.span, op, reason, "`%s=`".format(op), "write it out, as in `%1$s = (%1$s %2$s ...)%3$s`"
            .format(path is null ? "x" : path, op, markFor(reason, ctx)));
    }

    /// Reports that `what` can fail with `reason` in a form, `form`, with nowhere to write a mark, and
    /// what to write `instead`.
    private void reportNoPlace(Span span, string what, Type reason, string form, string instead)
    {
        _collector.reportError(DiagnosticCode.UnhandledError, span,
            "`%s` can fail with `%s`, and %s has no place to say what to do about it; %s"
                .format(what, _types.describe(reason), form, instead));
    }

    /// Whether `place`, which is written or marked `&`, is read through an `opIndex` that can fail,
    /// which has nowhere for a mark. It's reported unless the place is wrong already.
    private bool refusesPlace(const Expr place, bool wrong, BodyContext ctx)
    {
        auto index = place.kind.match!((ref const IndexExpr i) => i.object, (const MemberAccess m) => m.object, _ => null);
        if (index is null) return false;
        auto failing = place.id in _unhandled;
        if (failing is null) return refusesPlace(*index, wrong, ctx);
        auto reason = _types.errorOf(failing.type);
        _unhandled.remove(place.id);
        if (!wrong) reportNoPlace(place.span, "opIndex", reason, "an `x[i]` that's changed",
            "take the value out first, as in `mutable val y = x[i]%s`, change `y` and put it back with `x[i] = y`".format(markFor(reason, ctx)));
        return true;
    }

    /// The mark that does something about an error of type `reason` in `ctx`: `?` where the function
    /// passes it on.
    private string markFor(Type reason, BodyContext ctx)
    {
        return ctx.testBody || ctx.errors != Type.init && errorFits(reason, ctx.errors) ? "?" : "!";
    }

    /// `x op= v` reads `x`, or the place in it, works out `v`, and writes it, so `v` can't write
    /// the local the target starts at: what was read would no longer be what's there. The target's
    /// indices run before the read, so a write in one is like a write in a plain assignment's.
    private void checkCompoundWrites(const AssignStmt assign)
    {
        auto local = placeRoot(assign.target);
        if (local is null) return;
        auto name = local.kind.match!((const Identifier i) => i.name, _ => "");
        auto whole = assign.target.kind.match!((const Identifier _) => true, _ => false);
        Span write;
        if (writeOf(partsInRunOrder(assign)[$ - 1], _resolutions.resolutions[local.id], write))
        {
            _collector.reportError(DiagnosticCode.CompoundValueWritesPlace, write,
                "This writes `%s`, and it's in the value of a compound assignment to %s`%s`, which is read before the value and written after it; work the value out in a `val` first"
                    .format(name, whole ? "" : "a place in ", name));
        }
    }

    /// The name a place starts at, or null when it doesn't start at one.
    private static const(Expr)* placeRoot(return ref const Expr place)
    {
        return place.kind.match!(
            (const Identifier _) => &place,
            (const MemberAccess access) => placeRoot(*access.object),
            (ref const IndexExpr index) => placeRoot(*index.object),
            (_) => null,
        );
    }

    /// The first place in `e` that writes the local `local`: an assignment to it or to a place in
    /// it, or a `mutable` argument that is one. A lambda can't write a mutable local it reads, so its body
    /// isn't looked in.
    private bool writeOf(const Expr e, SymbolId local, out Span where)
    {
        bool found;

        void write(Span at)
        {
            found = true;
            where = at;
        }

        bool isIn(const Expr place)
        {
            auto start = placeRoot(place);
            if (start is null) return false;
            auto symbol = start.id in _resolutions.resolutions;
            return symbol !is null && *symbol == local;
        }

        // Nested functions can't name one another before they're declared.
        void delegate(const Expr) visitExpr;
        void visit(const(Expr)* e)
        {
            if (e !is null && !found) visitExpr(*e);
        }

        void target(const Expr t)
        {
            if (found) return;
            t.kind.match!(
                (const TupleLiteral tuple) {
                    foreach (ref element; tuple.elements) target(element);
                },
                (_) {
                    if (isIn(t)) write(t.span);
                    else visit(&t);
                },
            );
        }

        void visitCall(const Expr e)
        {
            bool withCallee;
            string name;
            auto called = asMade(e, withCallee, name);
            if (withCallee) visit(called.callee);
            foreach (i, ref arg; called.args)
            {
                if (found) return;
                if (called.isMarked(i) && isIn(arg)) write(arg.span);
                else visit(&arg);
            }
        }

        visitExpr = (const Expr e) {
            if (isCall(e)) return visitCall(e);
            e.kind.match!(
                (const Lambda _) {},
                (const BlockExpr b) {
                    foreach (ref statement; b.statements)
                    {
                        if (found) return;
                        statement.kind.match!(
                            (const AssignStmt a) {
                                visit(&a.value);
                                target(a.target);
                            },
                            (_) => eachChild(statement, (ref const Expr child) { visit(&child); }),
                        );
                    }
                    visit(b.value);
                },
                (_) => eachChild(e, (ref const Expr child) { visit(&child); }),
            );
        };

        visitExpr(e);
        return found;
    }

    /// A place an argument reads, or a call in it changes: the local or parameter it starts at, its
    /// name and the fields after it, and for a change the call that makes it.
    private static struct PlaceUse
    {
        SymbolId root;
        string[] path;
        Span span;
        string by;
    }

    /// What one argument of a call reads, and what the calls in it change.
    private static struct ArgumentUses
    {
        PlaceUse[] reads;
        PlaceUse[] changes;
    }

    /// Reports each argument of each call in `body` that reads a place before a later argument
    /// of the call changes it, which it would see as it was. Run once the body is typed, since
    /// what a method call changes is known only then.
    private void rejectReadsBeforeChanges(const Expr body)
    {
        Span[] reported;
        void visit(ref const Expr e)
        {
            if (isCall(e)) checkCallOrder(e, reported);
            e.kind.match!(
                (const BlockExpr block) {
                    foreach (ref statement; block.statements)
                    {
                        statement.kind.match!(
                            (const FunctionDecl nested) {
                                if (nested.body !is null) visit(*nested.body);
                            },
                            (_) {},
                        );
                    }
                },
                (_) {},
            );
            eachChild(e, &visit);
        }
        visit(body);
    }

    /// Reports each argument of the call `e` that reads a place a later argument changes, except
    /// at `reported`, where an outer call has. The call's own `mutable` arguments are neither read
    /// nor changed by evaluating them, so they don't count.
    private void checkCallOrder(const Expr e, ref Span[] reported)
    {
        bool withCallee;
        string name;
        auto call = asMade(e, withCallee, name);
        auto method = !withCallee;
        auto args = call.args;
        if (args.length < 2) return;
        auto uses = new ArgumentUses[args.length];
        auto changes = false;
        foreach (i, ref arg; args)
        {
            if (call.isMarked(i)) continue;
            usesIn(arg, uses[i]);
            changes |= i > 0 && uses[i].changes.length > 0;
        }
        if (!changes) return;

        string argument(size_t i) => method && i == 0 ? "the receiver" : "argument %s".format(method ? i : i + 1);
        foreach (i; 0 .. args.length)
        {
            foreach (read; uses[i].reads)
            {
                if (reported.canFind(read.span)) continue;
                foreach (j; i + 1 .. args.length)
                {
                    auto change = uses[j].changes.find!(c => c.root == read.root
                        && c.path[1 .. min($, read.path.length)] == read.path[1 .. min($, c.path.length)]);
                    if (change.empty) continue;
                    auto changer = change.front.by;
                    _collector.reportError(DiagnosticCode.ReadBeforeChange, read.span,
                        "`%s` is read here, in %s of `%s`, before `%s` changes `%s` in %s, so this sees it as it was; name `%s`'s result with a `val` before the call"
                            .format(read.path.join("."), argument(i), name, changer,
                                change.front.path.join("."), argument(j), changer));
                    reported ~= read.span;
                    break;
                }
            }
        }
    }

    /// The call `e` as it's made: a method call that passes its receiver has it as its first
    /// argument, which may be a `&` one, and any other call is as written, with its callee evaluated
    /// too (`withCallee`). `name` is what it's called, for a message.
    private const(CallExpr)* asMade(ref const Expr e, out bool withCallee, out string name)
    {
        bool passes;
        auto made = e.kind.match!(
            (ref const CallExpr call) {
                name = calledName(call);
                return &call;
            },
            (ref const MethodCall call) {
                name = call.name;
                passes = (e.id in _typing.receiverPassed) !is null;
                auto made = passes ? call.receiverFirst : call.asWritten;
                return new const CallExpr(made.callee, made.args, made.marked);
            },
            (_) => assert(0, "only a call is made"),
        );
        withCallee = !passes;
        return made;
    }

    /// The name a call is written with, for a message: a method's without its receiver.
    private static string calledName(const CallExpr call)
    {
        return call.callee.kind.match!(
            (const MemberAccess access) => access.member,
            (const SafeMemberAccess access) => access.member,
            _ => spelling(*call.callee),
        );
    }

    /// Adds to `uses` the places `e` reads and those the calls in it change, as `mutable`
    /// arguments or as receivers. A lambda only reads, the places it captures, since what it changes
    /// isn't changed where it's written.
    private void usesIn(ref const Expr e, ref ArgumentUses uses)
    {
        PlaceUse place;
        if (fieldChain(e, place))
        {
            place.span = e.span;
            uses.reads ~= place;
            return;
        }
        if (isCall(e)) return callUses(e, uses);
        e.kind.match!(
            (const Lambda lambda) {
                // It reads the mutable places it captures where it's written, and changes nothing there.
                ArgumentUses inside;
                usesIn(*lambda.body, inside);
                uses.reads ~= inside.reads;
            },
            (_) => eachChild(e, (ref const Expr child) { usesIn(child, uses); }),
        );
    }

    /// Adds to `uses` what the call `e` reads and changes, as `usesIn` does.
    private void callUses(ref const Expr e, ref ArgumentUses uses)
    {
        bool withCallee;
        string name;
        auto call = asMade(e, withCallee, name);
        if (withCallee) usesIn(*call.callee, uses);
        foreach (i, ref arg; call.args)
        {
            PlaceUse changed;
            if (call.isMarked(i) && fieldChain(arg, changed))
            {
                changed.span = e.span;
                changed.by = name;
                uses.changes ~= changed;
            }
            else
            {
                usesIn(arg, uses);
            }
        }
    }

    /// Whether `e` is a local or parameter, or a chain of fields of one, filling in `place`'s root
    /// and path when it is.
    private bool fieldChain(const Expr e, ref PlaceUse place)
    {
        return e.kind.match!(
            (const Identifier name) {
                auto symbol = e.id in _resolutions.resolutions;
                if (symbol is null) return false;
                auto local = (*symbol).match!((const Id!VarDecl _) => true, (const Id!Param _) => true, _ => false);
                if (!local) return false;
                place.root = *symbol;
                place.path = [name.name];
                return true;
            },
            (const MemberAccess access) {
                if (!fieldChain(*access.object, place)) return false;
                place.path ~= access.member;
                return true;
            },
            _ => false,
        );
    }

    /// The type a value assigned to `target` has to have, with what's read on the way synthesized,
    /// or `Type.init` when `target` is an element of something other than an array, whose
    /// `opIndexAssign` is chosen once the value is known.
    private Type targetType(const Expr target, BodyContext ctx)
    {
        auto index = target.kind.match!((ref const IndexExpr i) => &i, _ => null);
        if (index is null) return synthesize(target, ctx);
        auto range = asRange(index.index);
        auto objectType = _declarer.requireTyped(synthesize(*index.object, ctx), index.object.span);
        _typing.exprTypes[index.object.id] = objectType;
        Type type;
        if (objectType == _types.error || objectType == _types.never)
        {
            if (range is null) checkArgument(*index.index, _types.error, ctx);
            if (range !is null && range.start !is null) checkArgument(*range.start, _types.error, ctx);
            if (range !is null && range.end !is null) checkArgument(*range.end, _types.error, ctx);
            if (range !is null) _typing.exprTypes[index.index.id] = _types.error;
            type = _types.error;
        }
        else if (range !is null && _types.isArray(objectType))
        {
            // An array's slice is a view, which `checkAssignable` reports.
            if (range.start !is null) checkIndex(*range.start, ctx);
            if (range.end !is null) checkIndex(*range.end, ctx);
            _typing.exprTypes[index.index.id] = objectType;
            type = objectType;
        }
        else if (_types.isArray(objectType))
        {
            type = _types.arrayElement(objectType);
            auto indexType = isIntLiteral(*index.index) ? check(*index.index, _types.int_, ctx) : synthesize(*index.index, ctx);
            if (isInterval(indexType))
            {
                _collector.reportError(DiagnosticCode.InvalidAssignmentTarget, target.span,
                    "A slice can't be assigned to; assign its elements, as `xs[i] = v`");
                type = _types.error;
            }
            else requireIndex(*index.index, indexType);
        }
        else
        {
            return Type.init;
        }
        _typing.exprTypes[target.id] = type;
        return type;
    }

    /// Writes an element of something other than an array, the `target` of `x[i] = v`, which means
    /// `x = opIndexAssign(x, i, v)`. `v` is `value`, or else a value of type `type` with no
    /// expression, which has to be exactly the type `opIndexAssign` takes; so does an index that
    /// was already synthesized, when `indexRead`, since it was read with that type. Whether it
    /// could be written.
    private bool writeIndexed(const Expr target, const(Expr)* value, Type type, bool indexRead, BodyContext ctx)
    {
        auto index = target.kind.match!((ref const IndexExpr i) => &i, (_) => null);
        auto objectType = _typing.exprTypes.get(index.object.id, _types.error);
        auto given = placeholder(target.span);
        // `x[a..] = v` and `x[..b] = v` pass the interval they mean, as reading them does.
        auto range = asRange(index.index);
        auto open = range !is null && (range.start is null || range.end is null);
        auto exact = false;
        if (open && !indexRead)
        {
            if (openSliceInterval(target, *index, *range, objectType, ctx) == _types.error)
            {
                if (value !is null) checkArgument(*value, _types.error, ctx);
                _typing.exprTypes[target.id] = _types.error;
                return false;
            }
            exact = true;
        }
        auto indexType = indexRead || exact ? argumentType(*index.index) : Type.init;
        const(Expr)[] args = [given, indexRead || exact ? given : *index.index, value is null ? given : *value];
        Type[] typed = [objectType, indexType, value is null ? type : Type.init];
        auto write = syntaxFunction(target, target.span, "opIndexAssign", "`x[i] = v`", args, typed, ctx);
        if (!write.found)
        {
            _typing.exprTypes[target.id] = _types.error;
            return false;
        }
        auto params = write.signature.params;
        string problem;
        if (write.use.found && (params[0] != objectType || write.signature.ret != objectType))
        {
            auto ret = write.signature.ret;
            if (_types.isErrorUnion(ret) && _types.successOf(ret) == objectType && params[0] == objectType)
            {
                auto reason = _types.errorOf(ret);
                reportNoPlace(target.span, "opIndexAssign", reason, "`x[i] = v`",
                    "write the call out, as in `x = opIndexAssign(x, i, v)%s`".format(markFor(reason, ctx)));
                _typing.exprTypes[target.id] = _types.error;
                return false;
            }
            problem = "`x[i] = v` assigns what `opIndexAssign` returns back to `x`, so it has to take and return `%s`, but `%s` doesn't"
                .format(_types.describe(objectType), describeUse("opIndexAssign", write));
        }
        else if (exact && params[1] != indexType)
        {
            problem = "`x[a..] = v` and `x[..b] = v` pass `opIndexAssign` an `%s`, but `%s` takes `%s`"
                .format(_types.describe(indexType), describeUse("opIndexAssign", write), _types.describe(params[1]));
        }
        else if (indexRead && params[1] != indexType)
        {
            problem = "`%s` reads with an index of type `%s`, and writes back with `%s`, which takes `%s`"
                .format(_types.describe(objectType), _types.describe(indexType),
                    describeUse("opIndexAssign", write), _types.describe(params[1]));
        }
        else if (value is null && params[2] != type && type != _types.never)
        {
            problem = "`%s` writes back a `%s`, but `%s` takes `%s`".format(_types.describe(objectType),
                _types.describe(type), describeUse("opIndexAssign", write), _types.describe(params[2]));
        }
        if (problem !is null)
        {
            _collector.reportError(DiagnosticCode.TypeMismatch, target.span, problem);
            _typing.exprTypes[target.id] = _types.error;
            return false;
        }
        _typing.indexing.require(target.id).write = write.use;
        auto written = target.id;
        noteSyntaxUse(ctx.site, target.span, write);
        _typing.exprTypes[target.id] = params[2];
        return true;
    }

    /// After a write to `place`, the writes back into each element of something other than an array
    /// that holds it, each of which was read on the way.
    private void writeAround(const Expr place, BodyContext ctx)
    {
        place.kind.match!(
            (const MemberAccess access) => writeBack(*access.object, ctx),
            (const IndexExpr index) => writeBack(*index.object, ctx),
            (_) {},
        );
    }

    private void writeBack(const Expr place, BodyContext ctx)
    {
        auto index = place.kind.match!((ref const IndexExpr i) => &i, _ => null);
        if (index !is null && !_types.isArray(_typing.exprTypes.get(index.object.id, _types.error)))
        {
            auto type = _typing.exprTypes.get(place.id, _types.error);
            if (type == _types.error || !writeIndexed(place, null, type, true, ctx)) return;
        }
        writeAround(place, ctx);
    }

    /// `x[i] += v` reads `x[i]` and writes it with `i` evaluated once, so the read has to take each
    /// index as the type the write does. `value` is the operation, which reads the target again.
    private void checkCompoundIndices(const Expr target, const Expr value)
    {
        auto read = value.kind.match!((const BinaryExpr b) => b.left, _ => null);
        if (read is null) return;
        void compare(const Expr written, const Expr reread)
        {
            auto field = written.kind.match!((const MemberAccess m) => m.object, _ => null);
            if (field !is null)
            {
                compare(*field, *reread.kind.match!((const MemberAccess m) => m.object, _ => null));
                return;
            }
            auto pair = written.kind.match!((ref const IndexExpr i) => &i, _ => null);
            if (pair is null) return;
            auto other = reread.kind.match!((ref const IndexExpr i) => &i, _ => null);
            compare(*pair.object, *other.object);
            auto from = argumentType(*other.index);
            auto to = argumentType(*pair.index);
            if (from == to || _types.mentionsError(from) || _types.mentionsError(to) || asRange(pair.index) !is null) return;
            _collector.reportError(DiagnosticCode.TypeMismatch, pair.index.span,
                "This index is evaluated once, for the read and the write, but the read takes it as `%s` and the write as `%s`"
                    .format(_types.describe(from), _types.describe(to)));
        }
        compare(target, *read);
    }

    /// The type an argument is passed as, after any promotion.
    private Type argumentType(const Expr arg)
    {
        if (auto promoted = arg.id in _typing.promotions) return *promoted;
        return _typing.exprTypes.get(arg.id, _types.error);
    }

    /// The place `target` names as its binding and then field names, for telling whether two
    /// writes overlap. Each element is a place of its own, since indices aren't known. Only called
    /// on a target `checkAssignable` accepted.
    private string[] placePath(const Expr target)
    {
        return target.kind.match!(
            (const Identifier _) => [_resolutions.resolutions[target.id].to!string],
            (const MemberAccess access) => placePath(*access.object) ~ access.member,
            (const IndexExpr index) => placePath(*index.object) ~ "[%s]".format(_elementPlaces++),
            (_) => assert(0, "only names, fields and elements are places"),
        );
    }

    /// Reports each of `paths` that is, or is inside or around, one before it.
    private void reportOverlaps(const(string[])[] paths, const(Span)[] spans, string message)
    {
        foreach (i, path; paths)
        {
            foreach (earlier; paths[0 .. i])
            {
                auto shorter = min(path.length, earlier.length);
                if (path[0 .. shorter] != earlier[0 .. shorter]) continue;
                _collector.reportError(DiagnosticCode.OverlappingWrites, spans[i], message);
                break;
            }
        }
    }

    /// `(a, xs[i], _) = value`. Each target is checked as it would be on its own. A tuple literal's
    /// elements are checked against their targets, so they adapt; any other value's parts have to
    /// be exactly their targets' types, since a value doesn't convert. Targets can't overlap,
    /// except two elements of one array, whose indices aren't known.
    private void checkTupleAssign(const Expr target, const Expr value, BodyContext ctx)
    {
        Type[Id!Expr] placeTypes;
        const(string[])[] paths;
        Span[] spans;
        bool assignable = true;
        const(Expr)[] places;

        bool isDiscard(const Expr e) => e.kind.match!((const Identifier name) => name.name == discardName, _ => false);
        const(Expr)[] partsOf(const Expr e) => e.kind.match!((const TupleLiteral t) => t.elements, _ => null);

        void prepare(const Expr t)
        {
            if (auto parts = partsOf(t))
            {
                foreach (part; parts) prepare(part);
                return;
            }
            if (isDiscard(t)) return;
            auto type = targetType(t, ctx);
            placeTypes[t.id] = type;
            if (type == _types.error || !checkAssignable(t))
            {
                assignable = false;
                return;
            }
            places ~= t;
            paths ~= placePath(t);
            spans ~= t.span;
        }
        prepare(target);
        if (assignable)
        {
            reportOverlaps(paths, spans, "This overlaps a target before it, and one assignment can't change a place twice");
        }

        // A value that isn't a literal: each place takes its part, which has to be exactly its type.
        void takeParts(const Expr t, Type type)
        {
            if (type == _types.error || isDiscard(t)) return;
            auto parts = partsOf(t);
            // A value that never arrives leaves only the targets' indices to check.
            if (type == _types.never)
            {
                foreach (part; parts) takeParts(part, type);
                if (parts is null && placeTypes[t.id] == Type.init) writeIndexed(t, null, type, false, ctx);
                return;
            }
            if (parts is null)
            {
                auto expected = placeTypes[t.id];
                if (expected == Type.init)
                {
                    writeIndexed(t, null, type, false, ctx);
                    return;
                }
                if (expected != _types.error && type != expected)
                {
                    _collector.reportError(DiagnosticCode.TypeMismatch, t.span,
                        "This part of the value is `%s`, which doesn't convert to `%s`"
                            .format(_types.describe(type), _types.describe(expected)));
                }
                return;
            }
            if (!_types.isTuple(type) || _types.tupleElements(type).length != parts.length)
            {
                _collector.reportError(DiagnosticCode.PatternMismatch, t.span, _types.isTuple(type)
                    ? "These are %s targets, but `%s` has %s values"
                        .format(parts.length, _types.describe(type), _types.tupleElements(type).length)
                    : "These targets take apart a tuple, but the value is `%s`".format(_types.describe(type)));
                return;
            }
            foreach (i, part; parts) takeParts(part, _types.tupleElements(type)[i]);
        }

        void assign(const Expr t, const Expr v)
        {
            auto parts = partsOf(t);
            auto literal = v.kind.match!((const TupleLiteral l) => l.elements, _ => null);
            if (parts !is null && literal.length == parts.length)
            {
                Type[] types;
                foreach (i, part; parts)
                {
                    assign(part, literal[i]);
                    types ~= _typing.promotions.get(literal[i].id, _typing.exprTypes.get(literal[i].id, _types.error));
                }
                // Never built, as with a `val` pattern's literal.
                _typing.exprTypes[v.id] = unfinishedPart(v) ? _types.never : types.any!(t => isBareLiteralType(t))
                    ? _types.error : _declarer.tupleOf(types);
                return;
            }
            if (parts !is null)
            {
                takeParts(t, synthesize(v, ctx));
                return;
            }
            if (isDiscard(t))
            {
                synthesize(v, ctx);
                return;
            }
            if (placeTypes[t.id] == Type.init) writeIndexed(t, &v, Type.init, false, ctx);
            else check(v, placeTypes[t.id], ctx);
        }
        assign(target, value);
        if (!assignable) return;
        foreach (place; places)
        {
            if (_typing.exprTypes.get(place.id, _types.error) != _types.error) writeAround(place, ctx);
        }
    }

    /// The declaration `expr` builds a value of, or an invalid ID if it doesn't: a constructor call,
    /// or the name of a marker.
    private Id!TypeDecl constructedDecl(const Expr expr)
    {
        if (auto type = expr.id in _resolutions.constructions) return *type;
        auto symbol = expr.id in _resolutions.resolutions;
        if (symbol is null) return Id!TypeDecl.init;
        return (*symbol).match!(
            (const Id!TypeDecl type) {
                Id!TypeDecl marker;
                auto decl = _resolutions.declarations.types[type];
                if (decl.fields.length == 0 && !decl.native) marker = type;
                return marker;
            },
            _ => Id!TypeDecl.init,
        );
    }

    /// The type of `expr`, where nothing asks for a particular one. A constructor of a member its
    /// sum owns produces the sum.
    private Type synthesize(const Expr expr, BodyContext ctx)
    {
        ctx.toward = false;
        if (_testing == 0 || !expr.id.isValid) return synthesizeNow(expr, ctx);
        auto asked = Asked(expr.id, Type.init, _trials > 0);
        if (auto known = recall(asked, ctx)) return again(*known, expr, ctx).type;
        return remembering(asked, expr, ctx, inside => Fitted(synthesizeNow(expr, inside))).type;
    }

    /// `within`, when it's given, is as for `synthesizeExact`.
    private Type synthesizeNow(const Expr expr, BodyContext ctx, Fitted* within = null)
    {
        auto type = synthesizeExact(expr, ctx, Type.init, within);
        // A use of a generic one has already decided what it builds.
        if (type == _types.error || type == _types.never || genericUse(expr).found) return type;
        auto sum = _declarer.ownerOf(constructedDecl(expr));
        if (sum is null) return type;

        _typing.constructedMembers[expr.id] = type;
        _typing.exprTypes[expr.id] = *sum;
        return *sum;
    }

    /// `expected`, when there is one, is only for inferring the type arguments of a generic use.
    /// `within`, when it's given, is set to how a generic call's worst-fitting argument fitted.
    private Type synthesizeExact(const Expr expr, BodyContext ctx, Type expected = Type.init, Fitted* within = null)
    {
        return inBranch(expr.id, () => synthesizeInBranch(expr, ctx, expected, within));
    }

    /// What `work` gives when it types the expression `id`, inside which what an `if type` asks
    /// holds for its type when the expression is that `if`'s true branch.
    private T inBranch(T)(Id!Expr id, scope T delegate() work)
    {
        auto test = id in _testsByBranch;
        if (test is null || _activeTests.canFind(*test)) return work();
        _activeTests ~= *test;
        scope (exit) _activeTests = _activeTests[0 .. $ - 1];
        return work();
    }

    /// Drops what an earlier typing of `expr` recorded of it that this one may not record again.
    /// A statement is typed apart from the checks around it, once for each type its lambda is
    /// asked to return, and nothing takes back what the typing before left.
    private void forget(const Expr expr)
    {
        if (!expr.id.isValid) return;
        _typing.constructedMembers.remove(expr.id);
        if (expr.id in _typing.promotions) _typing.promotions.remove(expr.id);
        if (expr.id in _typing.failing) _typing.failing.remove(expr.id);
        if (expr.id in _unhandled) _unhandled.remove(expr.id);
    }

    /// What `type`, found for `expr`, is as the type of a value, which `T ! E` isn't. A call that can
    /// fail is what it gives when it doesn't, and one whose error the expression around it takes is
    /// an option of that, as what `!`, `?`, `??`, `catch` and `if val` take is.
    private Type asValue(const Expr expr, Type type)
    {
        if (!_types.isErrorUnion(type)) return type;
        auto handled = (expr.id in _resolutions.handled) !is null;
        if (handled) _typing.failing[expr.id] = type;
        else _unhandled[expr.id] = Unhandled(type);
        return resultOf(expr, type);
    }

    /// What `result`, which the function that `expr` calls returns, is as `expr`'s type (`asValue`).
    private Type resultOf(const Expr expr, Type result)
    {
        if (!_types.isErrorUnion(result)) return result;
        auto value = _types.successOf(result);
        return value != _types.error && expr.id in _resolutions.handled ? _types.option(value) : value;
    }

    private Type synthesizeInBranch(const Expr expr, BodyContext ctx, Type expected, Fitted* within)
    {
        // "what type is this?"
        forget(expr);
        auto form = synthesizeForm(expr, ctx, expected, within);
        if (form != Type.init)
        {
            if (form != _types.error && unfinishedPart(expr)) form = _types.never;
            form = asValue(expr, form);
            _typing.exprTypes[expr.id] = form;
            return form;
        }

        auto type = expr.kind.match!(
            (const BoolLiteral _) => _types.bool_,
            (const IntLiteral _) {
                _numberLiterals ~= expr;
                return _types.int_;
            },
            (const FloatLiteral _) {
                _numberLiterals ~= expr;
                return _types.float_;
            },
            (const StringLiteral _) => _types.string_,
            (const CharLiteral _) => _types.char_,
            (const InterpolatedString interpolated) => synthesizeInterpolated(interpolated, ctx),
            (const UnaryExpr unary) => synthesizeUnary(unary, ctx),
            (const BinaryExpr binary) => synthesizeBinary(binary, ctx),
            (const CallExpr call) => expr.id in _resolutions.conversions
                ? synthesizeConversion(call, _declarer.builtinType(_resolutions.conversions[expr.id]), expr.span, ctx)
                : deriveOrder(expr, call,
                    placeExpect(expr, synthesizeCall(expr, call, ctx, expected, within), ctx.site), ctx.site),
            (const MethodCall call) => expr.id in _resolutions.conversions
                ? synthesizeConversion(call.asWritten, _declarer.builtinType(_resolutions.conversions[expr.id]), expr.span, ctx)
                : deriveOrder(expr, call.asWritten,
                    placeExpect(expr, synthesizeMethodCall(expr, call, ctx, expected, within), ctx.site), ctx.site),
            (const MemberAccess member) => synthesizeMemberAccess(expr, member, ctx, expected),
            (const WithExpr with_) => synthesizeWith(expr, with_, ctx),
            (const WhileExpr while_) => synthesizeWhile(while_, expr.span, ctx),
            (const ForExpr for_) => synthesizeFor(expr, for_, ctx),
            (const IfExpr if_) => synthesizeIf(if_, expr.span, ctx),
            (const BlockExpr block) => synthesizeBlock(expr.id, block, ctx),
            (const UnitLiteral _) => _types.unit,
            (const Identifier _) => synthesizeIdentifier(expr, expected, ctx.site),
            (const SomeExpr _) => assert(0, "typed as a form"),
            (const NoneLiteral _) => _types.none,
            (const PropagateExpr propagate) => synthesizePropagate(propagate, expr.span, ctx, expected),
            (const AssertExpr assertion) => synthesizeAssert(assertion, ctx, expected),
            (const ReturnExpr ret) => synthesizeReturn(ret, ctx),
            (const FailExpr fail) => synthesizeFail(fail, expr.span, ctx),
            (const BreakExpr _) {
                requireLoop("break", expr.span, ctx);
                return _types.never;
            },
            (const ContinueExpr _) {
                requireLoop("continue", expr.span, ctx);
                return _types.never;
            },
            (const SafeMemberAccess access) => synthesizeSafeMember(expr, access, ctx, expected),
            (const ArrayLiteral _) => _types.emptyArray,
            (const MapLiteral _) => emptyDictionary(expr),
            (const IndexExpr index) => synthesizeIndex(expr, index, ctx),
            (const RangeExpr _) => assert(0, "a range with a bound left out is only an index"),
            (const TupleLiteral _) => assert(0, "typed as a form"),
            (const MatchExpr _) => assert(0, "typed as a form"),
            (const CatchExpr _) => assert(0, "typed as a form"),
            (const CaughtExpr caught) => synthesizeCaught(caught, ctx, expected),
            (const IsExpr test) => synthesizeIs(test, ctx),
            (const Lambda lambda) => typeLambda(expr, lambda, null, ctx.site),
        );
        if (type != _types.error && unfinishedPart(expr)) type = _types.never;
        type = asValue(expr, type);
        _typing.exprTypes[expr.id] = type;
        return type;
    }

    /// Whether a part of `expr` that always runs before it uses their values can't finish, so it's
    /// a `Never`: it never does.
    private bool unfinishedPart(const Expr expr)
    {
        return partsInRunOrder(expr, _resolutions, _typing).any!(p => _typing.exprTypes.get(p.id, Type.init) == _types.never);
    }

    /// A form as the call of the generic function it's typed as (docs/language/types.md, "Forms
    /// are calls"): each of `parts` is passed for a parameter of the type beside it in `taking`,
    /// and the call's result is `result`, both in terms of `params`.
    private struct Form
    {
        const(Expr)[] parts;
        Type[] taking;
        Type result;
        const(TypeParam)[] params;
        /// The type of each part that's typed already, or `Type.init`.
        Type[] typed;
        /// Whether each part only offers its type as a candidate, being asked whether it accepts
        /// one through another part, as a `return` is through the body it's in.
        bool[] offers;
        /// Whether the parts are a body and what it returns, so a part is checked against a type
        /// with that as what its `return`s are checked against.
        bool returns;
        /// Whether a bare `None`, `[]` or `[:]` that nothing gives a type is left as it is.
        bool keepsBare;
        /// The name of the function whose result type, left out, the parts are, for a bare `None`,
        /// `[]` or `[:]` among them to ask for it; otherwise null.
        string untyped;
        /// Whether the form is one of its parts though its result isn't a type parameter by itself, as
        /// `T?` isn't.
        bool chooses;
    }

    /// A type parameter of the function a form is typed as. `what` is what the parts that share
    /// it are called in an error.
    private const(TypeParam) formParam(string what)
    {
        if (auto known = what in _formParams) return *known;
        auto param = TypeParam(_ids.next!TypeParam, what);
        _formParams[what] = param;
        return param;
    }

    /// The type of the form at `at` typed as the call `form` describes, where `expected` is
    /// expected of it: its type parameters are found as a generic call's are, and each part is
    /// checked against what its parameter then is. `id` is the form's, when it's an expression.
    /// `within` is as for `synthesizeExact`.
    private Type formed(Id!Expr id, Span at, Form form, Type expected, BodyContext ctx, Fitted* within = null)
    {
        return formParts(id, form, formBinding(id, at, form, expected, ctx), ctx, within);
    }

    /// The type parameters of the form at `at` found as a generic call's are, as for `formed`.
    private Binding formBinding(Id!Expr id, Span at, Form form, Type expected, BodyContext ctx)
    {
        auto signature = FunctionData(form.taking.idup, form.result);
        Binding binding;
        binding.typed = form.typed.length > 0 ? form.typed.dup : new Type[form.parts.length];
        binding.offers = form.offers;
        binding.returns = form.returns;
        const call = CallExpr(null, cast(Expr[]) form.parts);
        bindCall(binding, signature, form.result, form.params, Id!FunctionDecl.init, call, expected, ctx, at, true);
        foreach (param; form.params)
        {
            if (param.id !in binding.bound) binding.bound[param.id] = unsaid(param, form, binding.typed, ctx);
        }
        return binding;
    }

    /// The form's type once `binding` has found its type parameters: each part is checked
    /// against what its parameter became, as `applyGeneric` does for a call.
    private Type formParts(Id!Expr id, Form form, Binding binding, BodyContext ctx, Fitted* within = null)
    {
        auto typed = binding.typed;
        ctx.toward = false;
        Fitted worst;
        // When the form can't finish, and so is a `Never`, by which of three kinds it is:
        // - one that builds a value of its parts, as an array, dictionary, tuple, range and `Some`
        //   do, can't when any part can't, since the value is never built;
        // - one that's one of its parts, as an `if`, `match`, block and `??` are, can't when none of
        //   them can, since any that finishes gives it its value;
        // - a body with its `return`s can't when none of them can: a `return` is a part wherever
        //   it is, typed already, and the body's value is one only when it can finish. So the
        //   body is checked against each candidate, with that as what its `return`s are checked
        //   against, and never taken as what it is by itself (`Binding.returns`).
        enum Kind { builds, chooses, returns }
        auto kind = form.returns ? Kind.returns : form.chooses || _types.isParameter(form.result) ? Kind.chooses : Kind.builds;
        auto unfinished = form.parts.length > 0 && (kind == Kind.chooses || kind == Kind.returns && _types.isParameter(form.result));
        void finishes(bool does)
        {
            unfinished = kind == Kind.builds ? unfinished || !does : unfinished && !does;
        }
        foreach (i, part; form.parts)
        {
            if (!part.id.isValid)
            {
                // What a `return` gives, by itself.
                finishes(typed[i] != _types.never);
                continue;
            }
            auto type = _types.substitute(form.taking[i], binding.bound);
            if (typed[i] != Type.init)
            {
                worst = worst.and(coerced(part, typed[i], type, ctx.site));
                finishes(typed[i] != _types.never);
                continue;
            }
            auto inside = ctx;
            if (form.returns) inside.returnType = type;
            auto reported = _collector.diagnostics.length;
            worst = worst.and(checkArgument(part, type, inside));
            // A range beside another kind of range of the same items: each can be made a `Seq`.
            auto own = _typing.exprTypes.get(part.id, _types.error);
            if (_collector.diagnostics.length > reported && _types.isParameter(form.result) && !form.returns
                && form.parts.any!(other => other.id != part.id && _typing.exprTypes.get(other.id, _types.error) == type)
                && ctx.site.module_ !is null && !_types.mentionsError(own) && !_types.mentionsError(type) && !isAssignable(own, type))
            {
                auto item = rangeItem(own, ctx.site);
                if (item != Type.init && item == rangeItem(type, ctx.site))
                {
                    _collector.amendFirstErrorSince(reported, "`.seq()` on each makes both a `Seq<%s>`".format(_types.describe(item)),
                        (const Diagnostic d) => d.span == part.span);
                }
            }
            finishes(_typing.exprTypes.get(part.id, _types.error) != _types.never);
        }
        if (within !is null) *within = worst;
        auto result = unfinished ? _types.never : _types.substitute(form.result, binding.bound);
        return _types.mentionsError(result) ? _types.error : result;
    }

    /// What `param` of `form` is when nothing says: each of its parts is typed as it would be
    /// anywhere, which reports one that needs a type, as the `None` of `[None]` does.
    private Type unsaid(const TypeParam param, const Form form, Type[] typed, BodyContext ctx)
    {
        auto reported = _collector.diagnostics.length;
        auto found = _types.never;
        foreach (i, part; form.parts)
        {
            if (!_types.mentionsParameter(form.taking[i], param.id)) continue;
            if (typed[i] == Type.init) typed[i] = synthesize(part, ctx);
            auto type = typed[i];
            if (_collector.diagnostics.length > reported || type == _types.never || found != _types.never) continue;
            found = form.keepsBare && isBareLiteralType(type) ? type
                : form.untyped !is null && isBareLiteralType(type) ? reportUntypedResult(form.untyped, type, part.span)
                : _declarer.requireTyped(type, part.span);
        }
        return _collector.diagnostics.length > reported ? _types.error : found;
    }

    /// Reports a bare `None`, `[]` or `[:]`, of `type`, that's what the function `name`, with no
    /// result type written, returns.
    private Type reportUntypedResult(string name, Type type, Span span)
    {
        auto bare = type == _types.none ? "None" : type == _types.emptyArray ? "[]" : "[:]";
        _collector.reportError(type == _types.none ? DiagnosticCode.UntypedNone : DiagnosticCode.UntypedEmptyArray, span,
            "`%s` returns this `%s`, which doesn't say what type it is; write `%s`'s result type".format(name, bare, name));
        return _types.error;
    }

    /// The type of `expr` when it's a form, typed as the call beside it in
    /// docs/language/types.md, "Forms are calls", or `Type.init` when it isn't one. `expected`
    /// and `within` are as for a generic call.
    private Type synthesizeForm(const Expr expr, BodyContext ctx, Type expected, Fitted* within)
    {
        Type typeOf(string what) => _declarer.parameterType(formParam(what));
        // `choose<T>(a: T, b: T): T`, the form `at`. A part typed already has its type in `typed`.
        Type chosenAt(const Expr at, string what, const(Expr)[] parts, Type[] typed, Type expected, BodyContext ctx,
            Fitted* within)
        {
            auto type = typeOf(what);
            auto form = Form(parts, type.repeat(parts.length).array, type, [formParam(what)], typed);
            // A bare `None`, `[]` or `[:]` that it's one of is what it is, until it
            // lands somewhere.
            form.keepsBare = true;
            if (!ctx.toward) return formed(at.id, at.span, form, expected, ctx, within);
            // The operand of `!` or `?` isn't converted, so each part is typed toward what's
            // expected and they share what that makes them.
            form.typed = parts.length.iota.map!(i => i < typed.length && typed[i] != Type.init ? typed[i]
                : synthesizeToward(parts[i], expected, ctx)).array;
            auto plain = ctx;
            plain.toward = false;
            plain.towardErrors = Type.init;
            return formed(at.id, at.span, form, Type.init, plain, within);
        }
        Type chosen(string what, const(Expr)[] parts) => chosenAt(expr, what, parts, null, expected, ctx, within);
        // An `if`, `else if`, `else` chain is one form, whose arms all share a type, as far as a
        // condition that can't finish: the `if` it heads is a `Never`, typed by itself, so its arms
        // decide nothing.
        Type chain(const Expr at, const IfExpr if_, bool headChecked, Type expected, BodyContext ctx, Fitted* within)
        {
            if (!headChecked) checkIfHead(if_, ctx);
            const(Expr)[] arms = [*if_.trueBody];
            Type[] typed = [Type.init];
            const(Expr)[] inner;
            const(Expr)* last = if_.falseBody;
            Type unfinished = Type.init;
            while (true)
            {
                auto next = last.kind.match!((ref const IfExpr i) => i.falseBody is null ? null : &i, (ref const _) => null);
                if (next is null) break;
                checkIfHead(*next, ctx);
                if (unfinishedPart(*last))
                {
                    auto plain = ctx;
                    plain.toward = false;
                    unfinished = chain(*last, *next, true, Type.init, plain, null);
                    if (unfinished != _types.error) unfinished = _types.never;
                    forget(*last);
                    _typing.exprTypes[last.id] = unfinished;
                    break;
                }
                inner ~= *last;
                arms ~= *next.trueBody;
                typed ~= Type.init;
                last = next.falseBody;
            }
            arms ~= *last;
            typed ~= unfinished;
            auto type = chosenAt(at, "Branches", arms, typed, expected, ctx, within);
            foreach (chained; inner)
            {
                forget(chained);
                _typing.exprTypes[chained.id] = type;
            }
            return type;
        }
        if (isOperatorForm(expr)) return synthesizeOperatorForm(expr, ctx, expected, within);
        return expr.kind.match!(
            (const IfExpr if_) => if_.falseBody is null ? Type.init : chain(expr, if_, false, expected, ctx, within),
            (const MatchExpr match_) {
                checkMatchHead(match_, expr.span, ctx);
                return chosen("Match arms", match_.arms.map!(arm => arm.body).array);
            },
            (const CatchExpr catch_) {
                auto value = checkCatchHead(catch_, expr.span, ctx, expected);
                return chosenAt(expr, "The call and the arms of its `catch`", *catch_.value ~ catch_.arms.map!(arm => arm.body).array,
                    [value], expected, ctx, within);
            },
            (const BlockExpr block) {
                if (block.value is null) return Type.init;
                checkBlockStatements(expr.id, block.statements, ctx);
                return chosen("Block values", [*block.value]);
            },
            (const SomeExpr some) {
                auto type = typeOf("Option values");
                return formed(expr.id, expr.span, Form([*some.value], [type], _types.option(type),
                    [formParam("Option values")]), expected, ctx, within);
            },
            (const ArrayLiteral literal) {
                if (literal.elements.length == 0) return Type.init;
                auto type = typeOf("Array elements");
                return formed(expr.id, expr.span, Form(literal.elements, type.repeat(literal.elements.length).array,
                    _types.array(type), [formParam("Array elements")]), expected, ctx, within);
            },
            (const MapLiteral literal) {
                if (literal.keys.length == 0) return Type.init;
                auto key = typeOf("Dictionary keys"), value = typeOf("Dictionary values");
                const(Expr)[] parts;
                Type[] taking;
                foreach (i, k; literal.keys)
                {
                    parts ~= [k, literal.values[i]];
                    taking ~= [key, value];
                }
                auto whole = _declarer.dictionaryOf(key, value, expr.span);
                if (whole == _types.error)
                {
                    foreach (part; parts) synthesize(part, ctx);
                    return whole;
                }
                auto type = formed(expr.id, expr.span, Form(parts, taking, whole,
                    [formParam("Dictionary keys"), formParam("Dictionary values")]), expected, ctx, within);
                return type == _types.never ? type : builtDictionary(expr, literal, type, ctx);
            },
            (const TupleLiteral literal) {
                auto params = literal.elements.length.iota.map!(i => formParam("Tuple element %s".format(i + 1))).array;
                auto types = params.map!(p => _declarer.parameterType(p)).array;
                return formed(expr.id, expr.span, Form(literal.elements, types, _types.tuple(types), params),
                    expected, ctx, within);
            },
            (const RangeExpr range) => range.start is null || range.end is null ? Type.init
                : rangeBounds(expr, range, "`a..b` needs integer bounds", ctx, true, expected, within),
            _ => Type.init,
        );
    }

    /// `[:]`, which is built with `lang.dictionary`'s `empty`.
    private Type emptyDictionary(const Expr expr)
    {
        _typing.emptyDictionary = dictionaryFunction("empty");
        if (_typing.emptyDictionary.isValid) return _types.emptyDictionary;
        _collector.reportError(DiagnosticCode.CompilerFailure, expr.span,
            "The compiler has a bug: `lang.dictionary` has no `empty` to make a `[:]` with");
        return _types.error;
    }

    /// Whether `type` is what a bare `None`, `[]` or `[:]` has until it lands somewhere.
    private bool isBareLiteralType(Type type)
    {
        return type == _types.none || type == _types.emptyArray || type == _types.emptyDictionary;
    }

    /// Whether `type` is a `[K: V]`.
    private bool isDictionary(Type type)
    {
        auto decl = _declarer.dictionaryDecl();
        return decl.isValid && _types[type].match!((const NominalData nominal) => nominal.decl == decl, _ => false);
    }

    private bool isDictionaryLiteral(const Expr expr)
    {
        return expr.kind.match!((const MapLiteral _) => true, _ => false);
    }

    /// `lang.dictionary`'s function `name`, which a literal is built with.
    private Id!FunctionDecl dictionaryFunction(string name)
    {
        return langFunction("lang.dictionary", name);
    }

    /// The function `name` that `lang`'s module `home` declares, or an invalid ID when it isn't loaded.
    private Id!FunctionDecl langFunction(string home, string name)
    {
        auto declaring = home in _resolutions.moduleScopes;
        auto symbol = declaring is null ? null : (*declaring).resolveLocal(name);
        if (symbol is null) return Id!FunctionDecl.init;
        return (*symbol).match!((const Id!FunctionDecl decl) => decl, _ => Id!FunctionDecl.init);
    }

    /// Records how the dictionary literal `expr`, typed as `type`, is built, and reports a constant
    /// written as two of its keys.
    private Type builtDictionary(const Expr expr, const MapLiteral literal, Type type, BodyContext ctx)
    {
        if (type == _types.error) return type;
        rejectRepeatedKeys(literal);
        auto empty = dictionaryFunction("empty");
        auto write = dictionaryFunction("opIndexAssign");
        if (!empty.isValid || !write.isValid)
        {
            _collector.reportError(DiagnosticCode.CompilerFailure, expr.span,
                "The compiler has a bug: `lang.dictionary` has no `empty` or no `opIndexAssign` to build a dictionary with");
            return _types.error;
        }
        auto args = _types.nominalArgs(type);
        _typing.dictionaryLiterals[expr.id] = DictionaryFunctions(FunctionUse(empty, args.dup, null),
            FunctionUse(write, args.dup, null));
        noteUse(ctx.site, expr.span, empty, args, null);
        noteUse(ctx.site, expr.span, write, args, null);
        return type;
    }

    /// A key that's written out and can't vary: a literal, one with a sign, or a tuple of those.
    private static bool isConstantKey(const Expr key)
    {
        return key.kind.match!(
            (const IntLiteral _) => true,
            (const FloatLiteral _) => true,
            (const StringLiteral _) => true,
            (const CharLiteral _) => true,
            (const BoolLiteral _) => true,
            (const UnaryExpr unary) => isConstantKey(*unary.operand),
            (const TupleLiteral tuple) => tuple.elements.all!(e => isConstantKey(e)),
            _ => false,
        );
    }

    private void rejectRepeatedKeys(const MapLiteral literal)
    {
        bool[string] seen;
        foreach (key; literal.keys)
        {
            if (!isConstantKey(key)) continue;
            auto value = keyValue(key, false);
            if (value is null) continue;
            if (value in seen)
            {
                _collector.reportError(DiagnosticCode.RepeatedKey, key.span,
                    "This key is written twice in the dictionary, and one of the two can only be a mistake");
            }
            else seen[value] = true;
        }
    }

    /// The constant key `key` as a string that two keys share exactly when they are the same key at
    /// runtime: a number as the key's type holds it (a `Float32` rounded to one, `-0.0` the same as
    /// `0.0`, as `Float` keys are), not as it was written. `negated` is a minus that wraps it.
    private string keyValue(const Expr key, bool negated)
    {
        import std.conv : to;
        import std.format : format;
        auto typed = key.id in _typing.exprTypes;
        auto type = typed is null ? Type.init : *typed;
        string floatKey(double value) { return format("f%016x", value == 0 ? 0UL : *cast(ulong*) &value); }
        string float32Key(float value) { return format("s%08x", value == 0 ? 0U : *cast(uint*) &value); }
        string number(double value, float single) { return type == _types.float32 ? float32Key(single) : floatKey(value); }
        string floatLiteralKey(const FloatLiteral f)
        {
            auto single = float32Of(f);
            if (isInfinity(f.value) || type == _types.float32 && isInfinity(single)) return null;
            return negated ? number(-f.value, -single) : number(f.value, single);
        }
        return key.kind.match!(
            (const FloatLiteral f) => floatLiteralKey(f),
            (const IntLiteral i)
            {
                if (i.tooLarge) return _types.isFloat(type) ? floatLiteralKey(floatOfInteger(i)) : null;
                if (_types.isInteger(type) || type == Type.init)
                    return negated && i.value != 0 ? "-" ~ i.value.to!string : i.value.to!string;
                return negated ? number(-cast(double) i.value, -cast(float) i.value)
                    : number(cast(double) i.value, cast(float) i.value);
            },
            (const UnaryExpr unary)
            {
                if (unary.op == UnaryOp.Minus) return keyValue(*unary.operand, !negated);
                auto operand = keyValue(*unary.operand, false);
                return operand is null ? null : format("(%s %s)", unary.op, operand);
            },
            (const TupleLiteral tuple)
            {
                auto parts = tuple.elements.map!(e => keyValue(e, false)).array;
                return parts.any!(p => p is null) ? null : format("(tuple%-(%s,%))", parts);
            },
            (_) => printExpr(key),
        );
    }

    /// `x[i]`, or `x[a..b]`. An array's are built in, with the range of a slice part of it rather
    /// than a value; anything else's call `opIndex`.
    private Type synthesizeIndex(const Expr expr, const IndexExpr index, BodyContext ctx)
    {
        auto objectType = _declarer.requireTyped(synthesize(*index.object, ctx), index.object.span);
        auto range = asRange(index.index);
        if (objectType == _types.error || objectType == _types.never)
        {
            if (range !is null) _typing.exprTypes[index.index.id] = objectType;
            if (range is null) checkArgument(*index.index, _types.error, ctx);
            if (range !is null && range.start !is null) checkArgument(*range.start, _types.error, ctx);
            if (range !is null && range.end !is null) checkArgument(*range.end, _types.error, ctx);
            return objectType;
        }
        if (_types.isArray(objectType))
        {
            if (range is null) return arrayIndexed(expr, index, objectType, ctx);
            _typing.exprTypes[index.index.id] = objectType;
            if (range.start !is null) checkIndex(*range.start, ctx);
            if (range.end !is null) checkIndex(*range.end, ctx);
            return objectType;
        }
        if (range !is null) return sliceIndexed(expr, index, *range, objectType, ctx);
        auto read = syntaxFunction(expr, expr.span, "opIndex", "`x[i]`", [*index.object, *index.index], [objectType, Type.init], ctx);
        if (!read.found) return _types.error;
        _typing.indexing.require(expr.id).read = read.use;
        auto readOf = expr.id;
        noteSyntaxUse(ctx.site, expr.span, read);
        return read.signature.ret;
    }

    /// `x[a..b]` on something other than an array, which is `opIndex(x, a..b)`. `x[a..]` is
    /// `opIndex(x, a..length(x))`, with `x` evaluated once, and `x[..b]` is `opIndex(x, 0..b)`.
    private Type sliceIndexed(const Expr expr, const IndexExpr index, const RangeExpr range, Type objectType,
        BodyContext ctx)
    {
        auto open = range.start is null || range.end is null;
        // Two literals have no type of their own, so they take the interval type an `opIndex` asks for.
        auto taken = !open && !hasOwnType(*index.index);
        auto interval = taken ? Type.init
            : open ? openSliceInterval(expr, index, range, objectType, ctx)
            : synthesize(*index.index, ctx);
        if (interval == _types.error || interval == _types.never) return interval;

        auto given = placeholder(index.index.span);
        auto args = [*index.object, open ? given : *index.index];
        auto slice = syntaxFunction(expr, expr.span, "opIndex", "`x[a..b]`", args, [objectType, interval], ctx, false);
        if (slice.failed) return _types.error;
        if (!slice.found)
        {
            if (taken) checkArgument(*index.index, _types.error, ctx);
            auto passed = taken ? intervalOf(_types.int_, expr.span) : interval;
            _collector.reportError(DiagnosticCode.InvalidOperand, expr.span,
                "`%s` can't be sliced: `x[a..b]` is `opIndex(x, a..b)`, and no `opIndex` here takes `%s` and `%s`"
                    .format(_types.describe(objectType), _types.describe(objectType), _types.describe(passed)));
            return _types.error;
        }
        if (open && slice.signature.params[1] != interval)
        {
            _collector.reportError(DiagnosticCode.TypeMismatch, expr.span,
                "`x[a..]` and `x[..b]` pass `opIndex` an `%s`, but `%s` takes `%s`"
                    .format(_types.describe(interval), describeUse("opIndex", slice), _types.describe(slice.signature.params[1])));
            return _types.error;
        }
        _typing.indexing.require(expr.id).read = slice.use;
        auto sliced = expr.id;
        noteSyntaxUse(ctx.site, expr.span, slice);
        return slice.signature.ret;
    }

    /// The `Interval` that `x[a..]` or `x[..b]` at `at` passes, recording the `length` that gives
    /// `x[a..]` its end, or `error` once reported.
    private Type openSliceInterval(const Expr at, const IndexExpr index, const RangeExpr range, Type objectType,
        BodyContext ctx)
    {
        Type interval;
        if (range.end is null)
        {
            auto length = syntaxFunction(at, at.span, "length", "`x[a..]`", [*index.object], [objectType], ctx);
            if (!length.found)
            {
                checkArgument(*range.start, _types.error, ctx);
                interval = _types.error;
            }
            else
            {
                _typing.indexing.require(at.id).length = length.use;
                auto lengthOf = at.id;
                noteSyntaxUse(ctx.site, at.span, length);
                auto end = length.signature.ret;
                if (_types.isErrorUnion(end))
                {
                    auto reason = _types.errorOf(end);
                    reportNoPlace(at.span, "length", reason, "`x[a..]`",
                        "write the end out, as in `x[a..length(x)%s]`".format(markFor(reason, ctx)));
                    checkArgument(*range.start, _types.error, ctx);
                    _typing.exprTypes[index.index.id] = _types.error;
                    return _types.error;
                }
                auto start = isIntLiteral(*range.start) && _types.isInteger(end)
                    ? check(*range.start, end, ctx)
                    : synthesize(*range.start, ctx);
                if (_types.isInteger(start) && _types.isInteger(end) && start != end)
                {
                    _collector.reportError(DiagnosticCode.TypeMismatch, range.start.span,
                        "`x[a..]` ends at `length(x)`, which is `%s`, so `a` has to be `%s` too, not `%s`"
                            .format(_types.describe(end), _types.describe(end), _types.describe(start)));
                    interval = _types.error;
                }
                else interval = openInterval(start, end, index.index.span);
            }
        }
        else
        {
            auto end = rangeEnd(*range.end, synthesize(*range.end, ctx));
            interval = openInterval(_types.isInteger(end) ? end : _types.int_, end, index.index.span);
        }
        _typing.exprTypes[index.index.id] = interval;
        return interval;
    }

    /// The `Interval` that `x[a..]` or `x[..b]` passes, with bounds of types `start` and `end`.
    private Type openInterval(Type start, Type end, Span span)
    {
        if (start == _types.error || end == _types.error) return _types.error;
        foreach (type; [start, end])
        {
            if (type == _types.never || _types.isInteger(type)) continue;
            _collector.reportError(DiagnosticCode.InvalidOperand, span,
                "`a..b` needs integer bounds, got `%s`".format(_types.describe(type)));
            return _types.error;
        }
        auto type = start == _types.never ? end : start;
        return type == _types.never ? type : intervalOf(type, span);
    }

    /// `xs[i]` on an array: built in for an `Int`, and otherwise `opIndex(xs, i)` when one takes
    /// what `i` is, as the prelude's does an `Interval<Int>`.
    private Type arrayIndexed(const Expr expr, const IndexExpr index, Type objectType, BodyContext ctx)
    {
        auto element = _types.arrayElement(objectType);
        if (isIntLiteral(*index.index))
        {
            check(*index.index, _types.int_, ctx);
            return element;
        }
        auto type = synthesize(*index.index, ctx);
        if (_types.isInteger(type) || type == _types.error || type == _types.never)
        {
            requireIndex(*index.index, type);
            return element;
        }
        auto read = syntaxFunction(expr, expr.span, "opIndex", "`x[i]`", [*index.object, *index.index], [objectType, type],
            ctx, false);
        if (read.failed) return _types.error;
        if (!read.found)
        {
            requireIndex(*index.index, type);
            return _types.error;
        }
        _typing.indexing.require(expr.id).read = read.use;
        auto readOf = expr.id;
        noteSyntaxUse(ctx.site, expr.span, read);
        return read.signature.ret;
    }

    /// An array's index or slice bound, which is an `Int`.
    private void checkIndex(const Expr expr, BodyContext ctx)
    {
        if (isIntLiteral(expr))
        {
            check(expr, _types.int_, ctx);
            return;
        }
        requireIndex(expr, synthesize(expr, ctx));
    }

    /// Reports `expr`, of type `type`, unless it's an `Int` and so can index an array.
    private void requireIndex(const Expr expr, Type type)
    {
        if (type == _types.int_ || type == _types.error || type == _types.never) return;
        auto interval = isInterval(type) ? "; an array is sliced by an `Interval<Int>`" : "";
        _collector.reportError(DiagnosticCode.TypeMismatch, expr.span, _types.isInteger(type)
            ? "An array index is an `Int`, not `%s`; convert it with `Int(...)`".format(_types.describe(type))
            : "An array index is an `Int`, not `%s`%s".format(_types.describe(type), interval));
    }

    /// An argument that syntax passes with no expression of its own, such as the 0 a left-out
    /// slice start means. It's given a type, so it's never synthesized.
    private static Expr placeholder(Span span)
    {
        return Expr(Id!Expr.init, span, ExprKind(Identifier(discardName)));
    }

    /// `lang`'s `Range`, which `for` loops over, or an invalid ID when `lang` isn't loaded.
    private Id!InterfaceDecl rangeDecl()
    {
        auto prelude = "lang.range" in _resolutions.moduleScopes;
        auto symbol = prelude is null ? null : (*prelude).resolveLocalType("Range");
        if (symbol is null) return Id!InterfaceDecl.init;
        return (*symbol).match!((const Id!InterfaceDecl decl) => decl, _ => Id!InterfaceDecl.init);
    }

    /// `lang`'s `Iterable`, which says what range a `for` steps a value through, or an invalid ID
    /// when `lang` isn't loaded.
    private Id!InterfaceDecl iterableDecl()
    {
        auto prelude = "lang.range" in _resolutions.moduleScopes;
        auto symbol = prelude is null ? null : (*prelude).resolveLocalType("Iterable");
        if (symbol is null) return Id!InterfaceDecl.init;
        return (*symbol).match!((const Id!InterfaceDecl decl) => decl, _ => Id!InterfaceDecl.init);
    }

    /// `lang`'s `Ord`, which `<` compares through, or an invalid ID when `lang` isn't loaded.
    private Id!InterfaceDecl ordDecl()
    {
        auto prelude = "lang.ord" in _resolutions.moduleScopes;
        auto symbol = prelude is null ? null : (*prelude).resolveLocalType("Ord");
        if (symbol is null) return Id!InterfaceDecl.init;
        return (*symbol).match!((const Id!InterfaceDecl decl) => decl, _ => Id!InterfaceDecl.init);
    }

    /// `lang`'s function that `op` calls on two values of a type that's an `Ord`.
    private Id!FunctionDecl orderingFunction(BinaryOp op)
    {
        auto name = op == BinaryOp.Less ? "less" : op == BinaryOp.LessEqual ? "lessEqual"
            : op == BinaryOp.Greater ? "greater" : "greaterEqual";
        return langFunction("lang.ord", name);
    }

    /// `a < b` and the like on anything but two numbers, Strings or Chars, which the machine
    /// compares: the two are `leftType` already, and its conformance to `Ord` says how they compare.
    private Type synthesizeOrdered(Id!Expr id, const BinaryExpr binary, Span span, Type leftType, BodyContext ctx)
    {
        auto op = cast(string) binary.op;
        auto ord = ordDecl();
        auto function_ = orderingFunction(binary.op);
        Conformance found;
        if (ord.isValid && function_.isValid)
        {
            Substitution bound;
            found = lookUp(Goal(ord, leftType, []), [], bound, ctx.site, 0);
        }
        else
        {
            found.failure = "`lang` isn't loaded to declare `Ord`";
        }
        if (!found.holds)
        {
            if (_types.mentionsParameter(leftType))
            {
                auto subject = _types.isParameter(leftType)
                    ? "`%s` could be any type".format(_types.describe(leftType))
                    : "`%s` holds a type parameter, which could be any type".format(_types.describe(leftType));
                _collector.reportError(DiagnosticCode.OpaqueTypeParameter, binary.left.span,
                    "%s, so its values can't be ordered with `%s`; a bound says they can, as in `T: Ord`".format(subject, op));
                return _types.error;
            }
            _collector.reportError(DiagnosticCode.InvalidOperand, binary.left.span,
                "`%s` compares two values of an `Ord`, and `%s` isn't one: %s".format(op, _types.describe(leftType),
                    found.failure is null ? "nothing says so yet" : found.failure));
            return _types.error;
        }
        _typing.comparisons[id] = FunctionUse(function_, [leftType], found.witnesses);
        noteUse(ctx.site, span, function_, [leftType], found.witnesses);
        return _types.bool_;
    }

    /// `lang`'s `Interval`, which `a..b` builds, or an invalid ID when `lang` isn't loaded.
    private Id!TypeDecl intervalDecl()
    {
        auto prelude = "lang.interval" in _resolutions.moduleScopes;
        auto symbol = prelude is null ? null : (*prelude).resolveLocalType("Interval");
        if (symbol is null) return Id!TypeDecl.init;
        return (*symbol).match!((const Id!TypeDecl decl) => decl, _ => Id!TypeDecl.init);
    }

    /// Names a type of `lang` or of the prelude's package in full when a module outside them
    /// declares a type of the same name, so an error that mentions both tells them apart.
    private void qualifyShadowedLibraryTypes(string prelude)
    {
        auto library = prelude is null ? null : prelude.findSplit(".")[0];
        bool ofLibrary(string m) => library !is null && (m == library || m.startsWith(library ~ "."));
        Id!TypeDecl[][string] byName;
        foreach (moduleScope; _resolutions.moduleScopes)
        {
            foreach (name, symbol; moduleScope.localTypes)
            {
                symbol.match!((const Id!TypeDecl decl) { byName[name] ~= decl; }, (_) {});
            }
        }
        foreach (name, decls; byName)
        {
            auto home(Id!TypeDecl d) => _resolutions.declarations.typeModules[d];
            if (!decls.any!(d => !isInLang(home(d)) && !ofLibrary(home(d)))) continue;
            foreach (d; decls)
            {
                if (isInLang(home(d))) _types.rename(d, langPackage ~ "." ~ name);
                else if (ofLibrary(home(d))) _types.rename(d, home(d) ~ "." ~ name);
            }
        }
    }

    private bool isInterval(Type type)
    {
        auto decl = intervalDecl();
        return decl.isValid && _types[type].match!((const NominalData nominal) => nominal.decl == decl, _ => false);
    }

    private Type intervalOf(Type element, Span span)
    {
        auto decl = intervalDecl();
        if (!decl.isValid)
        {
            _collector.reportError(DiagnosticCode.UnknownType, span,
                "`a..b` builds an `Interval`, which `lang` declares, and `lang` isn't loaded");
            return _types.error;
        }
        return _types.nominal(decl, "Interval", [element]);
    }

    /// The type of a name used as a value, reporting the declarations that have none.
    private Type symbolValue(SymbolId symbol, Span span, Site site)
    {
        auto isSumName = symbol.match!(
            (const Id!TypeDecl type) => _resolutions.declarations.types[type].members.length > 0,
            _ => false,
        );
        if (isSumName)
        {
            _collector.reportError(DiagnosticCode.InvalidOperand, span,
                "A sum type has no value of its own; build one of its members");
            return _types.error;
        }
        if (symbol.match!((const Id!TypeDecl type) => _declarer.isHandle(type), _ => false))
        {
            _collector.reportError(DiagnosticCode.InvalidOperand, span,
                "`%s` is a native type, which has no constructor; its values only come from native functions"
                    .format(symbolName(symbol)));
            return _types.error;
        }

        if (showsCondition(symbol))
        {
            _collector.reportError(DiagnosticCode.InvalidOperand, span,
                "`%s` shows the condition it's given, so it can only be called".format(symbolName(symbol)));
            return _types.error;
        }
        if (!expandedWhereCalled(symbol)) return symbolType(symbol);
        _collector.reportError(DiagnosticCode.NotSupportedYet, span,
            "`%s` is built into the compiler, so it can only be called for now".format(symbolName(symbol)));
        return _types.error;
    }

    /// Whether `symbol` is `assert` or `expect`, which take apart the condition as written.
    private bool showsCondition(SymbolId symbol)
    {
        return symbol.match!((const Id!FunctionDecl f) => isIntrinsic(f, "assert") || isIntrinsic(f, "expect"), _ => false);
    }

    private bool isIntrinsic(Id!FunctionDecl f, string name)
    {
        auto decl = _resolutions.declarations.functions[f];
        return decl.kind == FunctionKind.intrinsic && decl.name == name;
    }

    /// `call`, of type `type`, reported if it calls `expect`, `panics` or `fails` outside a test.
    private Type placeExpect(const Expr call, Type type, Site site)
    {
        auto callee = calleeOf(call.id);
        if (callee is null) callee = call.id in _typing.methodCallees;
        if (site.inTest || callee is null) return type;
        if (isIntrinsic(*callee, "expect"))
        {
            _collector.reportError(DiagnosticCode.ExpectOutsideTest, call.span,
                "`expect` records a failure for a test to report, so it can only be used in one or in a `.test.ag` file; `assert` stops the program instead");
        }
        reportCaughtOutsideTest(*callee, call.span);
        return type;
    }

    /// `call`, of type `type`. When it calls `derivedCompare`, works out how the type it's given
    /// is ordered: a declared type, each of whose parts is an `Ord`.
    private Type deriveOrder(const Expr expr, const CallExpr call, Type type, Site site)
    {
        auto callee = calleeOf(expr.id);
        if (callee is null) callee = expr.id in _typing.methodCallees;
        if (type == _types.error || callee is null || !isIntrinsic(*callee, "derivedCompare")) return type;
        auto given = call.callee.id in _typing.typeArguments;
        auto ord = ordDecl();
        if (given is null || !ord.isValid) return type;
        auto subject = (*given)[0];
        if (subject == _types.error) return type;

        auto declared = _types[subject].match!(
            (const NominalData nominal) => !_declarer.isIntrinsic(nominal.decl) && !_declarer.isHandle(nominal.decl), _ => false);
        if (!declared)
        {
            _collector.reportError(DiagnosticCode.InvalidOperand, expr.span,
                "`derivedCompare` orders a declared type by its members and fields, and `%s` isn't one".format(_types.describe(subject)));
            return _types.error;
        }

        auto failed = false;
        FunctionUse compareOf(Type part, lazy string what)
        {
            if (part == _types.error) { failed = true; return FunctionUse.init; }
            Substitution bound;
            auto found = lookUp(Goal(ord, part, []), [], bound, site, 0);
            if (!found.holds)
            {
                if (!failed)
                {
                    _collector.reportError(DiagnosticCode.InvalidOperand, expr.span,
                        "`derivedCompare` needs every part of `%s` to be an `Ord`, and %s, a `%s`, isn't one: %s".format(
                            _types.describe(subject), what, _types.describe(part),
                            found.failure is null ? "nothing says so yet" : found.failure));
                }
                failed = true;
                return FunctionUse.init;
            }
            auto compare = found.witnesses[0];
            noteUse(site, expr.span, compare.func, compare.typeArgs, compare.witnesses);
            return FunctionUse(compare.func, compare.typeArgs, compare.witnesses);
        }
        DerivedPart byFields(Type whole)
        {
            DerivedPart part;
            foreach (f; _declarer.fieldsOf(whole))
            {
                part.uses ~= compareOf(f.type, whole == subject ? "its field `%s`".format(f.name)
                    : "the field `%s` of `%s`".format(f.name, _types.describe(whole)));
            }
            return part;
        }
        bool ownedBy(Type member, Type sum)
        {
            auto owner = _types[member].match!((const NominalData n) => _declarer.ownerOf(n.decl), _ => null);
            if (owner is null) return false;
            return _types[*owner].match!(
                (const NominalData o) => _types[sum].match!((const NominalData s) => s.decl == o.decl, _ => false),
                _ => false);
        }

        DerivedOrder order;
        order.tags = compareOf(_types.int_, "an `Int`");
        auto members = _declarer.membersOf(subject);
        if (members.length == 0) order.parts = [byFields(subject)];
        foreach (member; members)
        {
            order.parts ~= ownedBy(member, subject) ? byFields(member)
                : DerivedPart(true, [compareOf(member, "its member `%s`".format(_types.describe(member)))]);
        }
        if (failed) return _types.error;
        _typing.derivedOrders[expr.id] = order;
        return type;
    }

    /// Whether `f`, used outside a test, is `panics` or `fails`, which is reported.
    private bool reportCaughtOutsideTest(Id!FunctionDecl f, Span span)
    {
        if (isIntrinsic(f, "panics"))
        {
            _collector.reportError(DiagnosticCode.PanicsOutsideTest, span,
                "`panics` survives a panic so that a test can check it, so it can only be used in one or in a `.test.ag` file");
            return true;
        }
        if (f != langFunction("lang.testing", "fails")) return false;
        _collector.reportError(DiagnosticCode.FailsOutsideTest, span,
            "`fails` gives the error some work fails with so that a test can check it, so it can only be used in one or in a `.test.ag` file; `catch` handles an error anywhere");
        return true;
    }

    /// Whether `symbol` is `derivedCompare`, which is worked out where it's called.
    private bool expandedWhereCalled(SymbolId symbol)
    {
        return symbol.match!((const Id!FunctionDecl f) => isIntrinsic(f, "derivedCompare"), _ => false);
    }

    private string symbolName(SymbolId symbol)
    {
        return symbol.match!(
            (const Id!FunctionDecl f) => _resolutions.declarations.functions[f].name,
            (const Id!TypeDecl t) => _resolutions.declarations.types[t].name,
            _ => "this",
        );
    }

    /// An array literal, which takes its element type from what it's checked against.
    private bool isArraySyntax(const Expr expr)
    {
        return expr.kind.match!((const ArrayLiteral _) => true, _ => false);
    }

    /// `x?`, which returns `None` from the enclosing function or passes on the error of the call
    /// `x`, so the function has to return an option or be one that can fail with it, or in a test's
    /// own body stops the test.
    private Type synthesizePropagate(const PropagateExpr propagate, Span span, BodyContext ctx, Type expected = Type.init)
    {
        auto held = _declarer.requireTyped(unwrapped(*propagate.operand, ctx, expected, true), propagate.operand.span);
        return propagated(*propagate.operand, held, span, ctx);
    }

    /// The value of `operand?`, at `span`, with `held` for the operand's type.
    private Type propagated(const Expr operand, Type held, Span span, BodyContext ctx)
    {
        if (ctx.leaves !is null) *ctx.leaves = true;
        if (!holdsValue(operand, held, "?")) return held == _types.never ? held : _types.error;
        auto returnType = ctx.returnType;
        auto value = _types.optionInner(held);
        auto begun = _collector.diagnostics.length;
        scope (exit) refuseSince(begun, ctx);
        if (auto failing = operand.id in _typing.failing)
        {
            auto reason = _types.errorOf(*failing);
            if (!ctx.testBody) failsWith(reason, span, ctx, ctx.inferred is null && ctx.errors == Type.init && _types.isOption(returnType)
                ? "`?` would turn this `%s` into `None` and lose it, since this function returns `%s`; write `?? { return None }` to mean that"
                    .format(_types.describe(reason), _types.describe(returnType)) : null);
            return value;
        }
        if (ctx.inferred !is null)
        {
            ctx.inferred.nones ~= span;
        }
        else if (ctx.testBody || returnType == _types.error) {}
        else if (ctx.errors != Type.init)
        {
            _collector.reportError(DiagnosticCode.InvalidPropagation, span,
                "`?` would return `None`, but this function returns `%s`, so it needs a reason; write `?? fail ...`"
                    .format(_types.describe(_types.errorUnion(returnType, ctx.errors))));
        }
        else if (!_types.isOption(returnType))
        {
            _collector.reportError(DiagnosticCode.InvalidPropagation, span,
                "`?` returns `None` when there's no value, but this function returns `%s`"
                    .format(_types.describe(returnType)));
        }
        return value;
    }

    /// Whether `held`, the type of the operand of `mark`, is one it takes a value out of, reporting
    /// it if not.
    private bool holdsValue(const Expr operand, Type held, string mark)
    {
        if (held == _types.error || held == _types.never) return false;
        if (auto calls = unhandledIn(operand))
        {
            foreach (call; calls) _unhandled.remove(call);
            _collector.reportError(DiagnosticCode.UnhandledError, operand.span,
                "`%s` takes a call that can fail, and this only holds one; %s".format(mark,
                    ["?", "!", "??", "catch"].canFind(mark) ? "write the `%s` after each call in it".format(mark)
                        : "handle the error of each call inside it"));
        }
        else if (_types.isOption(held)) return true;
        // Work inside it with nothing done about its error is the mistake, and leaves it unable to fail.
        else if (!holdsUnhandled(operand)) _collector.reportError(DiagnosticCode.InvalidOperand, operand.span,
            "`%s` needs an option or a call that can fail, got `%s`%s".format(mark, _types.describe(held),
                mark == "?." ? "; a field or function of any other value is reached with `.`" : ""));
        return false;
    }

    /// The calls that can fail, with nothing done about it, that `expr` can be the value of. One whose
    /// error waits for a lambda that a trial doesn't look into may turn out not to fail.
    private Id!Expr[] unhandledIn(const Expr expr)
    {
        Id!Expr[] found;
        void visit(ref const Expr outcome)
        {
            auto failing = outcome.id in _unhandled;
            if (failing !is null && !_types.mentionsError(_types.errorOf(failing.type))) found ~= outcome.id;
            eachOutcome(outcome, &visit);
        }
        visit(expr);
        return found;
    }

    /// Whether `expr` has a call anywhere in it that can fail with nothing done about it.
    private bool holdsUnhandled(const Expr expr)
    {
        bool found;
        void visit(ref const Expr part)
        {
            found = found || (part.id in _unhandled) !is null;
            if (!found) eachChild(part, &visit);
        }
        if (_unhandled.length > 0) visit(expr);
        return found;
    }

    /// `x!`: the value of an option or of a call that can fail, which lowering makes a panic when
    /// there isn't one.
    private Type synthesizeAssert(const AssertExpr assertion, BodyContext ctx, Type expected = Type.init)
    {
        auto held = _declarer.requireTyped(unwrapped(*assertion.operand, ctx, expected), assertion.operand.span);
        if (!holdsValue(*assertion.operand, held, "!")) return held == _types.never ? held : _types.error;
        return _types.optionInner(held);
    }

    /// The value of the call before a `catch`, whose errors the arms take.
    private Type synthesizeCaught(const CaughtExpr caught, BodyContext ctx, Type expected = Type.init)
    {
        auto type = _declarer.requireTyped(unwrapped(*caught.call, ctx, expected), caught.call.span);
        if (type == _types.error || type == _types.never) return type;
        if (caught.call.id in _typing.failing) return _types.optionInner(type);
        if (!_types.isOption(type) && holdsUnhandled(*caught.call)) holdsValue(*caught.call, type, "catch");
        else _collector.reportError(DiagnosticCode.InvalidOperand, caught.call.span, _types.isOption(type)
            ? "`catch` handles an error, and this `%s` is an option; `??` gives a value in place of `None`".format(_types.describe(type))
            : "`catch` handles the error of a call that can fail, and this `%s` can't".format(_types.describe(type)));
        return _types.error;
    }

    /// The operand of `!`, `?` (`propagates`) or `catch`, typed toward an option of `expected`, what's
    /// expected of the value it unwraps. For `?` a call's errors are those the function can fail with.
    private Type unwrapped(const Expr operand, BodyContext ctx, Type expected, bool propagates = false)
    {
        if (propagates && ctx.inferred is null) ctx.towardErrors = ctx.errors;
        else ctx.towardErrors = Type.init;
        if (expected == Type.init || expected == _types.error) return synthesize(operand, ctx);
        return synthesizeToward(operand, _types.option(expected), ctx);
    }

    /// The type of `expr`, toward `expected`, an option that `!` or `?` will unwrap. It only says
    /// what type arguments are, through branches and a block's value; nothing is converted to it.
    private Type synthesizeToward(const Expr expr, Type expected, BodyContext ctx)
    {
        auto isMethod = expr.kind.match!((const MethodCall call) => isMethodCall(expr.id, call),
            (const SafeMemberAccess _) => true, _ => false);
        auto unwraps = unwrapsCall(expr);
        if (isForm(expr) || isMethod || unwraps || genericUse(expr).found || isOverloadedUse(expr))
        {
            auto unconverted = ctx;
            unconverted.toward = true;
            return synthesizeExact(expr, unconverted, expected);
        }
        return synthesize(expr, ctx);
    }

    /// Whether an error of type `from` fits where `to` is expected: each type it lists is one `to`
    /// lists, or a member of a declared sum that `to` lists.
    private bool errorFits(Type from, Type to)
    {
        if (from == to || _types.mentionsError(from) || _types.mentionsError(to)) return true;
        auto targets = _types.listed(to);
        return _types.listed(from).all!(m => targets.canFind(m) || targets.any!(t => _declarer.membersOf(t).canFind(m)));
    }

    /// `a?.b`. A field that's already an option isn't wrapped again, which is what makes
    /// `a?.b?.c` one flat option: each `?.` works on the option the one before it produced. On a
    /// call that can fail it's `(a?).b`.
    private Type synthesizeSafeMember(const Expr expr, const SafeMemberAccess access, BodyContext ctx, Type expected)
    {
        auto objectType = _declarer.requireTyped(synthesize(*access.object, ctx), access.object.span);
        if (!holdsValue(*access.object, objectType, "?.")) return objectType == _types.never ? objectType : _types.error;

        auto passes = (access.object.id in _typing.failing) !is null;
        auto record = passes ? propagated(*access.object, objectType, expr.span, ctx) : _types.optionInner(objectType);
        Type read(Type field) => passes ? field : throughSafe(field);
        auto fields = _declarer.fieldsOf(record);
        foreach (i, field; fields)
        {
            if (field.name == access.member)
            {
                if (access.typeArgs.length > 0)
                {
                    _declarer.resolveTypeArguments(access.typeArgs);
                    _collector.reportError(DiagnosticCode.WrongTypeArgumentCount, expr.span,
                        "`%s` is a field, which takes no type arguments".format(access.member));
                }
                _typing.fieldIndexes[expr.id] = i;
                return read(field.type);
            }
        }
        auto shared_ = sharedFieldRead(expr, access.member, record);
        if (shared_ != Type.init) return read(shared_);
        reportNoMember(expr.span, passes ? record : objectType, access.member, passes);
        return _types.error;
    }

    /// Reports that `type` has no `member`. When `?.` took it from a call that can fail (`passes`)
    /// and it's an option that holds one with a value of its own, says how to reach that.
    private void reportNoMember(Span span, Type type, string member, bool passes)
    {
        _collector.reportError(DiagnosticCode.UnknownMember, span, "Type `%s` has no member named `%s`%s".format(
            _types.describe(type), member, passes && _types.isOption(type)
                ? "; the `?` of `f()?.%1$s` passes on the call's error, so write `(f()?)?.%1$s` to look inside the option it gives"
                    .format(member) : ""));
    }

    /// The errors `a` and `b` together, in the one form they're listed in: when one takes in the
    /// other, that one, and otherwise the list of both, which `errorList` leaves each type once in
    /// and without a member of a declared sum that's listed too.
    private Type mergedErrors(Type a, Type b)
    {
        if (errorFits(b, a)) return a;
        if (errorFits(a, b)) return b;
        return _types.errorList(_types.listed(a) ~ _types.listed(b));
    }

    /// A hole takes whatever `print` does, so its type needs no check of its own.
    private Type synthesizeInterpolated(const InterpolatedString interpolated, BodyContext ctx)
    {
        foreach (part; interpolated.parts)
        {
            _declarer.requireTyped(synthesize(part, ctx), part.span);
        }
        return _types.string_;
    }

    /// Reports that generic code can't do `what` with a value of `type`, which mentions a type
    /// parameter. `example` is the function parameter that would, with `%s` for the type.
    private Type reportOpaque(Span span, Type type, string what, string example)
    {
        auto subject = _types.isParameter(type)
            ? "`%s` could be any type".format(_types.describe(type))
            : "`%s` holds a type parameter, which could be any type".format(_types.describe(type));
        auto hint = example is null ? ""
            : "; for now, take a function that does it as a parameter, as in `%s`".format(example.replace("%s", _types.describe(type)));
        _collector.reportError(DiagnosticCode.OpaqueTypeParameter, span, "%s, so %s%s".format(subject, what, hint));
        return _types.error;
    }

    private bool isNumeric(Type t)
    {
        return _types.isInteger(t) || _types.isFloat(t);
    }

    private bool isOrdered(Type t)
    {
        return isNumeric(t) || t == _types.string_ || t == _types.char_;
    }

    /// What `~` joins.
    private bool isConcatenable(Type t)
    {
        return t == _types.string_ || t == _types.emptyArray || _types.isArray(t);
    }

    /// `UInt8(x)`: a literal is checked against the target where it's written, and any other
    /// number at runtime, where one that doesn't fit panics. `String(x)` takes a value of any type.
    private Type synthesizeConversion(const CallExpr call, Type target, Span span, BodyContext ctx)
    {
        rejectMutableArguments(call);
        _typing.exprTypes[call.callee.id] = target;
        if (call.args.length != 1)
        {
            foreach (arg; call.args)
            {
                synthesize(arg, ctx);
            }
            _collector.reportError(DiagnosticCode.WrongArgumentCount, span,
                "`%s` converts one %s, got %s arguments".format(_types.describe(target),
                    target == _types.string_ ? "value" : "number", call.args.length));
            return target;
        }

        auto arg = call.args[0];
        if (target == _types.string_)
        {
            _declarer.requireTyped(synthesize(arg, ctx), arg.span);
            return target;
        }
        if (isIntLiteral(arg))
        {
            check(arg, target, ctx);
            return target;
        }
        auto argType = synthesize(arg, ctx);
        if (_types.mentionsParameter(argType))
        {
            reportOpaque(arg.span, argType, "it can't be converted to `%s`".format(_types.describe(target)), null);
        }
        else if (argType != _types.error && argType != _types.never && !isNumeric(argType)
            && !(argType == _types.char_ && _types.isInteger(target)))
        {
            _collector.reportError(DiagnosticCode.InvalidOperand, arg.span,
                "`%s` can only convert a number, got `%s`".format(_types.describe(target), _types.describe(argType)));
        }
        return target;
    }

    /// The lambda written as `e`, or as part of the value `e` builds with a constructor, a tuple,
    /// an array or `Some`. A lambda deeper in, such as an argument of another call,
    /// isn't part of the value compared.
    private const(Expr)* writtenLambda(ref const Expr e)
    {
        const(Expr)* among(const Expr[] parts)
        {
            foreach (ref part; parts)
            {
                if (auto found = writtenLambda(part)) return found;
            }
            return null;
        }

        return e.kind.match!(
            (const Lambda _) => &e,
            (const TupleLiteral tuple) => among(tuple.elements),
            (const ArrayLiteral array) => among(array.elements),
            (const SomeExpr some) => writtenLambda(*some.value),
            _ => isCall(e) && e.id in _resolutions.constructions ? among(callArgs(e)) : null,
        );
    }

    /// `!a`, `+a`, and `-a` or `+a` on a number literal, which is a literal of its own. The other
    /// prefix operators are forms (`synthesizeOperatorForm`).
    private Type synthesizeUnary(const UnaryExpr unary, BodyContext ctx)
    {
        auto operandType = synthesize(*unary.operand, ctx);
        if (operandType == _types.never) return operandType;
        final switch (unary.op)
        {
            case UnaryOp.Minus:
                if ((*unary.operand).kind.match!((const IntLiteral _) => true, _ => false)) _negatedLiterals[unary.operand.id] = true;
                goto case;
            case UnaryOp.Plus:
                if (operandType == _types.error) return _types.error;
                if (!isNumeric(operandType))
                {
                    _collector.reportError(DiagnosticCode.InvalidOperand, unary.operand.span,
                        "`%s` needs a number, got `%s`".format(cast(string) unary.op, _types.describe(operandType)));
                    return _types.error;
                }
                return operandType;
            case UnaryOp.BitNot:
                assert(0, "a form");
            case UnaryOp.Not:
                requireAssignable(operandType, _types.bool_, unary.operand.span);
                return _types.bool_;
        }
    }

    /// Whether `expr` is an operator typed as the call of its row or of its operator function: any
    /// but `&&`, `||`, prefix `!` and `+`, and a number literal with a sign.
    private static bool isOperatorForm(const Expr expr)
    {
        static bool literal(const Expr e) => e.kind.match!(
            (const IntLiteral _) => true,
            (const FloatLiteral _) => true,
            (const UnaryExpr u) => (u.op == UnaryOp.Minus || u.op == UnaryOp.Plus) && literal(*u.operand),
            _ => false,
        );
        return expr.kind.match!(
            (const BinaryExpr binary) => binary.op != BinaryOp.And && binary.op != BinaryOp.Or,
            (const UnaryExpr unary) => (unary.op == UnaryOp.Minus || unary.op == UnaryOp.BitNot) && !literal(expr),
            _ => false,
        );
    }

    /// Whether `expr` is an operator whose row's result names its type parameter, so that it takes
    /// its type from where it goes: any but a comparison, whose result is a `Bool`.
    private static bool takesOperatorType(const Expr expr)
    {
        return isOperatorForm(expr) && expr.kind.match!(
            (const BinaryExpr binary) => !isComparison(binary.op),
            _ => true,
        );
    }

    private static bool isComparison(BinaryOp op)
    {
        with (BinaryOp) return op == Equal || op == NotEqual || op == Less || op == LessEqual || op == Greater
            || op == GreaterEqual;
    }

    /// Which built-in numbers the type parameter of an operator's row can be: `number`, `integer`
    /// and `signed` in docs/language/types.md, "Forms are calls", or any type.
    private enum Numbers { any, number, integer, signed }

    /// Whether `type` is one of `numbers`. A `Never` is, since nothing is computed with it.
    private bool isOf(Numbers numbers, Type type)
    {
        if (type == _types.never) return true;
        final switch (numbers)
        {
            case Numbers.any: return true;
            case Numbers.number: return isNumeric(type);
            case Numbers.integer: return _types.isInteger(type);
            case Numbers.signed: return _types.isFloat(type) || _types.isInteger(type) && _types.integerOf(type).signed;
        }
    }

    /// `numbers` as an error names one.
    private static string named(Numbers numbers)
    {
        final switch (numbers)
        {
            case Numbers.any: return "a value";
            case Numbers.number: return "a number";
            case Numbers.integer: return "an integer";
            case Numbers.signed: return "a signed number";
        }
    }

    /// An operator, typed as the call beside it in docs/language/types.md, "Forms are calls".
    /// `expected` and `within` are as for a generic call.
    private Type synthesizeOperatorForm(const Expr expr, BodyContext ctx, Type expected, Fitted* within)
    {
        return expr.kind.match!(
            (const UnaryExpr unary) => synthesizeArithmetic(expr, cast(string) unary.op, operatorFunction(unary.op),
                unary.op == UnaryOp.Minus ? Numbers.signed : Numbers.integer, [*unary.operand], ctx, expected, within),
            (const BinaryExpr binary) {
                final switch (binary.op)
                {
                    case BinaryOp.Add, BinaryOp.Subtract, BinaryOp.Multiply, BinaryOp.Divide, BinaryOp.Modulo:
                        return synthesizeArithmetic(expr, cast(string) binary.op, operatorFunction(binary.op), Numbers.number,
                            [*binary.left, *binary.right], ctx, expected, within);
                    case BinaryOp.WrappingAdd, BinaryOp.WrappingSubtract, BinaryOp.WrappingMultiply,
                        BinaryOp.BitAnd, BinaryOp.BitOr, BinaryOp.BitXor, BinaryOp.ShiftLeft, BinaryOp.ShiftRight:
                        return synthesizeArithmetic(expr, cast(string) binary.op, operatorFunction(binary.op), Numbers.integer,
                            [*binary.left, *binary.right], ctx, expected, within);
                    case BinaryOp.Equal, BinaryOp.NotEqual:
                        return synthesizeEquality(expr, binary, ctx, within);
                    case BinaryOp.Less, BinaryOp.LessEqual, BinaryOp.Greater, BinaryOp.GreaterEqual:
                        return synthesizeOrdering(expr, binary, ctx, within);
                    case BinaryOp.Concat, BinaryOp.Append:
                        return synthesizeConcat(expr, binary, ctx, expected, within);
                    case BinaryOp.Coalesce:
                        return synthesizeCoalesce(expr, binary, ctx, expected, within);
                    case BinaryOp.And, BinaryOp.Or:
                        assert(0, "not an operator form");
                }
            },
            (_) => assert(0, "not an operator form"),
        );
    }

    /// What each of `operands` is by itself: its own type, which it's typed with now and is also
    /// in `own`, or what it is with nothing expected, found by a test.
    private Type[] operandsAlone(const(Expr)[] operands, BodyContext ctx, out Type[] own)
    {
        own = new Type[operands.length];
        auto seen = new Type[operands.length];
        foreach (i, operand; operands)
        {
            if (hasOwnType(operand)) seen[i] = own[i] = synthesize(operand, ctx);
            else seen[i] = partAlone(operand, ctx);
        }
        return seen;
    }

    /// Types each of `operands` that hasn't a type of its own, which `own` says, where something
    /// is already wrong, so nothing more is reported of it.
    private Type operandsWrong(const(Expr)[] operands, const(Type)[] own, BodyContext ctx)
    {
        foreach (i, operand; operands)
        {
            if (own[i] == Type.init) checkArgument(operand, _types.error, ctx);
        }
        return _types.error;
    }

    /// Whether an operand is by itself something other than a number: not a number, not `Never`,
    /// and not an error already reported.
    private bool isRealNonNumber(Type t)
    {
        return !isNumeric(t) && t != _types.never && t != _types.error;
    }

    /// `a op b`, `-a` or `~a`: the call of the operator's row when every operand is a built-in
    /// number by itself, a literal included, and otherwise of its operator function `function_`,
    /// if it has one. The row's type parameters are `numbers`, and a shift's amount has one of its own.
    private Type synthesizeArithmetic(const Expr expr, string op, string function_, Numbers numbers,
        const(Expr)[] operands, BodyContext ctx, Type expected, Fitted* within)
    {
        Type[] own;
        auto seen = operandsAlone(operands, ctx, own);
        if (own.canFind(_types.error)) return operandsWrong(operands, own, ctx);
        auto syntax = operands.length == 1 ? "`%sa`".format(op) : "`a %s b`".format(op);
        if (function_ !is null && seen.any!(t => isRealNonNumber(t)))
        {
            return synthesizeOperator(expr.id, function_, syntax, operands, own, seen, expr.span, ctx);
        }
        if (seen.canFind(_types.error)) return operandsWrong(operands, own, ctx);
        // A number that isn't one the row takes keeps an error of its own, at the operand.
        foreach (i, operand; operands)
        {
            if (isOf(numbers, seen[i])) continue;
            operandsWrong(operands, own, ctx);
            _collector.reportError(DiagnosticCode.InvalidOperand, operand.span, numbers == Numbers.signed && isNumeric(seen[i])
                ? "`%s` can't be negated".format(_types.describe(seen[i]))
                : "`%s` needs %s, got `%s`".format(op, named(numbers), _types.describe(seen[i])));
            return _types.error;
        }
        auto shift = expr.kind.match!((const BinaryExpr binary) => binary.op == BinaryOp.ShiftLeft || binary.op == BinaryOp.ShiftRight,
            _ => false);
        const(TypeParam)[] params = [formParam("Operands of `%s`".format(op))];
        if (shift) params ~= formParam("Amounts of `%s`".format(op));
        auto types = params.map!(p => _declarer.parameterType(p)).array;
        auto form = Form(operands, operands.length.iota.map!(i => types[shift ? i : 0]).array, types[0], params, own);
        Substitution bound;
        return rowCalled(expr, op, form, numbers, seen, "combine", ctx, expected, within, bound);
    }

    /// The operator `op`'s `form`, whose operands are `seen` by themselves, typed as the call of
    /// its row, whose first type parameter is one of `numbers`, with what its type parameters
    /// became in `bound`. When the operands share no type, it's the operator's own error, which
    /// says what it can't `combine`. When they do, and what's expected is what an operand refuses,
    /// that's reported as for an argument. An operand with no type to give, as a bare `None`, is
    /// reported as it would be anywhere.
    private Type rowCalled(const Expr expr, string op, Form form, Numbers numbers, const(Type)[] seen, string combine,
        BodyContext ctx, Type expected, Fitted* within, out Substitution bound)
    {
        if (!seen.all!(t => gives(t)))
        {
            auto binding = formBinding(expr.id, expr.span, form, expected, ctx);
            bound = binding.bound;
            return formParts(expr.id, form, binding, ctx, within);
        }
        auto begun = beginAttempt(ctx);
        auto binding = formBinding(expr.id, expr.span, form, expected, ctx);
        auto numbered = isOf(numbers, binding.bound.get(form.params[0].id, _types.error));
        auto shares = !failed(begun) && numbered && form.parts.length.iota.all!(i => partAccepts(form, binding, i, ctx));
        if (shares) keep(begun);
        else takeBack(begun);
        // A part whose type comes from a lambda's body, where the others share a type that only
        // checking that body again would give it, is the error, reported at its lambda.
        bool byBody(size_t i) => form.typed[i] == Type.init && decidedByBody(form.parts[i], ctx);
        if (!shares && numbered && form.parts.length.iota.any!(i => byBody(i))
            && form.parts.length.iota.all!(i => byBody(i) || partAccepts(form, binding, i, ctx)))
        {
            binding = formBinding(expr.id, expr.span, form, Type.init, ctx);
        }
        else if (!shares)
        {
            if (expected == Type.init || !gives(alone(expr, ctx)))
            {
                foreach (i, part; form.parts)
                {
                    if (form.typed[i] == Type.init) synthesize(part, ctx);
                }
                _collector.reportError(DiagnosticCode.InvalidOperand, expr.span, "`%s` can't %s %-(`%s`%| and %)"
                    .format(op, combine, seen.map!(t => _types.describe(t))));
                return _types.error;
            }
            // A number the row doesn't take, as a `Float` for `1 & 2`, is refused as the whole;
            // otherwise a part that refuses what's expected is reported, as an argument would be.
            binding = formBinding(expr.id, expr.span, form, numbered ? expected : Type.init, ctx);
        }
        bound = binding.bound;
        return formParts(expr.id, form, binding, ctx, within);
    }

    /// Whether the part at `i` of `form` accepts what its parameter became in `binding`, found by
    /// a test when it has no type of its own.
    private bool partAccepts(Form form, Binding binding, size_t i, BodyContext ctx)
    {
        auto type = _types.substitute(form.taking[i], binding.bound);
        if (_types.mentionsError(type)) return true;
        auto typed = binding.typed[i];
        if (typed != Type.init) return typed == _types.never || _types.mentionsError(typed) || isAssignable(typed, type);
        auto part = form.parts[i];
        // A literal out of range for the type is reported by the range check, and is no refusal.
        auto test = tried(Asked(part.id, type, _trials > 0), ctx, () => checkArgument(part, type, ctx));
        return !test.failed || test.fitted.misfit;
    }

    /// Whether `part`, checked already, fits as it is: it wasn't promoted to fit, as an exact
    /// parameter requires. A bare `None`, `[]` or `[:]` is what it lands in.
    private bool unpromoted(const Expr part)
    {
        return (part.id in _typing.promotions) is null || isBareLiteralType(_typing.exprTypes.get(part.id, Type.init));
    }

    /// `a == b` or `a != b`: `eq<T>(a: T, b: T): Bool`, with the type's own equality.
    private Type synthesizeEquality(const Expr expr, const BinaryExpr binary, BodyContext ctx, Fitted* within)
    {
        auto op = cast(string) binary.op;
        const(Expr)[] operands = [*binary.left, *binary.right];
        auto lambda = writtenLambda(*binary.left);
        if (lambda is null) lambda = writtenLambda(*binary.right);
        auto param = formParam("Operands of `%s`".format(op));
        auto type = _declarer.parameterType(param);
        if (lambda !is null)
        {
            // What the lambda's parameters would be is beside the point, so only this is reported.
            quietly(() => formed(expr.id, expr.span, Form(operands, [type, type], _types.bool_, [param]), Type.init, ctx));
            _collector.reportError(DiagnosticCode.LambdaInComparison, lambda.span,
                "This lambda is equal to nothing else, since a function value is equal only to one made by the same "
                    ~ "function or lambda; compare a named function, or a value made earlier");
            return _types.error;
        }
        Type[] own;
        auto seen = operandsAlone(operands, ctx, own);
        if (own.canFind(_types.error)) return operandsWrong(operands, own, ctx);
        Substitution bound;
        auto result = rowCalled(expr, op, Form(operands, [type, type], _types.bool_, [param], own), Numbers.any, seen,
            "compare", ctx, Type.init, within, bound);
        // A bare `None` beside what was made an option to meet it, which is never `None`.
        foreach (side; 0 .. 2)
        {
            if (result == _types.error || !operands[side].kind.match!((const NoneLiteral _) => true, _ => false)) continue;
            if (unpromoted(operands[1 - side])) continue;
            _collector.reportError(DiagnosticCode.ComparedWithNone, expr.span,
                "This `%s` is always %s: the other side is `%s`, which is never `None`"
                    .format(op, binary.op == BinaryOp.Equal ? "false" : "true", _types.describe(seen[1 - side])));
            return _types.error;
        }
        return result;
    }

    /// `a < b`, `<=`, `>` or `>=`: `lt<T: Ord>(!a: T, !b: T): Bool`. Numbers, Strings and Chars
    /// the machine compares; any other type by its conformance to `Ord`.
    private Type synthesizeOrdering(const Expr expr, const BinaryExpr binary, BodyContext ctx, Fitted* within)
    {
        auto op = cast(string) binary.op;
        const(Expr)[] operands = [*binary.left, *binary.right];
        Type[] own;
        auto seen = operandsAlone(operands, ctx, own);
        if (own.canFind(_types.error)) return operandsWrong(operands, own, ctx);
        auto param = formParam("Operands of `%s`".format(op));
        auto type = _declarer.parameterType(param);
        Substitution bound;
        auto result = rowCalled(expr, op, Form(operands, [type, type], _types.bool_, [param], own), Numbers.any, seen, "compare", ctx,
            Type.init, within, bound);
        if (result == _types.error || result == _types.never) return result;
        if (!operands.all!(o => unpromoted(o)))
        {
            // A value isn't wrapped to meet an option: `None` is before every `Some`, so that would
            // quietly give a missing value a side.
            auto wraps = _types.isOption(seen[0]) != _types.isOption(seen[1]);
            _collector.reportError(DiagnosticCode.InvalidOperand, expr.span,
                "`%s` can't compare `%s` and `%s`%s".format(op, _types.describe(seen[0]), _types.describe(seen[1]),
                    wraps ? "; `None` is before every `Some`, so write the `Some(...)` out, or take the value out of the option first" : ""));
            return _types.error;
        }
        auto compared = bound.get(param.id, _types.error);
        if (compared == _types.never || isOrdered(compared)) return result;
        return synthesizeOrdered(expr.id, binary, expr.span, compared, ctx);
    }

    /// `a ~ b` or `a ~= b`: `concat<T>(a: [T], b: [T]): [T]`, or `(a: String, b: String): String`
    /// when an operand is a `String` by itself.
    private Type synthesizeConcat(const Expr expr, const BinaryExpr binary, BodyContext ctx, Type expected, Fitted* within)
    {
        auto op = cast(string) binary.op;
        const(Expr)[] operands = [*binary.left, *binary.right];
        Type[] own;
        auto seen = operandsAlone(operands, ctx, own);
        if (own.canFind(_types.error)) return operandsWrong(operands, own, ctx);
        // One that's nothing by itself, as `[None]` is, may be what the other makes it.
        foreach (i, operand; operands)
        {
            if (isConcatenable(seen[i]) || seen[i] == _types.never || seen[i] == _types.error) continue;
            operandsWrong(operands, own, ctx);
            _collector.reportError(DiagnosticCode.InvalidOperand, operand.span,
                "`%s` needs a String or an array, got `%s`".format(op, _types.describe(seen[i])));
            return _types.error;
        }
        if (seen.canFind(_types.string_))
        {
            if (seen.any!(t => t != _types.string_ && t != _types.never && t != _types.error))
            {
                operandsWrong(operands, own, ctx);
                _collector.reportError(DiagnosticCode.InvalidOperand, expr.span, "`%s` can't combine %-(`%s`%| and %)"
                    .format(op, seen.map!(t => _types.describe(t))));
                return _types.error;
            }
            foreach (i, operand; operands)
            {
                if (own[i] == Type.init) check(operand, _types.string_, ctx);
            }
            return _types.string_;
        }
        auto param = formParam("Elements of `%s`".format(op));
        auto array = _types.array(_declarer.parameterType(param));
        Substitution bound;
        return rowCalled(expr, op, Form(operands, [array, array], array, [param], own), Numbers.any, seen, "combine", ctx,
            expected, within, bound);
    }

    /// `a ?? b`, typed as the first of its two rows that takes the operands (docs/language/types.md,
    /// "Forms are calls"): `(!a: T?, b: T): T` and then `(!a: T?, b: T?): T?`, where a call that can
    /// fail is an option of what it gives.
    private Type synthesizeCoalesce(const Expr expr, const BinaryExpr binary, BodyContext ctx, Type expected, Fitted* within)
    {
        const(Expr)[] operands = [*binary.left, *binary.right];
        Type[] own;
        auto seen = operandsAlone(operands, ctx, own);
        if (own.canFind(_types.error)) return operandsWrong(operands, own, ctx);
        auto left = seen[0];
        auto unknown = left == _types.error;
        if (!_types.isOption(left) && left != _types.none && left != _types.never && !unknown)
        {
            operandsWrong(operands, own, ctx);
            holdsValue(*binary.left, left, "??");
            return _types.error;
        }
        auto value = formParam("Values of `??`");
        auto type = _declarer.parameterType(value), option = _types.option(type);
        auto rows = [Form(operands, [option, type], type, [value], own), Form(operands, [option, option], option, [value], own)];
        foreach (ref row; rows) row.chooses = true;

        // Each row is asked by a test, and the first that takes the operands is checked for real.
        ptrdiff_t takes(Type against)
        {
            foreach (k, row; rows)
            {
                auto asked = Asked(expr.id, against, _trials > 0, 0, cast(ubyte) (k + 1));
                auto test = tried(asked, ctx, () => remembering(asked, expr, ctx, (inside) {
                    auto type = formParts(expr.id, row, formBinding(expr.id, expr.span, row, against, inside), inside);
                    if (!unpromoted(*binary.left)) _collector.reportError(DiagnosticCode.InvalidOperand, expr.span, "inexact");
                    // A literal out of range is reported by the range check, and refuses no row.
                    return Fitted(type);
                }));
                if (!test.failed) return k;
            }
            return -1;
        }
        auto chosen = unknown && _trials > 0 ? 0 : takes(expected);
        // A row that takes the operands with nothing expected, whose result is then what's reported.
        if (chosen < 0 && expected != Type.init)
        {
            chosen = takes(Type.init);
            if (chosen >= 0) expected = Type.init;
        }
        if (chosen < 0)
        {
            auto payload = _types.isOption(left) ? _types.optionInner(left) : Type.init;
            auto right = seen[1];
            if (payload == Type.init || !gives(right) || right == _types.never)
            {
                chosen = 0;
            }
            else
            {
                foreach (i, operand; operands)
                {
                    if (own[i] == Type.init) synthesize(operand, ctx);
                }
                _collector.reportError(DiagnosticCode.TypeMismatch, binary.right.span,
                    "This is `%s` where `%s` or `%s` is expected, for `??` on `%s`".format(_types.describe(right),
                        _types.describe(payload), _types.describe(left), _types.describe(_typing.failing.get(binary.left.id, left))));
                return _types.error;
            }
        }
        auto row = rows[chosen];
        auto result = formParts(expr.id, row, formBinding(expr.id, expr.span, row, expected, ctx), ctx, within);
        if (result != _types.error && !unpromoted(*binary.left))
        {
            if (unknown) left = _typing.exprTypes.get(binary.left.id, left);
            if (!holdsUnhandled(*binary.left)) _collector.reportError(DiagnosticCode.InvalidOperand, binary.left.span,
                "`??` needs an option or a call that can fail, got `%s`".format(_types.describe(left)));
            return _types.error;
        }
        return result;
    }

    /// An operation that means a call of the operator function `name`, chosen as a call of it with
    /// the operands would be, so a literal operand takes the type its parameter asks for. `own` is
    /// each operand's own type, if it has one, and `seen` what each is by itself.
    private Type synthesizeOperator(Id!Expr id, string name, string syntax, const(Expr)[] args, Type[] own,
        const(Type)[] seen, Span span, BodyContext ctx)
    {
        auto shown = seen.map!(t => _types.mentionsError(t) ? "this operand" : "`" ~ _types.describe(t) ~ "`").array;
        // An operand that isn't a number is what's reported, as it was when only numbers had operators.
        auto blamed = args.length.iota.filter!(i => isRealNonNumber(seen[i]));
        // `+` doesn't join strings or arrays, so say what does.
        string hint;
        if (name == "opAdd")
        {
            auto joined = seen.filter!(t => t == _types.string_ || _types.isArray(t) || t == _types.emptyArray);
            if (!joined.empty)
            {
                auto what = joined.front == _types.string_ ? "strings" : "arrays";
                hint = "`+` adds numbers, and `~` joins %s, as in `a ~ b`".format(what);
            }
        }
        else if (args.length == 2 && seen.all!(t => t == _types.bool_))
        {
            if (name == "opAnd") hint = "`&` is for integers; to combine two `Bool`s, write `&&`";
            else if (name == "opOr") hint = "`|` is for integers; to combine two `Bool`s, write `||`";
            else if (name == "opXor") hint = "`^` is for integers; two `Bool`s differ when `a != b`";
        }
        auto at = Expr(id, span, ExprKind(Identifier(name)));
        auto function_ = syntaxFunction(at, args[blamed.front].span, name, syntax, args, own.dup, ctx, true, shown, hint);
        if (!function_.found) return _types.error;
        _typing.operators[id] = function_.use;
        noteSyntaxUse(ctx.site, span, function_);
        return function_.signature.ret;
    }

    /// `Some(x)` or `None`, written out, which takes its type from what it's checked against.
    private bool isOptionSyntax(const Expr expr)
    {
        return expr.kind.match!(
            (const SomeExpr _) => true,
            (const NoneLiteral _) => true,
            _ => false,
        );
    }

    /// A tuple written out, which takes its element types from what it's checked against.
    private bool isTupleLiteral(const Expr expr)
    {
        return expr.kind.match!((const TupleLiteral _) => true, _ => false);
    }

    private Type innermost(Type option)
    {
        while (_types.isOption(option)) option = _types.optionInner(option);
        return option;
    }

    /// `a && b` or `a || b`.
    private Type synthesizeBinary(const BinaryExpr binary, BodyContext ctx)
    {
        assert(binary.op == BinaryOp.And || binary.op == BinaryOp.Or, "an operator form");
        requireAssignable(synthesize(*binary.left, ctx), _types.bool_, binary.left.span);
        requireAssignable(synthesize(*binary.right, ctx), _types.bool_, binary.right.span);
        return _types.bool_;
    }

    /// A call of whatever its callee is, or of a module's function or a field's as a method call
    /// can be.
    private Type synthesizeCall(const Expr expr, const CallExpr call, BodyContext ctx, Type expected, Fitted* within = null)
    {
        Type[] typed;
        auto reported = _collector.diagnostics.length;
        auto chosen = chosenCall(expr, call, typed, ctx);
        if (chosen.unchosen)
        {
            _typing.exprTypes[call.callee.id] = _types.error;
            typeUnchosen(call, typed, ctx);
            return _types.error;
        }
        auto candidates = call.callee.id in _resolutions.overloads;
        scope (exit) if (candidates !is null) noteOtherCounts(reported, call, distinct(*candidates));
        return finishCall(expr, chosen, call, expected, ctx, typed, within);
    }

    /// What the call `expr` of `call`'s callee calls: the function an overloaded name chooses, a
    /// nested `def`, a generic function or constructor, a function, or a function value. `typed`
    /// is given the types of the arguments that choosing an overloaded function synthesized.
    private Chosen chosenCall(const Expr expr, const CallExpr call, ref Type[] typed, BodyContext ctx)
    {
        Chosen chosen;
        auto spelled = spelling(*call.callee);
        auto written = typeArgsOf(*call.callee);
        auto candidates = call.callee.id in _resolutions.overloads;
        if (candidates !is null)
        {
            typed = new Type[call.args.length];
            auto choice = chooseFunction(*call.callee, spelled, written, distinct(*candidates), call, typed, false, ctx);
            if (!choice.found) return Chosen.failed(choice.misfit);
            if (!choice.candidate.isValid) return Chosen.neverMade(choice.neverMade, spelled);
            _typing.chosenSymbols[call.callee.id] = choice.candidate.symbol;
            // A nested def is a local, called as any function value is.
            if (choice.candidate.local.isValid)
            {
                chosen.asValue = true;
                chosen.type = namedValue(*call.callee, choice.candidate.symbol, Type.init, ctx.site);
            }
            else _typing.chosenCallees[expr.id] = choice.candidate.func;
        }
        chosen.written = written;
        chosen.info = CalleeInfo(Id!FunctionDecl.init, spelled, false, candidates !is null && distinct(*candidates).count > 1);
        if (!chosen.asValue)
        {
            chosen.generic = genericUse(expr);
            auto function_ = chosen.generic.found ? null : calleeOf(expr.id);
            if (function_ !is null)
            {
                chosen.info.func = *function_;
                chosen.type = symbolType(SymbolId(*function_));
            }
        }
        return chosen;
    }

    /// Whether `expr` names an overloaded function or calls one, which are chosen as they're checked.
    private bool isOverloadedUse(const Expr expr)
    {
        if (expr.id in _resolutions.overloads) return true;
        auto callee = calleeOfCall(expr);
        return callee !is null && (callee.id in _resolutions.overloads) !is null;
    }

    private const(SymbolId)* resolutionOf(Id!Expr name)
    {
        if (auto chosen = name in _typing.chosenSymbols) return chosen;
        return name in _resolutions.resolutions;
    }

    private const(Id!FunctionDecl)* calleeOf(Id!Expr call)
    {
        if (auto chosen = call in _typing.chosenCallees) return chosen;
        return call in _resolutions.callees;
    }

    /// How an argument fits a parameter: not at all, by being promoted, or as it is.
    private enum Fit { none, promoted, asIs }

    /// What kind of thing keeps a function from fitting a call.
    private enum Misfit
    {
        none,
        /// It takes a different number of arguments or type arguments.
        arity,
        /// An argument is marked `&` where its parameter isn't `mutable`, or the other way round.
        mark,
        /// It would fit but for the receiver of `x.f()`, which it changes, so it's written `x&.f()`.
        unmarkedReceiver,
        /// It would fit but for the receiver of `x&.f()`, which it doesn't change, so the call means
        /// `x = f(x, args)`.
        markedReceiver,
        /// An argument's type doesn't fit its parameter.
        type,
        /// Its type parameters' bounds don't hold.
        bound,
    }

    /// One candidate of an overloaded call, tried against its arguments.
    private struct Trial
    {
        Candidate candidate;
        Fit[] fits;
        /// Its parameters' types, with the type parameters the trial found.
        Type[] params;
        /// What kind of thing keeps it from fitting, with `problem` saying it.
        Misfit misfit;
        string problem;

        bool fitsAll() const => misfit == Misfit.none;

        void fails(Misfit misfit, string problem)
        {
            this.misfit = misfit;
            this.problem = problem;
        }
    }

    /// The function an overloaded call chooses, and `misfit` when the call is left for its caller
    /// to finish: `unmarkedReceiver`, with no function, when only functions that change the
    /// receiver fit, and `markedReceiver`, with the function, when only functions that don't change
    /// a receiver marked `&` fit, so the call means `x = f(x, args)`. A call given an argument that
    /// can't finish isn't made, so where several functions fit it equally well none is chosen: it has
    /// only the type of a function to check it against, `neverMade`, which gives a `Never`.
    private struct Choice
    {
        Candidate candidate;
        Misfit misfit;
        Type neverMade;

        bool found() const => candidate.isValid || neverMade != Type.init;
    }

    /// How argument `i` of `call` meets its parameter, `mutable` or not, by its `&` mark: `none`
    /// when a marked argument meets a `mutable` parameter or an unmarked one a plain one;
    /// with `method`, `markedReceiver` for the receiver of `x&.f()` and a plain parameter, which
    /// `x&.f()` then passes to it as `x = f(x)`, and `unmarkedReceiver` for the receiver of `x.f()`
    /// and a `mutable` parameter; and otherwise `mark`.
    private static Misfit markMeets(const CallExpr call, size_t i, bool mutable, bool method = false)
    {
        auto marked = call.isMarked(i);
        if (marked == mutable) return Misfit.none;
        if (i > 0 || !method) return Misfit.mark;
        return marked ? Misfit.markedReceiver : Misfit.unmarkedReceiver;
    }

    /// Reports argument `i` of `call` if its mark doesn't meet its parameter, `mutable` or not.
    private void reportMarkMismatch(const CallExpr call, size_t i, bool mutable)
    {
        if (markMeets(call, i, mutable) == Misfit.none) return;
        _collector.reportError(DiagnosticCode.MutabilityMismatch, call.args[i].span, call.isMarked(i)
            ? "This parameter isn't `mutable`, so the argument can't be marked `&`"
            : "This parameter is `mutable`, so the call can change the argument; mark it `&`");
    }

    /// Chooses which of `candidates` a call of `name` invokes, by its arguments alone, reporting it
    /// when none or several do. With `method`, the call's first argument is the receiver of
    /// `x.f()`, which fits only a function that doesn't change it, or of `x&.f()`, a `&` argument;
    /// a receiver marked `&` that only functions not changing it fit chooses among those, for
    /// `x = f(x, args)`. Each argument with a type of its own is synthesized first, once,
    /// and its type is left in `typed`; the rest are tried against each candidate, and checked once
    /// one is chosen. What the call is expected to be counts only for the chosen function.
    private Choice chooseFunction(const Expr name, string spelled, const(TypeExpr)[] written,
        const Candidates candidates, const CallExpr call, Type[] typed, bool method, BodyContext ctx)
    {
        auto args = call.args;
        Trial[][] groups;
        foreach (group; candidates.all)
        {
            groups ~= group.map!(c => arityTrial(c, args.length, written.length)).array;
        }
        auto plausible = groups.joiner.filter!(t => t.fitsAll).array;
        // One candidate is called as a lone function is, so its arguments can adapt to it.
        if (plausible.length == 1) return Choice(plausible[0].candidate);
        if (plausible.length == 0)
        {
            reportNoOverload(name.span, spelled, groups);
            return Choice.init;
        }

        foreach (i, arg; args)
        {
            if (typed[i] == Type.init && (call.isMarked(i) || hasOwnType(arg))) typed[i] = synthesize(arg, ctx);
        }
        auto writtenTypes = written.map!(w => quietlyResolved(w)).array;
        Trial[][] tried;
        // The functions that fit, or failing that the ones not changing the receiver of `x&.f()`,
        // which then means `x = f(x)`, chosen among them as `x.f()` would be.
        const(Trial)[] among;
        void fitAll()
        {
            tried = groups.map!(g => g.dup).array;
            foreach (group; tried)
            {
                foreach (ref trial; group)
                {
                    if (trial.fitsAll) fitTrial(trial, call, typed, writtenTypes, method, ctx);
                }
            }
            among = ranked(tried, Misfit.none);
            if (among.length == 0) among = ranked(tried, Misfit.markedReceiver);
        }
        fitAll();
        // What a lambda's body decides, as the result of `mp(xs, x => x + 1)`, fits whatever the
        // rest of its type does, so it's what it is with nothing expected, and chooses by that:
        // among every function that fits, or the module's own would take what an import is for.
        // What can't finish or was already reported fits everything, so it's typed so too.
        if (among.length > 0 && tried.joiner.count!(t => t.misfit == among[0].misfit) > 1)
        {
            bool byItself(const Expr arg)
            {
                if (!arg.id.isValid || isLambda(arg)) return false;
                auto type = partAlone(arg, ctx);
                if (decidedByBody(arg, ctx)) return !isBareLiteralType(type);
                return type == _types.never || type == _types.error && !triedAlone(arg, ctx).failed;
            }
            auto open = args.length.iota.filter!(i => typed[i] == Type.init && byItself(args[i])).array;
            foreach (i; open) typed[i] = synthesize(args[i], ctx);
            if (open.length > 0) fitAll();
        }
        // An argument that was already reported fits anything, so it says nothing of which was meant or
        // what that gives, and an error here would only add to its own.
        if (among.length != 1 && typed.any!(t => t != Type.init && _types.mentionsError(t)))
        {
            auto taking = tried.joiner.filter!(t => t.misfit != Misfit.arity).array;
            foreach (i, arg; args)
            {
                if (!taking.any!(t => takesFailing(signatureOf(t.candidate).params[i])))
                    foreach (t; taking) passFor(arg, signatureOf(t.candidate).params[i], spelled, t.candidate.func, call, ctx.site);
            }
            return Choice.init;
        }
        if (among.length > 0)
        {
            const(Trial)[] unbeaten;
            auto chosen = best(among, unbeaten);
            if (chosen.isValid) return Choice(chosen, among[0].misfit);
            if (typed.canFind(_types.never) && args.length.iota.all!(i => typed[i] != Type.init
                || unbeaten.all!(t => t.params[i] == unbeaten[0].params[i])))
            {
                auto params = args.length.iota.map!(i => typed[i] != Type.init ? typed[i] : unbeaten[0].params[i]).array;
                return Choice(Candidate.init, among[0].misfit,
                    _types.function_(params, _types.never, signatureOf(unbeaten[0].candidate).mutables));
            }
            reportTie(unbeaten, name.span, spelled);
            return Choice.init;
        }
        // `x.f()` that only a function changing `x` would fit is left to say to write `x&.f()`.
        if (tried.joiner.any!(t => t.misfit == Misfit.unmarkedReceiver)) return Choice(Candidate.init, Misfit.unmarkedReceiver);
        if (!brokenArgument(call, typed, ctx)) reportNoOverload(name.span, spelled, tried);
        return Choice.init;
    }

    /// The trials to choose among, of those that fit, or that miss by `misfit`: the nearest group's,
    /// the block's nested defs or else the module's own functions, unless none of them does or an
    /// imported one takes more as it is than each of them. The imported ones are then ranked together,
    /// whichever import brings each.
    private const(Trial)[] ranked(const(Trial[])[] groups, Misfit misfit)
    {
        auto own = groups[0].filter!(t => t.misfit == misfit).array;
        auto imported = groups[1 .. $].joiner.filter!(t => t.misfit == misfit).array;
        return imported.any!(t => own.all!(u => takesMoreAsIs(t, u, false))) ? imported : own;
    }

    /// Whether `functions` are declared in more than one module, so a message has to say which.
    private bool acrossModules(R)(R functions)
    {
        auto homes = functions.map!(f => _resolutions.declarations.functionModules.get(f, null).idup).array;
        return homes.sort.uniq.array.length > 1;
    }

    /// `c` as a candidate for a call with `count` arguments and `written` type arguments, failed
    /// already if those can't fit it.
    private Trial arityTrial(Candidate c, size_t count, size_t written)
    {
        auto trial = Trial(c);
        auto params = signatureOf(c).params.length;
        // Only the type parameters a function declares can be written.
        auto typeParams = c.func.isValid ? _resolutions.declarations.functions[c.func].typeParams.length : 0;
        if (params != count)
        {
            trial.fails(Misfit.arity, "takes %s argument%s".format(params, params == 1 ? "" : "s"));
        }
        else if (written > 0 && typeParams != written)
        {
            trial.fails(Misfit.arity, typeParams == 0 ? "isn't generic" : "takes %s type arguments".format(typeParams));
        }
        return trial;
    }

    /// Whether an argument of `call` with no type in `typed` is wrong whatever it's passed to,
    /// which typing the arguments of a call that couldn't be chosen then reports.
    private bool brokenArgument(const CallExpr call, const(Type)[] typed, BodyContext ctx)
    {
        auto begun = beginAttempt(ctx);
        scope (exit) takeBack(begun);
        return typeUnchosen(call, typed, ctx).misfit || failed(begun);
    }

    /// How `arg`, which has no type of its own, fits `param`, in a trial that's taken back: it fits
    /// when checking it against `param` passes with every literal holding a value of the type it
    /// became, and as it is when nothing in it was promoted or it's a `param` with nothing expected.
    private Fit fitOf(const Expr arg, Type param, BodyContext ctx)
    {
        if (param == _types.error) return Fit.asIs;
        auto begun = beginAttempt(ctx);
        scope (exit) takeBack(begun);
        auto fit = asTrial(() => checkArgument(arg, param, ctx));
        if (failed(begun) || fit.misfit) return Fit.none;
        return fit.promoted && asTrial(() => alone(arg, ctx)) != param ? Fit.promoted : Fit.asIs;
    }

    /// Fills in how well each argument fits `trial`'s function, or why one doesn't, binding its
    /// type parameters as a call of it alone with nothing expected would, in a trial that records
    /// nothing. An argument with a type in `typed` is fitted by it, and one without is checked
    /// against its parameter as that call would check it. Bounds are checked once a function is
    /// chosen, so a failing one doesn't keep it from fitting.
    private void fitTrial(ref Trial trial, const CallExpr call, const(Type)[] typed, const(Type)[] written, bool method,
        BodyContext ctx)
    {
        auto params = typeParamsOf(trial.candidate);
        auto signature = signatureOf(trial.candidate);
        auto func = trial.candidate.func;
        // A receiver whose mark its function doesn't take is fitted as the function takes it, so
        // one that otherwise fits can say what the call should have been, or, for a marked one,
        // that it means `x = f(x, args)`.
        auto first = call.args.length > 0 ? markMeets(call, 0, signature.isMutable(0), method) : Misfit.none;
        auto unmarked = first == Misfit.unmarkedReceiver, assigned = first == Misfit.markedReceiver;
        bool passedMutable(size_t i) => i == 0 && (unmarked || assigned) ? unmarked : call.isMarked(i);
        // An integer literal is tried even when it's been synthesized, so it still adapts.
        bool tried(size_t i) => typed[i] == Type.init || isIntLiteral(call.args[i]) && call.args[i].id.isValid;
        string argument(size_t i) => method && i == 0 ? "the receiver" : "argument %s".format(method ? i : i + 1);
        string misfit(size_t i, Type param)
        {
            auto arg = call.args[i];
            auto core = layerCore(param);
            auto range = (isIntLiteral(arg) || isFloatLiteral(arg)) && isNumeric(core) ? outOfRange(arg, core) : null;
            if (range !is null) return "%s: %s".format(argument(i), range.startsWith("This ") ? "this " ~ range[5 .. $] : range);
            auto type = typed[i] == Type.init ? literalType(arg) : typed[i];
            return type == Type.init
                ? "%s can't be `%s`".format(argument(i), _types.describe(param))
                : "%s is `%s`, not `%s`".format(argument(i), _types.describe(type), _types.describe(param));
        }

        foreach (i; 0 .. call.args.length)
        {
            if (markMeets(call, i, signature.isMutable(i), method) != Misfit.mark) continue;
            trial.fails(Misfit.mark, call.isMarked(i)
                ? "%s is marked `&`, and its parameter isn't `mutable`".format(argument(i))
                : "%s has to be marked `&`".format(argument(i)));
            return;
        }
        Binding binding;
        foreach (i, type; written) binding.bound[params[i].id] = type;
        binding.typed = typed.dup;
        binding.leavesErrors = true;
        auto fits = new Fit[call.args.length];
        auto begun = beginAttempt(ctx);
        asTrial(() {
            // A nested def isn't generic, so there's nothing to bind.
            if (func.isValid)
            {
                bindCall(binding, signature, signature.ret, params, func, assigned ? call.firstUnmarked : call,
                    Type.init, ctx, Span.init);
                // Bounds don't rule a function out, but one that holds binds what its interface says.
                conformanceOf(func, binding.bound, ctx.site, 0, binding.unfinished);
            }
            // A type parameter nothing has decided could be anything, so what's passed for it fits.
            auto open = binding.bound.dup;
            foreach (param; params) open.require(param.id, _types.error);
            foreach (i, arg; call.args)
            {
                if (!tried(i) || passedMutable(i) != signature.isMutable(i)) continue;
                auto declared = signature.params[i];
                fits[i] = fitOf(arg, _types.substitute(declared, open), ctx);
                // A lambda's body isn't looked at.
                auto canFail = !isLambda(arg) && params.any!(p => _types.isErrorParameter(declared, p.id));
                if (fits[i] == Fit.asIs && canFail && cannotFail(declared, alone(arg, ctx))) fits[i] = Fit.promoted;
            }
        });
        takeBack(begun);
        trial.params = signature.params.map!(p => _types.substitute(p, binding.bound)).array;
        foreach (i, param; trial.params)
        {
            // A promotion into a sum binds nothing, so a parameter that still mentions a type
            // parameter takes no member of a sum.
            if (!tried(i))
            {
                fits[i] = typedFit(typed[i], param, params, passedMutable(i), false);
                if (fits[i] == Fit.asIs && cannotFail(signature.params[i], typed[i])) fits[i] = Fit.promoted;
            }
            if (fits[i] != Fit.none) continue;
            trial.fails(Misfit.type, misfit(i, param));
            return;
        }
        trial.fits = fits;
        if (unmarked) trial.fails(Misfit.unmarkedReceiver, "it changes the receiver, which is then marked: `x&.f()`");
        if (assigned) trial.fails(Misfit.markedReceiver, "%s is marked `&`, and its parameter isn't `mutable`".format(argument(0)));
    }

    /// How an argument of type `actual` fits `param`, which may still mention some of the
    /// candidate's own `params`.
    private Fit typedFit(Type actual, Type param, const(TypeParam)[] params, bool mutable, bool injects = true)
    {
        if (isAsIs(actual, param)) return Fit.asIs;
        if (mentionsAny(param, params) || _types.mentionsError(param) || _types.mentionsError(actual))
        {
            return couldBe(param, actual, params, injects) ? Fit.asIs : Fit.none;
        }
        return !mutable && isAssignable(actual, param) ? Fit.promoted : Fit.none;
    }

    /// Whether `declared` has a function that can fail where `actual`, which fits it, has one that can't
    /// fail, as `() -> T ! E` does for a `() -> Int`. They're the same type when the error is a
    /// `Never`, but to choose a function, going from one to the other is a promotion, as `Int` to
    /// `Int?` is.
    private bool cannotFail(Type declared, Type actual)
    {
        if (actual == Type.init || actual == _types.error || actual == _types.never) return false;
        bool any(const(Type)[] xs, const(Type)[] ys) => xs.length == ys.length && xs.length.iota.any!(i => cannotFail(xs[i], ys[i]));
        auto data = _types[actual];
        return _types[declared].match!(
            (const ErrorUnionData u) => !_types.isErrorUnion(actual) || cannotFail(u.success, _types.successOf(actual)),
            (const OptionData o) => _types.isOption(actual) && cannotFail(o.inner, _types.optionInner(actual)),
            (const ArrayData a) => _types.isArray(actual) && cannotFail(a.element, _types.arrayElement(actual)),
            (const TupleData t) => _types.isTuple(actual) && any(t.elements, _types.tupleElements(actual)),
            (const FunctionData f) => data.match!((const FunctionData g) => any(f.params ~ f.ret, g.params ~ g.ret), _ => false),
            (const NominalData n) => data.match!((const NominalData m) => m.decl == n.decl && any(n.args, m.args), _ => false),
            _ => false,
        );
    }

    private bool mentionsAny(Type type, const(TypeParam)[] params)
    {
        return params.any!(p => _types.mentionsParameter(type, p.id));
    }

    /// Whether `declared`, in which any of `params` could be any type, could take a value of
    /// `actual`. An error in either is a part that's unknown, which could be any type too.
    private bool couldBe(Type declared, Type actual, const(TypeParam)[] params, bool injects = true)
    {
        if (actual == _types.error || actual == _types.never || declared == _types.error) return true;
        if (!mentionsAny(declared, params) && !_types.mentionsError(declared) && !_types.mentionsError(actual))
        {
            return isAssignable(actual, declared);
        }
        // An error list with one that's unknown is at least the others.
        if (_types.isErrorList(actual))
            return _types.listed(actual).all!(e => e == _types.error || couldBe(declared, e, params, injects));
        auto data = _types[actual];
        return _types[declared].match!(
            (const TypeParamData _) => true,
            (const OptionData o) => (_types.isOption(actual) && couldBe(o.inner, _types.optionInner(actual), params, injects))
                || couldBe(o.inner, actual, params, injects),
            (const ErrorUnionData u) => (_types.isErrorUnion(actual) && couldBe(u.success, _types.successOf(actual), params, injects)
                    && couldBe(u.error, _types.errorOf(actual), params, injects))
                || couldBe(u.success, actual, params, injects),
            (const ErrorListData _) => true,
            (const ArrayData a) => actual == _types.emptyArray
                || _types.isArray(actual) && couldBe(a.element, _types.arrayElement(actual), params, injects),
            (const TupleData t) => data.match!(
                (const TupleData u) => u.elements.length == t.elements.length
                    && t.elements.length.iota.all!(i => couldBe(t.elements[i], u.elements[i], params, injects)),
                _ => false,
            ),
            (const FunctionData f) => data.match!(
                (const FunctionData g) => g.params.length == f.params.length && g.mutables == f.mutables
                    && f.params.length.iota.all!(i => couldBe(f.params[i], g.params[i], params, injects))
                    && couldBe(f.ret, g.ret, params, injects),
                _ => false,
            ),
            (const NominalData n) => actual == _types.emptyDictionary ? isDictionary(declared) : data.match!(
                (const NominalData m) => m.decl == n.decl
                    ? n.args.length.iota.all!(i => couldBe(n.args[i], m.args[i], params, injects))
                    : injects && _typing.members.get(n.decl, null).any!(member => declOf(member) == m.decl),
                _ => false,
            ),
            _ => false,
        );
    }

    /// A literal of a primitive type, or a negated number literal.
    private static bool isLiteral(const Expr arg)
    {
        return arg.kind.match!(
            (const BoolLiteral _) => true,
            (const IntLiteral _) => true,
            (const FloatLiteral _) => true,
            (const StringLiteral _) => true,
            (const CharLiteral _) => true,
            (const UnitLiteral _) => true,
            (const UnaryExpr unary) => unary.op == UnaryOp.Minus && unary.operand.kind.match!(
                (const IntLiteral _) => true,
                (const FloatLiteral _) => true,
                _ => false,
            ),
            _ => false,
        );
    }

    /// The type of a literal that has only one, or `Type.init` for anything else.
    private Type literalType(const Expr arg)
    {
        return arg.kind.match!(
            (const BoolLiteral _) => _types.bool_,
            (const FloatLiteral _) => _types.float_,
            (const UnaryExpr _) => isFloatLiteral(arg) ? _types.float_ : Type.init,
            (const StringLiteral _) => _types.string_,
            (const CharLiteral _) => _types.char_,
            (const UnitLiteral _) => _types.unit,
            _ => Type.init,
        );
    }

    /// The one of `trials` that no other beats, or none when there are several, the `unbeaten`. One
    /// already reported for taking the same parameters as an earlier function doesn't count.
    private Candidate best(const(Trial)[] trials, out const(Trial)[] unbeaten)
    {
        unbeaten = trials.filter!(t => !trials.any!(u => beats(u, t))).array;
        auto undecided = unbeaten.filter!(t => (t.candidate.symbol in _sameAsEarlier) is null).array;
        return undecided.length == 1 ? undecided[0].candidate : Candidate.init;
    }

    /// Reports a call of `spelled` that `unbeaten` fit and none of them is the best for.
    private void reportTie(const(Trial)[] unbeaten, Span span, string spelled)
    {
        auto tied = unbeaten.map!(t => "`" ~ overloadLabel(t.candidate) ~ "`").array;
        // Functions of different modules tie where a blanket forward brings them together.
        auto homes = unbeaten.map!(t => _resolutions.declarations.functionModules.get(t.candidate.func, null).idup).array.sort.uniq.array;
        if (homes.length > 1 && !homes.canFind(null) && !unbeaten.any!(t => (t.candidate.func in _resolutions.requirements) !is null))
        {
            _collector.reportError(DiagnosticCode.AmbiguousName, span,
                ("This call fits a `%s` of more than one module (%-(%s, %)) equally well: %s; import the one you mean "
                    ~ "and qualify it, as in `%s.%s(...)`").format(spelled, homes,
                    unbeaten.map!(t => "`" ~ overloadLabel(t.candidate, true) ~ "`").join(" and "), homes[0],
                    _resolutions.declarations.functions[unbeaten[0].candidate.func].name));
            return;
        }
        _collector.reportError(DiagnosticCode.AmbiguousOverload, span,
            "This call fits more than one `%s` equally well: %s; convert an argument, or annotate it, to choose one"
                .format(spelled, tied.join(" and ")));
    }

    /// Whether `a` is chosen over `b`, of two functions that fit a call: it takes more of the
    /// arguments as they are, or, taking the same ones, its parameters are narrower.
    private bool beats(const Trial a, const Trial b)
    {
        if (a.fits != b.fits) return takesMoreAsIs(a, b);
        return areNarrower(signatureOf(a.candidate).params, typeParamsOf(a.candidate),
            signatureOf(b.candidate).params, typeParamsOf(b.candidate));
    }

    /// Whether `a` takes as it is every argument of a call that `b` does, and at least one more.
    /// Unless `anyType`, a parameter that is only a type parameter, which takes anything, isn't
    /// enough to be that one.
    private bool takesMoreAsIs(const Trial a, const Trial b, bool anyType = true)
    {
        auto params = signatureOf(a.candidate).params;
        auto typeParams = typeParamsOf(a.candidate);
        bool counts(size_t i) => anyType || !_types[params[i]].match!((const TypeParamData p) => typeParams.canFind!(q => q.id == p.param), _ => false);
        return a.fits.length.iota.all!(i => a.fits[i] >= b.fits[i]) && a.fits.length.iota.any!(i => a.fits[i] > b.fits[i] && counts(i));
    }

    /// Whether the parameters `a`, of a function with the type parameters `aParams`, are narrower
    /// than `b`: values of the types `a` could be passed for `b`, and not the other way round. It's
    /// asked with nothing promoted, and with promotions only when that doesn't decide.
    private bool areNarrower(const(Type)[] a, const(TypeParam)[] aParams, const(Type)[] b, const(TypeParam)[] bParams)
    {
        foreach (promoting; [false, true])
        {
            Substitution forA, forB;
            auto there = goWhere(a, b, bParams, forB, promoting), back = goWhere(b, a, aParams, forA, promoting);
            if (there != back) return there;
        }
        return false;
    }

    /// Whether each of `from` goes where the one of `to` beside it is wanted, for `areNarrower`:
    /// part by part, with `params` standing for what `bound` says or is given to say. With
    /// `promoting`, an integer goes where a `Float` is wanted, and that where a `Float32` is.
    private bool goWhere(const(Type)[] from, const(Type)[] to, const(TypeParam)[] params, ref Substitution bound, bool promoting)
    {
        return from.length == to.length && from.length.iota.all!(i => goesWhere(from[i], to[i], params, bound, promoting));
    }

    private bool goesWhere(Type from, Type to, const(TypeParam)[] params, ref Substitution bound, bool promoting)
    {
        bool goes(Type a, Type b) => goesWhere(a, b, params, bound, promoting);
        auto before = bound.dup;
        auto data = _types[from];
        auto alike = from == to || _types[to].match!(
            (const TypeParamData p) {
                if (!params.canFind!(q => q.id == p.param)) return false;
                Substitution none;
                auto known = bound.get(p.param, from);
                // It can stand for the wider of two types that reach it.
                auto widens = promoting && goesWhere(known, from, null, none, true);
                if (known == from || widens) bound[p.param] = from;
                return known == from || widens || promoting && goesWhere(from, known, null, none, true);
            },
            (const OptionData o) => _types.isOption(from) && goes(_types.optionInner(from), o.inner),
            (const ErrorUnionData u) => _types.isErrorUnion(from) && goes(_types.successOf(from), u.success)
                && goes(_types.errorOf(from), u.error),
            (const ErrorListData l) {
                bindListed(l.members, from, params, bound);
                auto listed = _types.substitute(to, bound);
                return promoting ? errorFits(from, listed) : from == listed;
            },
            (const ArrayData a) => _types.isArray(from) && goes(_types.arrayElement(from), a.element),
            (const TupleData t) => _types.isTuple(from) && goWhere(_types.tupleElements(from), t.elements, params, bound, promoting),
            (const FunctionData f) => data.match!(
                (const FunctionData g) => g.mutables == f.mutables && goWhere(g.params ~ g.ret, f.params ~ f.ret, params, bound, promoting),
                _ => false,
            ),
            (const NominalData n) => data.match!(
                (const NominalData m) => m.decl == n.decl && goWhere(m.args, n.args, params, bound, promoting),
                _ => false,
            ),
            _ => false,
        );
        if (alike || !promoting) return alike;
        if (isNumeric(from) && isNumeric(to)) return reading(from) < reading(to);
        auto inside = _types.isOption(to) ? [_types.optionInner(to)] : _declarer.membersOf(to);
        return inside.any!((t) {
            bound = before.dup;
            return goes(from, t);
        });
    }

    private bool isGenericFunction(Id!FunctionDecl f)
    {
        return _resolutions.typeParamsOf(f).length > 0;
    }

    /// The type parameters of `c`, of which a nested def has none.
    private const(TypeParam)[] typeParamsOf(Candidate c)
    {
        return c.func.isValid ? _resolutions.typeParamsOf(c.func) : null;
    }

    /// `type` resolved without reporting anything, to look ahead at a type that's resolved again,
    /// and reported, where it's checked.
    private Type quietlyResolved(const TypeExpr type)
    {
        return quietly(() => _declarer.resolveType(type));
    }

    /// What `work` gives, with nothing it reports reported, the declarer's reports included.
    private T quietly(T)(scope T delegate() work)
    {
        auto collector = _collector, declarer = _declarer._collector;
        _collector = _declarer._collector = new Collector;
        scope (exit)
        {
            _collector = collector;
            _declarer._collector = declarer;
        }
        return work();
    }

    private FunctionData signatureOf(Id!FunctionDecl f)
    {
        return signatureOf(_typing.symbolTypes[SymbolId(f)]);
    }

    /// What `c` takes. A nested def's parameters are read from what's written, since a call can
    /// come before its body has been checked, and so its result is left out.
    private FunctionData signatureOf(Candidate c)
    {
        if (c.func.isValid) return signatureOf(c.func);
        auto params = lambdaOf(c.local).params;
        auto mutables = params.map!(p => p.mutable).array;
        // Stored empty when none is, as in a function type.
        return FunctionData(params.map!(p => quietlyResolved(p.type)).array.idup, Type.init,
            mutables.canFind(true) ? mutables.idup : null);
    }

    private FunctionData signatureOf(Type functionType)
    {
        return _types[functionType].match!((const FunctionData data) => data, _ => FunctionData.init);
    }

    /// What a wrong-count report says about the function called.
    private struct CalleeInfo
    {
        /// The function, when the call names one, which gives the parameters' names and the module.
        Id!FunctionDecl func;
        string spelled;
        bool hasReceiver;
        bool overloaded;
    }

    /// `repeat` takes 1 argument (value: T), but this call gives 2: the receiver and 1 in parentheses.
    /// A function that's overloaded or imported is named with its module.
    private string wrongCountMessage(const CalleeInfo info, const FunctionData signature, size_t given, Site site)
    {
        auto taken = signature.params.length;
        string count(size_t n, string none) => n == 0 ? none : "%s argument%s".format(n, n == 1 ? "" : "s");
        string name = info.spelled;
        string[] params;
        if (info.func.isValid)
        {
            auto decl = _resolutions.declarations.functions[info.func];
            auto home = _resolutions.declarations.functionModules[info.func];
            if ((info.overloaded || home != site.module_) && !name.canFind('.')) name = home ~ "." ~ name;
            foreach (i; 0 .. taken)
            {
                auto type = (signature.isMutable(i) ? "mutable " : "") ~ _types.describe(signature.params[i]);
                params ~= i < decl.params.length && !decl.params[i].takenApart ? decl.params[i].name ~ ": " ~ type : type;
            }
        }
        else
        {
            foreach (i; 0 .. taken) params ~= _types.describe(signature.params[i]);
        }
        auto message = "`%s` takes %s%s, but this call gives %s".format(name, count(taken, "no arguments"),
            taken == 0 ? "" : " (" ~ params.join(", ") ~ ")", count(given, "none"));
        if (info.hasReceiver && given > 0)
        {
            message ~= ": the receiver %s".format(given == 1 ? "alone" : "and %s in parentheses".format(given - 1));
        }
        return message;
    }

    /// `f(Int, String)`, or `lib.f<T: Json>(mutable T)` for a function of another module.
    private string overloadLabel(Id!FunctionDecl f, bool qualified = false)
    {
        auto decl = _resolutions.declarations.functions[f];
        auto signature = signatureOf(f);
        auto params = signature.params.length.iota
            .map!(i => (signature.isMutable(i) ? "mutable " : "") ~ _types.describe(signature.params[i])).join(", ");
        string bounded(const TypeParam p)
        {
            auto bounds = _typing.bounds.get(p.id, null).filter!(b => b.valid).map!(b => _declarer.describe(b)).array;
            return bounds.length == 0 ? p.name : p.name ~ ": " ~ bounds.join(" & ");
        }
        auto typeParams = decl.typeParams.length == 0 ? "" : "<" ~ decl.typeParams.map!(p => bounded(p)).join(", ") ~ ">";
        auto owner = qualified ? _resolutions.declarations.functionModules[f] ~ "." : "";
        return owner ~ decl.name ~ typeParams ~ "(" ~ params ~ ")";
    }

    private string overloadLabel(Candidate c, bool qualified = false)
    {
        return c.func.isValid ? overloadLabel(c.func, qualified) : localLabel(c.local);
    }

    /// A call with one candidate that takes its number of arguments is checked against that one
    /// alone, so when that one is imported, the first error about the call itself, since there
    /// were `reported`, says which others there are.
    private void noteOtherCounts(size_t reported, const CallExpr call, const Candidates candidates)
    {
        if (_collector.diagnostics.length == reported) return;
        const(Id!FunctionDecl)[] all;
        foreach (f; candidates.groups.joiner) if (!all.canFind(f)) all ~= f;
        auto others = all.filter!(f => signatureOf(f).params.length != call.args.length).array;
        if (others.length == 0 || others.length + 1 != all.length) return;
        // The module's own function is the one that was meant.
        if (candidates.groups[0].any!(f => signatureOf(f).params.length == call.args.length)) return;
        auto across = acrossModules(all);
        string counted(Id!FunctionDecl f)
        {
            auto params = signatureOf(f).params.length;
            return "`%s`, which takes %s argument%s".format(overloadLabel(f, across), params, params == 1 ? "" : "s");
        }
        bool aboutCall(const Diagnostic d)
        {
            return d.span == call.callee.span;
        }
        _collector.amendFirstErrorSince(reported, "there's also %-(%s, and %)".format(others.map!(f => counted(f))), &aboutCall);
    }

    private void reportNoOverload(Span span, string spelled, const(Trial[])[] groups)
    {
        string[] lines;
        foreach (g, group; groups)
        {
            foreach (trial; group) lines ~= "%s %s".format(overloadLabel(trial.candidate, g > 0), trial.problem);
        }
        _collector.reportError(DiagnosticCode.NoMatchingOverload, span,
            "No `%s` takes these arguments:\n    %-(%s\n    %)".format(spelled, lines));
    }


    /// Gives each argument of a call that couldn't be chosen a type, without reporting it again.
    private Fitted typeUnchosen(const CallExpr call, const(Type)[] typed, BodyContext ctx)
    {
        Fitted all;
        foreach (i, arg; call.args)
        {
            if (typed[i] == Type.init) all = all.and(checkArgument(arg, _types.error, ctx));
        }
        return all;
    }

    private const(Lambda) lambdaOf(Id!VarDecl local)
    {
        return _resolutions.declarations.locals[local].value.kind.match!((const Lambda l) => l, _ => Lambda.init);
    }

    /// The parameters of the nested `def` `local` as written, which are known before its result is.
    private string localLabel(Id!VarDecl local)
    {
        auto decl = _resolutions.declarations.locals[local];
        auto params = lambdaOf(local).params
            .map!(p => (p.mutable ? "mutable " : "") ~ _types.describe(quietlyResolved(p.type))).join(", ");
        return "%s(%s)".format(decl.name, params);
    }

    /// An overloaded function used as a value, chosen by the function type it's expected to be.
    private Type overloadedValue(const Expr name, const Candidates candidates, Type expected, Site site)
    {
        auto spelled = spelling(name);
        auto groups = candidates.all;
        if (expected == _types.error) return _types.error;
        if (expected == Type.init || !_types.isFunction(expected))
        {
            // The nearest group comes first, as for a call.
            if (groups[0].length == 1)
            {
                _typing.chosenSymbols[name.id] = groups[0][0].symbol;
                return namedValue(name, groups[0][0].symbol, expected, site);
            }
            reportOverloadedValue(name);
            return _types.error;
        }

        Trial[][] matching;
        foreach (group; groups)
        {
            matching ~= group.filter!(c => valueFits(c, typeArgsOf(name), expected, site)).map!(c => Trial(c)).array;
        }
        auto fits = ranked(matching, Misfit.none);
        const(Trial)[] unbeaten;
        auto chosen = best(fits, unbeaten);
        if (!chosen.isValid)
        {
            auto across = acrossModules(groups.joiner.map!(c => c.func));
            auto all = groups.joiner.map!(c => "`" ~ overloadLabel(c, across) ~ "`").array;
            _collector.reportError(fits.length == 0 ? DiagnosticCode.NoMatchingOverload : DiagnosticCode.AmbiguousOverload,
                name.span, "%s `%s` is a `%s`; there are %s".format(fits.length == 0 ? "No" : "More than one", spelled,
                    _types.describe(expected), all.join(", ")));
            return _types.error;
        }
        _typing.chosenSymbols[name.id] = chosen.symbol;
        return namedValue(name, chosen.symbol, expected, site);
    }

    /// Whether `c`, given the type arguments `written`, can be a value of `expected`.
    private bool valueFits(Candidate c, const(TypeExpr)[] written, Type expected, Site site)
    {
        // A nested def isn't generic, and its type is known once its body has been checked.
        if (c.local.isValid) return written.length == 0 && _typing.symbolTypes.get(c.symbol, Type.init) == expected;
        auto f = c.func;
        auto params = _resolutions.typeParamsOf(f);
        settleResult(f, false);
        auto type = _typing.symbolTypes[SymbolId(f)];
        if (written.length > 0 && written.length != _resolutions.declarations.functions[f].typeParams.length) return false;
        Substitution bound;
        foreach (i, w; written) bound[params[i].id] = quietlyResolved(w);
        bindParams(type, expected, params, bound);
        _trials++;
        auto conformance = conformanceOf(f, bound, site);
        _trials--;
        if (params.any!(p => p.id !in bound) || !conformance.holds) return false;
        return _types.substitute(type, bound) == expected;
    }

    private void reportOverloadedValue(const Expr name)
    {
        auto spelled = spelling(name);
        // One whose result is being worked out, or a nested def whose body hasn't been checked, has
        // no type to show yet.
        auto known = (name.id in _resolutions.overloads).all.joiner.filter!((c) {
            if (c.local.isValid) return (c.symbol in _typing.symbolTypes) !is null;
            settleResult(c.func, false);
            return _resultStates.get(c.func, ResultState.settled) == ResultState.settled;
        });
        _collector.reportError(DiagnosticCode.AmbiguousOverload, name.span,
            "`%s` is overloaded, so as a value it needs a function type to choose by%s".format(spelled, known.empty
                ? "" : ", as in `val f: %s = %s`".format(_types.describe(_typing.symbolTypes[known.front.symbol]), spelled)));
    }

    /// Reports two functions of one name in `mod` that take the same parameters, and two tests of one
    /// name in it or in it and the module `part` it's the companion test file of, and notes which
    /// functions are overloaded.
    private void checkOverloads(const Module mod, const(Module)* part)
    {
        Id!FunctionDecl[][string] seen;
        if (part !is null) foreach (decl; part.declarations) decl.kind.match!(
            (const FunctionDecl f) { if (f.testName !is null) seen[f.name] ~= f.id; }, (_) {});
        foreach (decl; mod.declarations)
        {
            decl.kind.match!(
                (const FunctionDecl f) {
                    // A second `main` is reported by name resolution.
                    if (f.name == "main") return;
                    auto earlier = seen.get(f.name, null);
                    seen[f.name] ~= f.id;
                    if (earlier.length == 0) return;
                    _typing.overloaded[f.id] = true;
                    foreach (e; earlier) _typing.overloaded[e] = true;
                    foreach (e; earlier)
                    {
                        if (reportDuplicateOverload(e, f)) break;
                    }
                },
                (_) {},
            );
        }
    }

    /// Reports each native that binds a C symbol another native, in any module, binds with a signature
    /// C passes differently under any supported convention, at the later one, since a C function has
    /// one signature. Each is compared with the first to bind the symbol, which is the one in the
    /// standard library if there is one, then in another package, then in the package being built,
    /// and within these by module name, so the error is in the code the user can change. A pair is
    /// checked whether or not the program reaches them. Two of one name in a module are
    /// `DuplicateOverload`'s.
    private void checkNativeSymbols(R)(R modules, const Program program)
    {
        struct Binding
        {
            string module_, name;
            bool standard;
            Id!FunctionDecl id;
            Span span;
            CallDescription[] calls;
            bool never;
        }

        enum standardPackageName = "std";
        auto entryPackage = program.packageOf.get(program.entryModule, null);
        uint ownership(const Module mod)
        {
            auto package_ = program.packageOf.get(mod.name, null);
            if (isInLang(mod.name) || package_ == standardPackageName) return 0;
            return package_ == entryPackage ? 2 : 1;
        }

        auto listed = modules.array;
        auto order = listed.length.iota.array.sort!((a, b) => ownership(listed[a]) != ownership(listed[b])
            ? ownership(listed[a]) < ownership(listed[b]) : listed[a].name < listed[b].name);
        Binding[string] bound;
        foreach (i; order)
        {
            auto mod = listed[i];
            foreach (decl; mod.declarations)
            {
                decl.kind.match!(
                    (const FunctionDecl f) {
                        if (f.kind != FunctionKind.native) return;
                        auto signature = signatureOf(f.id);
                        bool[Type] visiting;
                        if (!signature.params.all!(p => crossesIntoC(p, false, visiting)) || !crossesIntoC(signature.ret, true, visiting)) return;
                        bool structure(Type t) => _declarer.isStructureType(t);
                        const(Type)[] fields(Type t) => _types[t].match!(
                            (const NominalData n) => _typing.fields[n.decl].map!(x => x.type).array,
                            (_) => (const(Type)[]).init);
                        auto paramTypes = signature.params.map!(p => cTypeOf(_types, p, &structure, &fields)).array;
                        auto resultType = cTypeOf(_types, signature.ret, &structure, &fields);
                        CallDescription[] calls;
                        foreach (convention; [EnumMembers!Convention]) calls ~= describeCall(paramTypes, resultType, convention);
                        auto binding = Binding(mod.name, f.name, ownership(mod) == 0, f.id, f.nameSpan, calls, signature.ret == _types.never);
                        auto first = f.symbol in bound;
                        if (first is null)
                        {
                            bound[f.symbol] = binding;
                            return;
                        }
                        if (first.module_ == mod.name && first.name == f.name) return;
                        if (calls.length.iota.all!(i => crossesAlike(first.calls[i], first.never, calls[i], binding.never))) return;
                        auto place = first.standard || program.sources is null || !program.sources.has(first.span.file) ? ""
                            : " at %s(%s)".format(first.span.file, program.sources.locate(first.span).line);
                        _collector.reportError(DiagnosticCode.NativeSymbolMismatch, f.nameSpan,
                            ("`%s` binds the C symbol `%s` as `%s`, but `%s.%s`%s binds it as `%s`, which C passes differently "
                                ~ "on some platform; a symbol has one signature, so give one of them another with `native(\"...\")`").format(
                                f.name, f.symbol, _types.describe(_typing.symbolTypes[SymbolId(f.id)]), first.module_, first.name, place,
                                _types.describe(_typing.symbolTypes[SymbolId(first.id)])));
                    },
                    (_) {},
                );
            }
        }
    }

    /// Whether `type` has a C equivalent as a native's parameter or, if `isReturn`, result, or a
    /// structure's field: what `requireNativeType` reports otherwise, and a structure holding itself.
    private bool crossesIntoC(Type type, bool isReturn, ref bool[Type] visiting)
    {
        if (_types.isInteger(type) || type == _types.float_ || type == _types.float32 || type == _types.bool_) return true;
        if (isReturn && (type == _types.unit || type == _types.never)) return true;
        if (_declarer.isHandleType(type) || (_types.isOption(type) && _declarer.isHandleType(_types.optionInner(type)))) return true;
        if (!_declarer.isStructureType(type) || type in visiting) return false;
        visiting[type] = true;
        scope (exit) visiting.remove(type);
        return _types[type].match!(
            (const NominalData n) => n.args.length == 0 && _typing.fields[n.decl].all!(f => crossesIntoC(f.type, false, visiting)),
            (_) => false,
        );
    }

    /// Reports each function the module `m` forwards that takes the same parameters as one of its
    /// own, or as one an earlier forward listing the name brings when this one lists it too, since
    /// its importers choose among them all as one module's. Other forwards clash at a call.
    private void checkForwardedOverloads(string m)
    {
        auto forwarded = m in _resolutions.forwards;
        if (forwarded is null) return;
        foreach (name; (*forwarded).keys.sort)
        {
            // Works out what it exports, which reports a cycle of forwards that doesn't settle.
            exportedFunctions(m, name);
            auto own = _resolutions.publicFunctions(m, name);
            Id!FunctionDecl[] listed;
            foreach (forward; (*forwarded)[name])
            {
                auto brought = _resolutions.publicFunctions(forward.origin, name);
                if (!forward.listed) continue;
                reportForwardedDuplicate(m, own ~ listed, brought, forward);
                listed ~= brought;
            }
        }
    }

    /// Reports each function an import or forward lists that takes the same parameters as one of
    /// the module's own, and each one an import lists that does what one an earlier listing brings
    /// does, since the module asked for both. Two forwards that do are reported with what it forwards.
    private void checkListedOverloads(string m)
    {
        const(ListedImport)[] earlier;
        foreach (listing; _resolutions.listedImports.get(m, null))
        {
            auto brought = exportedFunctions(listing.target, listing.name);
            scope (exit) earlier ~= listing;
            if (brought.length == 0) continue;
            string clash;
            // A forward's against the module's public functions was reported with what it forwards.
            foreach (own; _resolutions.moduleScopes[m].functionsNamed(listing.name))
            {
                if (listing.forward && !_resolutions.declarations.functions[own].isPrivate) continue;
                if (brought.any!(f => sameOverload(own, f))) clash = "this module's `%s`".format(overloadLabel(own));
                if (clash !is null) break;
            }
            foreach (other; earlier.filter!(e => e.name == listing.name && e.target != listing.target && !(e.forward && listing.forward)))
            {
                if (clash !is null) break;
                foreach (f; exportedFunctions(other.target, listing.name))
                {
                    if (brought.canFind!(g => g != f && sameOverload(f, g))) clash = "`%s`, listed too,".format(overloadLabel(f, true));
                    if (clash !is null) break;
                }
            }
            if (clash is null) continue;
            _collector.reportError(DiagnosticCode.DuplicateOverload, listing.span,
                "`%s` from `%s` can't be listed: %s takes the same parameter types".format(listing.name, listing.target, clash));
        }
    }

    private void reportForwardedDuplicate(string m, const(Id!FunctionDecl)[] seen, const(Id!FunctionDecl)[] brought, Forward forward)
    {
        foreach (later; brought)
        {
            foreach (earlier; seen)
            {
                if (!sameParameters(earlier, later)) continue;
                auto home = _resolutions.declarations.functionModules[earlier];
                _collector.reportError(DiagnosticCode.DuplicateOverload, forward.span,
                    ("`%s` can't be forwarded: %s takes the same parameter types, so a module importing this one "
                        ~ "couldn't choose between them%s").format(overloadLabel(later, true),
                            home == m ? "this module's `" ~ overloadLabel(earlier) ~ "`" : "`" ~ overloadLabel(earlier, true)
                                ~ "`, forwarded too,",
                            _resolutions.boundFunctions.get(earlier, null).length + _resolutions.boundFunctions.get(later, null).length == 0
                                ? "" : ", whatever their bounds"));
                return;
            }
        }
    }

    /// Reports `later` if it can't be told apart from `earlier`, an overload declared before it.
    private bool reportDuplicateOverload(Id!FunctionDecl earlier, const FunctionDecl later)
    {
        auto first = _resolutions.declarations.functions[earlier];
        string problem;
        if (later.testName !is null)
        {
            _collector.reportError(DiagnosticCode.DuplicateDeclaration, later.nameSpan,
                "There's already a test named \"%s\" in this module".format(later.testName));
            return true;
        }
        if (first.kind == FunctionKind.native && later.kind == FunctionKind.native && first.symbol == later.symbol)
        {
            problem = "`%s` already binds the C symbol `" ~ later.symbol ~ "`; give this one another with `native(\"...\")`";
        }
        else if (sameParameters(earlier, later.id))
        {
            problem = sameParametersProblem(Candidate(earlier), first.name)
                ~ (_resolutions.boundFunctions.get(earlier, null).length + _resolutions.boundFunctions.get(later.id, null).length == 0
                    ? "" : ", whatever their bounds");
            _sameAsEarlier[SymbolId(later.id)] = true;
        }
        if (problem is null) return false;
        _collector.reportError(DiagnosticCode.DuplicateOverload, later.nameSpan, problem.format(later.name));
        return true;
    }

    /// What's wrong with an overload of `name` that takes the same parameters as `earlier`, with
    /// a `%s` for the name.
    private string sameParametersProblem(Candidate earlier, string name)
    {
        return "`%s` already takes `" ~ overloadLabel(earlier)[name.length .. $] ~ "`; overloads need different parameter types";
    }

    /// Whether `a` and `b` take the same parameter types, apart from what they name their type
    /// parameters; one `mutable` where the other isn't makes them different.
    private bool sameParameters(Id!FunctionDecl a, Id!FunctionDecl b)
    {
        return sameParameters(Candidate(a), Candidate(b));
    }

    private bool sameParameters(Candidate a, Candidate b)
    {
        Id!TypeParam[Id!TypeParam] renamed;
        return sameParameters(a, b, renamed);
    }

    /// Leaves in `renamed` which of `b`'s type parameters each of `a`'s is.
    private bool sameParameters(Candidate a, Candidate b, ref Id!TypeParam[Id!TypeParam] renamed)
    {
        auto aParams = signatureOf(a).params;
        auto bParams = signatureOf(b).params;
        if (aParams.length != bParams.length || signatureOf(a).mutables != signatureOf(b).mutables) return false;
        auto aTypeParams = typeParamsOf(a);
        auto bTypeParams = typeParamsOf(b);
        return aParams.length.iota.all!(i => sameUpToRenaming(aParams[i], bParams[i], aTypeParams, bTypeParams, renamed));
    }

    private bool sameUpToRenaming(Type a, Type b, const(TypeParam)[] aParams, const(TypeParam)[] bParams,
        ref Id!TypeParam[Id!TypeParam] renamed)
    {
        if (a == b) return true;
        bool same(Type x, Type y) => sameUpToRenaming(x, y, aParams, bParams, renamed);
        bool allSame(const(Type)[] xs, const(Type)[] ys) => xs.length == ys.length && xs.length.iota.all!(i => same(xs[i], ys[i]));
        auto other = _types[b];
        return _types[a].match!(
            (const TypeParamData p) => other.match!(
                (const TypeParamData q) {
                    if (!aParams.canFind!(t => t.id == p.param) || !bParams.canFind!(t => t.id == q.param)) return false;
                    if (auto existing = p.param in renamed) return *existing == q.param;
                    if (renamed.byValue.canFind(q.param)) return false;
                    renamed[p.param] = q.param;
                    return true;
                },
                _ => false,
            ),
            (const OptionData o) => _types.isOption(b) && same(o.inner, _types.optionInner(b)),
            (const ErrorUnionData u) => _types.isErrorUnion(b) && same(u.success, _types.successOf(b)) && same(u.error, _types.errorOf(b)),
            (const ErrorListData l) => _types.isErrorList(b) && allSame(l.members, _types.listed(b)),
            (const ArrayData x) => _types.isArray(b) && same(x.element, _types.arrayElement(b)),
            (const TupleData t) => _types.isTuple(b) && allSame(t.elements, _types.tupleElements(b)),
            (const FunctionData f) => other.match!(
                (const FunctionData g) => f.mutables == g.mutables && allSame(f.params, g.params) && same(f.ret, g.ret),
                _ => false,
            ),
            (const NominalData n) => other.match!(
                (const NominalData m) => n.decl == m.decl && allSame(n.args, m.args),
                _ => false,
            ),
            _ => false,
        );
    }

    /// How many bounds deep a search for a conformance goes before it's given up, which only a
    /// search that keeps reaching larger types gets to.
    private enum boundDepthLimit = 32;

    /// A type that has to satisfy an interface, while that's being looked into.
    private struct Goal
    {
        Id!InterfaceDecl decl;
        Type self;
        const(Type)[] args;
    }

    /// What a search for conformances found.
    private struct Conformance
    {
        /// The function found for each function the bounds declare. One whose bound wasn't looked
        /// into, because its type is unknown or already an error, has no `func`.
        Witness[] witnesses;
        /// Why the first bound that doesn't hold doesn't, worded to follow the function's name, or null.
        string failure;
        /// The type parameter whose bound doesn't hold, when that's the failure, and where in
        /// `failure` the type it's bound to is named.
        Id!TypeParam failedParam;
        size_t afterType;
        /// Whether it failed by going too deep.
        bool tooDeep;
        /// Whether a bound is still undecided: its type isn't known, or more than one function
        /// could say what a type argument of its interface is.
        bool pending;
        /// Whether it failed because more than one function fits as well as the best.
        bool ambiguous;

        bool holds() const => failure is null && !pending;
    }

    /// Keeps each conformance `modules` declare in `Typing.conformances`, before any body is
    /// checked, since a bound anywhere is looked up there. What a conformance's functions are is
    /// found once something needs it, and for every conformance before bodies are checked.
    private void declareConformances(R)(R modules)
    {
        foreach (mod; modules)
        {
            foreach (decl; mod.declarations)
            {
                decl.kind.match!(
                    (const ConformDecl c) {
                        auto holder = _resolutions.conformances[c.id];
                        auto self = _declarer.resolveType(c.type);
                        // Name resolution reported a type it couldn't resolve, and a type parameter alone
                        // outside the interface's module.
                        if (_types.mentionsError(self)) return;
                        bool declaredHere(const TypeExpr written)
                        {
                            auto bound = _declarer.resolveBound(written);
                            if (!bound.valid) return false;
                            auto local = _resolutions.moduleScopes[mod.name].resolveLocalType(
                                _resolutions.declarations.interfaces[bound.decl].name);
                            return local !is null && (*local).match!((const Id!InterfaceDecl d) => d == bound.decl, _ => false);
                        }
                        if (_types.isParameter(self) && !c.interfaces.all!(written => declaredHere(written))) return;
                        if (!decidesParameters(holder, self)) return;
                        foreach (written; c.interfaces)
                        {
                            auto bound = _declarer.resolveBound(written);
                            if (!bound.valid || bound.args.any!(a => _types.mentionsError(a))) continue;
                            auto entries = &_typing.conformances.require(bound.decl, null);
                            _entries ~= Entry(bound.decl, entries.length);
                            *entries ~= Conforming(c.id, bound, self, null, holder, mod.name, written.span);
                        }
                    },
                    (_) {},
                );
            }
        }
    }

    /// Whether each type parameter of `holder` that `self` doesn't mention is decided by
    /// a `when` bound on one that is decided, reporting each that isn't: it has to be in an
    /// argument of the bound's interface that only the interface's results mention, as `T` is in
    /// `S: Range<T>`.
    private bool decidesParameters(Id!FunctionDecl holder, Type self)
    {
        auto params = _resolutions.typeParamsOf(holder);
        bool[Id!TypeParam] known;
        foreach (param; params) if (_types.mentionsParameter(self, param.id)) known[param.id] = true;
        for (auto progress = true; progress;)
        {
            progress = false;
            foreach (param; params)
            {
                if (param.id in known) continue;
                auto fixed = params.any!(p => (p.id in known) !is null && _typing.bounds.get(p.id, null).any!(b => b.valid
                    && resultOnlyParameters(b.decl).any!(i => _types.mentionsParameter(b.args[i], param.id))));
                if (fixed) known[param.id] = progress = true;
            }
        }
        auto decided = true;
        foreach (param; params)
        {
            if (param.id in known) continue;
            _collector.reportError(DiagnosticCode.UndecidedConformParameter, param.span,
                ("`%s` isn't in the conforming type, and no `when` bound decides it; it has to be an argument of a bound's interface "
                    ~ "that only the interface's results mention, as `T` is in `S: Range<T>`").format(param.name));
            decided = false;
        }
        return decided;
    }

    /// The positions of the type parameters of `decl` that only results of its functions mention.
    private size_t[] resultOnlyParameters(Id!InterfaceDecl decl)
    {
        auto inArguments = argumentParameters(decl);
        return _resolutions.declarations.interfaces[decl].typeParams.length.iota.filter!(i => !inArguments.canFind(i)).array;
    }

    /// A goal on types with no type parameters, as `_lookups` keeps it.
    private struct Looked
    {
        Id!InterfaceDecl decl;
        Type self;
        immutable(Type)[] args;
    }

    /// A conformance in `Typing.conformances`: the `index`th of those to `decl`.
    private struct Entry
    {
        Id!InterfaceDecl decl;
        size_t index;
    }

    /// Finds the functions that make `entry`'s type satisfy its interface, as calls where it's
    /// declared would find them, with the bounds its `when` gives its type parameters,
    /// reporting it when they aren't found. Whether they are.
    private bool findConformance(Entry entry)
    {
        if (auto state = entry in _conformanceStates) return *state == ResultState.settled;
        _conformanceStates[entry] = ResultState.working;
        auto conforming = &_typing.conformances[entry.decl][entry.index];
        Substitution none;
        auto found = satisfy(Goal(conforming.bound.decl, conforming.self, conforming.bound.args), null, none,
            Site(conforming.module_, conforming.holder), null);
        conforming = &_typing.conformances[entry.decl][entry.index];
        if (!found.holds || entry in _cycledConformances)
        {
            if (entry !in _cycledConformances) _collector.reportError(found.tooDeep ? DiagnosticCode.BoundSearchTooDeep : DiagnosticCode.UnmetConformance, conforming.span,
                "`%s` can't be %s: %s".format(_types.describe(conforming.self), withArticle(_declarer.describe(conforming.bound)),
                    found.failure is null ? "more than one function could say what its type arguments are" : found.failure));
            _conformanceStates[entry] = ResultState.waiting;
            return false;
        }
        conforming.witnesses = found.witnesses;
        _conformanceStates[entry] = ResultState.settled;
        return true;
    }

    /// Reports, once, that finding `entry`'s functions led through a body whose result is worked
    /// out to a use of `entry` itself.
    private void reportConformanceCycle(Entry entry)
    {
        if (entry in _cycledConformances) return;
        _cycledConformances[entry] = true;
        auto conforming = _typing.conformances[entry.decl][entry.index];
        // It's found once, whatever check came upon it, so it stands if that check is taken back.
        apart(() {
            _collector.reportError(DiagnosticCode.UnmetConformance, conforming.span,
                ("`%s` can't be %s: a function it would use works out its result type from its body, which needs this "
                    ~ "conformance already; write that function's result type").format(_types.describe(conforming.self),
                    withArticle(_declarer.describe(conforming.bound))));
        });
    }

    /// Checks, once every body has been, that each conformance has one for what its interface
    /// requires, and that no two can apply to the same type and interface.
    private void checkConformances()
    {
        Conforming of(Entry e) => _typing.conformances[e.decl][e.index];
        foreach (entry; _entries) checkRequired(of(entry));
        foreach (entry; _entries)
        {
            foreach (earlier; 0 .. entry.index)
            {
                if (reportOverlap(of(Entry(entry.decl, earlier)), of(entry))) break;
            }
        }
    }

    /// Reports `entry` when its interface requires one that no conformance gives its type.
    private void checkRequired(const Conforming entry)
    {
        auto substitution = _declarer.substitutionOf(entry.bound, entry.self);
        foreach (required; _typing.requires.get(entry.bound.decl, null))
        {
            if (!required.valid) continue;
            auto wanted = Bound(required.decl, required.args.map!(a => _types.substitute(a, substitution)).array);
            Substitution none;
            if (lookUp(Goal(wanted.decl, entry.self, wanted.args), null, none, Site(entry.module_, entry.holder), 0).holds) continue;
            _collector.reportError(DiagnosticCode.MissingRequiredConformance, entry.span,
                "`%s` requires %s, and no conformance makes `%s` one; declare it too, on this line or another"
                    .format(_declarer.describe(entry.bound), withArticle(_declarer.describe(wanted)), _types.describe(entry.self)));
        }
    }

    /// What makes `goal.self` satisfy `goal`'s interface, looked up among the conformances, as
    /// `site` sees it: a type parameter of the function there satisfies what its bounds say, and
    /// is given the functions they supply. Otherwise it's the conformance whose type `goal.self`
    /// is an instance of, when its `when` bounds hold in turn, with its functions for that type.
    /// An argument of the interface that mentions one of `open` that isn't in `bound` yet is
    /// what the conformance says it is. `depth` is how many conformances' `when` bounds this is
    /// inside.
    private Conformance lookUp(const Goal goal, const(TypeParam)[] open, ref Substitution bound, Site site, size_t depth)
    {
        Conformance result;
        if (depth >= boundDepthLimit)
        {
            result.tooDeep = true;
            result.failure = "needs more than %s conformances in turn".format(boundDepthLimit);
            return result;
        }
        // A goal on types that mention no type parameter has one answer, wherever it's asked.
        auto concrete = !_types.mentionsParameter(goal.self) && !goal.args.any!(a => _types.mentionsParameter(a));
        auto key = Looked(goal.decl, goal.self, goal.args.idup);
        if (concrete)
        {
            if (auto known = key in _lookups) return *known;
        }
        auto unbound = open.filter!(p => p.id !in bound).array;
        // What the interface's arguments say about the open parameters, once one is chosen.
        bool matchArguments(const(Type)[] declared, ref Substitution into, const(TypeParam)[] params, ref Substitution opened)
        {
            foreach (i, arg; goal.args)
            {
                if (mentionsAny(arg, unbound)) continue;
                bindArgument(declared[i], arg, params, into);
                if (_types.substitute(declared[i], into) != arg) return false;
            }
            foreach (i, arg; goal.args)
            {
                if (!mentionsAny(arg, unbound)) continue;
                auto given = _types.substitute(declared[i], into);
                bindArgument(arg, given, unbound, opened);
                // Binding goes by shape, so what it leaves has to be the same type.
                auto now = _types.substitute(arg, opened);
                if (!mentionsAny(now, unbound.filter!(p => p.id !in opened).array) && !mentionsAny(given, params) && now != given)
                {
                    return false;
                }
            }
            return true;
        }

        // With an argument of the interface still unknown, two that fit leave it undecided.
        auto unknown = goal.args.any!(a => mentionsAny(a, unbound));
        auto param = _types[goal.self].match!((const TypeParamData p) => p.param, _ => Id!TypeParam.init);
        if (param.isValid)
        {
            auto owner = site.function_;
            if (!owner.isValid || !_resolutions.typeParamsOf(owner).canFind!(p => p.id == param))
            {
                result.failure = "nothing here says what it can do";
                return result;
            }
            // Its own bounds, then what each `if type` around the site asks of it.
            static struct Given { Bound bound; size_t index; Id!Expr test; }
            Given[] givens;
            foreach (k, b; _typing.bounds.get(param, null)) givens ~= Given(b, k);
            foreach (test; _activeTests)
            {
                auto asked = _resolutions.tests[test];
                if (asked.owner != owner || asked.param != param) continue;
                foreach (k, b; _typing.testBounds.get(test, null)) givens ~= Given(b, k, test);
            }
            Given[] fitting;
            Substitution chosen;
            foreach (given; givens)
            {
                if (!given.bound.valid || given.bound.decl != goal.decl) continue;
                Substitution none;
                auto opened = bound.dup;
                if (!matchArguments(given.bound.args, none, null, opened)) continue;
                if (fitting.length == 0) chosen = opened;
                // The same bound from a test supplies nothing more.
                if (fitting.canFind!(f => f.bound == given.bound)) continue;
                fitting ~= given;
            }
            // A conformance for every type that meets a bound can still say so, from what its `when` asks.
            if (fitting.length == 0 && _typing.conformances.get(goal.decl, null).any!(e => _types.isParameter(e.self))) goto declared;
            if (fitting.length == 0)
            {
                string[] others;
                foreach (g; givens.filter!(g => g.bound.valid && g.bound.decl == goal.decl))
                {
                    auto described = withArticle(_declarer.describe(g.bound));
                    if (!others.canFind(described)) others ~= described;
                }
                result.failure = others.length > 0 ? "its bounds make it %-(%s and %) instead".format(others)
                    : "nothing `%s` is bounded by says it is".format(_types.describe(goal.self));
                return result;
            }
            if (fitting.length > 1 && unknown)
            {
                result.pending = true;
                return result;
            }
            bound = chosen;
            auto from = fitting[0];
            foreach (f; from.test.isValid ? _resolutions.tests[from.test].functions : _resolutions.boundFunctions.get(owner, null))
            {
                auto requirement = _resolutions.requirements[f];
                if (requirement.param == param && requirement.bound == from.index) result.witnesses ~= Witness(f);
            }
            return result;
        }

    declared:
        // What the type's conformances make it, where they don't make it what's asked. One for the
        // type itself comes before one for every type that meets a bound, which can't apply as well.
        string[] instead;
        size_t[] fitting;
        Substitution[] bindings;
        auto entries = _typing.conformances.get(goal.decl, null);
        auto order = entries.length.iota.filter!(i => !_types.isParameter(entries[i].self)).array
            ~ entries.length.iota.filter!(i => _types.isParameter(entries[i].self)).array;
        foreach (i; order)
        {
            auto entry = entries[i];
            auto params = _resolutions.typeParamsOf(entry.holder);
            Substitution s;
            bindParams(entry.self, goal.self, params, s, true);
            if (_types.substitute(entry.self, s) != goal.self) continue;
            if (!coversWithNever(_typing, _types, entry.self, s)) continue;
            // A parameter that only a `when` bound decides is known once that bound is solved.
            foreach (k, arg; goal.args)
            {
                if (!mentionsAny(arg, unbound)) bindArgument(entry.bound.args[k], arg, params, s);
            }
            auto differs = goal.args.length.iota.any!(k => !mentionsAny(goal.args[k], unbound)
                && !mentionsAny(_types.substitute(entry.bound.args[k], s), params) && _types.substitute(entry.bound.args[k], s) != goal.args[k]);
            if (differs)
            {
                instead ~= withArticle(_declarer.describe(Bound(goal.decl, entry.bound.args.map!(a => _types.substitute(a, s)).array)));
                continue;
            }
            // One for the type itself is the only one that can apply to it.
            if (_types.isParameter(entry.self) && fitting.length > 0) continue;
            fitting ~= i;
            bindings ~= s;
        }
        if (fitting.length > 1 && unknown)
        {
            result.pending = true;
            return result;
        }
        if (fitting.length > 0)
        {
            auto i = fitting[0];
            auto entry = _typing.conformances[goal.decl][i];
            auto params = _resolutions.typeParamsOf(entry.holder);
            auto s = bindings[0];
            _asking ~= goal;
            auto when = conformanceOf(entry.holder, s, site, depth + 1);
            _asking = _asking[0 .. $ - 1];
            if (_types.isParameter(entry.self) && !when.pending && !when.tooDeep && when.failure !is null)
            {
                // It's for the types that meet its bounds, and this isn't one of them.
                result.failure = "no conformance says so" ~ conformHint(goal, open, bound, site);
                return result;
            }
            if (when.pending || when.failure !is null || params.any!(p => p.id !in s))
            {
                result.tooDeep = when.tooDeep;
                result.failure = when.tooDeep ? when.failure : "the conformance for `%s` %s".format(_types.describe(entry.self),
                    when.failure is null ? "can't say what its type arguments are" : when.failure);
                return result;
            }
            auto opened = bound.dup;
            Substitution none;
            if (!matchArguments(entry.bound.args.map!(a => _types.substitute(a, s)).array, none, null, opened))
            {
                result.failure = "it's %s instead".format(withArticle(_declarer.describe(
                    Bound(goal.decl, entry.bound.args.map!(a => _types.substitute(a, s)).array))));
                return result;
            }
            if (!findConformance(Entry(goal.decl, i)))
            {
                if (_conformanceStates.get(Entry(goal.decl, i), ResultState.waiting) == ResultState.working)
                {
                    // Not while a declaration's search is trying functions: one that needs itself just doesn't fit.
                    if (_resultStates.byValue.canFind(ResultState.working))
                    {
                        reportConformanceCycle(Entry(goal.decl, i));
                    }
                    else
                    {
                        result.failure = "that would need `%s: %s` to hold already".format(_types.describe(goal.self),
                            _declarer.describe(Bound(goal.decl, goal.args.dup)));
                        return result;
                    }
                }
                // Its declaration was reported, and the program is never lowered, so nothing reads these.
                bound = opened;
                result.witnesses = new Witness[_resolutions.declarations.interfaces[goal.decl].functions.length];
                return result;
            }
            bound = opened;
            result.witnesses = _typing.conformances[goal.decl][i].witnesses.map!(w => given(w, s, when.witnesses, entry.holder)).array;
            if (concrete) _lookups[key] = result;
            return result;
        }
        result.failure = instead.length > 0 ? "it's %-(%s and %) instead".format(instead)
            : "no conformance says so" ~ conformHint(goal, open, bound, site);
        return result;
    }

    /// `witness`, found for a conformance, as it is for its type parameters bound by `s`: what
    /// one of `holder`'s `when` bounds supplies is what `supplied` gives for it.
    private Witness given(const Witness witness, const Substitution s, const(Witness)[] supplied, Id!FunctionDecl holder)
    {
        if (auto requirement = witness.func in _resolutions.requirements)
        {
            if (requirement.owner == holder) return cast() supplied[requirement.index];
        }
        return Witness(witness.func, witness.typeArgs.map!(t => _types.substitute(t, s)).array,
            witness.witnesses.map!(w => given(w, s, supplied, holder)).array);
    }

    /// What to add when no conformance makes `goal.self` satisfy `goal` and the functions a
    /// conformance would need are there, since then a `conform` line is all that's missing. When
    /// the function found is generic, the line is for every type it takes, with its bounds.
    private string conformHint(const Goal goal, const(TypeParam)[] open, ref Substitution bound, Site site)
    {
        // One for `Never` can't be written once two types conform, whose functions both take it.
        if (_hinting || _trials > 0 || goal.self == _types.never) return "";
        _hinting = true;
        scope (exit) _hinting = false;
        auto tried = bound.dup;
        auto found = satisfy(goal, open, tried, site, null);
        if (!found.holds) return goal.decl == rangeDecl() || goal.decl == iterableDecl() ? byIndexHint(goal.self, site) : "";
        auto args = goal.args.map!(a => _types.substitute(a, tried)).array;
        auto line = "`conform %s: %s`".format(_types.describe(goal.self), _declarer.describe(Bound(goal.decl, args)));
        if (auto general = generalConformance(goal, found.witnesses)) line = general;
        if (_resolutions.declarations.interfaces[goal.decl].functions.length == 0) return "; declare it with %s".format(line);
        return "; it has the functions, so %s is all that's missing".format(line);
    }

    /// What to add when `self` isn't a range but the standard library's `byIndex` could step it:
    /// it's an `Indexed`, or it has the `length` and `opIndex` one needs. The compiler names no
    /// module outside `lang`, so the interfaces are the ones by those names that arrays conform to.
    private string byIndexHint(Type self, Site site)
    {
        Id!InterfaceDecl named(string name)
        {
            foreach (decl; _typing.conformances.byKey)
            {
                if (_resolutions.declarations.interfaces[decl].name == name
                    && _typing.conformances[decl].any!(entry => _types.isArray(entry.self)))
                    return decl;
            }
            return Id!InterfaceDecl.init;
        }
        auto indexed = named("Indexed"), sized = named("Sized");
        if (!indexed.isValid || !sized.isValid) return "";
        auto t = TypeParam(_ids.next!TypeParam, "T", Span.init);
        auto goal = Goal(indexed, self, [_types.parameter(t.id, "T")]);
        Substitution bound;
        if (lookUp(goal, [t], bound, site, 0).holds) return "; it's an `Indexed`, so `.byIndex()` steps it";
        Substitution tried, none;
        if (!satisfy(goal, [t], tried, site, null).holds || t.id !in tried) return "";
        if (!satisfy(Goal(sized, self, []), null, none, site, null).holds) return "";
        return "; it has a `length` and an `opIndex`, so `conform %s: Sized & Indexed<%s>` lets `.byIndex()` step it"
            .format(_types.describe(self), _types.describe(tried[t.id]));
    }

    /// The `conform` line for every type the generic function `witnesses[0]` stands for takes, as
    /// in `conform<T> Box<T>: Json when T: Json`, or null when it isn't generic in that type.
    private string generalConformance(const Goal goal, const(Witness)[] witnesses)
    {
        if (witnesses.length == 0 || !witnesses[0].func.isValid) return null;
        auto func = witnesses[0].func;
        auto funcParams = _resolutions.typeParamsOf(func);
        auto interface_ = _resolutions.declarations.interfaces[goal.decl];
        auto declared = signatureOf(interface_.functions[0].id);
        auto at = declared.params.countUntil!(p => _types.mentionsParameter(p, interface_.self.id));
        auto signature = signatureOf(func);
        if (at < 0 || at >= signature.params.length || declared.params[at] != _types.parameter(interface_.self.id, "Self")) return null;
        auto pattern = signature.params[at];
        if (!mentionsAny(pattern, funcParams) || _types.isParameter(pattern)) return null;
        // One for functions that can fail isn't for one that can't where `Never` doesn't meet a bound.
        Substitution covered;
        bindParams(pattern, goal.self, funcParams, covered, true);
        if (!coversWithNever(_typing, _types, pattern, covered)) return null;
        // What the interface's parameters are for that type, read off the function's signature.
        Substitution self;
        self[interface_.self.id] = pattern;
        Substitution args;
        bindParams(_types.substitute(symbolType(SymbolId(interface_.functions[0].id)), self), symbolType(SymbolId(func)),
            interface_.typeParams, args, true);
        if (interface_.typeParams.any!(p => p.id !in args)) return null;
        string[] when;
        foreach (param; funcParams)
        {
            if (!_types.mentionsParameter(pattern, param.id)) continue;
            auto written = _resolutions.declarations.typeParams[param.id].bounds.length;
            auto bounds = _typing.bounds.get(param.id, null);
            auto shown = bounds[0 .. min(written, bounds.length)].filter!(b => b.valid).map!(b => _declarer.describe(b)).array;
            if (shown.length > 0) when ~= "%s: %-(%s & %)".format(param.name, shown);
        }
        auto bound = Bound(goal.decl, interface_.typeParams.map!(p => cast() args[p.id]).array);
        auto params = funcParams.filter!(p => _types.mentionsParameter(pattern, p.id)
            || bound.args.any!(a => _types.mentionsParameter(a, p.id))).map!(p => p.name).array;
        return "`conform<%-(%s, %)> %s: %s%s`".format(params, _types.describe(pattern), _declarer.describe(bound),
            when.length == 0 ? "" : " when %-(%s, %)".format(when));
    }

    /// Reports `later` when it and `earlier`, of the same interface, could apply to one type.
    /// Whether it did.
    private bool reportOverlap(const Conforming earlier, const Conforming later)
    {
        auto vars = (_resolutions.typeParamsOf(earlier.holder) ~ _resolutions.typeParamsOf(later.holder)).map!(p => cast() p.id).array;
        bool unify(Type a, Type b, const(Id!TypeParam)[] vars, ref Substitution s) =>
            _declarer.unify(a, b, v => vars.canFind(v), v => neverMeetsBounds(_typing, _types, v), s);
        // One for every type that meets a bound applies to another's type only if that type could meet it.
        if (_types.isParameter(earlier.self) != _types.isParameter(later.self))
        {
            auto every = _types.isParameter(earlier.self) ? earlier : later;
            auto other = _types.isParameter(earlier.self) ? later : earlier;
            auto param = _types[every.self].match!((const TypeParamData p) => p.param, _ => Id!TypeParam.init);
            foreach (needed; _typing.bounds.get(param, null))
            {
                if (!needed.valid) continue;
                auto meets = _typing.conformances.get(needed.decl, null).any!((e) {
                    Substitution trial;
                    auto all = vars ~ _resolutions.typeParamsOf(e.holder).map!(p => cast() p.id).array;
                    return unify(e.self, other.self, all, trial);
                });
                if (!meets) return false;
            }
            auto asked = _typing.bounds.get(param, null).filter!(b => b.valid)
                .map!(b => "`" ~ _resolutions.declarations.interfaces[b.decl].name ~ "`").array;
            _collector.reportError(DiagnosticCode.OverlappingConformance, other.span,
                "`%s` conforms to `%s` already, as every %s does; a type has one conformance to an interface".format(
                    _types.describe(other.self), _resolutions.declarations.interfaces[every.bound.decl].name,
                    asked.length == 0 ? "type" : asked.join(" & ")));
            return true;
        }
        Substitution s;
        if (!unify(earlier.self, later.self, vars, s)) return false;
        // A type argument of the interface that only its results mention is what the conformance
        // says, not what it's for, so it doesn't tell two apart.
        foreach (i; argumentParameters(earlier.bound.decl))
        {
            if (!unify(earlier.bound.args[i], later.bound.args[i], vars, s)) return false;
        }
        auto both = _declarer.resolved(earlier.self, s);
        auto home = _resolutions.declarations.functionModules[earlier.holder];
        auto where = home == _resolutions.declarations.functionModules[later.holder] ? "" : " in `%s`".format(home);
        auto name = _resolutions.declarations.interfaces[earlier.bound.decl].name;
        _collector.reportError(DiagnosticCode.OverlappingConformance, later.span, both == earlier.self && both == later.self
            ? "`%s` already conforms to `%s`%s; a type has one conformance to an interface".format(_types.describe(both), name, where)
            : "`%s` already conforms to `%s`%s, and this conformance would apply to `%s` too; a type has one conformance to an interface"
                .format(_types.describe(earlier.self), name, where, _types.describe(both)));
        return true;
    }

    /// The positions of the type parameters of `decl` that a parameter of one of its functions mentions.
    private size_t[] argumentParameters(Id!InterfaceDecl decl)
    {
        auto interface_ = _resolutions.declarations.interfaces[decl];
        size_t[] found;
        foreach (i, param; interface_.typeParams)
        {
            auto mentioned = interface_.functions.any!(f => signatureOf(f.id).params.any!(p => _types.mentionsParameter(p, param.id)));
            if (mentioned) found ~= i;
        }
        return found;
    }

    /// Looks up what makes the types in `bound` satisfy the bounds of `func`'s type parameters, as
    /// calls from `site` see them, among the conformances. A bound whose type isn't in `bound` yet
    /// is left pending, and one whose interface has type arguments that aren't known yet binds them
    /// from the conformance found. `depth` is how many conformances' `when` bounds this is inside.
    /// `unfinished` are the type parameters that are a `Never` because nothing that reaches them
    /// can finish. With one, the call is never made, so a `Never` satisfies any bound, and what
    /// the bound gives is a `Never` too.
    private Conformance conformanceOf(Id!FunctionDecl func, ref Substitution bound, Site site, size_t depth = 0,
        const(Id!TypeParam)[] unfinished = null)
    {
        auto params = _resolutions.typeParamsOf(func);
        if (!bound.byValue.any!(v => mentionsAny(v, params))) return conformanceOf(func, params, null, null, bound, site, depth, unfinished);

        // In a call from `func`'s own body, what `bound` says is in terms of the same type
        // parameters it binds, and the search substitutes again for the ones it finds. So the
        // search binds stand-ins for them instead, and what it finds is copied back.
        auto standIns = params.map!(p => TypeParam(_ids.next!TypeParam, p.name, p.span, cast(TypeExpr[]) p.bounds)).array;
        Substitution renaming;
        Substitution renamed;
        foreach (i, param; params)
        {
            renaming[param.id] = _types.parameter(standIns[i].id, param.name);
            if (auto known = param.id in bound) renamed[standIns[i].id] = *known;
        }
        auto result = conformanceOf(func, params, standIns, renaming, renamed, site, depth, unfinished);
        foreach (i, param; params)
        {
            if (param.id !in bound && standIns[i].id in renamed) bound[param.id] = renamed[standIns[i].id];
        }
        return result;
    }

    /// `conformanceOf`, with each of `func`'s type parameters `params` standing for the one
    /// `renaming` gives in `bound`, which are `open`; with no `renaming`, they stand for themselves.
    private Conformance conformanceOf(Id!FunctionDecl func, const(TypeParam)[] params, const(TypeParam)[] open,
        Substitution renaming, ref Substitution bound, Site site, size_t depth, const(Id!TypeParam)[] unfinished)
    {
        Conformance result;
        auto supplied = _resolutions.boundFunctions.get(func, null);
        // Every bound, with functions or without.
        auto slots = boundSlots(_resolutions, _typing, func);
        if (slots.length == 0) return result;
        if (renaming.length == 0) open = params;
        Id!TypeParam key(Id!TypeParam param)
        {
            if (auto standIn = param in renaming) return _types[*standIn].match!((const TypeParamData p) => p.param, _ => param);
            return param;
        }
        Type inTermsOfOpen(Type type) => _types.substitute(_types.substitute(type, renaming), bound);
        result.witnesses = new Witness[supplied.length];
        auto decided = new bool[slots.length];

        for (auto progress = true; progress;)
        {
            progress = false;
            foreach (i, slot; slots)
            {
                if (decided[i]) continue;
                auto self = key(slot.param) in bound;
                if (self is null) continue;
                auto declared = _typing.bounds[slot.param][slot.bound];
                // One that couldn't be resolved was reported.
                if (!declared.valid)
                {
                    decided[i] = true;
                    continue;
                }
                auto goal = Goal(declared.decl, *self, declared.args.map!(a => inTermsOfOpen(a)).array);
                // What's already an error has been reported, and anything satisfies it.
                if (_types.mentionsError(goal.self) || goal.args.any!(a => _types.mentionsError(a)))
                {
                    decided[i] = true;
                    continue;
                }
                if (unfinished.length > 0 && goal.self == _types.never)
                {
                    foreach (param; open)
                    {
                        if (param.id !in bound && goal.args.any!(a => _types.mentionsParameter(a, param.id))) bound[param.id] = _types.never;
                    }
                    decided[i] = true;
                    progress = true;
                    continue;
                }
                auto found = lookUp(goal, open, bound, site, depth);
                if (found.pending) continue;
                if (found.tooDeep) return found;
                if (found.failure !is null)
                {
                    auto wanted = Bound(goal.decl, declared.args.map!(a => inTermsOfOpen(a)).array);
                    auto hidden = _resolutions.hiddenParams.get(func, null).canFind!(p => p.id == slot.param);
                    auto named = (hidden ? "needs %2$s, and `%3$s`" : "needs `%1$s` to be %2$s, and `%3$s`")
                        .format(_resolutions.declarations.typeParams[slot.param].name, withArticle(_declarer.describe(wanted)),
                            _types.describe(goal.self));
                    result.failure = "%s isn't one: %s".format(named, found.failure);
                    result.failedParam = slot.param;
                    result.afterType = named.length;
                    result.tooDeep = found.tooDeep;
                    result.ambiguous = found.ambiguous;
                    return result;
                }
                result.witnesses[slot.start .. slot.end] = found.witnesses[];
                decided[i] = true;
                progress = true;
            }
        }
        result.pending = decided.canFind(false);
        return result;
    }

    /// Looks for the function behind each function of `goal`'s interface, which is what it is for
    /// `goal.self` to satisfy it. `open` are the type parameters `goal.args` may still mention
    /// unbound, which the functions found bind in `bound`.
    private Conformance satisfy(const Goal goal, const(TypeParam)[] open, ref Substitution bound, Site site,
        const(Goal)[] stack)
    {
        Conformance result;
        string described(const Goal g) => "`%s: %s`".format(_types.describe(g.self), _declarer.describe(Bound(g.decl, g.args.dup)));
        if (stack.canFind(goal))
        {
            result.failure = "that would need %s to hold already".format(described(goal));
            return result;
        }
        if (stack.length >= boundDepthLimit)
        {
            result.tooDeep = true;
            result.failure = "has bounds that need more than %s others in turn, each for a larger type: %-(%s, then %), and so on"
                .format(boundDepthLimit, stack[0 .. 4].map!(g => described(g)));
            return result;
        }

        foreach (function_; _resolutions.declarations.interfaces[goal.decl].functions)
        {
            auto asked = Bound(goal.decl, goal.args.map!(a => _types.substitute(a, bound)).array);
            auto wanted = _types.substitute(symbolType(SymbolId(function_.id)), _declarer.substitutionOf(asked, goal.self));
            auto found = witnessFor(function_.name, signatureOf(wanted), open, bound, site, stack ~ goal);
            if (!found.holds)
            {
                found.witnesses = null;
                return found;
            }
            result.witnesses ~= found.witnesses;
        }
        return result;
    }

    /// One function a search for a witness tried.
    private struct Attempt
    {
        Trial trial;
        /// What its type parameters stand for, as far as the known arguments and its bounds say.
        Substitution binding;
        Witness[] witnesses;
        bool tooDeep;
    }

    /// The function a call of `name` from `site`, with arguments of `wanted`'s parameter types,
    /// chooses, which has to return exactly what `wanted` does. A parameter type that mentions one
    /// of `open` that isn't in `bound` yet isn't known: it takes no part in the choice, and the
    /// function chosen says what it is, as its result says what the result is.
    private Conformance witnessFor(string name, const FunctionData wanted, const(TypeParam)[] open, ref Substitution bound,
        Site site, const(Goal)[] stack)
    {
        Conformance result;
        auto unbound = open.filter!(p => p.id !in bound).array;
        auto known = wanted.params.map!(p => !mentionsAny(p, unbound)).array;
        string arguments()
        {
            auto shown = wanted.params.length.iota.map!(i => (wanted.isMutable(i) ? "mutable " : "") ~ _types.describe(wanted.params[i]));
            return wanted.params.length == 1 ? "`%-(%s%)`".format(shown) : "`(%-(%s, %))`".format(shown);
        }

        Attempt attempt(Id!FunctionDecl f)
        {
            auto tried = Attempt(Trial(Candidate(f)));
            auto signature = signatureOf(f);
            auto params = _resolutions.typeParamsOf(f);
            if (signature.params.length != wanted.params.length)
            {
                tried.trial.fails(Misfit.arity, "takes %s argument%s".format(signature.params.length, signature.params.length == 1 ? "" : "s"));
                return tried;
            }
            foreach (i, type; wanted.params)
            {
                if (known[i]) bindParams(signature.params[i], type, params, tried.binding);
            }
            tried.trial.fits = new Fit[wanted.params.length];
            foreach (i, type; wanted.params)
            {
                if (signature.isMutable(i) != wanted.isMutable(i))
                {
                    tried.trial.fails(Misfit.mark, wanted.isMutable(i)
                        ? "doesn't take argument %s as `mutable`".format(i + 1)
                        : "takes argument %s as `mutable`".format(i + 1));
                    return tried;
                }
                tried.trial.fits[i] = Fit.asIs;
                if (!known[i]) continue;
                auto param = _types.substitute(signature.params[i], tried.binding);
                tried.trial.fits[i] = typedFit(type, param, params, wanted.isMutable(i));
                if (tried.trial.fits[i] == Fit.asIs && cannotFail(signature.params[i], type)) tried.trial.fits[i] = Fit.promoted;
                if (tried.trial.fits[i] == Fit.none)
                {
                    tried.trial.fails(Misfit.type, "takes `%s` there, not `%s`".format(_types.describe(param), _types.describe(type)));
                    return tried;
                }
            }
            auto needs = conformanceOf(f, tried.binding, site);
            // Its other bounds can say what an error is, and with nothing to it's a `Never`, which
            // has to meet its own.
            auto undecided = params.filter!(p => p.id !in tried.binding && isErrorParameter(signature, p.id)).array;
            if (needs.failure is null && undecided.length > 0)
            {
                foreach (p; undecided) tried.binding[p.id] = _types.never;
                needs = conformanceOf(f, tried.binding, site);
            }
            tried.witnesses = needs.witnesses;
            tried.tooDeep = needs.tooDeep;
            if (needs.failure !is null) tried.trial.fails(Misfit.bound, needs.tooDeep ? needs.failure : needs.failure.replace("\n", "\n    "));
            return tried;
        }

        auto candidates = candidatesFrom(site, name);
        Attempt[][] groups;
        foreach (group; candidates.all) groups ~= group.map!(c => attempt(c.func)).array;
        foreach (tried; groups.joiner)
        {
            if (!tried.tooDeep) continue;
            result.tooDeep = true;
            result.failure = tried.trial.problem;
            return result;
        }

        // What's left to say once a function is chosen: what the arguments that weren't known
        // are, and that it returns what's wanted.
        Conformance finish(Attempt best, ref Substitution into)
        {
            Conformance finished;
            auto label = overloadLabel(best.trial.candidate.func, _resolutions.declarations.functionModules[best.trial.candidate.func] != site.module_);
            settleResult(best.trial.candidate.func);
            auto signature = signatureOf(best.trial.candidate.func);
            auto params = _resolutions.typeParamsOf(best.trial.candidate.func);
            auto missing = params.filter!(p => p.id !in best.binding);
            if (!missing.empty)
            {
                finished.failure = "nothing a call of `%s` passes says what its `%s` is".format(label, missing.front.name);
                return finished;
            }
            foreach (i, type; wanted.params)
            {
                if (!known[i]) bindParams(type, _types.substitute(signature.params[i], best.binding), open, into, true);
            }
            auto ret = _types.substitute(signature.ret, best.binding);
            bindParams(wanted.ret, ret, open, into, true);
            if (_types.mentionsError(ret))
            {
                // Already reported, so what it would have said isn't asked for again.
                foreach (param; open)
                {
                    if (param.id !in into && _types.mentionsParameter(wanted.ret, param.id)) into[param.id] = _types.error;
                }
            }
            foreach (i, type; wanted.params)
            {
                if (known[i]) continue;
                auto now = _types.substitute(type, into);
                auto param = _types.substitute(signature.params[i], best.binding);
                if (mentionsAny(now, open.filter!(p => p.id !in into).array) || typedFit(now, param, null, wanted.isMutable(i)) == Fit.none)
                {
                    finished.failure = "`%s` takes `%s` where `%s` is passed".format(label, _types.describe(param), _types.describe(now));
                    return finished;
                }
            }
            auto expected = _types.substitute(wanted.ret, into);
            if (expected != ret && !_types.mentionsError(ret) && !_types.mentionsError(expected))
            {
                finished.failure = "`%s` returns `%s`, where `%s` is needed".format(label, _types.describe(ret), _types.describe(expected));
                return finished;
            }
            finished.witnesses = [Witness(best.trial.candidate.func, params.map!(p => best.binding[p.id]).array, best.witnesses)];
            return finished;
        }

        auto pool = ranked(groups.map!(g => g.map!(t => t.trial).array).array, Misfit.none);
        if (pool.length == 0)
        {
            string[] lines;
            foreach (g, group; groups)
            {
                foreach (tried; group) lines ~= "\n    %s %s".format(overloadLabel(tried.trial.candidate.func, g > 0), tried.trial.problem);
            }
            result.failure = "no `%s` in scope takes %s%s%s".format(name, arguments(), lines.join, importHint(name, wanted, known, candidates, site.module_));
            return result;
        }
        // With an argument unknown, ranking the ones that are known could choose by half a call.
        if (pool.length > 1 && known.canFind(false))
        {
            result.pending = true;
            return result;
        }
        const(Trial)[] unbeaten;
        auto chosen = best(pool, unbeaten);
        if (!chosen.isValid)
        {
            auto across = acrossModules(unbeaten.map!(t => t.candidate.func));
            auto tied = unbeaten.map!(t => "`" ~ overloadLabel(t.candidate, across) ~ "`").array;
            result.failure = "more than one `%s` takes %s equally well: %-(%s and %)".format(name, arguments(), tied)
                ~ (across ? "; declare one in this module that calls the one you mean" : "");
            result.ambiguous = true;
            return result;
        }
        return finish(groups.joiner.find!(t => t.trial.candidate == chosen).front, bound);
    }

    /// The functions a call of `name` from `site` chooses from: the current module's, with those
    /// the bounds of the function it's in supply, then a group per imported module.
    private Candidates candidatesFrom(Site site, string name)
    {
        auto found = _resolutions.functionsFrom(site.module_, name);
        Id!FunctionDecl[] supplied;
        if (site.function_.isValid)
        {
            supplied = _resolutions.boundFunctions.get(site.function_, null)
                .filter!(f => _resolutions.declarations.functions[f].name == name && f !in _repeatedBounds).array.dup;
        }
        if (found.groups.length == 0) return Candidates([supplied]);
        found.groups[0] = supplied ~ found.groups[0];
        return cast(Candidates) unshadowed(found);
    }

    /// What to say when no function in scope fits and the module that declares one of the
    /// arguments' types has one that would, since importing it is all that's missing.
    private string importHint(string name, const FunctionData wanted, const(bool)[] known, const Candidates seen, string from)
    {
        foreach (type; wanted.params)
        {
            auto decl = declOf(type);
            if (!decl.isValid) continue;
            auto home = _resolutions.declarations.typeModules[decl];
            foreach (f; _resolutions.publicFunctions(home, name))
            {
                if (seen.groups.joiner.canFind(f)) continue;
                auto signature = signatureOf(f);
                auto params = _resolutions.typeParamsOf(f);
                if (signature.params.length != wanted.params.length) continue;
                Substitution binding;
                foreach (i, argument; wanted.params)
                {
                    if (known[i]) bindParams(signature.params[i], argument, params, binding);
                }
                auto fits = wanted.params.length.iota.all!(i => !known[i] || signature.isMutable(i) == wanted.isMutable(i)
                    && typedFit(wanted.params[i], _types.substitute(signature.params[i], binding), params, wanted.isMutable(i)) != Fit.none);
                if (!fits) continue;
                // An import that brings it already is one that doesn't list it.
                auto via = _resolutions.moduleScopes[from].importedModules.find!(m => _resolutions.broughtFunctions(m, name).canFind(f));
                if (!via.empty)
                {
                    return "\n    `%s` has a `%s` that would fit; list it in the import of `%s` to use that one"
                        .format(via.front, overloadLabel(f), via.front);
                }
                return "\n    `%s` has a `%s` that would fit; import it to use that one".format(home, overloadLabel(f));
            }
        }
        return null;
    }

    /// Reports a use of the function spelled `spelled` whose type arguments don't satisfy its bounds.
    /// When the expected type gave the type parameter whose bound fails, the error says so.
    private void reportUnsatisfied(Span span, string spelled, const Conformance conformance,
        const(Id!TypeParam)[] fromExpected = null)
    {
        string failure = conformance.failure;
        if (conformance.failedParam.isValid && fromExpected.canFind(conformance.failedParam))
        {
            failure = failure[0 .. conformance.afterType] ~ ", which the expected type gives `%s`,"
                .format(_resolutions.declarations.typeParams[conformance.failedParam].name) ~ failure[conformance.afterType .. $];
        }
        _collector.reportError(conformance.tooDeep ? DiagnosticCode.BoundSearchTooDeep : DiagnosticCode.UnsatisfiedBound, span,
            "`%s` %s".format(spelled, failure));
    }

    /// A use of a generic function or constructor: what it has to find, and what it is in terms of
    /// that.
    private struct Generic
    {
        /// The name the use is written with, which may give the type arguments.
        Id!Expr name;
        Span span;
        string spelled;
        const(TypeExpr)[] written;
        /// The function's type parameters, or those of the type a constructor names. `written`
        /// gives the first `writable` of them, which leaves out a function's hidden ones.
        const(TypeParam)[] params;
        size_t writable;
        /// The function, when it is one, whose bounds its type arguments have to satisfy.
        Id!FunctionDecl func;
        /// The function's type, or a constructor's or marker's, in terms of `params`.
        Type type;
        /// For a constructor of a member a generic sum owns: the sum, and its parameters, which
        /// include `params`.
        Type owner;
        const(TypeParam)[] ownerParams;
        /// The type a constructor names, in terms of `params`.
        Type member;
        /// For a name that's an alias of an instance, like `IntBox` for `Box<Int>`, that instance,
        /// which gives the type arguments.
        Type aliased;

        bool found() const => type != Type.init;
        bool writes() const => written.length > 0 || aliased != Type.init;
    }

    /// What `expr` uses generically, if it's a call or value of a generic function or constructor.
    private Generic genericUse(const Expr expr)
    {
        return expr.kind.match!(
            (const CallExpr call) => expr.id in _resolutions.conversions ? Generic.init : genericNamed(*call.callee),
            // A method call's function is generic or not as the receiver chooses it.
            (const MethodCall call) => expr.id in _resolutions.conversions || isMethodCall(expr.id, call)
                ? Generic.init : genericNamed(*call.callee),
            (const Identifier _) => genericNamed(expr),
            (const MemberAccess _) => genericNamed(expr),
            _ => Generic.init,
        );
    }

    private Generic genericNamed(const Expr name)
    {
        auto symbol = resolutionOf(name.id);
        if (symbol is null) return Generic.init;
        Generic g;
        g.name = name.id;
        g.span = name.span;
        g.spelled = spelling(name);
        g.written = typeArgsOf(name);
        if (auto alias_ = name.id in _resolutions.aliasedInstances) g.aliased = _declarer.aliasType(*alias_);
        auto found = (*symbol).match!(
            (const Id!FunctionDecl f) {
                auto aliased = g.aliased;
                g = genericOf(f, name, g.spelled, g.written);
                g.aliased = aliased;
                return g.found;
            },
            (const Id!TypeDecl t) {
                auto decl = _resolutions.declarations.types[t];
                if (decl.members.length > 0) return false;
                if (auto owner = _declarer.ownerOf(t))
                {
                    if (_types.mentionsParameter(*owner))
                    {
                        g.owner = *owner;
                        g.ownerParams = _declarer.typeParamsOf(declOf(*owner));
                    }
                }
                if (decl.typeParams.length == 0 && g.owner == Type.init) return false;
                g.params = decl.typeParams;
                g.writable = g.params.length;
                g.type = _typing.symbolTypes[SymbolId(t)];
                g.member = _typing.nominalTypes[t];
                return true;
            },
            _ => false,
        );
        return found ? g : Generic.init;
    }

    /// A use of the function `f` through `name`, spelled `spelled` with `written` type arguments,
    /// when it's generic.
    private Generic genericOf(Id!FunctionDecl f, const Expr name, string spelled, const(TypeExpr)[] written)
    {
        Generic g;
        g.params = _resolutions.typeParamsOf(f);
        if (g.params.length == 0) return Generic.init;
        g.name = name.id;
        g.span = name.span;
        g.spelled = spelled;
        g.written = written;
        g.writable = _resolutions.declarations.functions[f].typeParams.length;
        g.func = f;
        settleResult(f);
        g.type = _typing.symbolTypes[SymbolId(f)];
        return g;
    }

    private static const(TypeExpr)[] typeArgsOf(const Expr name)
    {
        return name.kind.match!(
            (const Identifier id) => id.typeArgs,
            (const MemberAccess access) => access.typeArgs,
            _ => (const(TypeExpr)[]).init,
        );
    }

    /// `name` as written, for a message: `f`, or `a.b.f` when the object is a module path.
    private static string spelling(const Expr name)
    {
        return name.kind.match!(
            (const Identifier id) => id.name,
            (const MemberAccess access) => access.object.kind.match!(
                (const Identifier _) => spelling(*access.object) ~ "." ~ access.member,
                (const MemberAccess _) => spelling(*access.object) ~ "." ~ access.member,
                _ => access.member,
            ),
            _ => "this",
        );
    }

    private Id!TypeDecl declOf(Type type)
    {
        return _types[type].match!((const NominalData n) => n.decl, _ => Id!TypeDecl.init);
    }

    /// Reports type arguments written on `name`, which isn't generic.
    private void rejectTypeArguments(const(TypeExpr)[] written, string name, Span span)
    {
        if (written.length == 0) return;
        _declarer.resolveTypeArguments(written);
        _collector.reportError(DiagnosticCode.WrongTypeArgumentCount, span,
            "`%s` isn't generic, so it takes no type arguments".format(name));
    }

    /// Whether a use of `g` that's expected to be `expected` builds the member it names rather than
    /// the sum that owns it.
    private bool buildsMember(const Generic g, Type expected)
    {
        if (expected == Type.init || expected == _types.error) return false;
        auto member = declOf(g.member);
        auto owner = declOf(g.owner);
        bool wanted(Type type)
        {
            if (_types.isOption(type)) return wanted(_types.optionInner(type));
            auto decl = declOf(type);
            if (decl == member) return true;
            return decl.isValid && decl != owner && _declarer.membersOf(type).any!(m => declOf(m) == member);
        }
        return wanted(expected);
    }

    /// `type` with `result` for its result: a function's return type, or a marker itself.
    private Type withResult(Type type, Type result)
    {
        return _types[type].match!(
            (const FunctionData f) => _types.function_(f.params, result, f.mutables),
            _ => result,
        );
    }

    /// Binds what each parameter in `params` that `declared` mentions has to be for `declared` to be
    /// `actual`. Nothing is reported, and a parameter that's already bound is left alone. With
    /// `exact`, as inside another type, nothing is promoted. `T ! E` is what a function returns: `E`
    /// is a `Never` for one that can't fail, and a parameter that's a whole result is only what one
    /// that can fail gives when it doesn't.
    private void bindParams(Type declared, Type actual, const(TypeParam)[] params, ref Substitution bound, bool exact = false)
    {
        if (actual == _types.error && _trials > 0 && _types.isParameter(declared))
        {
            // What a trial left open stays open in what takes its type from it.
            _types[declared].match!(
                (const TypeParamData p) {
                    if (params.canFind!(q => q.id == p.param)) bound.require(p.param, actual);
                },
                (_) {},
            );
            return;
        }
        if (actual == _types.error || actual == _types.never || isBareLiteralType(actual)) return;
        // Work that can fail given to what takes work that can't is refused once its value is known.
        if (_types.isErrorUnion(actual) && !_types.isErrorUnion(declared)) actual = _types.successOf(actual);
        auto data = _types[actual];
        _types[declared].match!(
            (const TypeParamData p) {
                if (params.canFind!(q => q.id == p.param) && p.param !in bound) bound[p.param] = actual;
            },
            (const OptionData o) => bindParams(o.inner, _types.isOption(actual) ? _types.optionInner(actual) : actual, params, bound,
                exact || _types.isOption(actual)),
            (const ErrorUnionData u) {
                if (_types.isErrorUnion(actual))
                {
                    bindParams(u.success, _types.successOf(actual), params, bound, true);
                    bindParams(u.error, _types.errorOf(actual), params, bound, true);
                }
                else
                {
                    bindParams(u.success, actual, params, bound, true);
                    bindArgument(u.error, _types.never, params, bound);
                }
            },
            (const ErrorListData l) => bindListed(l.members, actual, params, bound, exact),
            (const ArrayData a) {
                if (_types.isArray(actual)) bindParams(a.element, _types.arrayElement(actual), params, bound, true);
            },
            (const TupleData t) => data.match!(
                (const TupleData u) {
                    if (u.elements.length != t.elements.length) return;
                    foreach (i, element; t.elements) bindParams(element, u.elements[i], params, bound, true);
                },
                (_) {},
            ),
            (const FunctionData f) => data.match!(
                (const FunctionData g) {
                    if (g.params.length != f.params.length) return;
                    foreach (i, param; f.params) bindParams(param, g.params[i], params, bound, true);
                    bindParams(f.ret, g.ret, params, bound, true);
                },
                (_) {},
            ),
            (const NominalData n) => data.match!(
                (const NominalData m) {
                    if (m.decl != n.decl) return;
                    foreach (i, arg; n.args) bindArgument(arg, m.args[i], params, bound);
                },
                (_) {},
            ),
            (_) {},
        );
    }

    /// `bindParams` for the type argument `actual` where `declared` is written, which is that type
    /// exactly, a `Never` included.
    private void bindArgument(Type declared, Type actual, const(TypeParam)[] params, ref Substitution bound)
    {
        if (actual != _types.never) return bindParams(declared, actual, params, bound, true);
        _types[declared].match!(
            (const TypeParamData p) {
                if (params.canFind!(q => q.id == p.param)) bound.require(p.param, actual);
            },
            (_) {},
        );
    }

    /// Binds the one type parameter a written error list names to what `actual` lists beyond the
    /// list's other types, so `Int ! E | Overflow` binds `E` from `Int ! Negative | Overflow`. When
    /// that's nothing, `E` is a `Never` where the list has to be `actual` exactly.
    private void bindListed(const(Type)[] declared, Type actual, const(TypeParam)[] params, ref Substitution bound,
        bool exact = false)
    {
        auto open = declared.filter!(m => mentionsAny(m, params)).array;
        if (open.length != 1 || !_types.isParameter(open[0])) return;
        auto rest = _types.listed(actual).filter!(m => !declared.canFind(m)).array;
        if (rest.length > 0) bindParams(open[0], _types.errorList(rest), params, bound);
        else if (exact) bindArgument(open[0], _types.never, params, bound);
    }

    /// Binds from where a use's result is expected to land: a result that is only a type parameter
    /// takes it whole, any other result binds inside an option it can't be itself, and at the member
    /// of a sum that the result names. With `toward`, the value is taken out of both
    /// (`BodyContext.toward`) and lands as any other does.
    private void bindExpected(Type result, Type expected, const(TypeParam)[] params, ref Substitution bound, bool toward = false)
    {
        if (expected == Type.init || expected == _types.error && _trials == 0) return;
        if (toward && _types.isOption(expected) && _types.isOption(result))
        {
            return bindExpected(_types.optionInner(result), _types.optionInner(expected), params, bound);
        }
        auto bare = _types.isParameter(result);
        if (!bare && _types.isOption(expected) && !_types.isOption(result)) expected = _types.optionInner(expected);
        auto decl = declOf(result);
        if (decl.isValid && declOf(expected).isValid && declOf(expected) != decl)
        {
            auto member = _declarer.membersOf(expected).find!(m => declOf(m) == decl);
            if (!member.empty) expected = member.front;
        }
        // An array, option or tuple is the one member of a sum that's written as it is.
        else if (!bare && !decl.isValid && _declarer.isSum(expected))
        {
            auto alike = _declarer.membersOf(expected).filter!(m => _types.isArray(result) && _types.isArray(m)
                || _types.isOption(result) && _types.isOption(m) || _types.isTuple(result) && _types.isTuple(m)
                    && _types.tupleElements(result).length == _types.tupleElements(m).length).array;
            if (alike.length == 1) expected = alike[0];
        }
        bindParams(result, expected, params, bound);
    }

    private bool isBound(Type declared, const(TypeParam)[] params, const Substitution bound)
    {
        return !params.any!(p => p.id !in bound && _types.mentionsParameter(declared, p.id));
    }

    /// Binds what `g.written` gives, reporting it unless it gives every one of `g.params` that can
    /// be written.
    private void bindWritten(const Generic g, ref Substitution bound)
    {
        auto args = _declarer.resolveTypeArguments(g.written);
        if (g.aliased != Type.init)
        {
            if (args.length > 0 || g.aliased == _types.error)
            {
                if (args.length > 0)
                {
                    _collector.reportError(DiagnosticCode.WrongTypeArgumentCount, g.span,
                        "`%s` isn't generic, so it takes no type arguments".format(g.spelled));
                }
                foreach (param; g.params ~ g.ownerParams) bound[param.id] = _types.error;
                return;
            }
            args = _types.nominalArgs(g.aliased).dup;
        }
        if (args.length == g.writable)
        {
            foreach (i, arg; args) bound[g.params[i].id] = arg;
            return;
        }
        _collector.reportError(DiagnosticCode.WrongTypeArgumentCount, g.span, g.writable == 0
            ? "`%s` has no type parameters to write: the types it takes come from its arguments".format(g.spelled)
            : "`%s` takes %s type arguments, got %s; write all of them or none".format(g.spelled, g.writable, args.length));
        foreach (param; g.params ~ g.ownerParams) bound[param.id] = _types.error;
    }

    /// Whether `expr` has a type of its own, or takes its type from where it goes, which doesn't
    /// depend on what surrounds it (docs/language/types.md, "A type of its own").
    private bool hasOwnType(const Expr expr)
    {
        // A placeholder stands for a value that has been typed.
        if (!expr.id.isValid) return true;
        if (auto known = expr.id in _ownTypes) return *known;
        auto own = decidesOwnType(expr);
        _ownTypes[expr.id] = own;
        return own;
    }

    private bool decidesOwnType(const Expr expr)
    {
        if (expr.id in _resolutions.overloads || isIntLiteral(expr) || isFloatLiteral(expr) || isForm(expr)) return false;
        bool named(const(TypeExpr)[] typeArgs)
        {
            return typeArgs.length > 0 || expr.id in _resolutions.aliasedInstances || !genericNamed(expr).found;
        }
        return expr.kind.match!(
            (const Identifier id) => named(id.typeArgs),
            (const MemberAccess access) => named(access.typeArgs),
            (const NoneLiteral _) => false,
            (const ArrayLiteral _) => false,
            (const MapLiteral _) => false,
            (const AssertExpr assertion) => hasOwnType(*assertion.operand),
            (const PropagateExpr propagate) => hasOwnType(*propagate.operand),
            (const CaughtExpr caught) => hasOwnType(*caught.call),
            (const Lambda lambda) => lambda.params.all!(p => p.annotated)
                && (lambda.returnType !is null || hasOwnType(*lambda.body)),
            _ => !isCall(expr) || callHasOwnType(expr),
        );
    }

    /// A call has a type of its own unless it's of a generic function or constructor whose result
    /// names one of its type parameters, which is read off the signature. A call of overloaded
    /// functions is chosen by its own arguments and is then one kind or the other by the function
    /// chosen, so it has one when none of the functions taking as many arguments could make it
    /// the other: one that would be the other is checked with what's expected after it's chosen,
    /// as any call without a type of its own is, and one that's chosen with a type of its own is
    /// then accepted as that.
    private bool callHasOwnType(const Expr expr)
    {
        bool method;
        auto call = writtenCall(expr, method);
        if (expr.id in _resolutions.conversions) return true;
        // A receiver marked `&` that a function doesn't change makes the call `x = f(x)`, a `()`.
        auto markedFirst = method && expr.kind.match!((const MethodCall m) => m.receiverMarked, _ => false);
        bool namesNone(const Candidate c) => !c.func.isValid || markedFirst && !signatureOf(c.func).isMutable(0)
            || !mentionsAny(signatureOf(c.func).ret, _resolutions.typeParamsOf(c.func));
        if (method || call.callee.id in _resolutions.overloads)
        {
            auto written = method
                ? call.callee.kind.match!((const MemberAccess access) => access.typeArgs.length > 0, _ => true)
                : typeArgsOf(*call.callee).length > 0;
            auto taking = takingAsMany(expr, call, method);
            return written || taking is null || taking.all!(c => namesNone(c));
        }
        auto g = genericNamed(*call.callee);
        if (!g.found || g.writes || !_types.isFunction(g.type)) return true;
        auto sum = g.owner != Type.init;
        return !mentionsAny(sum ? g.owner : signatureOf(g.type).ret, sum ? g.ownerParams : g.params);
    }

    /// What `expr`, which has no type of its own, is with nothing expected, found by a test:
    /// an error when it's nothing, as a `Box([])` is.
    private Type alone(const Expr expr, BodyContext ctx)
    {
        auto found = triedAlone(expr, ctx);
        return found.failed ? _types.error : found.fitted.type;
    }

    private Tried triedAlone(const Expr expr, BodyContext ctx)
    {
        return tried(Asked(expr.id, Type.init, _trials > 0), ctx, () => Fitted(synthesize(expr, ctx)));
    }

    /// Whether what `expr`, which has no type of its own, is with nothing expected comes from a
    /// lambda's body, in it or in a part of it: a trial, which doesn't look in lambdas' bodies,
    /// leaves it open, and leaves something to a lambda.
    private bool decidedByBody(const Expr expr, BodyContext ctx)
    {
        if (hasOwnType(expr) || !holdsLambda(expr)) return false;
        if (auto known = expr.id in _decidedByBody) return *known;
        auto before = _leftToLambdas;
        auto type = asTrial(() => alone(expr, ctx));
        return _decidedByBody[expr.id] = _types.mentionsError(type) && _leftToLambdas > before;
    }

    /// What `expr`, which has no type of its own, is by itself, looking in no lambda's body unless
    /// its type comes from one: then it's typed so for real, and the types its lambdas were checked
    /// with stand. Otherwise it's found in a trial, which leaves its lambdas to be checked once
    /// with the type it's then given.
    private Type partAlone(const Expr expr, BodyContext ctx)
    {
        auto found = triedPart(expr, ctx);
        return found.failed ? _types.error : found.fitted.type;
    }

    /// The test that `partAlone` does.
    private Tried triedPart(const Expr expr, BodyContext ctx)
    {
        if (_trials > 0 || isLambda(expr) || !holdsLambda(expr) || decidedByBody(expr, ctx)) return triedAlone(expr, ctx);
        return asTrial(() => triedAlone(expr, ctx));
    }

    /// What `expr`, which has no type of its own, is with nothing expected, or an error when
    /// that's nothing or a bare `None`, `[]` or `[:]`.
    private Type aloneType(const Expr expr, BodyContext ctx)
    {
        auto type = alone(expr, ctx);
        return gives(type) ? type : _types.error;
    }

    /// Whether `type`, found for an expression with nothing expected, is one a type parameter can be.
    private bool gives(Type type)
    {
        return !_types.mentionsError(type) && !isBareLiteralType(type);
    }

    /// What a lambda passed for a parameter of type `declared` is checked against, when each of its
    /// parameters is annotated or known by now. An unknown return type is left to infer.
    private const(FunctionData)* lambdaExpectation(const Lambda lambda, Type declared, const(TypeParam)[] params,
        const Substitution bound)
    {
        return _types[declared].match!(
            (const FunctionData f) {
                if (f.params.length != lambda.params.length) return null;
                foreach (i, param; f.params)
                {
                    if (!lambda.params[i].annotated && !isBound(param, params, bound)) return null;
                }
                auto ret = isBound(f.ret, params, bound) ? _types.substitute(f.ret, bound) : Type.init;
                return new const FunctionData(f.params.map!(p => _types.substitute(p, bound)).array.idup, ret, f.mutables);
            },
            _ => null,
        );
    }

    /// What finding a call's type parameters has found.
    private struct Binding
    {
        Substitution bound;
        /// Each argument's type, once it has one of its own.
        Type[] typed;
        /// The type parameters the expected type gave.
        Id!TypeParam[] fromExpected;
        /// In a trial, the type parameters only a lambda's result would decide, which stay unbound.
        Id!TypeParam[] undecided;
        /// Those left waiting for a lambda that needs another of them first.
        Id!TypeParam[] waiting;
        /// The error types that would be found with a value's type that nothing in the call says.
        Id!TypeParam[] unknownErrors;
        /// Those that are a `Never` because no part that reaches them can finish, so the call is
        /// never made and their bounds hold.
        Id!TypeParam[] unfinished;
        /// Whether an error type that nothing decides stays unbound, for a function that's only
        /// being tried.
        bool leavesErrors;
        /// The parts that only offer a candidate, a form's `offers`.
        bool[] offers;
        /// A form's `returns`.
        bool returns;
        /// The type parameters that parts with a type of their own gave.
        Id!TypeParam[] fromValues;
        /// The lambdas whose bodies, wrong by themselves, left a type parameter unknown.
        size_t[] wrongBodies;

        bool offered(size_t i) const => i < offers.length && offers[i];
    }

    /// Whether a function with `signature` uses the type parameter `param`
    /// as an error, after a `!`. When nothing decides one of those, it's a `Never`: nothing fails.
    private bool isErrorParameter(const FunctionData signature, Id!TypeParam param)
    {
        return _types.isErrorParameter(signature.ret, param) || signature.params.any!(p => _types.isErrorParameter(p, param));
    }

    /// What `declared` gives the type parameter `param` when it's `actual`, or `Type.init`.
    private Type givenBy(Type declared, Type actual, const TypeParam param)
    {
        Substitution only;
        bindParams(declared, actual, (&param)[0 .. 1], only);
        auto given = param.id in only;
        return given is null ? Type.init : *given;
    }

    /// In a trial, binds as open each of `params` that a bound gives from one bound to a type a
    /// trial left open, which the conformance can't say anything of.
    private void opensThroughBounds(ref Substitution bound, const(TypeParam)[] params)
    {
        bool gives(const TypeParam bounded, const TypeParam one) => _typing.bounds.get(bounded.id, null)
            .any!(b => b.valid && resultOnlyParameters(b.decl).any!(index => index < b.args.length
                && _types.mentionsParameter(b.args[index], one.id)));
        for (auto changed = true; changed;)
        {
            changed = false;
            foreach (one; params)
            {
                if (one.id in bound) continue;
                if (!params.any!(q => q.id != one.id && q.id in bound && _types.mentionsError(bound[q.id]) && gives(q, one))) continue;
                bound[one.id] = _types.error;
                changed = true;
            }
        }
    }

    /// Whether a bound of `func` gives `param`: it's a type argument that the interface of
    /// another type parameter's bound decides, as `T` in `R: Range<T>`.
    private bool givenByBound(Id!FunctionDecl func, const(TypeParam)[] params, const TypeParam param)
    {
        if (!func.isValid) return false;
        if (auto known = param.id in _givenByBound) return *known;
        bool given(const TypeParam one)
        {
            foreach (bounded; params)
            {
                if (bounded.id == one.id) continue;
                foreach (bound; _typing.bounds.get(bounded.id, null).filter!(b => b.valid))
                {
                    foreach (index; resultOnlyParameters(bound.decl))
                    {
                        if (index < bound.args.length && _types.mentionsParameter(bound.args[index], one.id)) return true;
                    }
                }
            }
            return false;
        }
        foreach (one; params) _givenByBound[one.id] = given(one);
        return _givenByBound[param.id];
    }

    /// Whether `expr` is the value of what `!`, `?` or `catch` follows, which is typed toward what's
    /// expected of that value.
    private static bool unwrapsCall(const Expr expr)
    {
        return expr.kind.match!((const AssertExpr _) => true, (const PropagateExpr _) => true, (const CaughtExpr _) => true,
            _ => false);
    }

    /// Whether `expr` is a form that a type expected of it is passed into, for its parts to be
    /// checked against that type's.
    private static bool isForm(const Expr expr)
    {
        return expr.kind.match!(
            (const IfExpr if_) => if_.falseBody !is null,
            (const MatchExpr _) => true,
            (const CatchExpr _) => true,
            (const BlockExpr block) => block.value !is null,
            (const SomeExpr _) => true,
            (const ArrayLiteral literal) => literal.elements.length > 0,
            (const MapLiteral literal) => literal.keys.length > 0,
            (const TupleLiteral _) => true,
            (const RangeExpr range) => range.start !is null && range.end !is null,
            _ => takesOperatorType(expr),
        );
    }

    /// How many option layers `type` has, which orders candidates so that one that fits another
    /// comes before it.
    private size_t layersOf(Type type)
    {
        return _types.isOption(type) ? 1 + layersOf(_types.optionInner(type)) : 0;
    }

    /// Finds `params`, the type parameters of a call of a function with `signature` and `result`,
    /// each as the type that the arguments reaching it share (docs/language/types.md, "A shared
    /// type"): the arguments whose parameter types mention it are its parts, and its candidates
    /// are what the parts with a type of their own give, then what `expected` gives through the
    /// result, then what every part is with nothing expected, with an option or the parts'
    /// errors together where needed. It's the least candidate that every part accepts, in the
    /// first of those groups that has one.
    ///
    /// A type parameter that a bound of `func` gives is what the conformance says, once the
    /// bounded one is found. A lambda is asked once the type parameters among its own parameter
    /// types are found: what its body gives then counts for those in its result, and it refuses
    /// none it takes. In a trial, which an attempt around this takes back, a lambda's body isn't
    /// looked at, and what only its result would decide is undecided.
    /// An ambiguity is reported at `at`.
    private void bindCall(ref Binding b, const FunctionData signature, Type result, const(TypeParam)[] params,
        Id!FunctionDecl func, const CallExpr call, Type expected, BodyContext ctx, Span at, bool form = false)
    {
        auto trial = _trials > 0;
        auto args = call.args;
        if (b.typed.length < args.length) b.typed.length = args.length;

        // Each lambda among the arguments, and the function type it's passed for when that takes
        // as many parameters.
        auto lambdas = new const(Lambda)*[args.length];
        auto functions = new const(FunctionData)*[args.length];
        foreach (i, arg; args)
        {
            if (b.typed[i] != Type.init || !isLambda(arg)) continue;
            auto lambda = arg.kind.match!((const Lambda l) => l, (_) => Lambda.init);
            lambdas[i] = new const Lambda(lambda.tupleof);
            functions[i] = _types[signature.params[i]].match!(
                (const FunctionData f) => f.params.length == lambda.params.length
                    ? new const FunctionData(f.params, f.ret, f.mutables) : null,
                _ => null,
            );
        }
        const(Lambda)* lambdaAt(size_t i) => lambdas[i];
        const(FunctionData)* functionAt(size_t i) => functions[i];
        bool writesResult(size_t i) => lambdaAt(i).returnType !is null && (args[i].id in _resolutions.lambdaFloors) is null;
        bool reaches(size_t i, const TypeParam param) => _types.mentionsParameter(signature.params[i], param.id);
        bool takes(const(FunctionData)* f, const TypeParam param) => f.params.any!(p => _types.mentionsParameter(p, param.id));

        foreach (i, arg; args)
        {
            if (b.typed[i] != Type.init || !arg.id.isValid || isLambda(arg)) continue;
            // One that reaches no type parameter is checked against its parameter like any argument.
            // A body is asked, so that its `return`s are, and a constructor of a member that a
            // sum owns builds the member or the sum by what's expected.
            auto part = hasOwnType(arg) && !isBound(signature.params[i], params, b.bound) && !b.returns
                && _declarer.ownerOf(constructedDecl(arg)) is null;
            if (part || call.isMarked(i)) b.typed[i] = synthesize(arg, ctx);
        }

        // What each argument with no type of its own is with nothing expected, found when asked.
        // A part whose type then comes from a lambda's body is checked so, for group 3, before
        // anything is decided, and the types its lambdas were checked with stand. Any other part
        // that holds a lambda is asked only in trials, which don't look in lambdas' bodies:
        // nothing that decides a type does.
        auto itself = new Type[args.length];
        // The type of each that has a mistake in it with nothing expected, as far as it's known. It
        // may be right with a type to go by, so what it gives counts only once no type suits, with
        // `blaming`: the mistake is then what's reported, and not that the part doesn't fit.
        auto mistaken = new Type[args.length];
        bool blaming;
        auto byBody = new bool[args.length];
        bool unlooked(size_t i) => !trial && !byBody[i] && !isLambda(args[i]) && holdsLambda(args[i]);
        Type aloneAt(size_t i)
        {
            if (blaming && mistaken[i] != Type.init && gives(mistaken[i])) return mistaken[i];
            if (itself[i] != Type.init) return itself[i];
            auto found = triedPart(args[i], ctx);
            if (!trial && found.failed && !found.onlyUntyped && found.fitted.type != _types.error) mistaken[i] = found.fitted.type;
            return itself[i] = found.failed ? _types.error : found.fitted.type;
        }
        if (!trial)
        {
            foreach (i, arg; args)
            {
                if (b.typed[i] != Type.init || !arg.id.isValid || isLambda(arg) || !decidedByBody(arg, ctx)) continue;
                byBody[i] = true;
                aloneAt(i);
            }
        }
        // A lambda's type with its parameters as `expectation` says and its result left to its
        // body, which is kept in `openType`, and in `openErrors` the errors it returns, which are
        // known where its values have no type by themselves.
        auto openType = new Type[args.length], openErrors = new Type[args.length];
        Type opened(size_t i, const(FunctionData)* expectation)
        {
            auto arg = args[i];
            auto ret = signatureOf(signature.params[i]).ret;
            auto apart = _types.isErrorUnion(ret);
            auto optional = _types.isOption(apart ? _types.successOf(ret) : ret);
            auto shape = _types.function_(expectation.params, _types.error, expectation.mutables);
            auto asked = Asked(arg.id, shape, false, cast(ubyte) (1 + (optional ? 1 : 0) + (apart ? 2 : 0)));
            auto found = tried(asked, ctx, () => remembering(asked, arg, ctx,
                inside => Fitted(typeLambda(arg, *lambdaAt(i), expectation, inside.site, optional, apart))));
            auto returned = _types.isFunction(found.fitted.type) ? signatureOf(found.fitted.type).ret : _types.error;
            openErrors[i] = _types.isErrorUnion(returned) ? _types.errorOf(returned)
                : found.failed && !found.onlyUntyped ? _types.error : _types.never;
            return openType[i] = found.failed ? _types.error : found.fitted.type;
        }

        // `chosen` with the errors that the lambda at `i`, passed for a `() -> T ! E`, fails with, as
        // the type parameters of its error that aren't found yet, a `Never` when it can't fail. Its
        // values are then held to `T` as they would be to that of a `() -> T`, and neither decides
        // or refuses the other.
        Substitution withErrors(size_t i, const Substitution chosen)
        {
            auto filled = cast(Substitution) chosen.dup;
            auto lands = functionAt(i) is null ? _types.error : functionAt(i).ret;
            if (!_types.isErrorUnion(lands) || isBound(_types.errorOf(lands), params, chosen)) return filled;
            auto error = _types.errorOf(lands);
            if (openErrors[i] != _types.never) bindParams(error, openErrors[i], params, filled, true);
            else foreach (one; _types.listed(error)) bindArgument(one, _types.never, params, filled);
            return filled;
        }

        // The arguments in the order they're asked: those that need no checking first.
        auto order = args.length.iota.array;
        int cost(size_t i) => b.typed[i] != Type.init ? 0 : isLambda(args[i]) ? 3 : isLiteral(args[i]) ? 1 : 2;
        order.sort!((x, y) => cost(x) < cost(y), SwapStrategy.stable);

        // Whether what's being found now is what's reported when nothing suits, where a part that
        // refuses a candidate only because its lambdas' types stand counts as accepting it, so
        // that's the error reported.
        bool reporting;
        bool passes(Tried t) => !t.failed || reporting && t.onlyStands;

        // Whether the argument at `i` accepts its parameter's type with `chosen` for the type
        // parameters, a candidate of `group`. A lambda taking `param` refuses none. A part whose
        // type comes from a lambda's body is only tried before group 3, which it's a candidate of,
        // and refuses one that the trial does, or that its own type doesn't fit.
        bool acceptsAs(size_t i, const TypeParam param, const Substitution chosen, int group)
        {
            auto arg = args[i];
            auto type = _types.substitute(signature.params[i], chosen);
            auto whole = isBound(signature.params[i], params, chosen);
            if (b.offered(i)) return true;
            auto inside = ctx;
            if (b.returns) inside.returnType = type;
            if (b.typed[i] != Type.init)
            {
                return typedFit(b.typed[i], type, params, call.isMarked(i) || signature.isMutable(i)) != Fit.none;
            }
            if (!arg.id.isValid) return true;
            if (auto f = functionAt(i))
            {
                // A parameter type it writes is the only one it takes.
                foreach (j, own; lambdaAt(i).params)
                {
                    if (own.annotated && isBound(f.params[j], params, chosen)
                        && _types.substitute(f.params[j], chosen) != quietlyResolved(own.type)) return false;
                }
                if (trial || takes(f, param)) return true;
                auto expectation = lambdaExpectation(*lambdaAt(i), signature.params[i], params, chosen);
                if (expectation is null) return true;
                if (!whole)
                {
                    auto own = opened(i, expectation);
                    auto filled = withErrors(i, chosen);
                    if (!isBound(signature.params[i], params, filled)) return own != _types.error;
                    type = _types.substitute(signature.params[i], filled);
                }
                // It accepts what its body made it.
                if (openType[i] == type) return true;
                return passes(tried(Asked(arg.id, type, false), inside, () => checkArgument(arg, type, inside)));
            }
            if (blaming && !b.returns && mistaken[i] != Type.init) return couldBe(type, mistaken[i], params);
            // One that reaches a type parameter that isn't found yet is checked once they all are.
            if (!whole)
            {
                auto found = aloneAt(i);
                return !gives(found) || couldBe(type, found, params);
            }
            // It accepts what it is with nothing expected, and a call what that fits. A body is
            // asked, since its `return`s are then checked against the type.
            auto found = itself[i];
            if (!b.returns && found != Type.init && gives(found) && (found == type || fallsBack(arg) && isAssignable(found, type)))
                return true;
            // A part whose type comes from a lambda's body is a candidate of group 3, and before that
            // isn't looked in.
            auto inTrial = unlooked(i) || byBody[i] && group < 3;
            auto test = inTrial
                ? tried(Asked(arg.id, type, true), inside, () => asTrial(() => checkArgument(arg, type, inside)))
                : tried(Asked(arg.id, type, trial), inside, () => checkArgument(arg, type, inside));
            // Where a trial left its type to a lambda, what it is by itself says whether it fits.
            if (!b.returns && !test.failed && (trial || inTrial) && _types.mentionsError(test.fitted.type))
            {
                found = aloneAt(i);
                return !gives(found) || isAssignable(found, type);
            }
            return passes(test);
        }

        bool accepts(size_t i, const TypeParam param, const Substitution chosen, int group)
        {
            // A `return` is checked against each candidate for what the body returns, which
            // doesn't decide how the lambdas in it stand.
            return b.returns ? forgettingStands(() => acceptsAs(i, param, chosen, group)) : acceptsAs(i, param, chosen, group);
        }

        // Whether every part accepts its parameter's type with `chosen` for the type parameters.
        bool partsAccept(const TypeParam param, const Substitution chosen, int group)
        {
            return order.all!(i => !reaches(i, param) || accepts(i, param, chosen, group));
        }

        // In a trial, whether a part that reaches the type parameter being found is one whose type
        // the trial left open, as a call whose result a lambda decides is.
        bool leftOpen;

        // The first candidate that every part accepted and a bound refused, which is then
        // what's reported.
        Type unbounded;

        // Whether the result fits what's expected with `chosen` for the type parameters, as far
        // as that says: its other type parameters are taken to be what the expected type gives.
        bool resultFits(const TypeParam param, const Substitution chosen)
        {
            if (expected == Type.init || _types.mentionsError(expected) || !_types.mentionsParameter(result, param.id)) return true;
            auto whole = cast(Substitution) chosen.dup;
            bindExpected(result, expected, params, whole, ctx.toward);
            if (!isBound(result, params, whole)) return true;
            auto lands = _types.substitute(result, whole);
            if (!ctx.toward || !_types.isOption(lands) || !_types.isOption(expected)) return isAssignable(lands, expected);
            return isAssignable(_types.optionInner(lands), _types.optionInner(expected));
        }

        // Whether `candidate` can be `param`: the result then fits what's expected, every part
        // accepts it, and it meets the bounds.
        bool suits(const TypeParam param, Type candidate, int group)
        {
            if (candidate == _types.error) return true;
            auto chosen = b.bound.dup;
            chosen[param.id] = candidate;
            if (!resultFits(param, chosen) || !partsAccept(param, chosen, group)) return false;
            if (func.isValid && _typing.bounds.get(param.id, null).length > 0)
            {
                auto met = conformanceOf(func, chosen, ctx.site, 0, b.unfinished);
                if (met.failure !is null && met.failedParam == param.id)
                {
                    if (unbounded == Type.init) unbounded = candidate;
                    return false;
                }
            }
            return true;
        }

        // When no candidate suits `param`: the one the most parts accept, which the arguments
        // are then reported against. `groups` are the candidates in the order they're preferred
        // when parts accept them alike, and several in one group that are is what's reported,
        // and an error type.
        Type nearest(const TypeParam param, Type[][] groups)
        {
            Type[] all;
            size_t[] from;
            foreach (g, group; groups)
            {
                foreach (candidate; group)
                {
                    if (candidate == Type.init || candidate == _types.error || all.canFind(candidate)) continue;
                    all ~= candidate;
                    from ~= g;
                }
            }
            if (all.length == 0) return Type.init;
            size_t agreeing(Type candidate)
            {
                auto chosen = b.bound.dup;
                chosen[param.id] = candidate;
                return (resultFits(param, chosen) ? 1 : 0)
                    + order.count!(i => reaches(i, param) && accepts(i, param, chosen, 3));
            }
            reporting = true;
            auto counts = all.map!(candidate => agreeing(candidate)).array;
            reporting = false;
            auto most = all.length.iota.filter!(k => counts[k] == counts.maxElement).array;
            // What's expected comes first, so the part that refuses it is what's reported, and
            // then what the parts with a type of their own give.
            auto preferred = [1, 0, 2].find!(g => most.any!(k => from[k] == g)).front;
            auto best = most.filter!(k => from[k] == preferred).array;
            if (best.length == 1 || trial) return all[best[0]];
            // Alike, and one fits the others: the least is the one to report against, except
            // among what the expected type gives, where it's the whole of it, the type written.
            auto smallest = best.find!(k => best.all!(other => from[k] == 1 ? isAssignable(all[other], all[k])
                : isAssignable(all[k], all[other])));
            if (!smallest.empty) return all[smallest.front];
            auto erase = "";
            if (form && best.length == 2 && ctx.site.module_ !is null)
            {
                auto item = rangeItem(all[best[0]], ctx.site);
                if (item != Type.init && item == rangeItem(all[best[1]], ctx.site))
                    erase = "; `.seq()` on each makes both a `Seq<%s>`".format(_types.describe(item));
            }
            _collector.reportError(DiagnosticCode.TypeMismatch, at, form
                ? "%s have different types %-(`%s`%| and %)%s".format(param.name, best.map!(k => _types.describe(all[k])), erase)
                : "`%s` has to be one type, and the arguments for it are %-(`%s`%| and %), which share none"
                    .format(param.name, best.map!(k => _types.describe(all[k]))));
            return _types.error;
        }

        // The least of `candidates` that suits `param`, or `Type.init` when none does: one that
        // fits each of the others that suit, or is one of them without the option that group 3
        // added, which `added` maps back to it. Two that suit, neither less than the other, is an
        // error, unless they're number types, where an integer comes before `Float` and `Float`
        // before `Float32`.
        Type least(const TypeParam param, Type[] candidates, int group, const Type[Type] added = null)
        {
            Type[] distinct;
            foreach (candidate; candidates)
            {
                if (candidate != Type.init && !distinct.canFind(candidate)) distinct ~= candidate;
            }
            distinct.sort!((x, y) => layersOf(x) < layersOf(y), SwapStrategy.stable);
            foreach (k, candidate; distinct)
            {
                if (!suits(param, candidate, group)) continue;
                auto rivals = distinct[k + 1 .. $].filter!(other => !isAssignable(candidate, other)
                    && added.get(other, Type.init) != candidate && suits(param, other, group)).array;
                if (rivals.length == 0) return candidate;
                auto all = candidate ~ rivals;
                if (all.all!(t => isNumeric(t)))
                {
                    auto first = all.map!(t => reading(t)).minElement;
                    auto earliest = all.filter!(t => reading(t) == first).array;
                    if (earliest.length == 1) return earliest[0];
                }
                _collector.reportError(DiagnosticCode.TypeMismatch, at, form
                    ? "%s could be %-(`%s`%| or %) here, and neither fits the other; write the type of one"
                        .format(param.name, all.map!(t => _types.describe(t)))
                    : "`%s` could be %-(`%s`%| or %) here, and neither fits the other; write the type arguments, or the type of an argument"
                        .format(param.name, all.map!(t => _types.describe(t))));
                return _types.error;
            }
            return Type.init;
        }

        // Whether a part of type `type` says what a type parameter is: one that can't finish isn't
        // an argument, and what stands for a `?` counts as a bare `None`.
        bool says(Type type) => type != _types.never && gives(type);
        // Whether every part that reaches `param` is known to be one that can't finish, which
        // makes it a `Never`. With one that can, or may, a part that can't says nothing of it. A
        // lambda isn't counted: it has been asked by now, and doesn't say what `param` is.
        bool unfinished(const TypeParam param)
        {
            auto reaching = args.length.iota.filter!(i => reaches(i, param) && functionAt(i) is null);
            return !reaching.empty && reaching.all!(i => (b.typed[i] != Type.init ? b.typed[i] : itself[i]) == _types.never);
        }

        // What the parts with a type of their own give `param`: an argument's type, and what a
        // lambda writes for its parameters and its result.
        Type[] given(const TypeParam param)
        {
            Type[] candidates;
            foreach (i, arg; args)
            {
                if (!reaches(i, param)) continue;
                if (b.typed[i] != Type.init)
                {
                    if (says(b.typed[i]) && !b.offered(i)) candidates ~= givenBy(signature.params[i], b.typed[i], param);
                    continue;
                }
                auto f = functionAt(i);
                if (f is null) continue;
                auto lambda = lambdaAt(i);
                foreach (j, own; lambda.params)
                {
                    if (own.annotated) candidates ~= givenBy(f.params[j], quietlyResolved(own.type), param);
                }
                if (writesResult(i)) candidates ~= givenBy(f.ret, quietly(() => _declarer.resolveResult(*lambda.returnType)), param);
            }
            // An argument that can't fail beside one that can doesn't say there's no error.
            return candidates.any!(t => t != Type.init && t != _types.never) ? candidates.filter!(t => t != _types.never).array
                : candidates;
        }

        // What the expected type gives `param` through the result, or as an error, what `?` can pass
        // on. When the result is only the type parameter, that's the expected type without its
        // option layers, and then the whole of it.
        Type[] wanted(const TypeParam param)
        {
            Substitution only;
            if (ctx.toward && ctx.towardErrors != Type.init && _types.isErrorUnion(signature.ret))
                bindParams(_types.errorOf(signature.ret), ctx.towardErrors, (&param)[0 .. 1], only);
            if (expected != Type.init && _types.mentionsParameter(result, param.id))
                bindExpected(result, expected, (&param)[0 .. 1], only, ctx.toward);
            auto whole = param.id in only;
            if (whole is null) return null;
            // A result that isn't converted has to be the whole of it.
            if (!_types.isParameter(result) || _types.mentionsError(*whole) || ctx.toward) return [*whole];
            return [layerCore(*whole), *whole];
        }

        // Whether `candidates`, which the expected type gives `param`, are the one type it can be:
        // the result holds it in an array, a tuple or a declared type, which fit nothing but
        // themselves, or is the type parameter alone where what's expected has no option or sum for
        // another type to fit.
        bool decided(const TypeParam param, Type[] candidates)
        {
            if (candidates.length == 0 || candidates.any!(c => c != candidates[0]) || _types.mentionsError(candidates[0])) return false;
            if (ctx.toward || _types.mentionsError(expected)) return false;
            if (_types.isParameter(result))
            {
                return !_types.isOption(expected) && !_declarer.isSum(expected);
            }
            return !_types.isOption(result);
        }

        // What every part is with nothing expected, then each of those as an option.
        // `failed` are the lambdas whose bodies were wrong, which is then the report.
        Type[] byThemselves(const TypeParam param, out Type[] bases, out size_t[] failed, out Type[Type] added)
        {
            leftOpen = false;
            bool noError;
            foreach (i, arg; args)
            {
                if (!reaches(i, param)) continue;
                Type found;
                if (b.typed[i] != Type.init) found = b.typed[i];
                else if (!arg.id.isValid) continue;
                else if (auto f = functionAt(i))
                {
                    if (trial || takes(f, param)) continue;
                    auto expectation = lambdaExpectation(*lambdaAt(i), signature.params[i], params, b.bound);
                    if (expectation is null) continue;
                    found = opened(i, expectation);
                }
                else found = aloneAt(i);
                if (trial && found != Type.init && _types.mentionsError(found)) leftOpen = true;
                auto among = b.typed[i] == Type.init ? param.id in withErrors(i, b.bound) : null;
                if (among is null && functionAt(i) !is null && found == _types.error) failed ~= i;
                if (among is null && !says(found)) continue;
                auto base = among is null ? givenBy(signature.params[i], found, param) : *among;
                noError |= base == _types.never;
                if (base == Type.init || base == _types.never) continue;
                bases ~= base;
            }
            if (bases.length == 0 && noError) return [_types.never];
            // An option is offered for a type that a part can't be.
            bool refused(Type base)
            {
                auto chosen = b.bound.dup;
                chosen[param.id] = base;
                return !partsAccept(param, chosen, 3);
            }
            auto candidates = bases.dup;
            foreach (base; bases.filter!(base => refused(base)))
            {
                added[_types.option(base)] = base;
                candidates ~= _types.option(base);
            }
            return candidates;
        }

        // Whether `param` waits for a lambda whose result gives it, and whose own parameter
        // types aren't found yet. A part with a type of its own decides before the lambda.
        bool waits(const TypeParam param)
        {
            if (given(param).any!(t => t != Type.init)) return false;
            foreach (i; 0 .. args.length)
            {
                auto f = functionAt(i);
                if (f is null || !reaches(i, param) || takes(f, param) || writesResult(i)) continue;
                if (lambdaExpectation(*lambdaAt(i), signature.params[i], params, b.bound) is null) return true;
            }
            return false;
        }
        // In a trial, whether a lambda's body would say what `param` is.
        bool leftToLambda(const TypeParam param)
        {
            return trial && args.length.iota.any!(i => functionAt(i) !is null && reaches(i, param)
                && !takes(functionAt(i), param) && !writesResult(i));
        }

        // An error that nothing decides is a `Never`, unless something the call takes a value of isn't
        // found either: that's then what it has to say, and what fails with it isn't known.
        bool isError(const TypeParam p) => isErrorParameter(signature, p.id);
        bool lacksValue() => params.any!(p => !isError(p) && p.id !in b.bound && !b.undecided.canFind(p.id));

        bool[Id!TypeParam] asked;
        bool pending(const TypeParam param) => param.id !in b.bound && param.id !in asked && !b.undecided.canFind(param.id);
        // Finds `param`.
        void decide(const TypeParam param)
        {
            unbounded = Type.init;
            Type[] fromResult = wanted(param), alone;
            // Where the result fits what's expected only with the one type the expected type
            // gives, that's what it is or nothing is, and the parts are checked against it.
            if (decided(param, fromResult))
            {
                b.bound[param.id] = fromResult[0];
                b.fromExpected ~= param.id;
                if (given(param).any!(t => t != Type.init)) b.fromValues ~= param.id;
                return;
            }
            auto fromParts = given(param);
            Type fromKnown()
            {
                auto found = least(param, fromParts, 1);
                if (found != Type.init)
                {
                    b.fromValues ~= param.id;
                    return found;
                }
                found = least(param, fromResult, 2);
                if (found != Type.init) b.fromExpected ~= param.id;
                return found;
            }
            auto found = fromKnown();
            if (found == Type.init && leftToLambda(param))
            {
                b.undecided ~= param.id;
                _leftToLambdas++;
                return;
            }
            size_t[] failed;
            Type[Type] added;
            if (found == Type.init) found = least(param, byThemselves(param, alone, failed, added), 3, added);
            if (found == Type.init && unbounded != Type.init) found = unbounded;
            if (found == Type.init && mistaken.any!(t => t != Type.init))
            {
                blaming = true;
                found = fromKnown();
                if (found == Type.init) found = least(param, byThemselves(param, alone, failed, added), 3, added);
                if (found == Type.init && unbounded != Type.init) found = unbounded;
            }
            scope (exit) blaming = false;
            if (found == Type.init) found = nearest(param, [fromParts, fromResult, alone]);
            if (found == Type.init && failed.length > 0)
            {
                found = _types.error;
                b.wrongBodies ~= failed;
            }
            // What a trial left open stays open in what takes its type from it.
            if (found == Type.init && leftOpen) found = _types.error;
            if (found == Type.init && unfinished(param))
            {
                found = _types.never;
                b.unfinished ~= param.id;
            }
            if (found == Type.init && !form && !b.leavesErrors && isError(param))
            {
                if (lacksValue()) b.unknownErrors ~= param.id;
                else found = _types.never;
            }
            if (found != Type.init) b.bound[param.id] = found;
        }

        // In whatever order the bounds and the lambdas allow, which isn't the order they're declared in.
        auto bounded = func.isValid && params.any!(p => _typing.bounds.get(p.id, null).length > 0);
        while (params.any!(p => pending(p)))
        {
            if (bounded)
            {
                conformanceOf(func, b.bound, ctx.site, 0, b.unfinished);
                foreach (param; b.undecided) b.bound.remove(param);
                // What a trial left open stays open in what a bound gives from it.
                if (trial) opensThroughBounds(b.bound, params);
            }
            // Each that's left waiting for a lambda that needs another first is an error.
            auto open = params.filter!(p => pending(p) && !givenByBound(func, params, p)).array;
            auto ready = open.filter!(p => !waits(p)).array;
            if (ready.empty)
            {
                auto lacking = open;
                if (lacksValue())
                {
                    lacking = open.filter!(p => !isError(p)).array;
                    b.unknownErrors ~= open.filter!(p => isError(p)).map!(p => cast() p.id).array;
                }
                b.waiting = lacking.map!(p => cast() p.id).array;
                break;
            }
            // An error comes last, since it's what the values, whose type is then known, are beside.
            auto values = ready.find!(p => !isError(p));
            auto next = values.empty ? ready[0] : values[0];
            decide(next);
            asked[next.id] = true;
        }
    }

    /// A call of `g` with `call`'s arguments, whose type arguments are written or inferred. With a
    /// `receiver`, the first argument is a method call's, already synthesized.
    /// `pretyped` is as for `applyCallee`. `hasReceiver` says the first argument is the `x` of `x.f()`,
    /// and `overloaded` that there are other functions the call could have meant.
    private Type applyGeneric(const Expr expr, const Generic g, const CallExpr call, Type expected, BodyContext ctx,
        const(Type)[] pretyped = null, bool hasReceiver = false, bool overloaded = false, Fitted* within = null)
    {
        auto args = call.args;
        auto sum = g.owner != Type.init && !buildsMember(g, expected);
        auto params = sum ? g.ownerParams : g.params;
        auto shape = sum ? withResult(g.type, g.owner) : g.type;
        auto typed = new Type[args.length];
        foreach (i, type; pretyped) typed[i] = type;
        void typeTheRest()
        {
            _declarer.resolveTypeArguments(g.written);
            foreach (i, arg; args)
            {
                if (typed[i] == Type.init) synthesize(arg, ctx);
            }
        }

        if (!_types.isFunction(shape))
        {
            typeTheRest();
            _collector.reportError(DiagnosticCode.NotCallable, expr.span,
                "`%s` is a value, not a function, so it can't be called".format(g.spelled));
            return _types.error;
        }
        auto signature = _types[shape].match!((const FunctionData f) => f, (_) => FunctionData.init);
        if (signature.params.length != args.length)
        {
            typeTheRest();
            _collector.reportError(DiagnosticCode.WrongArgumentCount, expr.span,
                wrongCountMessage(CalleeInfo(g.func, g.spelled, hasReceiver, overloaded), signature, args.length, ctx.site));
            return _types.error;
        }

        // An argument whose parameter mentions no type parameter is checked first: nothing the
        // binding finds changes it, and what's wrong with it is then found before what the
        // binding reads, which is what a failed check is remembered by.
        auto checked = new bool[args.length];
        foreach (i, arg; args)
        {
            if (typed[i] != Type.init || call.isMarked(i) || signature.isMutable(i) || mentionsAny(signature.params[i], params)) continue;
            passFor(arg, signature.params[i], g.spelled, g.func, call, ctx.site);
            checkArgument(arg, signature.params[i], ctx);
            checked[i] = true;
        }

        foreach (i, arg; args) passFor(arg, signature.params[i], g.spelled, g.func, call, ctx.site);
        Binding binding;
        binding.typed = typed;
        if (g.writes) bindWritten(g, binding.bound);
        auto bounded = sum ? Id!FunctionDecl.init : g.func;
        bindCall(binding, signature, resultOf(expr, signature.ret), params, bounded, call, expected, ctx, g.span);
        // In a trial, what only a lambda's result would decide is open, and anything fits it.
        foreach (param; binding.undecided) binding.bound.require(param, _types.error);
        // A parameter only a bound decides is unknown because the bound failed, so that's the error.
        if (bounded.isValid && params.any!(p => p.id !in binding.bound))
        {
            if (binding.bound.byValue.any!(t => _types.mentionsError(t)))
            {
                foreach (p; params) if (p.id !in binding.bound) binding.bound[p.id] = _types.error;
            }
            auto tried = binding.bound.dup;
            auto early = conformanceOf(bounded, tried, ctx.site, 0, binding.unfinished);
            if (early.failure !is null && !early.tooDeep)
            {
                reportUnsatisfied(g.span, g.spelled, early, binding.fromExpected);
                foreach (p; params) if (p.id !in binding.bound) binding.bound[p.id] = _types.error;
            }
        }
        if (binding.waiting.length > 0)
        {
            auto names = params.filter!(p => binding.waiting.canFind(p.id)).map!(p => "`" ~ p.name ~ "`").array;
            _collector.reportError(DiagnosticCode.CannotInferTypeArgument, expr.span,
                "Nothing in this call says what %s %s: %s for a lambda that needs another first; write the type arguments"
                    .format(names.join(" and "), names.length == 1 ? "is" : "are", names.length == 1 ? "it waits" : "each waits"));
            foreach (p; params) binding.bound.require(p.id, _types.error);
        }
        foreach (param; binding.unknownErrors) binding.bound.require(param, _types.error);
        reportUnbound(expr, g, params, sum, signature, args, typed, hasReceiver, binding.bound, expected, ctx);
        auto bound = binding.bound;
        Conformance conformance;
        if (bounded.isValid) conformance = conformanceOf(bounded, bound, ctx.site, 0, binding.unfinished);
        if (conformance.failure !is null) reportUnsatisfied(g.span, g.spelled, conformance, binding.fromExpected);

        auto paramTypes = signature.params.map!(p => _types.substitute(p, bound)).array;
        string[][] places;
        Span[] placeSpans;
        // The call fits where it goes as the arguments that reach a type parameter fitted theirs:
        // what any other became is the same wherever the call goes.
        Fitted worst;
        scope (exit) if (within !is null) *within = worst;
        auto checkedFrom = _collector.diagnostics.length;
        foreach (i, arg; args)
        {
            // In a test, an argument that's refused has failed it, and the rest say no more.
            if (_testing > 0 && _trials == 0 && _collector.diagnostics[checkedFrom .. $].any!(d => d.severity == Severity.Error)) break;
            if (!call.isMarked(i))
            {
                reportMarkMismatch(call, i, signature.isMutable(i));
                if (checked[i]) continue;
                auto reported = _collector.diagnostics.length;
                auto fit = typed[i] != Type.init ? coerced(arg, typed[i], paramTypes[i], ctx.site)
                    : decidedBefore(i, args, signature.params, typed, bound, params, binding.fromValues,
                        binding.fromExpected, expected, paramTypes[i], ctx)
                        ? Fitted(_types.error)
                    : checkArgument(arg, paramTypes[i], ctx);
                if (binding.wrongBodies.canFind(i) && _collector.diagnostics.length == reported)
                {
                    // Nothing is wrong inside it, so it's what it returns that has no type.
                    auto lambda = arg.kind.match!((const Lambda l) => l, (_) => Lambda.init);
                    auto f = signatureOf(paramTypes[i]);
                    auto open = FunctionData(f.params, Type.init, f.mutables);
                    typeLambda(arg, lambda, &open, ctx.site, _types.isOption(_types.isErrorUnion(f.ret) ? _types.successOf(f.ret) : f.ret));
                }
                if (mentionsAny(signature.params[i], params)) worst = worst.and(fit);
                continue;
            }
            if (!signature.isMutable(i))
            {
                if (typed[i] == Type.init) synthesize(arg, ctx);
                reportMarkMismatch(call, i, false);
                continue;
            }
            if (checkMutableArgument(arg, paramTypes[i], ctx, typed[i]))
            {
                places ~= placePath(arg);
                placeSpans ~= arg.span;
            }
        }
        reportOverlaps(places, placeSpans,
            "This overlaps an argument marked `&` before it, and one call can't change a place through two");

        _typing.exprTypes[g.name] = _types.substitute(shape, bound);
        _typing.typeArguments[g.name] = params.map!(p => bound[p.id]).array;
        if (conformance.witnesses.length > 0) _typing.witnesses[g.name] = conformance.witnesses;
        noteNamed(ctx.site, g, sum, conformance.witnesses);
        if (sum) _typing.constructedMembers[expr.id] = _types.substitute(g.member, bound);
        return _types.substitute(signature.ret, bound);
    }

    /// Notes that `arg` is passed for a parameter of type `declared` in `call`, a call of `name`,
    /// which is `func` when it's a module's function, if that takes work that can't fail.
    private void passFor(const Expr arg, Type declared, string name, Id!FunctionDecl func, const CallExpr call, Site site)
    {
        if (!arg.id.isValid || !_types.isFunction(declared) || takesFailing(declared)) return;
        auto passed = Passed(name, func, call.args[0].id, site);
        _passed[arg.id] = passed;
        arg.kind.match!((const Lambda lambda) { _passed[lambda.body.id] = passed; }, (_) {});
    }

    /// Whether `arg`, a lambda passed for a parameter of type `declared` and checked against `type`,
    /// that one, returns what doesn't fit a type parameter that its parameters take, which was then
    /// found from the rest of the call before its body was looked at, though not from a value with a
    /// type of its own, one of `given`. That's reported, asking for its parameters' types to be
    /// written, in place of what's wrong inside it.
    private bool decidedBefore(size_t i, const(Expr)[] args, const(Type)[] declaredAll, const(Type)[] typed,
        const Substitution bound, const(TypeParam)[] params, const(Id!TypeParam)[] given,
        const(Id!TypeParam)[] fromExpected, Type expected, Type type, BodyContext ctx)
    {
        auto arg = args[i], declared = declaredAll[i];
        if (!isLambda(arg) || _trials > 0) return false;
        auto lambda = arg.kind.match!((const Lambda l) => l, (_) => Lambda.init);
        if (lambda.returnType !is null || !_types.isFunction(type) || _types.mentionsError(type)) return false;
        auto f = signatureOf(declared);
        if (f.params.length != lambda.params.length) return false;
        // The type parameter its result gives, and the parameter that takes it without writing it.
        const(TypeParam)* taken;
        size_t at;
        foreach (ref param; params)
        {
            if (!_types.mentionsParameter(f.ret, param.id) || given.canFind(param.id)) continue;
            auto j = f.params.length.iota.countUntil!(k => !lambda.params[k].annotated && _types.mentionsParameter(f.params[k], param.id));
            if (j < 0) continue;
            taken = &param;
            at = j;
            break;
        }
        if (taken is null || !tried(Asked(arg.id, type, false), ctx, () => checkArgument(arg, type, ctx)).failed) return false;
        auto wanted = signatureOf(type);
        auto shape = _types.function_(wanted.params, _types.error, wanted.mutables);
        auto expectation = new const FunctionData(wanted.params, Type.init, wanted.mutables);
        auto open = tried(Asked(arg.id, shape, false, 1), ctx,
            () => Fitted(typeLambda(arg, lambda, expectation, ctx.site)));
        if (open.failed || _types.mentionsError(open.fitted.type)) return false;
        auto returns = signatureOf(open.fitted.type).ret;
        // What it returns can fit, and its errors be what doesn't.
        if (_types.isErrorUnion(returns)) returns = _types.successOf(returns);
        auto expectedOfIt = _types.isErrorUnion(wanted.ret) ? _types.successOf(wanted.ret) : wanted.ret;
        if (isAssignable(returns, expectedOfIt)) return false;
        auto reported = _collector.diagnostics.length;
        checkArgument(arg, type, ctx);
        _collector.dropAfter(reported);
        auto name = lambda.params[at].name;
        // Writing its parameter's type helps only where the rest of the call takes what it returns.
        Substitution as;
        foreach (key, value; bound) as[key] = value;
        as[taken.id] = returns;
        bool takes(size_t k)
        {
            if (k == i || !_types.mentionsParameter(declaredAll[k], taken.id) || isLambda(args[k])) return true;
            auto target = _types.substitute(declaredAll[k], as);
            if (typed[k] != Type.init) return isAssignable(typed[k], target);
            if (!args[k].id.isValid) return true;
            return !tried(Asked(args[k].id, target, true), ctx, () => asTrial(() => checkArgument(args[k], target, ctx))).failed;
        }
        auto from = fromExpected.canFind(taken.id) && expected != Type.init && !_types.mentionsError(expected)
            ? "the rest of the call and the `%s` expected of it".format(_types.describe(expected)) : "the rest of the call";
        if (args.length.iota.all!(k => takes(k)))
        {
            _collector.reportError(DiagnosticCode.LambdaTypesStand, lambda.body.span,
                ("This lambda returns `%s`, where `%s` is expected: `%s` was found from %s before the lambda was looked "
                    ~ "at, since a lambda's body is checked once its parameter types are known; write the type of `%s`, or "
                    ~ "the type arguments").format(_types.describe(returns), _types.describe(expectedOfIt), taken.name, from,
                    name));
        }
        else
        {
            _collector.reportError(DiagnosticCode.LambdaTypesStand, lambda.body.span,
                "This lambda returns `%s`, which doesn't fit `%s`, what `%s` was found to be from %s"
                    .format(_types.describe(returns), _types.describe(expectedOfIt), taken.name, from));
        }
        return true;
    }

    /// Checks an argument against `type`, which is an error type when what it needed couldn't be
    /// found, and a lambda then has nothing more to say.
    private Fitted checkArgument(const Expr arg, Type type, BodyContext ctx)
    {
        if (isLambda(arg) && layerCore(type) == _types.error)
        {
            auto lambda = arg.kind.match!((const Lambda l) => l, (_) => Lambda.init);
            auto unknown = FunctionData(_types.error.repeat(lambda.params.length).array.idup, _types.error);
            return Fitted(typeLambda(arg, lambda, &unknown, ctx.site));
        }
        return fitted(arg, type, ctx);
    }

    /// Reports the first of `params` that nothing bound, as the argument that didn't fit when one
    /// should have bound it, and binds each to `error`.
    private void reportUnbound(const Expr expr, const Generic g, const(TypeParam)[] params, bool sum,
        const FunctionData signature, const(Expr)[] args, Type[] typed, bool hasReceiver, ref Substitution bound,
        Type expected, BodyContext ctx)
    {
        auto reported = false;
        foreach (param; params)
        {
            if (param.id in bound) continue;
            scope (exit) bound[param.id] = _types.error;
            if (reported) continue;
            reported = true;

            bool mentions(size_t i) => _types.mentionsParameter(signature.params[i], param.id);
            // One that should have said, and has no type of its own, is typed with nothing expected,
            // so it's reported where it needs a type, as it would be anywhere.
            auto reports = _collector.diagnostics.length;
            foreach (i, arg; args)
            {
                if (mentions(i) && typed[i] == Type.init && !isLambda(arg) && !isIntLiteral(arg) && !isFloatLiteral(arg))
                {
                    typed[i] = synthesize(arg, ctx);
                }
            }
            if (_collector.diagnostics.length > reports) continue;
            // A number literal is what it is by default, when that's what couldn't say.
            Type seen(size_t i) => typed[i] != Type.init ? typed[i]
                : isIntLiteral(args[i]) || isFloatLiteral(args[i]) ? literalDefault(args[i]) : Type.init;
            // One that can't finish says nothing, so it isn't the one that should have.
            auto culprit = args.length.iota.filter!(i => seen(i) != Type.init && seen(i) != _types.never && mentions(i) && !isLambda(args[i]));
            if (!culprit.empty)
            {
                auto i = culprit.front;
                auto type = seen(i);
                if (_types.mentionsError(type)) continue;
                if (_declarer.requireTyped(type, args[i].span) == _types.error) continue;
                _collector.reportError(DiagnosticCode.TypeMismatch, args[i].span,
                    "`%s` takes `%s` %s, but this is `%s`".format(g.spelled, _types.describe(signature.params[i]),
                        hasReceiver && i == 0 ? "first" : "here", _types.describe(type)));
                continue;
            }
            auto hidden = g.params[g.writable .. $].canFind!(p => p.id == param.id);
            auto taking = args.length.iota.filter!(i => hidden && mentions(i));
            if (!taking.empty)
            {
                _collector.reportError(DiagnosticCode.CannotInferTypeArgument, args[taking.front].span,
                    "`%s` takes any `%s` here, so this needs a type of its own; annotate it".format(g.spelled, param.name));
                continue;
            }
            if (sum && !g.params.canFind!(p => p.id == param.id))
            {
                auto owner = _resolutions.declarations.types[declOf(g.owner)].name;
                _collector.reportError(DiagnosticCode.CannotInferTypeArgument, expr.span,
                    "This builds a `%s`, but nothing here says what `%s` is; annotate the type it's used as, as in `val x: %s = ...`"
                        .format(_types.describe(_types.substitute(g.owner, bound)), param.name,
                            _declarer.example(owner, g.ownerParams.length, "")));
                continue;
            }
            _collector.reportError(DiagnosticCode.CannotInferTypeArgument, expr.span,
                "Nothing in this call says what `%s` is; write the type arguments, as in `%s`"
                    .format(param.name, _declarer.example(g.spelled, g.writable, args.length == 0 ? "()" : "(...)")));
        }
    }

    /// Reports a use of `g` as a value that nothing gives its type arguments. `sum` says it's a marker
    /// that builds its generic sum.
    private void reportUninferredValue(const Expr expr, const Generic g, bool sum)
    {
        if (sum && g.owner != Type.init)
        {
            auto owner = _resolutions.declarations.types[declOf(g.owner)].name;
            _collector.reportError(DiagnosticCode.CannotInferTypeArgument, expr.span,
                "This `%s` has no type to take here; annotate one, as in `val x: %s = %s`"
                    .format(g.spelled, _declarer.example(owner, g.ownerParams.length, ""), g.spelled));
            return;
        }
        _collector.reportError(DiagnosticCode.CannotInferTypeArgument, expr.span,
            g.writable < g.params.length
                ? "`%s` takes any `%s`, so as a value it needs a function type to say which, as in `val f: (...) -> ... = %s`"
                    .format(g.spelled, g.params[g.writable].name, g.spelled)
                : "`%s` is generic, so as a value it needs its type arguments, as in `%s`, or a type to take them from"
                    .format(g.spelled, _declarer.example(g.spelled, g.writable, "")));
    }

    /// A generic function, constructor or marker used as a value, which has one type: from its
    /// written type arguments, or the function type it's expected to be.
    private Type instantiateValue(const Expr expr, const Generic g, Type expected, Site site)
    {
        auto sum = !_types.isFunction(g.type) && g.owner != Type.init && !buildsMember(g, expected);
        auto params = sum ? g.ownerParams : g.params;
        auto shape = sum ? g.owner : g.type;
        Substitution bound;
        if (g.writes) bindWritten(g, bound);
        auto open = params.filter!(p => p.id !in bound).map!(p => cast() p.id).array;
        if (open.length > 0) bindExpected(shape, expected, params, bound);
        auto fromExpected = open.filter!(p => p in bound).array;
        Conformance conformance;
        if (g.func.isValid) conformance = conformanceOf(g.func, bound, site);
        if (params.any!(p => p.id !in bound))
        {
            // An expected type that's already wrong has been reported.
            if (expected == Type.init || !_types.mentionsError(expected)) reportUninferredValue(expr, g, sum);
            foreach (param; params) bound.require(param.id, _types.error);
        }
        else if (conformance.failure !is null)
        {
            reportUnsatisfied(g.span, g.spelled, conformance, fromExpected);
        }
        if (conformance.witnesses.length > 0) _typing.witnesses[g.name] = conformance.witnesses;
        _typing.typeArguments[g.name] = params.map!(p => bound[p.id]).array;
        noteNamed(site, g, sum, conformance.witnesses);
        if (sum) _typing.constructedMembers[expr.id] = _types.substitute(g.member, bound);
        // Without its type arguments the value has no type, rather than one made up from `error`.
        if (params.any!(p => bound[p.id] == _types.error)) return _types.error;
        return _types.substitute(shape, bound);
    }

    /// A call through a value, which has only the name it's written with.
    private CalleeInfo valueCallee(const Expr callee)
    {
        return CalleeInfo(Id!FunctionDecl.init, spelling(callee));
    }

    /// `typed` has the type of each argument that has already been given one, and is otherwise
    /// `Type.init`, or empty when none has. `info` says which function is called, for an error about the call.
    private Type applyCallee(Type calleeType, const CallExpr call, Span span, BodyContext ctx, const(Type)[] typed = null,
        CalleeInfo info = CalleeInfo.init)
    {
        Type typeOf(size_t i) => i < typed.length ? typed[i] : Type.init;
        // Each argument is checked against its parameter when there is one, and synthesized
        // otherwise, so even a wrong call gives every argument a type and its own errors.
        void synthesizeArgs()
        {
            foreach (i, arg; call.args)
            {
                if (typeOf(i) == Type.init) synthesize(arg, ctx);
            }
        }
        if (calleeType == _types.error || calleeType == _types.never)
        {
            synthesizeArgs();
            return calleeType;
        }
        return _types[calleeType].match!(
            (const FunctionData funcData) {
                if (funcData.params.length != call.args.length)
                {
                    synthesizeArgs();
                    _collector.reportError(DiagnosticCode.WrongArgumentCount, span,
                        wrongCountMessage(info.spelled is null ? valueCallee(*call.callee) : info, funcData, call.args.length, ctx.site));
                    return _types.error;
                }
                string[][] places;
                Span[] placeSpans;
                foreach (i, arg; call.args)
                {
                    auto type = typeOf(i);
                    if (!call.isMarked(i))
                    {
                        reportMarkMismatch(call, i, funcData.isMutable(i));
                        passFor(arg, funcData.params[i], info.spelled is null ? spelling(*call.callee) : info.spelled, info.func, call, ctx.site);
                        if (type == Type.init) check(arg, funcData.params[i], ctx);
                        else coerce(arg, type, funcData.params[i], ctx.site);
                        continue;
                    }
                    if (!funcData.isMutable(i))
                    {
                        if (type == Type.init) synthesize(arg, ctx);
                        reportMarkMismatch(call, i, false);
                        continue;
                    }
                    if (checkMutableArgument(arg, funcData.params[i], ctx, type))
                    {
                        places ~= placePath(arg);
                        placeSpans ~= arg.span;
                    }
                }
                reportOverlaps(places, placeSpans,
                    "This overlaps an argument marked `&` before it, and one call can't change a place through two");
                return funcData.ret;
            },
            (_) {
                synthesizeArgs();
                _collector.reportError(DiagnosticCode.NotCallable, span,
                    "Expression of type `%s` is not function-like and cannot be called".format(_types.describe(calleeType)));
                return _types.error;
            },
        );
    }

    /// Whether `expr` is `a?.b` or `a?.f(...)` with the field or call a `Unit`, or a call that can't
    /// finish, which as a statement drops only whether it ran.
    private bool givesUnit(const Expr expr)
    {
        if (auto safe = expr.id in _typing.safeCalls) return safe.called == _types.unit || safe.called == _types.never;
        return expr.kind.match!(
            (const SafeMemberAccess access) {
                auto held = _typing.exprTypes.get(access.object.id, _types.error);
                auto record = _types.isOption(held) ? _types.optionInner(held) : _types.error;
                auto index = expr.id in _typing.fieldIndexes;
                return index !is null && _declarer.fieldsOf(record)[*index].type == _types.unit;
            },
            _ => false,
        );
    }

    /// Whether `object.f(...)` is on a value and some declaration could be `f`. `object?.f(...)`
    /// always is one, for a field as for a function.
    private bool isMethodCall(Id!Expr expr, const MethodCall call)
    {
        return call.safe || (expr in _resolutions.methodLookups) !is null && !isModulePath(*call.receiver);
    }

    /// `x.f(args)`, `x&.f(args)` or `x?.f(args)`: a call of a function with `x` as its first
    /// argument, or a call of a module's function or of a field's. Only the first takes `&.`, which
    /// is reported for the others unless the call is wrong already, since then it's only what made
    /// it miss a function.
    private Type synthesizeMethodCall(const Expr expr, const MethodCall call, BodyContext ctx, Type expected, Fitted* within)
    {
        auto reported = _collector.diagnostics.length;
        Type type;
        if (isMethodCall(expr.id, call))
        {
            type = methodCall(expr, call, ctx, expected, within);
            if (type == _types.error) sayModuleHidden(*call.callee, reported);
        }
        else type = synthesizeCall(expr, call.asWritten, ctx, expected, within);
        if (!call.receiverMarked || (expr.id in _typing.receiverPassed) !is null) return type;
        // A name resolution couldn't find was reported before checking began.
        auto callee = call.callee.span;
        bool inCall(const Diagnostic d) => d.span.file == callee.file && d.span.start >= callee.start && d.span.end <= callee.end;
        if (_collector.diagnostics[reported .. $].any!(d => d.severity == Severity.Error)
            || _collector.diagnostics[0 .. reported].any!(d => d.severity == Severity.Error && inCall(d))) return type;
        if (isModulePath(*call.receiver))
        {
            _collector.reportError(DiagnosticCode.MutabilityMismatch, call.callee.span,
                "`%s` is named through its module, so it's called with `.`: `&.` marks a receiver that a function changes"
                    .format(call.name));
        }
        else rejectMarkedReceiver(call, "`%s` isn't a function the receiver is passed to".format(call.name));
        return _types.error;
    }

    /// When `x` in the member access `access` is a local named like an imported module that has the
    /// member, says so in the first error reported since `reported`, since the module was likely meant.
    private void sayModuleHidden(const Expr access, size_t reported)
    {
        auto hidden = access.id in _resolutions.hiddenModules;
        if (hidden is null || _collector.diagnostics.length == reported) return;
        auto member = access.kind.match!((const MemberAccess m) => m.member, _ => assert(0, "only a member access hides a module"));
        _collector.amend(reported, "\n    `%1$s` here is a local, which hides the module `%1$s`; rename the local to use `%1$s.%2$s`"
            .format(*hidden, member));
    }

    /// `object.f(args)`. A field named `f` comes first; otherwise it's `f(object, args)`, with the
    /// `f` a plain name finds at module level. A receiver with a type of its own was synthesized
    /// to look for the field, so it's an argument that already has its type; one with none is
    /// left to the function as an argument is. `object?.f(args)` is the same call on
    /// `object`'s value, made an option again, or on a call that can fail, `(object?).f(args)`.
    private Type methodCall(const Expr expr, const MethodCall call, BodyContext ctx, Type expected, Fitted* within)
    {
        auto object = call.receiver;
        auto member = call.name;
        if (!call.safe)
        {
            // A receiver with no type of its own has the fields of what it would be with nothing
            // expected, and without the one named it waits for the function as an argument does.
            Type objectType;
            if (hasOwnType(*object))
            {
                objectType = synthesize(*object, ctx);
            }
            else
            {
                auto fallback = aloneType(*object, ctx);
                if (fallback != _types.error && hasField(fallback, member)) objectType = synthesize(*object, ctx);
            }
            return callOn(expr, call, objectType, ctx, expected, within);
        }

        auto held = _declarer.requireTyped(synthesize(*object, ctx), object.span);
        if (!holdsValue(*object, held, "?."))
        {
            foreach (arg; call.args) synthesize(arg, ctx);
            return held == _types.never ? held : _types.error;
        }
        auto passes = (object.id in _typing.failing) !is null;
        auto value = passes ? propagated(*object, held, expr.span, ctx) : _types.optionInner(held);
        // Without a field or a function named `member`, it's the field that's missing.
        if ((expr.id in _resolutions.methodLookups) is null && !hasField(value, member))
        {
            reportNoMember(call.callee.span, passes ? value : held, member, passes);
            foreach (arg; call.args) synthesize(arg, ctx);
            return _types.error;
        }
        // What's expected of the result, as far as it says what's expected of the call.
        auto inner = passes ? expected : expected != Type.init && _types.isOption(expected) ? _types.optionInner(expected) : Type.init;
        auto called = callOn(expr, call, value, ctx, inner, within);
        if (called == _types.error) return called;
        if (!passes && _types.isErrorUnion(called)) return reportFailsInside(expr, call, called);
        auto promotion = object.id in _typing.promotions;
        _typing.safeCalls[expr.id] = SafeCall(called, promotion is null ? Type.init : *promotion);
        _typing.promotions.remove(object.id);
        return passes ? called : throughSafe(called);
    }

    /// The type of `a?.b` or `a?.f(...)`, with `a` an option, when `b` or the call on `a`'s value is
    /// `inner`. It's flat: an option isn't wrapped again.
    private Type throughSafe(Type inner)
    {
        return inner == _types.error || _types.isOption(inner) ? inner : _types.option(inner);
    }

    /// Reports `a?.f(...)`, with `a` an option, calling an `f` that can fail, `called` saying how:
    /// nothing could be done about its error, inside the option.
    private Type reportFailsInside(const Expr expr, const MethodCall call, Type called)
    {
        auto path = writtenPath(*call.receiver);
        reportNoPlace(expr.span, call.name, _types.errorOf(called), call.receiverMarked ? "`?&.`" : "`?.`",
            "take the value out of the option first, as in " ~ (call.receiverMarked
                ? "`mutable val x = %1$s!`, then call `x&.%2$s(...)` and put `x` back".format(path is null ? "option" : path, call.name)
                : "`if val x = %1$s => x.%2$s(...)`, and handle the error of that call".format(path is null ? "option" : path, call.name)));
        return _types.error;
    }

    /// `object.f(args)` with `object` of type `objectType`, as `methodCall` describes, or
    /// `object?.f(args)` on its value. `object&.f(args)` passes the receiver as a `&` argument, to a
    /// function that changes its first argument, which only it can call.
    private Type callOn(const Expr expr, const MethodCall call, Type objectType, BodyContext ctx, Type expected, Fitted* within)
    {
        auto object = call.receiver;
        auto member = call.name;
        if (objectType == _types.error || objectType != Type.init && hasField(objectType, member))
        {
            auto calleeType = fieldOf(*call.callee, member, objectType, call.typeArgs);
            _typing.exprTypes[call.callee.id] = calleeType;
            return applyCallee(calleeType, call.asWritten, expr.span, ctx);
        }

        auto lookup = distinct(_resolutions.methodLookups[expr.id]);
        const made = call.receiverFirst;
        _typing.receiverPassed[expr.id] = true;
        auto receiver = objectType == Type.init ? Type.init : _declarer.requireTyped(objectType, object.span);
        auto typed = new Type[made.args.length];
        typed[0] = receiver;
        auto reported = _collector.diagnostics.length;
        scope (exit) noteOtherCounts(reported, made, lookup);

        auto chosen = chosenOn(*call.callee, call.name, call.typeArgs, made, typed, lookup, ctx);
        if (chosen.unchosen)
        {
            if (chosen.first == Misfit.unmarkedReceiver) reportUnmarked(call);
            _typing.exprTypes[call.callee.id] = _types.error;
            typeUnchosen(made, typed, ctx);
            return _types.error;
        }
        _typing.exprTypes[call.callee.id] = chosen.type;
        if (chosen.info.func.isValid) _typing.methodCallees[expr.id] = chosen.info.func;
        if (!receiverFits(member, chosen.type, receiver, call.callee.span))
        {
            return applyCallee(_types.error, made, expr.span, ctx, typed);
        }
        return finishCall(expr, chosen, made, expected, ctx, typed, within, &call);
    }

    /// The function a method call of `name` through `callee`, made into `made`, calls with its
    /// receiver first: the one function of its name, or the one `lookup` chooses. `typed` has the
    /// receiver's type.
    private Chosen chosenOn(const Expr callee, string name, const(TypeExpr)[] typeArgs, const CallExpr made, Type[] typed,
        const Candidates lookup, BodyContext ctx)
    {
        Id!FunctionDecl function_;
        if (lookup.count == 1)
        {
            function_ = cast() lookup.groups.joiner.front;
        }
        else if (typed[0] != _types.error)
        {
            auto choice = chooseFunction(callee, name, typeArgs, lookup, made, typed, true, ctx);
            if (!choice.found) return Chosen.failed(choice.misfit);
            if (!choice.candidate.isValid)
            {
                auto unmade = Chosen.neverMade(choice.neverMade, name);
                unmade.first = choice.misfit;
                return unmade;
            }
            function_ = choice.candidate.func;
        }
        if (!function_.isValid) return Chosen.failed(Misfit.none);
        settleResult(function_);
        Chosen chosen;
        chosen.type = _typing.symbolTypes[SymbolId(function_)];
        chosen.generic = genericOf(function_, callee, name, typeArgs);
        chosen.written = typeArgs;
        chosen.info = CalleeInfo(function_, name, true, lookup.count > 1);
        chosen.first = markMeets(made, 0, signatureOf(chosen.type).isMutable(0), true);
        return chosen;
    }

    /// Reports `x.f()` reaching a function that changes `x`, which is written `x&.f()`, and can't
    /// be after `?.`.
    private void reportUnmarked(const MethodCall call)
    {
        if (call.safe)
        {
            receiverChangeable(*call.receiver, call.name, true);
            return;
        }
        auto path = writtenPath(*call.receiver);
        _collector.reportError(DiagnosticCode.MutabilityMismatch, call.callee.span, path is null
            ? "`%1$s` changes its first argument, so a call of it marks the receiver: write `&.%1$s(...)` for `.%1$s(...)`"
                .format(call.name)
            : "`%1$s` changes its first argument, so a call of it marks the receiver: write `%2$s&.%1$s(...)`"
                .format(call.name, path));
    }

    /// What a call calls once it's chosen: a module-level function, generic or not, a nested
    /// `def`, or a function value, with what its messages need.
    private struct Chosen
    {
        /// The callee's function type, for a generic one in terms of its type parameters, for a
        /// method call, a nested `def` or a function that isn't generic; otherwise `Type.init`.
        Type type;
        /// Found for a generic function or constructor.
        Generic generic;
        /// Called as a function value is: a nested `def`, or what a call that's never made is
        /// checked against.
        bool asValue;
        /// The type arguments written on the callee.
        const(TypeExpr)[] written;
        /// `info.func` is valid for a module-level function.
        CalleeInfo info;
        /// How a method call's receiver meets its parameter: `markedReceiver` when the call means
        /// `x = f(x, args)`, and, with nothing chosen, `unmarkedReceiver` when only functions
        /// changing the receiver fit. `none` for any other call.
        Misfit first;
        /// Whether nothing could be chosen, which has been reported unless `first` says otherwise.
        bool unchosen;

        static Chosen failed(Misfit first) => Chosen(Type.init, Generic.init, false, null, CalleeInfo.init, first, true);

        static Chosen neverMade(Type type, string spelled) =>
            Chosen(type, Generic.init, true, null, CalleeInfo(Id!FunctionDecl.init, spelled));
    }

    /// Checks `call` against what it chose, as `chosen.first` says: `x = f(x, args)` for
    /// `markedReceiver`, and otherwise a call of it. `method` is the method call `call` was made
    /// from, whose receiver a function that changes it has to be able to change.
    private Type finishCall(const Expr expr, const Chosen chosen, const CallExpr call, Type expected, BodyContext ctx,
        ref Type[] typed, Fitted* within, const(MethodCall)* method = null)
    {
        final switch (chosen.first)
        {
            case Misfit.none:
                if (method !is null && signatureOf(chosen.type).isMutable(0)
                    && !receiverChangeable(*method.receiver, method.name, false))
                {
                    return applyCallee(_types.error, call, expr.span, ctx, typed);
                }
                return applyChosen(expr, chosen, call, expected, ctx, typed, within);
            case Misfit.unmarkedReceiver:
                reportUnmarked(*method);
                return applyCallee(_types.error, call, expr.span, ctx, typed);
            case Misfit.markedReceiver:
                if (typed[0] == Type.init) typed[0] = synthesize(call.args[0], ctx);
                return fallBack(expr, chosen, call.firstUnmarked, typed[0], method.safe, ctx, typed);
            case Misfit.arity, Misfit.mark, Misfit.type, Misfit.bound:
                assert(0, "a chosen function's first argument meets its parameter, or a method call's receiver misses by its mark");
        }
    }

    /// Checks `call` against the function `chosen`, with `typed` as `applyCallee` takes it.
    private Type applyChosen(const Expr expr, const Chosen chosen, const CallExpr call, Type expected, BodyContext ctx,
        const(Type)[] typed, Fitted* within)
    {
        if (chosen.asValue)
        {
            _typing.exprTypes[call.callee.id] = chosen.type;
            return applyCallee(chosen.type, call, expr.span, ctx, typed);
        }
        if (chosen.generic.found)
        {
            return applyGeneric(expr, chosen.generic, call, expected, ctx, typed, chosen.info.hasReceiver, chosen.info.overloaded,
                within);
        }
        // A function named directly is called, not used as a value, so an intrinsic can be.
        if (chosen.info.func.isValid)
        {
            rejectTypeArguments(chosen.written, chosen.info.spelled, call.callee.span);
            _typing.exprTypes[call.callee.id] = chosen.type;
            return applyCallee(chosen.type, call, expr.span, ctx, typed, chosen.info);
        }
        return applyCallee(synthesize(*call.callee, ctx), call, expr.span, ctx);
    }

    /// `x&.f(args)` calling an `f` that doesn't change its first argument, which means
    /// `x = f(x, args)`, as `a += b` means `a = a + b`. `made` is the call with `x` passed as
    /// a value, of type `placeType`. `x` is read as the call's first argument and written when it
    /// returns, as a compound assignment reads and writes its place, so no other argument can write
    /// the local `x` starts at. Its value is `()`.
    private Type fallBack(const Expr expr, const Chosen chosen, const CallExpr made, Type placeType, bool safe,
        BodyContext ctx, const(Type)[] typed)
    {
        auto name = chosen.info.spelled;
        auto place = made.args[0];
        auto changeable = placeType != _types.error && receiverChangeable(place, name, false, true);
        auto reported = _collector.diagnostics.length;
        auto called = applyChosen(expr, chosen, made, placeType == _types.error ? Type.init : placeType, ctx, typed, null);
        // An argument that doesn't fit is the error, not the assignment it would make.
        auto wrong = _collector.diagnostics[reported .. $].any!(d => d.severity == Severity.Error);
        auto writes = writesFallbackPlace(made, name);
        if (!changeable || wrong || writes || called == _types.error || _types.mentionsError(called)) return _types.error;
        if (!isAssignable(called, placeType))
        {
            auto path = writtenPath(place);
            if (_types.isErrorUnion(called) && isAssignable(_types.successOf(called), placeType))
            {
                auto reason = _types.errorOf(called);
                reportNoPlace(expr.span, name, reason, safe ? "`?&.`" : "`&.`", (safe
                    ? "take the value out of the option first, as in `if val x = %1$s => { %1$s = x.%2$s(...)%3$s }`"
                    : "write it out, as in `%1$s = %1$s.%2$s(...)%3$s`").format(path, name, markFor(reason, ctx)));
                return _types.error;
            }
            auto gives = "`%s` gives `%s`, not `%s`".format(name, _types.describe(called), _types.describe(placeType));
            _collector.reportError(DiagnosticCode.TypeMismatch, expr.span, safe
                ? "`%1$s?&.%2$s(...)` replaces the value in `%1$s` with `%2$s`'s result here, since no `%2$s` that changes its first argument fits, and %3$s"
                    .format(path, name, gives)
                : "`%1$s&.%2$s(...)` means `%1$s = %1$s.%2$s(...)` here, since no `%2$s` that changes its first argument fits, and %3$s"
                    .format(path, name, gives));
            return _types.error;
        }
        _typing.fallbacks[expr.id] = placeType;
        return _types.unit;
    }

    /// Whether an argument of `made`, which is `x = f(x, args)` for a call of `name` with `x`
    /// marked, writes the local `x` starts at, reporting it: `x` was read before the arguments
    /// were evaluated, and is written after the call.
    private bool writesFallbackPlace(const CallExpr made, string name)
    {
        auto path = writtenPath(made.args[0]);
        auto local = placeRoot(made.args[0]);
        if (path is null || local is null) return false;
        auto symbol = local.id in _resolutions.resolutions;
        if (symbol is null) return false;
        auto root = local.kind.match!((const Identifier i) => i.name, _ => "");
        foreach (i, ref arg; made.args[1 .. $])
        {
            Span write;
            auto start = made.isMarked(i + 1) ? placeRoot(arg) : null;
            if (start !is null && (start.id in _resolutions.resolutions) !is null && _resolutions.resolutions[start.id] == *symbol)
            {
                write = arg.span;
            }
            else if (!writeOf(arg, *symbol, write)) continue;
            _collector.reportError(DiagnosticCode.CompoundValueWritesPlace, write,
                "This writes `%s`, in a call that means `%s = %s` since `%s` doesn't change its first argument, so `%s` is read before this argument and written after the call; work the argument out in a `val` first"
                    .format(root, path, "%s.%s(...)".format(path, name), name, path));
            return true;
        }
        return false;
    }

    /// `e` as written when it's a name or a field path rooted at one, or null.
    private static string writtenPath(const Expr e)
    {
        return e.kind.match!(
            (const Identifier i) => i.typeArgs.length == 0 ? i.name : null,
            (const MemberAccess access) {
                auto object = writtenPath(*access.object);
                return object is null || access.typeArgs.length > 0 ? null : object ~ "." ~ access.member;
            },
            _ => null,
        );
    }

    /// Reports `call`'s receiver marked with `&.` where nothing takes it as a `&` argument.
    private void rejectMarkedReceiver(const MethodCall call, string why)
    {
        _collector.reportError(DiagnosticCode.MutabilityMismatch, call.callee.span,
            "%s, so it's called with `.` and not `&.`, which passes the receiver to a function that changes it".format(why));
    }

    /// Whether a receiver of type `receiver` can be the first argument of a function of type
    /// `functionType`, reporting why not. Its type is checked as any argument's is.
    private bool receiverFits(string member, Type functionType, Type receiver, Span calleeSpan)
    {
        if (receiver == _types.error) return false;
        if (signatureOf(functionType).params.length > 0) return true;
        _collector.reportError(DiagnosticCode.WrongArgumentCount, calleeSpan,
            "`%s` takes no arguments, so it can't be called on a value".format(member));
        return false;
    }

    /// Whether `object`, the receiver of a call of `member`, which changes it or, with `assigns`,
    /// whose result is assigned to it, is a place it can change, reporting why not. What's before
    /// `?.` (`safe`) never is.
    private bool receiverChangeable(const Expr object, string member, bool safe, bool assigns = false)
    {
        if (safe)
        {
            auto path = writtenPath(object);
            _collector.reportError(DiagnosticCode.InvalidAssignmentTarget, object.span,
                "`%s` changes its first argument, and what's before `?.` isn't a place it can change; %s"
                    .format(member, path is null ? "take the value out into a `mutable val` first"
                        : "to change the value in `%1$s` where it is, write `%1$s?&.%2$s(...)`".format(path, member)));
            return false;
        }
        refusesPlace(object, true, BodyContext.init);
        if (namesPlace(object)) return checkAssignable(object, (assigns ? "assigned `%s`'s result" : "changed by `%s`").format(member));
        auto propagated = object.kind.match!((const PropagateExpr p) => writtenPath(*p.operand), _ => null);
        _collector.reportError(DiagnosticCode.InvalidAssignmentTarget, object.span,
            (assigns ? "`&.%1$s` gives the receiver `%1$s`'s result" : "`%1$s` changes its first argument").format(member)
                ~ ", so the receiver has to be a place: a `mutable val`, a `mutable` parameter or a field of one; "
                ~ (propagated is null ? "name this value with a `mutable val` first"
                    : "`%1$s?` gives a value, so to change the value in `%1$s` where it is, write `%1$s?&.%2$s(...)`, with `?&.` together"
                        .format(propagated, member)));
        return false;
    }

    /// Whether `e` is a name, or a field of a field of one, whatever it names.
    private static bool namesPlace(const Expr e)
    {
        return e.kind.match!(
            (const Identifier _) => true,
            (const MemberAccess access) => namesPlace(*access.object),
            _ => false,
        );
    }

    /// Whether `e` is a place a call can change, as `checkAssignable` would find it for a
    /// `mutable` argument, without reporting anything.
    private bool isMutablePlace(const Expr e)
    {
        return e.kind.match!(
            (const Identifier _) {
                auto symbol = e.id in _resolutions.resolutions;
                if (symbol is null) return false;
                return (*symbol).match!(
                    (const Id!VarDecl local) => _resolutions.declarations.locals[local].mutable,
                    (const Id!Param param) => _resolutions.declarations.params[param].mutable,
                    _ => false,
                );
            },
            (const MemberAccess access) => (e.id in _typing.sharedFieldReads) is null && isMutablePlace(*access.object),
            _ => false,
        );
    }

    private bool hasField(Type type, string name)
    {
        return _declarer.fieldsOf(type).canFind!(f => f.name == name);
    }

    /// A `mutable` argument is written back when the call returns, so it must be a place of exactly
    /// the parameter's type. Whether it's one that can be overlap-checked. `type` is the argument's,
    /// when it's been synthesized already.
    private bool checkMutableArgument(const Expr arg, Type param, BodyContext ctx, Type type = Type.init)
    {
        if (type == Type.init) type = synthesize(arg, ctx);
        if (type == _types.error) return false;
        if (!checkAssignable(arg, "marked `&`"))
        {
            refusesPlace(arg, true, ctx);
            return false;
        }
        if (type == param || _types.mentionsError(param)) return true;
        _collector.reportError(DiagnosticCode.TypeMismatch, arg.span,
            "An argument marked `&` is written back, so it has to be exactly `%s`, not `%s`"
                .format(_types.describe(param), _types.describe(type)));
        return false;
    }

    /// For the calls that aren't to a function, which can't take a `mutable` argument.
    private void rejectMutableArguments(const CallExpr call)
    {
        foreach (i; 0 .. call.args.length) reportMarkMismatch(call, i, false);
    }

    /// `object with (a = 1, b.c = 2)`: a copy of `object`, so it has `object`'s type, and each value
    /// is checked as an assignment to that field would be.
    private Type synthesizeWith(const Expr expr, const WithExpr with_, BodyContext ctx)
    {
        auto objectType = _declarer.requireTyped(synthesize(*with_.object, ctx), with_.object.span);
        if (objectType == _types.never)
        {
            foreach (ref update; with_.updates) synthesize(update.value, ctx);
            return objectType;
        }

        size_t[][] indexes;
        string[][] paths;
        Span[] spans;
        foreach (ref update; with_.updates)
        {
            size_t[] steps;
            auto fieldType = updatedField(objectType, update, steps);
            check(update.value, fieldType, ctx);
            indexes ~= steps;
            if (fieldType == _types.error) continue;
            paths ~= update.path.dup;
            spans ~= update.span;
        }
        reportOverlaps(paths, spans, "This overlaps an update before it, and one `with` can't change a place twice");
        _typing.updatePaths[expr.id] = indexes;
        return objectType;
    }

    /// The type of the field `update` writes, reached from `object`, with the field index of each
    /// step of its path in `steps`.
    private Type updatedField(Type object, const FieldUpdate update, out size_t[] steps)
    {
        auto type = object;
        foreach (name; update.path)
        {
            if (type == _types.error) return type;
            auto fields = _declarer.fieldsOf(type);
            auto index = fields.countUntil!(f => f.name == name);
            if (index < 0)
            {
                auto shared_ = sharedFieldsOf(type).canFind!(f => f.name == name);
                _collector.reportError(DiagnosticCode.UnknownMember, update.span, shared_
                    ? "`%s` is a shared field of `%s`, whose values belong to its members, so `with` can't change it"
                        .format(name, _types.describe(type))
                    : "Type `%s` has no field named `%s`".format(_types.describe(type), name));
                return _types.error;
            }
            steps ~= index;
            type = fields[index].type;
        }
        return type;
    }

    private Type synthesizeMemberAccess(const Expr expr, const MemberAccess member, BodyContext ctx, Type expected)
    {
        // `std.math.pow`: resolution already found the declaration, or the functions it could be.
        if (auto candidates = expr.id in _resolutions.overloads) return overloadedValue(expr, distinct(*candidates), expected, ctx.site);
        if (auto symbol = expr.id in _resolutions.resolutions) return namedValue(expr, *symbol, expected, ctx.site);
        // `std.math.nope` or `std.nope`: resolution reported it.
        if (isModulePath(*member.object)) return _types.error;

        auto object = synthesize(*member.object, ctx);
        if (object == _types.never) return object;
        auto reported = _collector.diagnostics.length;
        auto type = fieldOf(expr, member.member, object, member.typeArgs);
        if (type == _types.error) sayModuleHidden(expr, reported);
        return type;
    }

    /// The field `member` names on a value of `objectType`, reported if there's none, and its
    /// `written` type arguments reported once it's found, since a field takes none.
    private Type fieldOf(const Expr expr, string member, Type objectType, const(TypeExpr)[] written = null)
    {
        if (written.length > 0) _declarer.resolveTypeArguments(written);
        if (objectType == _types.error) return _types.error;

        void rejectWritten()
        {
            if (written.length == 0) return;
            _collector.reportError(DiagnosticCode.WrongTypeArgumentCount, expr.span,
                "`%s` is a field, which takes no type arguments".format(member));
        }
        auto fields = _declarer.fieldsOf(objectType);
        foreach (i, field; fields)
        {
            if (field.name == member)
            {
                rejectWritten();
                _typing.fieldIndexes[expr.id] = i;
                return field.type;
            }
        }
        auto shared_ = sharedFieldRead(expr, member, objectType);
        if (shared_ != Type.init)
        {
            rejectWritten();
            return shared_;
        }
        auto hint = "";
        auto object = (expr.id in _resolutions.methodLookups) is null ? null
            : expr.kind.match!((const MemberAccess access) => writtenPath(*access.object), _ => null);
        if (object !is null)
        {
            hint = "; `(%1$s.%2$s)(...)` calls a value held in `%1$s`, and `%1$s.%2$s(...)` calls the function `%2$s` with `%1$s`"
                .format(object, member);
        }
        _collector.reportError(DiagnosticCode.UnknownMember, expr.span,
            "Type `%s` has no member named `%s`%s".format(_types.describe(objectType), member, hint));
        return _types.error;
    }

    /// The type of the shared field `member` of a value of `objectType`, recorded as read by
    /// `expr`, or `Type.init` if it has no such shared field.
    private Type sharedFieldRead(const Expr expr, string member, Type objectType)
    {
        foreach (i, field; sharedFieldsOf(objectType))
        {
            if (field.name != member) continue;
            _typing.sharedFieldReads[expr.id] = i;
            return field.type;
        }
        return Type.init;
    }

    private bool isModulePath(const Expr expr)
    {
        return (expr.id in _resolutions.modulePaths) !is null;
    }

    /// Whether `symbol` is a nested `def` whose result type is being worked out from the body at
    /// `site`, which is reported the first time.
    private bool usesUnsettled(SymbolId symbol, Site site)
    {
        auto local = symbol.match!((const Id!VarDecl l) => l, _ => Id!VarDecl.init);
        if (!local.isValid) return false;
        for (auto nested = site.unsettled; nested !is null; nested = nested.outer)
        {
            if (nested.self != local) continue;
            // An attempt would drop the report, so it's left for the check that stands.
            if (_trying > 0) return true;
            if (!nested.usedItself)
            {
                auto name = _resolutions.declarations.locals[local].name;
                _collector.reportError(DiagnosticCode.RecursiveResultType, nested.written,
                    ("The type `%s` returns is worked out from its body, which uses `%s` before that's known; "
                        ~ "write the type it returns out").format(name, name));
            }
            nested.usedItself = true;
            return true;
        }
        return false;
    }

    private Type symbolType(SymbolId symbol)
    {
        symbol.match!((const Id!FunctionDecl f) => settleResult(f), (const Id!ConstDecl c) => settleConstant(c), (_) {});
        if (auto type = symbol in _typing.symbolTypes)
        {
            noteRead(symbol, *type);
            return *type;
        }
        // A module used as a value; name resolution has already reported it.
        if (symbol.match!((const Id!Module _) => true, _ => false)) return _types.error;
        // This should never happen: every symbol that can be resolved should have a type.
        _collector.reportError(DiagnosticCode.CompilerFailure, Span.init,
            "The compiler has a bug: no type found for symbol %s".format(symbol.to!string));
        return _types.error;
    }

    private Type synthesizeWhile(const WhileExpr while_, Span span, BodyContext ctx)
    {
        if (while_.binding is null)
        {
            auto condType = synthesize(*while_.condition, ctx);
            requireAssignable(condType, _types.bool_, while_.condition.span);
        }
        else
        {
            checkOptionBinding(*while_.binding, "while val", ctx);
        }
        checkLoopBody(*while_.body, ctx);
        return _types.unit;
    }

    private Type synthesizeFor(const Expr expr, const ForExpr for_, BodyContext ctx)
    {
        auto iterable = &for_.binding.value;
        auto range = asRange(iterable);
        _typing.symbolTypes[SymbolId(for_.binding.id)] = range is null
            ? synthesizeForValue(expr, *iterable, ctx)
            : synthesizeForRange(*iterable, *range, ctx);
        checkLoopBody(*for_.body, ctx);
        return _types.unit;
    }

    /// The element type of what a `for` loops over, which isn't `a..b`: an array, or a value that
    /// `next` takes.
    private Type synthesizeForValue(const Expr for_, const Expr iterable, BodyContext ctx)
    {
        auto type = _declarer.requireTyped(synthesize(iterable, ctx), iterable.span);
        if (_types.isArray(type)) return _types.arrayElement(type);
        if (type == _types.error || type == _types.never) return type;
        // The one the compiler builds for `a..b`, looped over as `a..b` is, which never needs its length.
        if (isInterval(type) && _types.isInteger(_types.nominalArgs(type)[0]))
        {
            _typing.intervalLoops[for_.id] = true;
            return _types.nominalArgs(type)[0];
        }
        auto element = loopElement(for_, iterable, type, ctx);
        if (element != Type.init) return element;
        _collector.reportError(DiagnosticCode.InvalidOperand, iterable.span,
            "`for` needs an array, a range, or a value that `next` takes; got `%s`"
                .format(_types.describe(type)));
        return _types.error;
    }

    /// A function that syntax calls, as `syntaxFunction` finds it.
    private struct SyntaxUse
    {
        /// Not found for a call that's never made, which `signature` alone says how to check.
        FunctionUse use;
        /// With the type arguments filled in.
        FunctionData signature;
        /// Whether finding it was reported as an error.
        bool failed;

        bool found() const => signature.ret != Type.init;
    }

    /// What `for` yields from a `type` that isn't an array or an interval: the element of the
    /// type's conformance to `lang`'s `Range`, whose `next` steps it. A type that isn't a `Range`
    /// and is an `Iterable` is stepped through the range its `iterate` gives. Inside a generic
    /// function, a type parameter's bounds say what it is. `Type.init` when there's no `lang`.
    private Type loopElement(const Expr for_, const Expr iterable, Type type, BodyContext ctx)
    {
        auto range = rangeDecl();
        if (!range.isValid) return Type.init;
        if (!_loopElement.id.isValid) _loopElement = TypeParam(_ids.next!TypeParam, "T", iterable.span);
        Substitution bound;
        auto found = lookUp(Goal(range, type, [_types.parameter(_loopElement.id, "T")]), [_loopElement], bound, ctx.site, 0);
        if (found.holds && _loopElement.id in bound)
        {
            auto next = found.witnesses[0];
            _typing.loops[for_.id] = LoopFunctions(FunctionUse(next.func, next.typeArgs, next.witnesses));
            noteUse(ctx.site, iterable.span, next.func, next.typeArgs, next.witnesses);
            return bound[_loopElement.id];
        }

        auto collection = iterableDecl();
        if (!_loopRange.id.isValid) _loopRange = TypeParam(_ids.next!TypeParam, "R", iterable.span);
        Substitution gives;
        auto made = lookUp(Goal(collection.isValid ? collection : range, type, [_types.parameter(_loopRange.id, "R")]),
            [_loopRange], gives, ctx.site, 0);
        if (collection.isValid && made.holds && _loopRange.id in gives)
        {
            auto stepped = gives[_loopRange.id];
            Substitution inner;
            auto steps = lookUp(Goal(range, stepped, [_types.parameter(_loopElement.id, "T")]), [_loopElement], inner, ctx.site, 0);
            if (!steps.holds || _loopElement.id !in inner)
            {
                _collector.reportError(DiagnosticCode.InvalidOperand, iterable.span,
                    "`for` loops over what `iterate` gives for a `%s`, and `%s` isn't a `Range`: %s".format(_types.describe(type),
                        _types.describe(stepped), steps.failure is null ? "nothing says what it gives" : steps.failure));
                return _types.error;
            }
            auto iterate = made.witnesses[0];
            auto next = steps.witnesses[0];
            _typing.loops[for_.id] = LoopFunctions(FunctionUse(next.func, next.typeArgs, next.witnesses),
                FunctionUse(iterate.func, iterate.typeArgs, iterate.witnesses));
            noteUse(ctx.site, iterable.span, iterate.func, iterate.typeArgs, iterate.witnesses);
            noteUse(ctx.site, iterable.span, next.func, next.typeArgs, next.witnesses);
            return inner[_loopElement.id];
        }

        _collector.reportError(DiagnosticCode.InvalidOperand, iterable.span, "`for` loops over a `Range` or an `Iterable`, and `%s` is neither: %s"
            .format(_types.describe(type), found.failure is null ? "nothing says what it gives" : found.failure));
        return _types.error;
    }

    /// The function `name` that `syntax` at `at` calls with `args`, chosen as a call is from the
    /// functions resolution found there, with its type arguments bound by the arguments. An
    /// argument with a type in `typed` has it already: it's been synthesized, or it's a placeholder
    /// for a value with no expression, which the caller checks. The rest are checked against their
    /// parameters. Not found when no function takes them, which is reported when `required`;
    /// failed when finding one reported an error. `shown` is how a missing function is reported
    /// to take its arguments, in place of the first argument's type.
    private SyntaxUse syntaxFunction(const Expr at, Span span, string name, string syntax, const(Expr)[] args,
        Type[] typed, BodyContext ctx, bool required = true, string[] shown = null, string hint = null)
    {
        SyntaxUse failed;
        failed.failed = true;
        void typeTheRest()
        {
            foreach (i, arg; args)
            {
                if (typed[i] == Type.init) checkArgument(arg, _types.error, ctx);
            }
        }

        auto lookups = at.id in _resolutions.operatorLookups;
        auto recorded = lookups is null ? null : name in *lookups;
        const(Candidates)* lookup = recorded is null ? null : [distinct(*recorded)].ptr;
        // What's indexed or looped over is what a reader looks for the function by.
        bool takesFirst(Id!FunctionDecl f)
        {
            auto params = signatureOf(f).params;
            auto typeParams = _resolutions.typeParamsOf(f);
            if (params.length != args.length) return false;
            Substitution open;
            foreach (param; typeParams) open[param.id] = _types.error;
            auto fit = typed[0] == Type.init ? fitOf(args[0], _types.substitute(params[0], open), ctx)
                : typedFit(typed[0], params[0], typeParams, false);
            return fit != Fit.none;
        }
        if (lookup is null || !lookup.groups.joiner.any!takesFirst)
        {
            if (!required) return SyntaxUse.init;
            typeTheRest();
            auto taken = shown is null ? "a `%s`".format(_types.describe(typed[0]))
                : shown.join(" and ");
            _collector.reportError(DiagnosticCode.InvalidOperand, shown is null && args[0].id.isValid ? args[0].span : span,
                "%s calls `%s`, and no `%s` here takes %s%s".format(syntax, name, name, taken, hint is null ? "" : "; " ~ hint));
            return failed;
        }
        // Each argument with a type of its own is synthesized once, so it's fitted by its type.
        foreach (i, arg; args)
        {
            if (typed[i] == Type.init && hasOwnType(arg)) typed[i] = synthesize(arg, ctx);
        }
        auto call = CallExpr(null, cast(Expr[]) args);
        // An operator whose function is the only one taking as many operands calls it as if there
        // were no others, as a call of it would, so what's wrong is reported at the operand.
        auto taking = lookup.groups.joiner.filter!(f => signatureOf(f).params.length == args.length).array;
        SyntaxUse passed(SyntaxUse found)
        {
            foreach (i, arg; args)
            {
                if (!arg.id.isValid) continue;
                if (typed[i] != Type.init) coerce(arg, typed[i], found.signature.params[i], ctx.site);
                else checkArgument(arg, found.signature.params[i], ctx);
            }
            return found;
        }
        Id!FunctionDecl function_;
        if (shown !is null && taking.length == 1) function_ = cast() taking[0];
        else
        {
            Candidates fitting;
            Trial[][] tried;
            foreach (group; lookup.groups)
            {
                Trial[] fits;
                Trial[] all;
                foreach (f; group)
                {
                    auto trial = arityTrial(Candidate(f), args.length, 0);
                    if (trial.fitsAll) fitTrial(trial, call, typed, null, false, ctx);
                    all ~= trial;
                    if (trial.fitsAll) fits ~= trial;
                }
                tried ~= all;
                fitting.groups ~= fits.map!(t => t.candidate.func).array;
            }
            fitting.sources = lookup.sources.dup;
            auto reportable = !typed.any!(t => t != Type.init && _types.mentionsError(t));
            if (fitting.count == 0)
            {
                if (!required) return SyntaxUse.init;
                typeTheRest();
                if (reportable) reportNoOverload(span, name, tried);
                return failed;
            }

            auto named = Expr(Id!Expr.init, span, ExprKind(Identifier(name)));
            auto choice = chooseFunction(named, name, null, fitting, call, typed, false, ctx);
            if (choice.neverMade != Type.init) return passed(SyntaxUse(FunctionUse.init, signatureOf(choice.neverMade)));
            function_ = choice.candidate.func;
        }
        if (!function_.isValid)
        {
            typeTheRest();
            return failed;
        }

        auto params = _resolutions.typeParamsOf(function_);
        auto signature = signatureOf(function_);
        Binding binding;
        binding.typed = typed;
        bindCall(binding, signature, signature.ret, params, function_, call, Type.init, ctx, span);
        auto bound = binding.bound;
        void typeUnchecked()
        {
            foreach (i, arg; args)
            {
                if (typed[i] == Type.init && arg.id.isValid) synthesize(arg, ctx);
            }
        }
        auto unbound = params.filter!(p => p.id !in bound);
        if (!unbound.empty)
        {
            typeUnchecked();
            _collector.reportError(DiagnosticCode.CannotInferTypeArgument, span,
                "%s uses `%s: %s` here, but nothing it passes says what its `%s` is".format(syntax, name,
                    _types.describe(symbolType(SymbolId(function_))), unbound.front.name));
            return failed;
        }
        auto conformance = conformanceOf(function_, bound, ctx.site);
        if (conformance.failure !is null)
        {
            typeUnchecked();
            _collector.reportError(conformance.tooDeep ? DiagnosticCode.BoundSearchTooDeep : DiagnosticCode.UnsatisfiedBound, span,
                "%s calls `%s`, and `%s` %s".format(syntax, name, overloadLabel(function_), conformance.failure));
            return failed;
        }
        return passed(SyntaxUse(FunctionUse(function_, params.map!(p => bound[p.id]).array, conformance.witnesses),
            signatureOf(_types.substitute(symbolType(SymbolId(function_)), bound))));
    }

    /// A function that syntax uses, as an error message names it, with its signature.
    private string describeUse(string name, const SyntaxUse use)
    {
        return "%s: %s".format(name, _types.describe(symbolType(SymbolId(use.use.func))));
    }

    /// The type of a `for` range's bounds, which is also its own type and that of each value.
    /// Only integers count, and a literal takes the type of the number beside it.
    private Type synthesizeForRange(const Expr expr, const RangeExpr range, BodyContext ctx)
    {
        auto type = rangeBounds(expr, range, "`for` needs a range of integers", ctx);
        _typing.exprTypes[expr.id] = type;
        return type;
    }

    /// The bounds of `a..b`, typed as `interval<T: integer>(a: T, b: T)`: the one integer type
    /// they share, or with `interval` the `Interval` of it, which is what `expected` is expected
    /// of. `problem` begins the error for bounds that aren't integers, and `within` is as for
    /// `synthesizeExact`.
    private Type rangeBounds(const Expr expr, const RangeExpr range, string problem, BodyContext ctx,
        bool interval = false, Type expected = Type.init, Fitted* within = null)
    {
        auto param = formParam("Range bounds");
        auto bound = _declarer.parameterType(param);
        auto result = interval ? intervalOf(bound, expr.span) : bound;
        if (result == _types.error)
        {
            synthesize(*range.start, ctx);
            synthesize(*range.end, ctx);
            return result;
        }
        auto form = Form([*range.start, *range.end], [bound, bound], result, [param]);
        // An end with a type of its own is typed first, so that what's wrong with a method call
        // there is reported as that, and not again as a bound.
        if (hasOwnType(*range.end)) form.typed = [Type.init, rangeEnd(*range.end, synthesize(*range.end, ctx))];
        auto type = rangeEnd(*range.end, formed(expr.id, expr.span, form, expected, ctx, within));
        if (form.typed.length > 0 && form.typed[1] == _types.error) return _types.error;
        if (type == _types.error || type == _types.never) return type;
        auto element = interval ? _types.nominalArgs(type)[0] : type;
        if (element == _types.never) return element;
        if (!_types.isInteger(element))
        {
            _collector.reportError(DiagnosticCode.InvalidOperand, expr.span,
                "%s, got `%s`".format(problem, _types.describe(element)));
            return _types.error;
        }
        return type;
    }

    /// The type `typed` gives the end of `a..b`. A method call written after a range is part of
    /// its end, since `0..10.map(f)` is `0..(10.map(f))`, so an error about the call itself, and
    /// not about something inside its receiver or arguments, says so.
    private Type rangeEnd(const Expr end, lazy Type typed)
    {
        auto reported = _collector.diagnostics.length;
        auto type = typed;
        auto call = end.kind.match!((ref const MethodCall c) => &c, _ => null);
        auto access = call is null ? null : (*call.callee).kind.match!((ref const MemberAccess a) => &a, _ => null);
        if (access is null || isModulePath(*access.object)) return type;

        bool inside(Span span, Span part) => span.start >= part.start && span.end <= part.end;
        bool aboutCall(const Diagnostic d)
        {
            auto receiver = access.object.span;
            if (inside(d.span, receiver) && d.span != receiver) return false;
            return !call.args.any!(a => inside(d.span, a.span));
        }
        auto method = access.member;
        auto hint = "`a..b.%s(...)` calls `%s` on `b`, so to call it on the range, write `(a..b).%s(...)`";
        // Reported once, as the call, and not again as a bound.
        auto amended = _collector.amendFirstErrorSince(reported, hint.format(method, method, method), &aboutCall);
        return amended ? _types.error : type;
    }

    /// `break` and `continue` act on the loop whose body holds them, so a condition or what a
    /// `for` loops over isn't part of this and they belong to any loop around it.
    private void checkLoopBody(const Expr body, BodyContext ctx)
    {
        ctx.inLoop = true;
        checkDiscarded(body, ctx);
    }

    /// What `dg` gives when it checks the true branch of `if_`, inside which what an `if type`
    /// asks holds for its type.
    private T trueBranch(T)(const IfExpr if_, scope T delegate() dg)
    {
        auto test = if_.test is null ? null : if_.trueBody.id in _testsByBranch;
        if (test is null) return dg();
        _activeTests ~= *test;
        scope (exit) _activeTests = _activeTests[0 .. $ - 1];
        return dg();
    }

    /// What the `if type` `if_` asks for its type, and the signatures of the functions that
    /// gives its true branch.
    private void declareTest(const IfExpr if_)
    {
        auto found = if_.trueBody.id in _testsByBranch;
        if (found is null || *found in _typing.testBounds) return;
        auto test = _resolutions.tests[*found];
        auto self = _declarer.parameterType(*_resolutions.declarations.typeParams[test.param]);
        auto asked = _declarer.boundsOn(if_.test.bounds, self);
        _typing.testBounds[*found] = asked;
        // What the type has to be here already, from its bounds and the tests around this one.
        Bound[] already = _typing.bounds.get(test.param, null).dup;
        Id!FunctionDecl[] outer = _resolutions.boundFunctions.get(test.owner, null).dup;
        foreach (around; _activeTests)
        {
            if (_resolutions.tests[around].param != test.param) continue;
            already ~= _typing.testBounds.get(around, null);
            outer ~= _resolutions.tests[around].functions;
        }
        rejectImpossibleBounds(if_.test.name, if_.test.span, already ~ asked, already.length);
        foreach (supplied; test.functions)
        {
            auto requirement = _resolutions.requirements[supplied];
            auto bound = asked[requirement.bound];
            _typing.symbolTypes[SymbolId(supplied)] = _types.substitute(_typing.symbolTypes[SymbolId(requirement.declared)],
                _declarer.substitutionOf(bound, self));
            // One that's supplied already, or by a bound before it here, is that one.
            auto name = _resolutions.declarations.functions[supplied].name;
            auto same = outer.find!(d => _resolutions.declarations.functions[d].name == name
                && (d !in _repeatedBounds) && _typing.symbolTypes.get(SymbolId(d), Type.init) == _typing.symbolTypes[SymbolId(supplied)]);
            if (!same.empty) _repeatedBounds[supplied] = same.front;
            outer ~= supplied;
        }
    }

    /// The condition, or the binding of an `if val`. An `if type` has neither.
    private void checkIfHead(const IfExpr if_, BodyContext ctx)
    {
        if (if_.test !is null)
        {
            declareTest(if_);
            return;
        }
        if (if_.binding is null)
        {
            auto condType = synthesize(*if_.condition, ctx);
            requireAssignable(condType, _types.bool_, if_.condition.span);
            return;
        }

        checkOptionBinding(*if_.binding, "if val", ctx);
    }

    /// The binding of an `if val` or `while val`, which holds the payload of its initializer.
    private void checkOptionBinding(const VarDecl binding, string keyword, BodyContext ctx)
    {
        auto initializer = binding.value;
        auto optionType = _declarer.requireTyped(synthesize(initializer, ctx), initializer.span);
        auto payload = optionType == _types.never ? optionType : _types.error;
        // In a `while val`, a call that can fail is one nothing is done about.
        if (initializer.id !in _unhandled && holdsValue(initializer, optionType, keyword)) payload = _types.optionInner(optionType);
        _typing.symbolTypes[SymbolId(binding.id)] = payload;
    }

    /// An `if` with no `else`, which has no value.
    private Type synthesizeIf(const IfExpr if_, Span span, BodyContext ctx)
    {
        checkIfHead(if_, ctx);
        trueBranch(if_, () => checkDiscarded(*if_.trueBody, ctx));
        return _types.unit;
    }

    /// A block with no value.
    private Type synthesizeBlock(Id!Expr id, const BlockExpr block, BodyContext ctx)
    {
        checkBlockStatements(id, block.statements, ctx);
        return valuelessBlockType(block);
    }

    /// The type of a block with no value expression, after its statements have been checked.
    private Type valuelessBlockType(const BlockExpr block)
    {
        if (block.statements.length > 0 && alwaysExits(block.statements[$ - 1]))
        {
            return _types.never;
        }
        return _types.unit;
    }

    /// Whether control never continues past `stmt`, so a block ending in it has type Never.
    private bool alwaysExits(const Stmt stmt)
    {
        return stmt.kind.match!(
            (const ExprStmt e) => _typing.exprTypes.get(e.expr.id, _types.error) == _types.never,
            _ => false,
        );
    }

    private Type synthesizeIdentifier(const Expr expr, Type expected, Site site)
    {
        if (auto candidates = expr.id in _resolutions.overloads) return overloadedValue(expr, distinct(*candidates), expected, site);
        if (auto symbol = expr.id in _resolutions.resolutions) return namedValue(expr, *symbol, expected, site);
        // Name resolution couldn't find it and has already reported that.
        return _types.error;
    }

    /// What `name`, which resolution found to be `symbol`, is as a value.
    private Type namedValue(const Expr name, SymbolId symbol, Type expected, Site site)
    {
        if (!site.inTest && symbol.match!((const Id!FunctionDecl f) => reportCaughtOutsideTest(f, name.span), _ => false))
            return _types.error;
        if (usesUnsettled(symbol, site)) return _types.error;
        auto generic = genericNamed(name);
        if (generic.found && !expandedWhereCalled(symbol)) return instantiateValue(name, generic, expected, site);
        if (generic.found) _declarer.resolveTypeArguments(generic.written);
        else rejectTypeArguments(typeArgsOf(name), spelling(name), name.span);
        return symbolValue(symbol, name.span, site);
    }

    /// Whether a constructor of `member`, which `owner` owns, should build the member itself.
    private bool wantsMember(Type member, Type owner, Type expected)
    {
        if (expected == member) return true;
        if (_types.isOption(expected)) return wantsMember(member, owner, _types.optionInner(expected));
        return expected != owner && _declarer.membersOf(expected).canFind(member);
    }

    /// The one member of `sum` that the option, array, dictionary or tuple written out as `expr` can be, or
    /// `Type.init` if `expr` isn't one of those or there's no single member.
    private Type memberForSyntax(const Expr expr, Type sum)
    {
        auto candidates = expr.kind.match!(
            (const SomeExpr _) => _declarer.membersOf(sum).filter!(m => _types.isOption(m)).array,
            (const NoneLiteral _) => _declarer.membersOf(sum).filter!(m => _types.isOption(m)).array,
            (const ArrayLiteral _) => _declarer.membersOf(sum).filter!(m => _types.isArray(m)).array,
            (const MapLiteral _) => _declarer.membersOf(sum).filter!(m => isDictionary(m)).array,
            (const TupleLiteral literal) => _declarer.membersOf(sum)
                .filter!(m => _types.isTuple(m) && _types.tupleElements(m).length == literal.elements.length).array,
            _ => (const(Type)[]).init,
        );
        return candidates.length == 1 ? candidates[0] : Type.init;
    }

    /// Checks `expr` against `expected`, which is passed into its parts.
    private Type check(const Expr expr, Type expected, BodyContext ctx)
    {
        return fitted(expr, expected, ctx).type;
    }

    /// `check`, with whether `expr`, or a part of it that the type is passed down to, was promoted.
    private Fitted fitted(const Expr expr, Type expected, BodyContext ctx)
    {
        ctx.toward = false;
        if (!expr.id.isValid || expected == Type.init) return fittedTo(expr, expected, ctx);
        auto falls = fallsBack(expr);
        if (_testing == 0 && !falls) return fittedTo(expr, expected, ctx);
        auto asked = Asked(expr.id, expected, _trials > 0);
        auto known = recall(asked, ctx);
        // In a test only what it found is wanted, and what failed stands in no attempt.
        if (known !is null && (_testing > 0 || known.failed && _trying > 0)) return again(*known, expr, ctx);
        if (!falls) return remembering(asked, expr, ctx, inside => fittedTo(expr, expected, inside));
        return accepted(asked, known, expr, expected, ctx);
    }

    /// Whether `expr` is a call with no type of its own, which is accepted where a type is
    /// expected as what it is with nothing expected, when it isn't by having the type passed in.
    private bool fallsBack(const Expr expr)
    {
        auto takes = isForm(expr) || isCall(expr) || unwrapsCall(expr);
        return takes && !hasOwnType(expr);
    }

    /// Checks the call `expr`, which has no type of its own, against `expected`: the type is
    /// passed into it, and if that fails and what it is with nothing expected fits, it's
    /// accepted as that, so an expected type never refuses what fits by itself. `known` is what's
    /// remembered of the check, if anything, which says which of the two to do.
    private Fitted accepted(Asked asked, const(Remembered)* known, const Expr expr, Type expected, BodyContext ctx)
    {
        Fitted asItself()
        {
            Fitted within;
            auto type = synthesizeNow(expr, ctx, &within);
            return coerced(expr, type, expected, ctx.site).and(within);
        }
        if (known !is null) return known.own ? asItself() : fittedTo(expr, expected, ctx);

        Reading reading;
        reading.looked = _collector.diagnostics.length;
        reading.standing = _standing.length;
        reading.leftBefore = _leftToLambdas;
        reading.trying = _trying;
        if (ctx.inferred !is null) reading.returnedBefore = *ctx.inferred;
        _reading ~= &reading;
        auto inside = ctx;
        inside.leaves = &reading.leaves;
        auto begun = beginAttempt(ctx);
        auto passed = fittedTo(expr, expected, inside);
        if (!failed(begun))
        {
            endReading(reading, expr, ctx);
            remember(asked, expr, ctx, reading, Remembered(passed));
            keep(begun);
            return passed;
        }
        auto problems = _collector.diagnostics[begun.diagnostics .. $].dup;
        takeBack(begun);
        auto itself = alone(expr, inside);
        endReading(reading, expr, ctx);
        if (gives(itself) && !_types.mentionsError(expected) && isAssignable(itself, expected))
        {
            auto fitted = asItself();
            remember(asked, expr, ctx, reading, Remembered(fitted, false, true));
            return fitted;
        }
        remember(asked, expr, ctx, reading, Remembered(Fitted(_types.error), true, false, problems));
        if (_trying == 0) return fittedTo(expr, expected, ctx);
        foreach (problem; problems) _collector.report(problem);
        return Fitted(_types.error);
    }

    private Fitted fittedTo(const Expr expr, Type expected, BodyContext ctx)
    {
        return inBranch(expr.id, () => fittedInBranch(expr, expected, ctx));
    }

    private Fitted fittedInBranch(const Expr expr, Type expected, BodyContext ctx)
    {
        forget(expr);
        Fitted promoted(Fitted inner)
        {
            _typing.promotions[expr.id] = expected;
            return Fitted(expected, true, inner.misfit);
        }
        if (isLambda(expr) && _types.isFunction(expected))
        {
            auto data = _types[expected].match!(
                (const FunctionData f) => f,
                (_) => assert(0, "checked above"),
            );
            auto lambda = expr.kind.match!(
                (const Lambda l) => l,
                (_) => assert(0, "checked above"),
            );
            return coerced(expr, typeLambda(expr, lambda, &data, ctx.site), expected, ctx.site);
        }
        // What's expected can say what a generic use's type arguments are, also through `!` and `?`.
        auto isMethod = expr.kind.match!((const MethodCall call) => isMethodCall(expr.id, call),
            (const SafeMemberAccess _) => true, _ => false);
        auto unwraps = unwrapsCall(expr);
        if (isForm(expr) || isMethod || unwraps || genericUse(expr).found || isOverloadedUse(expr))
        {
            Fitted within;
            auto type = synthesizeExact(expr, ctx, expected, &within);
            return coerced(expr, type, expected, ctx.site).and(within);
        }
        auto constructed = constructedDecl(expr);
        if (auto owner = _declarer.ownerOf(constructed))
        {
            auto member = _typing.nominalTypes[constructed];
            if (wantsMember(member, *owner, expected)) return coerced(expr, synthesizeExact(expr, ctx), expected, ctx.site);
        }
        if (_declarer.isSum(expected))
        {
            auto member = memberForSyntax(expr, expected);
            if (member != Type.init) return promoted(fitted(expr, member, ctx));
        }

        auto isOption = _types.isOption(expected);
        auto isArray = _types.isArray(expected);
        // An array or tuple written out against an option is checked against what it holds, then promoted.
        if (isOption && (isArraySyntax(expr) || isTupleLiteral(expr) || isLambda(expr) || isDictionaryLiteral(expr)))
        {
            return promoted(fitted(expr, _types.optionInner(expected), ctx));
        }
        auto asDictionary = isDictionary(expected) && isDictionaryLiteral(expr);
        // An empty array or dictionary is what's expected.
        if (isArray || asDictionary)
        {
            auto passedDown = expr.kind.match!(
                (const ArrayLiteral _) => isArray,
                (const MapLiteral _) => asDictionary,
                _ => false,
            );
            if (passedDown)
            {
                auto whole = expr.kind.match!(
                    (const ArrayLiteral _) => expected,
                    (const MapLiteral literal) => builtDictionary(expr, literal, expected, ctx),
                    (_) => assert(0, "only an empty array or dictionary is passed down"),
                );
                _typing.exprTypes[expr.id] = whole;
                return Fitted(whole);
            }
        }

        return coerced(expr, synthesize(expr, ctx), expected, ctx.site);
    }

    /// Fits `expr`, already found to have type `type`, to `expected`: a number literal becomes the
    /// number there, a value that isn't an option yet is promoted, and anything else has to be
    /// assignable.
    private Type coerce(const Expr expr, Type type, Type expected, Site site = Site.init)
    {
        return coerced(expr, type, expected, site).type;
    }

    /// `coerce`, with whether it was promoted.
    private Fitted coerced(const Expr expr, Type type, Type expected, Site site = Site.init)
    {
        if (isIntLiteral(expr) || isFloatLiteral(expr)) return coercedLiteral(expr, type, expected, site);
        return Fitted(fitTo(expr, type, expected, site), !isAsIs(type, expected));
    }

    /// A number literal, of `type` by itself, where `expected` is: it becomes the number that
    /// `literalTarget` finds inside `expected`'s option layers.
    private Fitted coercedLiteral(const Expr expr, Type type, Type expected, Site site)
    {
        auto core = layerCore(expected);
        const(Type)[] tied;
        auto number = literalTarget(expr, core, tied);
        if (tied.length > 0)
        {
            _collector.reportError(DiagnosticCode.TypeMismatch, expr.span,
                "This literal could be %-(`%s`%| or %) in `%s`, and none is its default; convert it to the one you mean, as in `%s(...)`"
                    .format(tied.map!(t => _types.describe(t)), _types.describe(core), _types.describe(tied[0])));
            return Fitted(_types.error);
        }
        if (number == Type.init)
        {
            if (isIntLiteral(expr) && _declarer.isSum(core))
            {
                auto hint = _declarer.membersOf(core).any!(m => _types.isOption(m) && isNumeric(innermost(m))) ? "; write `Some(...)`" : "";
                _collector.reportError(DiagnosticCode.TypeMismatch, expr.span,
                    "An integer isn't a member of `%s`%s".format(_types.describe(core), hint));
                return Fitted(_types.error);
            }
            requireAssignable(type, expected, expr.span, site);
            return Fitted(type);
        }
        adaptLiteral(expr, number);
        if (number != expected) _typing.promotions[expr.id] = expected;
        return Fitted(expected, expected != literalDefault(expr), outOfRange(expr, number) !is null);
    }

    /// What a number literal is with nothing expected.
    private Type literalDefault(const Expr literal)
    {
        return isIntLiteral(literal) ? _types.int_ : _types.float_;
    }

    /// The number type the number literal `literal` becomes where `target` is expected, inside any
    /// option layers: `target` when it's a number the literal can be, and in a sum
    /// the number member that overloaded functions taking each would be chosen by, of those its
    /// value fits. When its value fits none, it's as if it fitted all, so the range check reports
    /// it against the one a lone function would be. `Type.init` when nothing there takes the
    /// literal, or when members tie, which are then `tied`.
    private Type literalTarget(const Expr literal, Type target, out const(Type)[] tied)
    {
        auto integer = isIntLiteral(literal);
        bool takes(Type t) => integer ? isNumeric(t) : _types.isFloat(t);
        if (!_declarer.isSum(target)) return takes(target) ? target : Type.init;
        auto numbers = _declarer.membersOf(target).filter!(m => takes(m)).array;
        auto fitting = numbers.filter!(m => outOfRange(literal, m) is null).array;
        if (fitting.length > 0) numbers = fitting;
        if (numbers.canFind(literalDefault(literal))) return literalDefault(literal);
        auto unbeaten = numbers.filter!(m => !numbers.any!(n => areNarrower([n], null, [m], null))).array;
        if (unbeaten.length == 1) return unbeaten[0];
        tied = unbeaten;
        return Type.init;
    }

    /// The order of number types where one has to be chosen: 0 for an integer, 1 for `Float` and
    /// 2 for `Float32`.
    private int reading(Type type)
    {
        return type == _types.float32 ? 2 : _types.isFloat(type) ? 1 : 0;
    }

    /// Why the number literal `expr`, possibly signed, holds no value of `type`, or null when it
    /// does. A literal fits a type by its value, as the range check at the end reports.
    private string outOfRange(const Expr expr, Type type)
    {
        return expr.kind.match!(
            (const IntLiteral literal) => outOfRange(literal, false, type),
            (const FloatLiteral literal) => outOfRange(literal, type),
            (const UnaryExpr unary) => unary.operand.kind.match!(
                (const IntLiteral literal) => outOfRange(literal, unary.op == UnaryOp.Minus, type),
                _ => outOfRange(*unary.operand, type),
            ),
            _ => null,
        );
    }

    private string outOfRange(const IntLiteral literal, bool negated, Type type)
    {
        // Where only a float fits, it's the float literal of its value.
        if (literal.tooLarge && _types.isFloat(type)) return outOfRange(floatOfInteger(literal), type, "integer literal");
        if (literal.tooLarge) return "This integer literal doesn't fit in 64 bits";
        if (!_types.isInteger(type)) return null;
        auto info = _types.integerOf(type);
        if (negated && !info.signed) return "`%s` can't hold a negative value".format(_types.describe(type));
        if (literal.value > (negated ? info.minMagnitude : info.maxValue))
        {
            return "`%s%s` doesn't fit in `%s`".format(negated ? "-" : "", literal.value, _types.describe(type));
        }
        return null;
    }

    private string outOfRange(const FloatLiteral literal, Type type, string what = "float literal")
    {
        auto value = literal.value;
        if (type == _types.float32 && value == value && isInfinity(float32Of(literal)))
        {
            return "This %s doesn't fit in `Float32`; its largest value is about 3.4028235e38".format(what);
        }
        if (type == _types.float_ && isInfinity(value))
        {
            return "This %s doesn't fit in `Float`; its largest value is about 1.7976931348623157e308".format(what);
        }
        return null;
    }

    private Type fitTo(const Expr expr, Type type, Type expected, Site site)
    {
        auto hasValue = type != _types.error && type != _types.never;
        if (_declarer.isSum(expected) || _types.isOption(expected))
        {
            if (hasValue && type != expected && isAssignable(type, expected))
            {
                _typing.promotions[expr.id] = expected;
                return expected;
            }
        }
        else if (type == _types.emptyArray && _types.isArray(expected)
            || type == _types.emptyDictionary && isDictionary(expected))
        {
            _typing.promotions[expr.id] = expected;
            return expected;
        }
        if (refusesFailing(expr, type, expected) || refusesOption(expr, type, expected)) return type;
        requireAssignable(type, expected, expr.span, site, isAssignable(type, expected) ? null : chosenBy(expr, expected));
        return type;
    }

    /// Whether `expr`, of type `type`, is a function that can fail where `expected` is one that
    /// can't and takes the same, which is reported.
    private bool refusesFailing(const Expr expr, Type type, Type expected)
    {
        if (!_types.isFunction(type) || !_types.isFunction(expected) || _types.mentionsError(expected)) return false;
        auto given = signatureOf(type), wanted = signatureOf(expected);
        if (!_types.isErrorUnion(given.ret) || _types.isErrorUnion(wanted.ret) || given.params != wanted.params) return false;
        auto passed = expr.id in _passed;
        _collector.reportError(DiagnosticCode.WorkCanFail, expr.span, "This function can fail with `%s`, and %s".format(
            _types.describe(_types.errorOf(given.ret)), passed !is null ? takesWhatCannotFail(*passed)
                : "one that can't is expected here; write a lambda that calls it and handles the error"));
        return true;
    }

    /// Whether `expr` is the `f()` of `f()?.g()`, giving an option whose value is what `g` takes,
    /// which is reported.
    private bool refusesOption(const Expr expr, Type type, Type expected)
    {
        if (expr.id !in _typing.failing || !_types.isOption(type) || isAssignable(type, expected)
            || !isAssignable(_types.optionInner(type), expected)) return false;
        _collector.reportError(DiagnosticCode.TypeMismatch, expr.span,
            "The `?` after this call passes on its error, and what's left is `%s`, not `%s`; write `(f()?)?.g()` to look inside the option too"
                .format(_types.describe(type), _types.describe(_types.optionInner(type))));
        return true;
    }

    /// For a call that chose among functions taking as many arguments, one of the others giving
    /// what's expected, which it chose, as a mismatch with `expected` says, since its arguments
    /// alone decided it; null otherwise.
    private string chosenBy(const Expr expr, Type expected)
    {
        if (!isCall(expr)) return null;
        bool method;
        auto call = writtenCall(expr, method);
        auto chosen = expr.id in _typing.methodCallees;
        if (chosen is null) chosen = expr.id in _typing.chosenCallees;
        if (chosen is null) return null;
        auto taking = takingAsMany(expr, call, method).filter!(c => c.func.isValid).map!(c => c.func).array;
        bool gives(const Id!FunctionDecl f)
        {
            auto ret = signatureOf(f).ret;
            return !mentionsAny(ret, _resolutions.typeParamsOf(f)) && isAssignable(ret, expected);
        }
        if (!taking.any!(f => f != *chosen && gives(f))) return null;
        return "; its arguments choose `%s`, whatever is expected"
            .format(overloadLabel(*chosen, acrossModules(taking)));
    }

    /// The call `expr` as it's written, its callee called with its arguments, and whether it's a
    /// method call (`isMethodCall`).
    private const(CallExpr) writtenCall(ref const Expr expr, out bool method)
    {
        bool isMethod;
        auto written = expr.kind.match!(
            (ref const CallExpr call) => call,
            (ref const MethodCall call) {
                isMethod = isMethodCall(expr.id, call);
                return call.asWritten;
            },
            (_) => assert(0, "only a call is written as one"),
        );
        method = isMethod;
        return written;
    }

    /// The functions a call of a name with several, or a method call, could invoke that take as
    /// many arguments as it passes, the receiver among them; null for any other call.
    private const(Candidate)[] takingAsMany(const Expr expr, const CallExpr call, bool method)
    {
        const(Candidates)* among;
        auto count = call.args.length;
        if (method)
        {
            among = expr.id in _resolutions.methodLookups;
            count++;
        }
        else among = call.callee.id in _resolutions.overloads;
        if (among is null) return null;
        return distinct(*among).all.joiner.filter!(c => signatureOf(c).params.length == count).array;
    }

    /// `type` with every option layer taken off.
    private Type layerCore(Type type)
    {
        while (true)
        {
            if (!_types.isOption(type)) return type;
            type = _types.optionInner(type);
        }
    }

    /// The subject and every pattern of a `match`, then whether the arms cover it. Bindings have
    /// their types once this returns, so the arms can be checked.
    private void checkMatchHead(const MatchExpr match_, Span span, BodyContext ctx)
    {
        auto subject = subjectOf(*match_.subject, ctx);
        checkArmPatterns(match_.arms, subject, "match", span, ctx);
    }

    /// The type of `value`, which patterns are matched against. A call with nothing done about its
    /// error is the one mistake, whichever side its patterns are for.
    private Type subjectOf(const Expr value, BodyContext ctx)
    {
        auto type = _declarer.requireTyped(synthesize(value, ctx), value.span);
        return value.id in _unhandled ? _types.error : type;
    }

    /// As `checkMatchHead`, for a `catch`, with the type the call gives when it doesn't fail, of
    /// which `expected` is expected.
    private Type checkCatchHead(const CatchExpr catch_, Span span, BodyContext ctx, Type expected = Type.init)
    {
        auto value = synthesizeExact(*catch_.value, ctx, expected);
        auto failing = catch_.call.id in _typing.failing;
        checkArmPatterns(catch_.arms, value != _types.error && failing !is null ? _types.errorOf(*failing) : _types.error,
            "catch", span, ctx);
        return value;
    }

    /// The patterns of the arms of a `match` or `catch` (`keyword`) at `span`, against a `subject`.
    private void checkArmPatterns(const MatchArm[] arms, Type subject, string keyword, Span span, BodyContext ctx)
    {
        auto reported = _collector.diagnostics.length;
        auto outer = _unresolvedPattern;
        _unresolvedPattern = false;
        scope (exit) _unresolvedPattern = outer;
        foreach (ref arm; arms) reportAlternativeBindings(arm.pattern, false);
        auto patterns = arms.map!(arm => checkArmPattern(arm.pattern, subject, ctx)).array;
        if (subject == _types.error || subject == _types.never) return;
        // A pattern that's already wrong would only be reported again as a gap in the coverage, or
        // make the arms after it look unreachable.
        if (_collector.diagnostics.length > reported || _unresolvedPattern) return;
        checkCoverage(arms, patterns, subject, keyword, span, _types, _declarer, _collector);
    }

    /// `value is pattern`. Unlike an arm's, the pattern needn't cover the value, and has to be able to
    /// fail: one every value matches tests nothing.
    private Type synthesizeIs(const IsExpr test, BodyContext ctx)
    {
        auto reported = _collector.diagnostics.length;
        Type subject;
        if (auto not = test.value.kind.match!((ref const UnaryExpr u) => u.op == UnaryOp.Not ? &u : null, (ref const _) => null))
        {
            // `!s is Circle` is `(!s) is Circle`: the operand is typed here, so that one that isn't
            // a `Bool` gets one error saying so rather than two that don't say why. It's typed once:
            // typing the whole `!` after it would double the work at each level of nesting.
            auto operand = synthesize(*not.operand, ctx);
            if (_collector.diagnostics.length > reported || isUnknown(operand)) return _types.bool_;
            if (!isAssignable(operand, _types.bool_))
            {
                _collector.reportError(DiagnosticCode.TypeMismatch, test.value.span,
                    ("`!` applies to the `%s` before `is`, not to the `is`, and needs a `Bool`; to test that a value "
                    ~ "doesn't match, write `!(value is Pattern)`").format(_types.describe(operand)));
                return _types.bool_;
            }
            subject = _types.bool_;
            _typing.exprTypes[test.value.id] = subject;
        }
        else subject = subjectOf(*test.value, ctx);
        reported = _collector.diagnostics.length;
        auto outer = _unresolvedPattern;
        _unresolvedPattern = false;
        scope (exit) _unresolvedPattern = outer;
        reportAlternativeBindings(*test.pattern, false);
        auto pattern = checkArmPattern(*test.pattern, subject, ctx);
        if (isUnknown(subject) || _collector.diagnostics.length > reported || _unresolvedPattern) return _types.bool_;
        if (matchesEverything(pattern, subject, _types, _declarer, _collector))
        {
            // A pattern that only takes the value apart is a `val`'s job, or a `match`'s.
            auto whole = test.pattern.kind.match!((ref const VarDecl _) => true, (ref const _) => false);
            auto tuple = test.pattern.kind.match!((ref const TuplePattern _) => true, (ref const _) => false);
            auto apart = !bindsNames(*test.pattern) ? ""
                : isValPattern(*test.pattern) ? "; to name %s, write `val %s = ` and the value before it"
                    .format(whole ? "it" : "its parts", patternText(*test.pattern))
                : tuple ? "; to name its parts, use a `match`"
                : "; to name its parts, read its fields or use a `match`";
            _collector.reportError(DiagnosticCode.PatternCannotFail, test.pattern.span,
                "Every `%s` matches this pattern, so the `is` is always true and tests nothing%s"
                    .format(_types.describe(subject), apart));
        }
        else checkRepeatedAlternatives(pattern, subject, _types, _declarer, _collector);
        return _types.bool_;
    }

    /// Whether a `val` takes `pattern`: a name, `_`, or a tuple of those.
    private static bool isValPattern(ref const Pattern pattern)
    {
        return pattern.kind.match!(
            (ref const VarDecl binding) => binding.type is null,
            (ref const TuplePattern tuple) => tuple.elements.length >= 2 && tuple.elements.all!((ref e) => isValPattern(e)),
            (ref const _) => false,
        );
    }

    /// `pattern`, which `isValPattern`, as it's written.
    private static string patternText(ref const Pattern pattern)
    {
        return pattern.kind.match!(
            (ref const VarDecl binding) => binding.name,
            (ref const TuplePattern tuple) => "(" ~ tuple.elements.map!((ref e) => patternText(e)).join(", ") ~ ")",
            (ref const _) => assert(0, "not a val's pattern"),
        );
    }

    private Type checkDiscardedArms(const MatchArm[] arms, BodyContext ctx)
    {
        auto types = arms.map!(arm => checkDiscarded(arm.body, ctx)).array;
        return types.all!(t => t == _types.never) ? _types.never : _types.unit;
    }

    private bool isUnknown(Type type)
    {
        return type == _types.error || type == _types.never;
    }

    private CoveragePattern reportPattern(Span span, string message)
    {
        _collector.reportError(DiagnosticCode.PatternMismatch, span, message);
        return CoveragePattern.init;
    }

    /// Checks `pattern` against a value of `subject`, giving each binding its type.
    private CoveragePattern checkArmPattern(const Pattern pattern, Type subject, BodyContext ctx, bool throughLists = true)
    {
        auto alternatives = pattern.kind.match!((ref const AlternativesPattern a) => &a, _ => null);
        if (alternatives !is null) return checkAlternatives(pattern, *alternatives, subject, ctx, throughLists);
        if (throughLists && _types.isErrorList(subject)) return checkListPattern(pattern, subject, ctx);
        _typing.patternSubjects[pattern.id] = subject;
        if (_types.isParameter(subject))
        {
            auto bound = pattern.kind.match!(
                (const VarDecl binding) {
                    auto type = binding.type is null ? subject : _declarer.resolveType(*binding.type);
                    _typing.symbolTypes[SymbolId(binding.id)] = type;
                    return type == subject || type == _types.error;
                },
                (const ConstructorPattern constructor) {
                    // Its name alone, which is `_: T`.
                    if (constructor.arguments.length == 0 && quietlyResolved(constructor.type) == subject) return true;
                    checkArmPattern(pattern, _types.error, ctx);
                    _typing.patternSubjects[pattern.id] = subject;
                    return false;
                },
                (_) {
                    checkArmPattern(pattern, _types.error, ctx);
                    _typing.patternSubjects[pattern.id] = subject;
                    return false;
                },
            );
            if (!bound) reportOpaque(pattern.span, subject, "a pattern on it can only bind it to a name", null);
            return CoveragePattern.init;
        }
        if (_types.isOption(subject) && standsInsideOption(pattern))
        {
            return promoted(pattern, checkArmPattern(pattern, _types.optionInner(subject), ctx, throughLists));
        }
        return pattern.kind.match!(
            (const VarDecl binding) => checkArmBinding(pattern, binding, subject),
            (const TuplePattern tuple) => checkArmTuple(pattern, tuple, subject, ctx),
            (const ConstructorPattern constructor) => checkArmConstructor(pattern, constructor, subject, ctx),
            (const SomePattern some) {
                if (_types.isOption(subject))
                {
                    return CoveragePattern("some", [checkArmPattern(*some.inner, _types.optionInner(subject), ctx)]);
                }
                checkArmPattern(*some.inner, _types.error, ctx);
                if (isUnknown(subject)) return CoveragePattern.init;
                return reportPattern(pattern.span, "`Some` needs an option, but the value is `%s`".format(_types.describe(subject)));
            },
            (const NonePattern _) {
                if (_types.isOption(subject)) return CoveragePattern("none");
                if (isUnknown(subject)) return CoveragePattern.init;
                return reportPattern(pattern.span, "`None` needs an option, but the value is `%s`".format(_types.describe(subject)));
            },
            (const LiteralPattern literal) {
                if (isOrdered(subject) || subject == _types.bool_)
                {
                    check(*literal.value, subject, ctx);
                    return CoveragePattern(printExpr(*literal.value));
                }
                synthesize(*literal.value, ctx);
                if (isUnknown(subject)) return CoveragePattern.init;
                return reportPattern(pattern.span, "A literal can't match a value of type `%s`".format(_types.describe(subject)));
            },
            (const AlternativesPattern _) => assert(0, "alternatives are checked before the subject is looked at"),
        );
    }

    /// Whether `pattern`, on an option, is one for what the option holds: a literal, or a constructor
    /// or member's name, none of which an option can be. A binding with a type is too, which
    /// `checkArmBinding` decides once it has the type.
    private bool standsInsideOption(const Pattern pattern)
    {
        return pattern.kind.match!(
            (const LiteralPattern _) => true,
            (const ConstructorPattern constructor) {
                auto symbol = constructor.type.id in _resolutions.typeResolutions;
                if (symbol is null) return true;
                return (*symbol).match!(
                    (const Id!AliasDecl a) => !_types.isOption(_declarer.aliasType(a)),
                    (_) => true,
                );
            },
            (_) => false,
        );
    }

    /// Records that `pattern` is read inside one more option than it was, and what it covers there,
    /// given what it covers of the option's value.
    private CoveragePattern promoted(const Pattern pattern, CoveragePattern inner)
    {
        auto already = pattern.id in _typing.patternPromotions;
        _typing.patternPromotions[pattern.id] = already is null ? 1 : *already + 1;
        return CoveragePattern("some", [inner]);
    }

    /// `p | q`: each alternative is checked against the whole subject, as a lone pattern would be.
    private CoveragePattern checkAlternatives(const Pattern pattern, const AlternativesPattern alternatives, Type subject,
        BodyContext ctx, bool throughLists)
    {
        _typing.patternSubjects[pattern.id] = subject;
        CoveragePattern[] parts;
        foreach (ref alternative; alternatives.alternatives)
        {
            auto part = checkArmPattern(alternative, subject, ctx, throughLists);
            part.span = alternative.span;
            parts ~= part;
        }
        return CoveragePattern(null, null, pattern.span, parts);
    }

    /// Reports each name `pattern` binds while it's inside an alternative, which `inside` says.
    private void reportAlternativeBindings(const Pattern pattern, bool inside)
    {
        pattern.kind.match!(
            (const VarDecl binding) {
                if (!inside || binding.name == discardName) return;
                _collector.reportError(DiagnosticCode.AlternativeBinding, binding.nameSpan,
                    "An alternative can't bind a name, and `%s` here would be a new binding, not a use of one that exists; write `_` for a part you don't need"
                        .format(binding.name));
            },
            (const TuplePattern tuple) { foreach (element; tuple.elements) reportAlternativeBindings(element, inside); },
            (const ConstructorPattern constructor) {
                foreach (argument; constructor.arguments) reportAlternativeBindings(argument, inside);
            },
            (const SomePattern some) => reportAlternativeBindings(*some.inner, inside),
            (const NonePattern _) {},
            (const LiteralPattern _) {},
            (const AlternativesPattern alternatives) {
                foreach (alternative; alternatives.alternatives) reportAlternativeBindings(alternative, true);
            },
        );
    }

    /// A pattern on a value of the error list `subject`. One that names a member of a declared sum
    /// the list names reaches through it, as widening does, so it tests for that sum first.
    private CoveragePattern checkListPattern(const Pattern pattern, Type subject, BodyContext ctx)
    {
        auto members = _declarer.membersOf(subject);
        auto instances = bareInstances(pattern, members);
        if (instances.length > 1)
        {
            pattern.kind.match!(
                (const ConstructorPattern c) { foreach (argument; c.arguments) checkArmPattern(argument, _types.error, ctx); },
                (_) {},
            );
            _collector.reportError(DiagnosticCode.AmbiguousInstance, pattern.span, ambiguousInstanceMessage(subject, pattern, instances));
            return CoveragePattern.init;
        }
        auto through = reachedThrough(pattern, members);
        if (through >= 0)
        {
            _typing.patternsThrough[pattern.id] = through;
            auto inner = checkArmPattern(pattern, members[through], ctx);
            _typing.patternListSubjects[pattern.id] = subject;
            return CoveragePattern("member%s".format(through), [inner]);
        }
        _typing.patternsThrough.remove(pattern.id);
        auto result = checkArmPattern(pattern, subject, ctx, false);
        // Coverage looks inside a sum the list names, so a pattern for all of it is a wildcard there.
        if (auto index = pattern.id in _typing.patternMembers)
        {
            if (_declarer.isSum(members[*index])) result.args = [CoveragePattern.init];
        }
        return result;
    }

    /// Which of an error list's `members` a pattern reaches through, or -1 when it doesn't: one
    /// that names a type the list doesn't, which a declared sum the list names has as a member.
    private ptrdiff_t reachedThrough(const Pattern pattern, const(Type)[] members)
    {
        Id!TypeDecl decl;
        auto written = Type.init;
        pattern.kind.match!(
            (const ConstructorPattern c) {
                if (c.type.kind.match!((const NamedType n) => n.args.length > 0, (_) => false))
                {
                    written = quietlyResolved(c.type);
                }
                else if (auto symbol = c.type.id in _resolutions.typeResolutions)
                {
                    // An alias names one instance, so it reaches only a sum that has that one.
                    (*symbol).match!(
                        (const Id!AliasDecl a) { written = _declarer.aliasType(a); },
                        (_) {
                            expandAlias(*symbol, _resolutions.declarations.aliases, _resolutions.typeResolutions)
                                .match!((const Id!TypeDecl t) { decl = t; }, (_) { written = quietlyResolved(c.type); });
                        },
                    );
                }
            },
            (const VarDecl binding) {
                if (binding.type !is null) written = quietlyResolved(*binding.type);
            },
            (_) {},
        );
        bool names(Type t) => decl.isValid ? declOf(t) == decl : t == written;
        if (!decl.isValid && written == Type.init) return -1;
        if (members.any!(m => names(m))) return -1;
        return members.countUntil!(m => _declarer.isSum(m) && _declarer.membersOf(m).any!(x => names(x)));
    }

    /// The instances of a generic type that a constructor pattern written without type arguments
    /// or an alias can reach in an error list's `members`, directly or through a sum the list
    /// names; none for any other pattern.
    private Type[] bareInstances(const Pattern pattern, const(Type)[] members)
    {
        Id!TypeDecl decl;
        pattern.kind.match!(
            (const ConstructorPattern c) {
                if (c.type.kind.match!((const NamedType n) => n.args.length > 0, (_) => false)) return;
                if (auto symbol = c.type.id in _resolutions.typeResolutions)
                {
                    (*symbol).match!((const Id!TypeDecl t) { decl = t; }, (_) {});
                }
            },
            (_) {},
        );
        if (!decl.isValid || _declarer.typeParamsOf(decl).length == 0) return null;
        Type[] found;
        void add(Type t)
        {
            if (declOf(t) == decl && !found.canFind(t)) found ~= t;
        }
        foreach (member; members)
        {
            add(member);
            if (_declarer.isSum(member)) foreach (inner; _declarer.membersOf(member)) add(inner);
        }
        return found;
    }

    /// Why a constructor pattern without type arguments can't take apart a `subject` that can be
    /// each of `instances`.
    private string ambiguousInstanceMessage(Type subject, const Pattern pattern, const(Type)[] instances)
    {
        auto name = pattern.kind.match!((const ConstructorPattern c) => printTypeExpr(c.type), (_) => "");
        return "`%s` can be more than one instance of `%s` (%-(%s%|, %)), so write which, as in `%s(...)`, or name an alias of it"
            .format(_types.describe(subject), name, instances.map!(i => "`%s`".format(_types.describe(i))),
                _types.describe(instances[0]));
    }

    /// Wildcards for what's inside a `member` that a pattern didn't take apart.
    private CoveragePattern[] wildcardsFor(Type member)
    {
        auto fields = _declarer.fieldsOf(member);
        return new CoveragePattern[fields.length];
    }

    /// Records that `pattern` tests for `member` of the sum `subject`, reporting it if there's no such member.
    private bool recordMember(const Pattern pattern, Type member, Type subject, out string key)
    {
        auto index = _declarer.membersOf(subject).countUntil(member);
        if (index < 0)
        {
            reportPattern(pattern.span, "`%s` can't be a `%s`".format(_types.describe(subject), _types.describe(member)));
            return false;
        }
        _typing.patternMembers[pattern.id] = index;
        key = "member%s".format(index);
        return true;
    }

    private CoveragePattern checkArmBinding(const Pattern pattern, const VarDecl binding, Type subject)
    {
        if (binding.type is null)
        {
            _typing.symbolTypes[SymbolId(binding.id)] = subject;
            return CoveragePattern.init;
        }
        auto type = _declarer.resolveType(*binding.type);
        _typing.symbolTypes[SymbolId(binding.id)] = type;
        if (type == _types.error) _unresolvedPattern = true;
        return checkTypedBinding(pattern, type, subject);
    }

    /// What a binding of `type`, or its name alone, covers in `subject`, read inside each option that isn't `type` itself.
    private CoveragePattern checkTypedBinding(const Pattern pattern, Type type, Type subject)
    {
        if (type != _types.error && type != subject && _types.isOption(subject))
        {
            auto held = _types.optionInner(subject);
            _typing.patternSubjects[pattern.id] = held;
            return promoted(pattern, checkTypedBinding(pattern, type, held));
        }
        return testsForMember(pattern, type, subject);
    }

    /// What a pattern that matches any value of `type` covers in `subject`: everything if it's the
    /// subject's own type, else the member of the sum it names.
    private CoveragePattern testsForMember(const Pattern pattern, Type type, Type subject)
    {
        if (type == _types.error || isUnknown(subject) || type == subject) return CoveragePattern.init;

        string key;
        if (!recordMember(pattern, type, subject, key)) return CoveragePattern.init;
        return CoveragePattern(key, wildcardsFor(type));
    }

    private CoveragePattern checkArmTuple(const Pattern pattern, const TuplePattern tuple, Type subject, BodyContext ctx)
    {
        if (_types.isTuple(subject) && _types.tupleElements(subject).length == tuple.elements.length)
        {
            auto parts = _types.tupleElements(subject);
            CoveragePattern[] args;
            foreach (i, element; tuple.elements)
            {
                args ~= checkArmPattern(element, parts[i], ctx);
            }
            return CoveragePattern("tuple", args);
        }
        foreach (element; tuple.elements)
        {
            checkArmPattern(element, _types.error, ctx);
        }
        if (isUnknown(subject)) return CoveragePattern.init;
        return reportPattern(pattern.span, _types.isTuple(subject)
            ? "This pattern takes apart %s values, but `%s` has %s".format(tuple.elements.length,
                _types.describe(subject), _types.tupleElements(subject).length)
            : "This pattern takes apart a tuple, but the value is `%s`".format(_types.describe(subject)));
    }

    private CoveragePattern checkArmConstructor(const Pattern pattern, const ConstructorPattern constructor,
        Type subject, BodyContext ctx)
    {
        void checkArgumentsAsUnknown()
        {
            foreach (argument; constructor.arguments)
            {
                checkArmPattern(argument, _types.error, ctx);
            }
        }

        Id!TypeDecl decl;
        Type aliased;
        if (auto symbol = constructor.type.id in _resolutions.typeResolutions)
        {
            expandAlias(*symbol, _resolutions.declarations.aliases, _resolutions.typeResolutions)
                .match!((const Id!TypeDecl type) { decl = type; }, (_) {});
            (*symbol).match!((const Id!AliasDecl a) { aliased = _declarer.aliasType(a); }, (_) {});
        }
        else
        {
            // Name resolution reported it.
            _unresolvedPattern = true;
            checkArgumentsAsUnknown();
            return CoveragePattern.init;
        }
        auto written = Type.init;
        if (constructor.type.kind.match!((const NamedType n) => n.args.length > 0, (_) => false))
        {
            written = _declarer.resolveType(constructor.type);
            if (written == _types.error)
            {
                // Name resolution reported an unknown type argument; the declarer, the rest.
                _unresolvedPattern = true;
                checkArgumentsAsUnknown();
                return CoveragePattern.init;
            }
        }
        auto bare = constructor.arguments.length == 0;
        auto members = decl.isValid ? _resolutions.declarations.types[decl].members.length : 0;

        // A generic type takes the arguments written after it or of the instance an alias names,
        // or else of the instance the subject is or holds.
        Type type;
        if (!decl.isValid)
        {
            type = aliased != Type.init && aliased != _types.error ? aliased : _declarer.resolveType(constructor.type);
            if (type == _types.error) _unresolvedPattern = true;
        }
        else
        {
            type = _typing.nominalTypes[decl];
            if (written != Type.init)
            {
                type = written;
            }
            else if (aliased != Type.init && aliased != _types.error && declOf(aliased) == decl)
            {
                type = aliased;
            }
            else if (_declarer.typeParamsOf(decl).length > 0)
            {
                auto instance = (declOf(subject) == decl ? [subject] : _declarer.membersOf(subject).filter!(m => declOf(m) == decl).array);
                if (instance.length > 1)
                {
                    checkArgumentsAsUnknown();
                    _collector.reportError(DiagnosticCode.AmbiguousInstance, pattern.span,
                        ambiguousInstanceMessage(subject, pattern, instance));
                    return CoveragePattern.init;
                }
                Substitution unknown;
                foreach (param; _declarer.typeParamsOf(decl)) unknown[param.id] = _types.error;
                type = instance.length > 0 ? instance[0] : _types.substitute(type, unknown);
            }
        }
        // A type's name alone takes nothing apart, so it is `_: Type` whatever the type is.
        if (bare)
        {
            if (decl.isValid) _typing.patternConstructors[pattern.id] = decl;
            return checkTypedBinding(pattern, type, subject);
        }
        if (!decl.isValid || members > 0)
        {
            checkArgumentsAsUnknown();
            return reportPattern(pattern.span, "`%s` has no constructor; bind a value of it with `name: %s`"
                .format(printTypeExpr(constructor.type), printTypeExpr(constructor.type)));
        }

        if (_declarer.isHandle(decl))
        {
            checkArgumentsAsUnknown();
            return reportPattern(pattern.span, "A native type isn't taken apart by a pattern; bind a value of it with `name: %s`"
                .format(printTypeExpr(constructor.type)));
        }
        if (_declarer.isIntrinsic(decl))
        {
            checkArgumentsAsUnknown();
            return reportPattern(pattern.span, "A `%s` isn't taken apart by a pattern; bind it with a name and read it with `get`"
                .format(printTypeExpr(constructor.type)));
        }

        auto fields = _declarer.fieldsOf(type);
        _typing.patternConstructors[pattern.id] = decl;
        if (constructor.arguments.length != fields.length)
        {
            checkArgumentsAsUnknown();
            return reportPattern(pattern.span, "`%s` has %s fields, but this pattern takes apart %s; use `_` for a field you don't need"
                .format(_types.describe(type), fields.length, constructor.arguments.length));
        }

        CoveragePattern[] args;
        foreach (i, argument; constructor.arguments)
        {
            args ~= checkArmPattern(argument, fields[i].type, ctx);
        }
        if (isUnknown(subject)) return CoveragePattern.init;
        if (type == subject) return CoveragePattern("product", args);

        string key;
        if (!recordMember(pattern, type, subject, key)) return CoveragePattern.init;
        return CoveragePattern(key, args);
    }

    /// An integer literal, possibly signed: the only integer that takes the type expected of it.
    /// Number values never convert implicitly; only literals adapt to where they're used.
    private bool isLambda(const Expr expr)
    {
        return expr.kind.match!((const Lambda _) => true, _ => false);
    }

    private bool isIntLiteral(const Expr expr)
    {
        return expr.kind.match!(
            (const IntLiteral _) => true,
            (const UnaryExpr unary) => (unary.op == UnaryOp.Minus || unary.op == UnaryOp.Plus)
                && isIntLiteral(*unary.operand),
            _ => false,
        );
    }

    /// A float literal, possibly signed. It's a `Float` unless the type expected of it is `Float32`.
    private bool isFloatLiteral(const Expr expr)
    {
        return expr.kind.match!(
            (const FloatLiteral _) => true,
            (const UnaryExpr unary) => (unary.op == UnaryOp.Minus || unary.op == UnaryOp.Plus)
                && isFloatLiteral(*unary.operand),
            _ => false,
        );
    }

    /// Re-records a number literal (and any sign on it) as `type`.
    private Type adaptLiteral(const Expr expr, Type type)
    {
        expr.kind.match!(
            (const UnaryExpr unary) { adaptLiteral(*unary.operand, type); },
            (_) {},
        );
        _typing.exprTypes[expr.id] = type;
        return type;
    }

    /// Whether a value of type `from` is a `to` as it is, with nothing promoted.
    private bool isAsIs(Type from, Type to)
    {
        if (from == to) return true;
        if (from == _types.error || to == _types.error) return true;  // already reported
        if (from == _types.never) return true;                         // no value ever arrives
        // `None` is the option it lands in, and `[]` and `[:]` the array and dictionary.
        return from == _types.none && _types.isOption(to) || from == _types.emptyArray && _types.isArray(to)
            || from == _types.emptyDictionary && isDictionary(to);
    }

    /// The fit relation: whether a value of type `from` can go where a `to` is expected, promoted
    /// through as many layers as it takes. Checking, inference and overload choice all ask this.
    private bool isAssignable(Type from, Type to)
    {
        if (isAsIs(from, to)) return true;
        return _types[to].match!(
            // T -> T?, through every layer, ending at most in a sum.
            (const OptionData o) => isAssignable(from, o.inner),
            (const ErrorListData _) => errorFits(from, to),
            // A member, or a list of errors that are each one.
            (const NominalData _) => _types.listed(from).all!(m => _declarer.membersOf(to).canFind(m)),
            // Both have the layout of an array with no elements, so no conversion hides here.
            (const ArrayData _) => _types.isArray(from) && _types.arrayElement(from) == _types.never,
            _ => false,
        );
    }

    private void requireAssignable(Type from, Type to, Span span, Site site = Site.init, string chosen = null)
    {
        if (isAssignable(from, to)) return;
        // An error in a type has been reported. In a trial it's a part that's still open, and the
        // rest has to fit around it.
        if (_types.mentionsError(to) && _trials == 0) return;
        // An unknown part of the value is no reason to pass over a difference outside it.
        if ((_types.mentionsError(from) || _types.mentionsError(to)) && couldBe(to, from, null, _trials == 0)) return;
        auto opaque = _types.isParameter(to)
            ? ", which could be any type; only a value of type `%s` is one".format(_types.describe(to)) : "";
        auto collect = "";
        if (site.module_ !is null && _types.isArray(to) && !_types.isArray(from))
        {
            auto item = rangeItem(from, site);
            if (item != Type.init && isAssignable(item, _types.arrayElement(to))) collect = "; `.array()` collects it into one";
        }
        _collector.reportError(DiagnosticCode.TypeMismatch, span,
            "Type `%s` is not assignable to type `%s`%s%s%s".format(_types.describe(from), _types.describe(to), opaque, collect, chosen));
    }

    /// What `type` gives as a `Range`, or through the range its `Iterable` gives, as `site` sees
    /// it; `Type.init` when it's neither. Only for wording an error.
    private Type rangeItem(Type type, Site site)
    {
        auto range = rangeDecl();
        auto collection = iterableDecl();
        if (!range.isValid || _types.isParameter(type)) return Type.init;
        auto t = TypeParam(_ids.next!TypeParam, "T", Span.init);
        Substitution bound;
        if (lookUp(Goal(range, type, [_types.parameter(t.id, "T")]), [t], bound, site, 0).holds && t.id in bound)
            return bound[t.id];
        if (!collection.isValid) return Type.init;
        auto r = TypeParam(_ids.next!TypeParam, "R", Span.init);
        Substitution gives;
        if (!lookUp(Goal(collection, type, [_types.parameter(r.id, "R")]), [r], gives, site, 0).holds || r.id !in gives)
            return Type.init;
        Substitution inner;
        if (lookUp(Goal(range, gives[r.id], [_types.parameter(t.id, "T")]), [t], inner, site, 0).holds && t.id in inner)
            return inner[t.id];
        return Type.init;
    }

}

package Typing checkTypes(const ref Program program, const ref Resolution resolution, Collector collector, NodeIds ids)
{
    auto typeChecker = new TypeChecker(resolution, collector, ids);
    return typeChecker.checkProgram(program);
}

/// Whether `expr` has a `return`, a `fail`, a postfix `?` or a `?.` that passes on a call's error,
/// any of which leaves the function or lambda it's the body of.
private bool leavesIn(const Expr expr)
{
    return expr.kind.match!(
        (const Lambda _) => false,
        (const ReturnExpr _) => true,
        (const PropagateExpr _) => true,
        (const FailExpr _) => true,
        (const SafeMemberAccess _) => true,
        (_) => anyChild(expr, (ref const Expr child) => leavesIn(child)),
    );
}

/// Whether `expr` is a lambda or has one among its parts.
private bool holdsLambdaIn(const Expr expr)
{
    return expr.kind.match!(
        (const Lambda _) => true,
        (_) => anyChild(expr, (ref const Expr child) => holdsLambdaIn(child)),
    );
}
