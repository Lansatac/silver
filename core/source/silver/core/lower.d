module silver.core.lower;

import std.algorithm : any, canFind, countUntil, filter, map, min, sort;
import std.array : array;
import std.range : iota;
import std.format : format;
import std.sumtype : match;
import std.typecons : Rebindable, rebindable;

import ast = silver.ast;
import silver.ast : discardName, Id, Span;
import silver.core.abi : crossesAlike, hostConvention;
import silver.core.counts : insertCounts;
import silver.core.layout : ValueLayout;
import silver.core.nodes;
import silver.core.settle : settle;
import silver.core.slots : numberLocals;
import silver.core.tails : passTailCallsOn;
import silver.sema : Analysis, DerivedOrder, DerivedPart, DictionaryFunctions, FunctionUse, IndexFunctions, LoopFunctions, SafeCall, Provision, SharedProvider, ConstBuilt, ConstChar, ConstFloat32, ConstPromoted, float32Of, floatOfInteger, ConstInt, ConstUInt, ConstUnit, ConstValue, ArrayData, ErrorListData, ErrorUnionData, FunctionData, Intrinsic, NominalData, Primitive,
    Bound, OptionData, Substitution, SymbolId, TupleData, Type, TypeTable, Witness;

/// A parameter's local name. Discarded ones get a name no Silver identifier can have, so several
/// in one function stay distinct where a backend names them.
private string paramName(string name, size_t index)
{
    return name == discardName ? "_.%s".format(index) : name;
}

/// `program` as Core, starting from its `main`. `analysis` must have no errors.
/// Throws: DiagnosticException (`CompilerFailure`) at the first construct that isn't lowered yet.
Program lowerProgram(const ref ast.Program program, const Analysis analysis)
{
    auto mains = ast.mainFunctions(program);
    assert(mains.length == 1, "sema reports a program without exactly one `main`");
    return lowerFrom(mains[0].id, analysis, program.sources, true);
}

/// `root` and every function it calls, directly or not, as a Program whose entry point is
/// `root`. When `root` is the program's `main`, it's given the program's arguments if it takes them.
Program lowerFrom(Id!(ast.FunctionDecl) root, const Analysis analysis, const ast.SourceMap sources, bool isMain = false)
{
    auto lowering = new Lowering(analysis, sources);
    auto entry = lowering.slotFor(InstanceKey(root));
    lowering.lowerPending();
    entry = lowering.entryFor(entry, isMain);
    // Printing the error `main` returns can reach a type's own `opString`.
    lowering.lowerPending();
    lowering.settleTypes();
    auto program = Program(rebindable(analysis.types), lowering.functions, entry, lowering.libraries);
    program.natives = lowering.natives;
    lowering.describeTypes(program);
    checkNatives(program);
    passTailCallsOn(program);
    insertCounts(program);
    numberLocals(program);
    return program;
}

/// The tests written in `program`'s entry module and then in its companion test file, if it was
/// loaded with one, and every function they call, as a Program to run for its tests. `analysis`
/// must have no errors.
Program lowerTests(const ref ast.Program program, const Analysis analysis)
{
    auto lowering = new Lowering(analysis, program.sources);
    TestCase[] tests;
    auto companion = ast.companionName(program.entryModule) in program.modules;
    foreach (mod; [program.modules[program.entryModule]] ~ (companion is null ? [] : [*companion]))
    {
        foreach (decl; mod.declarations)
        {
            decl.kind.match!(
                (const ast.FunctionDecl f) {
                    if (f.testName !is null) tests ~= TestCase(f.testName, lowering.slotFor(InstanceKey(f.id)), f.nameSpan);
                },
                (_) {},
            );
        }
    }
    lowering.lowerPending();
    lowering.settleTypes();
    auto lowered = Program(rebindable(analysis.types), lowering.functions, size_t.max, lowering.libraries);
    lowered.natives = lowering.natives;
    lowered.tests = tests;
    lowering.describeTypes(lowered);
    checkNatives(lowered);
    passTailCallsOn(lowered);
    insertCounts(lowered);
    numberLocals(lowered);
    return lowered;
}

/// Natives that bind one symbol cross alike, since a C function has one signature, which sema
/// checks (`NativeSymbolMismatch`) and the backends rely on.
private void checkNatives(const ref Program program)
{
    foreach (i, ref later; program.natives)
    {
        foreach (ref earlier; program.natives[0 .. i])
        {
            assert(earlier.symbol != later.symbol || crossesAlike(program, earlier, later, hostConvention),
                "sema refuses natives that bind one symbol with signatures C passes differently");
        }
    }
}

/// How deeply an instance's type arguments can nest, which only polymorphic recursion reaches.
enum instanceNestingLimit = 64;

/// A function with its type arguments, which are empty for one that isn't generic, and the
/// instance behind each function its bounds declare, as `Lowering.witnessId` numbers them.
/// A sum with shared fields and the index of one of them, whose function reads it.
private struct SharedFieldKey
{
    Type sum;
    size_t index;
}

private struct InstanceKey
{
    Id!(ast.FunctionDecl) decl;
    immutable(Type)[] args;
    immutable(uint)[] witnesses;
}

/// The Analysis as one instance of a generic function reads it: every type it answers with has
/// the instance's type arguments filled in, so the rest of lowering only sees concrete types. A
/// type argument that's `Never` is `unfailing` in them, so what's an error union in the function
/// is one here. What it doesn't override, it answers as the Analysis does.
private struct Instance
{
    Rebindable!(const Analysis) analysis;
    Substitution substitution;

    const(Analysis) base() const => analysis;
    alias base this;

    Type concrete(Type type) const => analysis.instantiate(type, substitution);

    private FunctionData signature(Type type) const
    {
        return analysis.types[concrete(type)].match!(
            (const FunctionData data) => data,
            (_) => assert(0, "a function's type is a function type"),
        );
    }

    Type typeOf(Id!(ast.Expr) id) const => concrete(analysis.typeOf(id));
    Type typeOf(Id!(ast.Param) id) const => concrete(analysis.typeOf(id));
    Type typeOf(Id!(ast.VarDecl) id) const => concrete(analysis.typeOf(id));
    Type typeOf(Id!(ast.ConstDecl) id) const => analysis.typeOf(id);
    FunctionData signatureOf(Id!(ast.FunctionDecl) id) const => signature(analysis.typeOf(id));
    FunctionData signatureOf(Id!(ast.Expr) lambda) const => signature(analysis.typeOf(lambda));

    /// The signature of the instance of `func` with `typeArgs`, which are concrete already.
    FunctionData signatureOf(Id!(ast.FunctionDecl) func, immutable(Type)[] typeArgs) const
    {
        Substitution instance;
        foreach (i, param; analysis.typeParametersOf(func)) instance[param.id] = typeArgs[i];
        return analysis.types[analysis.instantiate(analysis.typeOf(func), instance)].match!(
            (const FunctionData data) => data,
            (_) => assert(0, "a function's type is a function type"),
        );
    }

    const(Type)* promotionOf(Id!(ast.Expr) id) const
    {
        auto option = analysis.promotionOf(id);
        if (option is null) return null;
        auto type = new Type;
        *type = concrete(*option);
        return type;
    }

    /// What `a?.f(...)` does on `a`'s value, with its types for this instance.
    const(SafeCall)* safeCallOf(Id!(ast.Expr) call) const
    {
        auto safe = analysis.safeCallOf(call);
        if (safe is null) return null;
        auto instance = new SafeCall;
        *instance = SafeCall(concrete(safe.called), safe.promotion == Type.init ? Type.init : concrete(safe.promotion));
        return instance;
    }

    const(Type)* constructedMemberOf(Id!(ast.Expr) id) const
    {
        auto member = analysis.constructedMemberOf(id);
        if (member is null) return null;
        auto type = new Type;
        *type = concrete(*member);
        return type;
    }

    /// The functions the `for` loop `for_` calls, with their type arguments for this instance.
    const(LoopFunctions)* loopOf(Id!(ast.Expr) for_) const
    {
        auto loop = analysis.loopOf(for_);
        if (loop is null) return null;
        auto instance = new LoopFunctions;
        *instance = LoopFunctions(concrete(loop.next), loop.iterate.found ? concrete(loop.iterate) : FunctionUse.init);
        return instance;
    }

    /// How the call `call` of `derivedCompare` orders its type, with the type arguments of the
    /// functions it calls for this instance.
    DerivedOrder derivedOrderOf(Id!(ast.Expr) call) const
    {
        auto order = analysis.derivedOrderOf(call);
        assert(order !is null, "sema works out every call of `derivedCompare`");
        return DerivedOrder(concrete(order.tags),
            order.parts.map!(p => DerivedPart(p.whole, p.uses.map!(u => concrete(u)).array)).array);
    }

    /// The function the comparison `binary` calls, with its type arguments for this instance, or
    /// null if a `Prim` compares its operands.
    const(FunctionUse)* comparisonOf(Id!(ast.Expr) binary) const
    {
        auto use = analysis.comparisonOf(binary);
        if (use is null) return null;
        auto instance = new FunctionUse;
        *instance = concrete(*use);
        return instance;
    }

    /// The operator function the arithmetic `operation` calls, with its type arguments for this
    /// instance, or null if it's on built-in numbers.
    const(FunctionUse)* operatorOf(Id!(ast.Expr) operation) const
    {
        auto use = analysis.operatorOf(operation);
        if (use is null) return null;
        auto instance = new FunctionUse;
        *instance = concrete(*use);
        return instance;
    }

    /// The functions that build the dictionary literal `literal`, with their type arguments for
    /// this instance.
    DictionaryFunctions dictionaryOf(Id!(ast.Expr) literal) const
    {
        auto functions = analysis.dictionaryOf(literal);
        assert(functions !is null, "sema records how every dictionary literal is built");
        return DictionaryFunctions(concrete(functions.empty), concrete(functions.write));
    }

    /// The functions `index` calls, with their type arguments for this instance, or null if it
    /// indexes an array.
    const(IndexFunctions)* indexingOf(Id!(ast.Expr) index) const
    {
        auto functions = analysis.indexingOf(index);
        if (functions is null) return null;
        auto instance = new IndexFunctions;
        *instance = IndexFunctions(concrete(functions.read), concrete(functions.write), concrete(functions.length));
        return instance;
    }

    private FunctionUse concrete(const FunctionUse f) const
    {
        return FunctionUse(f.func, f.typeArgs.map!(t => concrete(t)).array, cast(Witness[]) f.witnesses);
    }

    /// What the type parameters of the generic `name` uses stand for in this instance.
    immutable(Type)[] typeArgumentsOf(Id!(ast.Expr) name) const
    {
        return analysis.typeArgumentsOf(name).map!(t => concrete(t)).array.idup;
    }
}

/// A nested `def` inside its own body, where naming it rebuilds its closure from its captures.
private struct Self
{
    size_t slot;
    Local[] captures;
}

/// One step of a path into a value, as `p.a.b` takes: the field's index, and its type.
private struct Step
{
    size_t index;
    Type type;
    /// Whether it's into the payload of member `index` of an option or error union, not a field.
    bool payload;
}

/// A local and the steps from it to a place.
private struct PlaceOf
{
    Local root;
    Step[] steps;
}

private final class Lowering
{
    /// The Analysis as the function being lowered reads it.
    private Instance _analysis;
    /// Each local and param of the function being lowered, and each value its closure captures.
    private Local[SymbolId] _locals;
    /// The nested `def` being lowered, which can name itself.
    private Self[SymbolId] _selves;
    /// What holds the call's result for each CaughtExpr being lowered.
    private Local[Id!(ast.Expr)] _caught;
    /// What `return` and `?` return from in the function being lowered.
    private Type _returnType;
    /// Whether this is a test's own body, where `?` stops the test.
    private bool _testBody;
    /// The label of the innermost loop whose body is being lowered, which `break` and `continue` leave.
    private size_t _loop = size_t.max;
    private size_t _nextLabel;
    private string _moduleName;
    /// The node being lowered, for reporting what isn't lowered yet.
    private Span _span;
    /// Expressions already lowered to these, as the index of `xs[i] += v` is.
    private Expr[Id!(ast.Expr)] _lowered;
    /// Places an expression stands for other than what it says, as the receiver of `x?&.f()` is the
    /// payload of `x`.
    private PlaceOf[Id!(ast.Expr)] _places;
    private ValueLayout _layout;

    /// What a value holds by value, which says what can be taken out of a place.
    private ValueLayout layout()
    {
        if (_layout is null)
        {
            _layout = new ValueLayout(types,
                (Type type) => types[type].match!(
                    (const NominalData _) => !isCellType(type) && !isNativeType(type) && !isSum(type),
                    (_) => false),
                (Type type) => fieldTypes(type));
        }
        return _layout;
    }

    /// What becomes `Program.functions`. A function gets its slot when a call first names it,
    /// and is lowered later from `_pending`, so recursion never lowers a function twice. A
    /// generic function gets one per instance.
    Function[] functions;
    private size_t[InstanceKey] _slots;
    private InstanceKey[] _pending;
    /// The instance being lowered, and the one each instance was first needed by, for showing how
    /// an instance nested too deeply came about.
    private InstanceKey _current;
    private InstanceKey[InstanceKey] _neededBy;
    /// Each `native library` a call has needed, in the order first needed.
    string[] libraries;
    /// Each C function called, as it was declared, in the order first called.
    Native[] natives;

    /// The functions lowering makes up, by what they're for, so each is made once.
    private size_t[Type] _equalities;
    private size_t[Type] _formats;
    private size_t[SharedFieldKey] _sharedFieldReads;
    private size_t[Type] _hashes;
    private size_t _hashCombine = noFunction;
    /// A constructor used as a value, by its type and the function type it has.
    private size_t[Type][Id!(ast.TypeDecl)] _constructors;
    /// Each lambda's function, by the instance it was lowered in and the lambda, so a closure of
    /// it is always of one function, and so equal to another of it with equal captures.
    private size_t[Id!(ast.Expr)][InstanceKey] _lambdas;
    /// The function type of each lambda's closures, by the lambda's function.
    private Type[size_t] _lambdaTypes;
    /// Whether any instance has a type argument that's `Never`, without which no type needs settling.
    private bool _unfailing;
    /// Whether the program compares function values, which is when each lambda with captures
    /// needs a `captureEquality`.
    private bool _comparesFunctions;
    /// Likewise, whether it hashes function values, when each needs a `captureHash`.
    private bool _hashesFunctions;
    private size_t[Id!(ast.FunctionDecl)] _nativeWrappers;
    /// An intrinsic used as a value, by the instance it is.
    private size_t[InstanceKey] _intrinsicWrappers;
    /// The instances that stand behind a bound's functions, each under the number an `InstanceKey`
    /// names it by.
    private InstanceKey[] _witnesses;
    /// Inside the true branch of an `if type` that holds for the instance being lowered, the
    /// witness each function its bounds supply stands for.
    private uint[Id!(ast.FunctionDecl)] _testWitnesses;
    private uint[InstanceKey] _witnessIds;
    /// A witness used as a value of a function type that isn't its own, by the instance and that type.
    private size_t[Type][InstanceKey] _adapters;

    /// The source, for the condition `assert` shows.
    private const ast.SourceMap _sources;

    this(const Analysis analysis, const ast.SourceMap sources)
    {
        _analysis = Instance(rebindable(analysis), null);
        _sources = sources;
    }

    /// Where the instance `key` is in `functions`, giving it a slot and queueing it the first time.
    size_t slotFor(InstanceKey key)
    {
        key = settled(key);
        if (auto existing = key in _slots) return *existing;
        if (_current != key) _neededBy[key] = _current;
        if (key.args.any!(a => types.depth(a) > instanceNestingLimit)) reportNesting(key);
        auto slot = reserveSlot();
        _slots[key] = slot;
        _pending ~= key;
        return slot;
    }

    /// Stops at an instance whose type arguments nest too deeply, showing the instances that
    /// led to it.
    private void reportNesting(InstanceKey key)
    {
        import silver.ast : Diagnostic, DiagnosticCode, DiagnosticException;

        string[] chain = [instanceName(key)];
        for (auto at = key; at in _neededBy; at = _neededBy[at])
        {
            if (!_neededBy[at].decl.isValid) break;
            chain = instanceName(_neededBy[at]) ~ chain;
        }
        enum shown = 3;
        auto elided = chain.length > 2 * shown + 1
            ? chain[0 .. shown] ~ "... %s more ...".format(chain.length - 2 * shown) ~ chain[$ - shown .. $]
            : chain;
        throw new DiagnosticException(Diagnostic(DiagnosticCode.InstanceNestingTooDeep, _span,
            "This program nests generic instances past the limit of %s deep, through:\n    %-(%s\n    -> %)"
                .format(instanceNestingLimit, elided)));
    }

    /// `first<Int>`, or the plain name of a function that isn't generic. An overloaded one adds its
    /// declared parameter types, as in `show(Int)`.
    private string instanceName(InstanceKey key)
    {
        import std.range : iota;

        auto name = printedName(key);
        if (!_analysis.isOverloaded(key.decl)) return name;
        auto declared = _analysis.signatureOf(key.decl, key.args);
        auto params = declared.params.length.iota.map!(i => (declared.isMutable(i) ? "mutable " : "") ~ types.describe(declared.params[i]));
        return "%s(%-(%s, %))".format(name, params);
    }

    /// How a function value of the instance `key` prints: `first<Int>`, or just its name.
    private string printedName(InstanceKey key)
    {
        string name = _analysis.declarationOf(key.decl).name;
        return key.args.length == 0 ? name : "%s<%-(%s, %)>".format(name, key.args.map!(a => types.describe(a)));
    }

    /// The entry point for `main` at `slot`: `main` itself, or a function that calls it with the
    /// program's arguments when it takes them, and when it returns an error union, exits with the
    /// error printed when there is one.
    size_t entryFor(size_t slot, bool isMain)
    {
        auto main = functions[slot];
        immutable fallible = types.isErrorUnion(main.returnType);
        immutable takesArguments = isMain && main.params.length > 0;
        if (!fallible && !takesArguments) return slot;
        auto span = main.body.span;
        _span = span;
        _moduleName = main.moduleName;
        Expr[] args;
        if (takesArguments)
        {
            assert(main.params.length == 1, "sema gives `main` no parameter or the arguments");
            args = [Expr(main.params[0].type, span, ExprKind(IntrinsicCall(Intrinsic.programArguments, [])))];
        }
        auto call = Expr(main.returnType, span, ExprKind(Call(slot, args)));
        Expr body;
        if (!fallible) body = call;
        else
        {
            auto result = temp("result", main.returnType);
            auto message = formatted(payload(use(result, span), 0));
            auto exit = Expr(types.never, span, ExprKind(IntrinsicCall(Intrinsic.exitWithError, [message])));
            body = Expr(types.unit, span, ExprKind(Block([let(result, call),
                eval(when(not(isMember(use(result, span), 1)), exit))], null)));
        }
        auto entry = reserveSlot();
        functions[entry] = Function("main.entry", main.moduleName, null, null, types.unit, body, FunctionOrigin.derived);
        return entry;
    }

    /// `type` as it is once every function is lowered. What a type means outside the function being
    /// lowered (which conformance it has, how it prints, what function is made for it) is asked of
    /// this, and never of a type with an `unfailing` in it.
    private Type settled(Type type)
    {
        return _unfailing ? (cast(TypeTable) types).settled(type) : type;
    }

    /// ditto
    private InstanceKey settled(InstanceKey key)
    {
        return _unfailing ? InstanceKey(key.decl, key.args.map!(a => settled(a)).array.idup, key.witnesses) : key;
    }

    /// `value` as an expression of `type`, which is the same type once settled. It's put in a block,
    /// since what an `Inject` makes is read from its own type.
    private Expr retyped(Expr value, Type type)
    {
        if (value.type == type) return value;
        assert(settled(value.type) == settled(type), "only a `Never` tells the two types apart");
        return Expr(type, value.span, ExprKind(Block(null, boxed(value))));
    }

    private Expr settled(Expr value) => retyped(value, settled(value.type));

    /// Whether no value of `type` ever arrives.
    private bool isNever(Type type)
    {
        return type == types.never || type == types.unfailing;
    }

    void settleTypes()
    {
        if (_unfailing) settle(functions, types, t => settled(t), t => _analysis.membersOf(t));
    }

    private size_t reserveSlot()
    {
        functions ~= Function.init;
        return functions.length - 1;
    }

    void lowerPending()
    {
        // Comparing or hashing a capture can call a type's own `opEquals` or `opHash`, which is
        // lowered from source and can hold lambdas of its own, so this goes round until nothing is left.
        for (auto more = true; more;)
        {
            while (_pending.length > 0)
            {
                auto key = _pending[0];
                _pending = _pending[1 .. $];
                auto lowered = lowerFunction(key);
                functions[_slots[key]] = lowered;
            }
            more = false;
            if (_comparesFunctions && compareCaptures()) more = true;
            if (_hashesFunctions && hashCaptures()) more = true;
        }
    }

    /// Gives each lambda with captures that hasn't one a `captureHash`, once every function is
    /// lowered, as `compareCaptures` does. Whether it made any.
    private bool hashCaptures()
    {
        auto made = false;
        foreach (slot; _lambdaTypes.keys.sort)
        {
            if (functions[slot].captures.length == 0 || functions[slot].captureHash != noFunction) continue;
            auto hasher = captureHashFunction(slot);
            functions[slot].captureHash = hasher;
            made = true;
        }
        return made;
    }

    /// The function hashing the captures of a closure of the lambda at `target`, in order.
    private size_t captureHashFunction(size_t target)
    {
        auto lambda = functions[target];
        _span = lambda.body.span;
        _moduleName = lambda.moduleName;
        auto span = _span;
        auto closure = new Local("f", _lambdaTypes[target]);
        Expr[] parts;
        foreach (i, capture; lambda.captures)
        {
            parts ~= hashOf(Expr(capture.type, span, ExprKind(Capture(boxed(use(closure, span)), target, i))));
        }
        auto body = combined(parts, span);
        auto slot = reserveSlot();
        functions[slot] = Function("hash.captures." ~ lambda.name, _moduleName, [closure], null, types.uint_, body,
            FunctionOrigin.derived);
        return slot;
    }

    /// Gives each lambda with captures that hasn't one a `captureEquality`. It's made only once
    /// every function is lowered, since a comparison can reach a closure of any lambda in the
    /// program. Whether it made any.
    private bool compareCaptures()
    {
        auto made = false;
        foreach (slot; _lambdaTypes.keys.sort)
        {
            if (functions[slot].captures.length == 0 || functions[slot].captureEquality != noFunction) continue;
            // Made first, since making it can move `functions`.
            auto compare = captureEqualityFunction(slot);
            functions[slot].captureEquality = compare;
            made = true;
        }
        return made;
    }

    /// The function telling whether two closures of the lambda at `target` hold equal captures.
    private size_t captureEqualityFunction(size_t target)
    {
        auto lambda = functions[target];
        _span = lambda.body.span;
        _moduleName = lambda.moduleName;
        auto span = _span;
        auto type = _lambdaTypes[target];
        auto a = new Local("a", type);
        auto b = new Local("b", type);
        Expr capture(Local closure, size_t i)
        {
            return Expr(lambda.captures[i].type, span, ExprKind(Capture(boxed(use(closure, span)), target, i)));
        }
        Expr[] tests;
        foreach (i; 0 .. lambda.captures.length) tests ~= equality(capture(a, i), capture(b, i));
        auto slot = reserveSlot();
        functions[slot] = Function("equal.captures." ~ lambda.name, _moduleName, [a, b], null, types.bool_,
            allOf(tests, span), FunctionOrigin.derived);
        return slot;
    }

    /// The number of the instance that `witness`, found in the function being lowered, stands for
    /// in the instance of it being lowered.
    private uint witnessId(const Witness witness)
    {
        if (auto tested = witness.func in _testWitnesses) return *tested;
        if (auto index = _analysis.witnessIndexOf(witness.func)) return _current.witnesses[*index];
        auto ids = witness.witnesses.map!(w => witnessId(w)).array;
        auto key = settled(InstanceKey(witness.func, witness.typeArgs.map!(t => _analysis.concrete(t)).array.idup, ids.idup));
        if (auto existing = key in _witnessIds) return *existing;
        auto id = cast(uint) _witnesses.length;
        _witnesses ~= key;
        _witnessIds[key] = id;
        return id;
    }

    /// The instance a use of `func` means, given the type arguments and witnesses sema recorded
    /// for the use. A function a bound supplies is whichever one this instance was given for it.
    private InstanceKey instanceOf(Id!(ast.FunctionDecl) func, immutable(Type)[] typeArgs, const(Witness)[] witnesses)
    {
        if (auto tested = func in _testWitnesses) return _witnesses[*tested];
        if (auto index = _analysis.witnessIndexOf(func)) return _witnesses[_current.witnesses[*index]];
        return InstanceKey(func, typeArgs, witnesses.map!(w => witnessId(w)).array.idup);
    }

    private Function lowerFunction(InstanceKey key)
    {
        auto func = _analysis.declarationOf(key.decl);
        assert(func.kind == ast.FunctionKind.ordinary, "a call to a native or an intrinsic has a node of its own, so they never get a slot");
        Substitution substitution;
        foreach (i, param; _analysis.typeParametersOf(key.decl))
        {
            _unfailing |= key.args[i] == types.never;
            substitution[param.id] = key.args[i] == types.never ? types.unfailing : key.args[i];
        }
        _analysis = Instance(_analysis.analysis, substitution);
        _current = key;
        _span = func.nameSpan;
        _testWitnesses = null;
        _locals = null;
        _selves = null;
        auto signature = _analysis.signatureOf(func.id);
        _returnType = signature.ret;
        _testBody = func.testName !is null;
        _moduleName = _analysis.moduleOf(func.id);
        Local[] params;
        foreach (i, ref param; func.params)
        {
            auto local = new Local(paramName(param.name, i), signature.params[i], signature.isMutable(i));
            _locals[SymbolId(param.id)] = local;
            params ~= local;
        }
        auto body = given(lowerExpr(*func.body));
        return Function(instanceName(key), _moduleName, params, null, signature.ret, body, FunctionOrigin.declared,
            printedName(key));
    }

    /// Stops at a type nested too deeply. Sema rejects the generic types that would nest without
    /// end, so this is a program whose types are finite but deep.
    private void reportTypeNesting(Type type)
    {
        import silver.ast : Diagnostic, DiagnosticCode, DiagnosticException;

        throw new DiagnosticException(Diagnostic(DiagnosticCode.InstanceNestingTooDeep, _span,
            "This program nests types past the limit of %s deep; the deepest is `%s`"
                .format(instanceNestingLimit, types.describe(type))));
    }

    /// The types of the declared types `program` uses, which backends need to lay them out.
    void describeTypes(ref Program program)
    {
        bool[Type] seen;
        void visitType(Type type)
        {
            if (type in seen) return;
            seen[type] = true;
            assert(type != types.unfailing, "settling leaves no stand-in for `Never`");
            if (types.depth(type) > instanceNestingLimit) reportTypeNesting(type);
            types[type].match!(
                (const NominalData nominal) {
                    if (isNativeType(type))
                    {
                        program.nativeTypes[type] = true;
                        return;
                    }
                    if (isCellType(type))
                    {
                        auto contents = cellContents(type);
                        program.cellContents[type] = contents;
                        visitType(contents);
                        return;
                    }
                    auto members = _analysis.membersOf(type);
                    if (members.length > 0)
                    {
                        program.sumMembers[type] = members;
                        foreach (member; members) visitType(member);
                        return;
                    }
                    auto fields = fieldTypes(type);
                    program.recordFields[type] = fields;
                    if (isStructureType(type)) program.nativeStructures[type] = true;
                    foreach (field; fields) visitType(field);
                },
                (const OptionData option) => visitType(option.inner),
                (const ErrorUnionData u) {
                    visitType(u.success);
                    visitType(u.error);
                },
                (const ErrorListData list) {
                    program.sumMembers[type] = list.members;
                    foreach (member; list.members) visitType(member);
                },
                (const ArrayData array) => visitType(array.element),
                (const TupleData tuple) {
                    foreach (element; tuple.elements) visitType(element);
                },
                (const FunctionData func) {
                    foreach (param; func.params) visitType(param);
                    visitType(func.ret);
                },
                (_) {},
            );
        }

        void visitExpr(const Expr e)
        {
            visitType(e.type);
            void all(const Expr[] exprs)
            {
                foreach (ref expr; exprs) visitExpr(expr);
            }
            e.kind.match!(
                (const Call call) => all(call.args),
                (const CallClosure call) {
                    visitExpr(*call.callee);
                    all(call.args);
                },
                (const MakeClosure closure) => all(closure.captures),
                (const ForeignCall call) => all(call.args),
                (const IntrinsicCall call) => all(call.args),
                (const Prim prim) => all(prim.args),
                (const Convert convert) => visitExpr(*convert.value),
                (const If if_) {
                    visitExpr(*if_.condition);
                    visitExpr(*if_.trueBody);
                    visitExpr(*if_.falseBody);
                },
                (const Block block) {
                    foreach (ref statement; block.statements)
                    {
                        statement.kind.match!(
                            (const Let let) {
                                visitType(let.local.type);
                                visitExpr(let.value);
                            },
                            (const Assign assign) => visitExpr(assign.value),
                            (const AssignElement assign) {
                                visitExpr(assign.index);
                                visitExpr(assign.value);
                            },
                            (const Eval eval) => visitExpr(eval.expr),
                            (const Drop drop) => visitExpr(drop.value),
                        );
                    }
                    if (block.result !is null) visitExpr(*block.result);
                },
                (const Loop loop) => visitExpr(*loop.body),
                (const Return return_) => visitExpr(*return_.value),
                (const TailCall tail) => visitExpr(*tail.call),
                (const Construct construct) => all(construct.fields),
                (const Field field) => visitExpr(*field.object),
                (const Update update) {
                    visitExpr(*update.object);
                    visitExpr(*update.value);
                },
                (const Inject inject) {
                    if (inject.payload !is null) visitExpr(*inject.payload);
                },
                (const IsMember test) => visitExpr(*test.subject),
                (const Payload payload) => visitExpr(*payload.subject),
                (const ArrayLit literal) => all(literal.elements),
                (const Index index) {
                    visitExpr(*index.array);
                    visitExpr(*index.index);
                },
                (const Slice slice) {
                    visitExpr(*slice.array);
                    visitExpr(*slice.start);
                    visitExpr(*slice.end);
                },
                (const Length length) => visitExpr(*length.array),
                (const Cell cell) => all(cell.args),
                (const Capture capture) => visitExpr(*capture.closure),
                (const Dup dup) => visitExpr(*dup.value),
                (const Move move) => visitExpr(*move.place),
                (_) {},
            );
        }

        foreach (ref func; program.functions)
        {
            foreach (local; func.params ~ func.captures) visitType(local.type);
            visitType(func.returnType);
            visitExpr(func.body);
        }
        // Describing a native's call needs the layout of each structure it's declared with.
        foreach (ref native; program.natives)
        {
            foreach (param; native.params) visitType(param);
            visitType(native.result);
        }
    }

    // Expressions

    private Expr lowerExpr(const ast.Expr e)
    {
        if (auto lowered = e.id in _lowered) return *lowered;
        auto outer = _span;
        _span = e.span;
        scope (exit) _span = outer;

        auto type = _analysis.typeOf(e.id);
        // A constructor of a member its sum owns builds the member, then becomes the sum, unless it's given
        // something that can't finish.
        auto member = type == types.never ? null : _analysis.constructedMemberOf(e.id);
        Type built = member is null ? type : *member;
        auto value = lowerRaw(e, built);
        assert(type != types.never || cannotFinish(value), "an expression that's a `Never` can't finish");
        if (member !is null) value = inject(_analysis.memberIndexFor(type, built), value, type);
        if (auto option = _analysis.promotionOf(e.id)) value = promote(value, type, *option);
        return value;
    }

    /// Whether `value`, lowered as a `Never`, can't finish as far as its own shape says: neither arm of an `If`
    /// can. What's given a `Never` isn't lowered, so one that could finish would lose it without a word.
    private bool cannotFinish(const ref Expr value)
    {
        if (value.type != types.never) return false;
        return value.kind.match!(
            (const ref If choice) => cannotFinish(*choice.trueBody) && cannotFinish(*choice.falseBody),
            (const ref Block block) => block.result is null || cannotFinish(*block.result),
            (const ref _) => true,
        );
    }

    /// `e` as a value of `type`, before anything sema records on top of it is applied.
    private Expr lowerRaw(const ast.Expr e, Type type)
    {
        auto span = e.span;
        Expr make(ExprKind kind)
        {
            return Expr(type, span, kind);
        }

        if (auto call = e.kind.match!((ref const ast.ReturnExpr r) => r.tail ? r.value : null, _ => null)) return lowerTail(*call, span);

        // What uses the value of a part that can't finish never does: the parts run in order as far
        // as the first such one.
        if (type == types.never)
        {
            if (auto parts = asFarAsUnfinished(_analysis.partsInRunOrder(e))) return lowerUnfinished(parts, span);
        }

        return e.kind.match!(
            (const ast.UnitLiteral _) => make(ExprKind(UnitLit())),
            (const ast.BoolLiteral literal) => make(ExprKind(BoolLit(literal.value))),
            (const ast.IntLiteral literal) => make(numberLiteral(literal, false, type)),
            (const ast.FloatLiteral literal) => make(floatLiteral(literal, type)),
            (const ast.StringLiteral literal) => make(ExprKind(StringLit(literal.value))),
            (const ast.CharLiteral literal) => make(ExprKind(IntLit(literal.value))),
            (const ast.InterpolatedString interpolated) => lowerInterpolated(interpolated, span),
            (const ast.Identifier _) => symbolValue(resolved(e), type, span, e.id),
            (const ast.UnaryExpr unary) {
                if (auto called = _analysis.operatorOf(e.id)) return callUse(*called, [lowerExpr(*unary.operand)], span);
                return make(lowerUnary(unary, type));
            },
            (const ast.BinaryExpr binary) => lowerBinary(binary, e, type),
            (const ast.IfExpr if_) => lowerIf(e.id, if_, type, span),
            (const ast.BlockExpr block) => lowerBlock(block, type, span),
            (const ast.WhileExpr while_) => lowerWhile(while_, span),
            (const ast.ForExpr for_) => lowerFor(e, for_, span),
            (const ast.CallExpr call) => lowerDirectCall(e, call, type),
            (const ast.MethodCall call) => lowerMethodCall(e, call, type),
            (const ast.MemberAccess access) => lowerMember(e, access, type),
            (const ast.SomeExpr some) => make(ExprKind(Inject(1, boxed(lowerExpr(*some.value))))),
            // A `None` whose value is used is promoted to the option it lands in, which replaces
            // this; one that's dropped is nothing.
            (const ast.NoneLiteral _) => Expr(types.unit, span, ExprKind(UnitLit())),
            (const ast.PropagateExpr propagate) => lowerPropagate(propagate, type, span),
            (const ast.AssertExpr assertion) => lowerAssert(assertion, type, span),
            (const ast.ReturnExpr return_) => returnExpr(given(lowerExpr(*return_.value))),
            (const ast.FailExpr fail) => failWith(lowerExpr(*fail.error), span),
            (const ast.BreakExpr _) => breakExpr(span, _loop),
            (const ast.ContinueExpr _) => continueExpr(span, _loop),
            (const ast.SafeMemberAccess access) => lowerSafeMember(e, access, type),
            (const ast.ArrayLiteral literal) => make(ExprKind(ArrayLit(literal.elements.map!(el => lowerExpr(el)).array))),
            (const ast.IndexExpr index) => lowerIndex(e, index, type, span),
            (const ast.TupleLiteral literal) => make(ExprKind(Construct(literal.elements.map!(el => lowerExpr(el)).array))),
            (const ast.WithExpr with_) => lowerWith(e, with_, type),
            (const ast.MatchExpr match_) => lowerMatch(match_, type, span),
            (const ast.CatchExpr catch_) => lowerCatch(catch_, type, span),
            (const ast.CaughtExpr _) => payload(use(_caught[e.id], span), 1),
            (const ast.IsExpr test) => lowerIs(test, span),
            (const ast.Lambda lambda) => lowerLambda(e, lambda, type),
            // One with no type of its own is made where it's promoted, as a bare `None` is.
            (const ast.MapLiteral literal) => type == types.emptyDictionary ? make(ExprKind(UnitLit()))
                : lowerDictionary(e, literal, span),
            // Outside a slice or a `for`, `a..b` builds an `Interval`.
            (const ast.RangeExpr range) => construct(type, [lowerExpr(*range.start), lowerExpr(*range.end)], span),
        );
    }

    /// `[k: v]` is an empty dictionary with each entry written into it in turn, so a key written
    /// again takes the later value in the earlier place.
    private Expr lowerDictionary(const ast.Expr e, const ast.MapLiteral literal, Span span)
    {
        auto functions = _analysis.dictionaryOf(e.id);
        auto made = callUse(functions.empty, [], span);
        if (literal.keys.length == 0) return made;
        auto held = temp("dictionary", made.type, true);
        Stmt[] statements = [let(held, made)];
        foreach (i, key; literal.keys)
        {
            auto entry = [use(held, span), lowerExpr(key), lowerExpr(literal.values[i])];
            statements ~= assign(held, callUse(functions.write, entry, span));
        }
        return Expr(made.type, span, ExprKind(Block(statements, boxed(use(held, span)))));
    }

    private SymbolId resolved(const ast.Expr use)
    {
        auto symbol = _analysis.resolutionOf(use.id);
        assert(symbol !is null, "sema resolves every identifier");
        return *symbol;
    }

    /// The value a name refers to, as an expression of `type`. `name` is the name's own node, which
    /// says what a generic function's type arguments are.
    private Expr symbolValue(SymbolId symbol, Type type, Span span, Id!(ast.Expr) name = Id!(ast.Expr).init)
    {
        if (auto local = symbol in _locals) return use(*local, span);
        if (auto self = symbol in _selves)
        {
            return Expr(type, span, ExprKind(MakeClosure(self.slot, self.captures.map!(c => use(c, span)).array)));
        }
        return symbol.match!(
            (const Id!(ast.FunctionDecl) func) => functionValue(
                instanceOf(func, _analysis.typeArgumentsOf(name), _analysis.witnessesOf(name)), type, span),
            (const Id!(ast.ConstDecl) constant) => constantValue(constant, span),
            (const Id!(ast.TypeDecl) decl) => typeValue(decl, type, span),
            (_) => notLowered!Expr("a reference to that kind of name"),
        );
    }

    /// The instance `key` of a named function, used as a value of `type`.
    private Expr functionValue(InstanceKey key, Type type, Span span)
    {
        if (type != settled(type)) return retyped(functionValue(settled(key), settled(type), span), type);
        key = settled(key);
        auto decl = _analysis.declarationOf(key.decl);
        auto signature = _analysis.signatureOf(key.decl, key.args);
        // A witness can take more than the bound's function does, as a call's arguments are promoted.
        auto wanted = functionData(type);
        if (wanted.params != signature.params || wanted.ret != signature.ret)
        {
            return Expr(type, span, ExprKind(MakeClosure(adapter(key, type), null)));
        }
        final switch (decl.kind)
        {
            case ast.FunctionKind.ordinary:
                return Expr(type, span, ExprKind(MakeClosure(slotFor(key), null)));
            case ast.FunctionKind.native:
                return Expr(type, span, ExprKind(MakeClosure(nativeWrapper(key.decl), null)));
            case ast.FunctionKind.intrinsic:
                return Expr(type, span, ExprKind(MakeClosure(intrinsicWrapper(key.decl, type, key.args), null)));
            case ast.FunctionKind.required:
                assert(0, "a function a bound supplies is replaced by its witness");
        }
    }

    /// A function of type `type` that calls the instance `key`, whose parameters take what
    /// `type`'s do after a promotion.
    private size_t adapter(InstanceKey key, Type type)
    {
        if (auto existing = key in _adapters)
        {
            if (auto slot = type in *existing) return *slot;
        }
        auto slot = reserveSlot();
        _adapters[key][type] = slot;
        auto signature = functionData(type);
        Local[] params;
        foreach (i, param; signature.params) params ~= new Local("arg.%s".format(i), param, signature.isMutable(i));
        auto body = callInstance(key, params.map!(p => use(p, _span)).array, _span);
        functions[slot] = Function(instanceName(key), _analysis.moduleOf(key.decl), params, null, signature.ret, body,
            FunctionOrigin.derived, printedName(key));
        return slot;
    }

    /// A function that does what the intrinsic `func` does, for using it as a value of the
    /// function type `type`.
    private size_t intrinsicWrapper(Id!(ast.FunctionDecl) func, Type type, immutable(Type)[] typeArgs)
    {
        auto key = InstanceKey(func, typeArgs);
        if (auto existing = key in _intrinsicWrappers) return *existing;
        auto slot = reserveSlot();
        _intrinsicWrappers[key] = slot;
        auto decl = _analysis.declarationOf(func);
        auto signature = functionData(type);
        Local[] params;
        foreach (i, ref param; decl.params) params ~= new Local(paramName(param.name, i), signature.params[i]);
        auto body = intrinsicCall(_analysis.intrinsicOf(func), params.map!(p => use(p, _span)).array, signature, _span);
        functions[slot] = Function(instanceName(key), _analysis.moduleOf(func), params, null, signature.ret, body,
            FunctionOrigin.derived, printedName(key));
        return slot;
    }

    /// A value of `type`, a tuple or a declared type that isn't a sum, built from `fields`.
    private Expr construct(Type type, Expr[] fields, Span span)
    {
        if (isCellType(type)) return Expr(type, span, ExprKind(Cell(CellOp.New, fields)));
        return Expr(type, span, ExprKind(Construct(fields)));
    }

    /// A function that calls the native `func`, for using it as a value.
    private size_t nativeWrapper(Id!(ast.FunctionDecl) func)
    {
        if (auto existing = func in _nativeWrappers) return *existing;
        auto slot = reserveSlot();
        _nativeWrappers[func] = slot;
        auto decl = _analysis.declarationOf(func);
        auto signature = _analysis.signatureOf(func);
        Local[] params;
        foreach (i, ref param; decl.params) params ~= new Local(paramName(param.name, i), signature.params[i]);
        auto args = params.map!(p => use(p, _span)).array;
        auto body = Expr(signature.ret, _span, ExprKind(ForeignCall(nativeFor(func, _span), args)));
        functions[slot] = Function(decl.name, _analysis.moduleOf(func), params, null, signature.ret, body,
            FunctionOrigin.derived, decl.name);
        return slot;
    }

    /// A marker's name is its one value, and any other type's name is its constructor.
    private Expr typeValue(Id!(ast.TypeDecl) decl, Type type, Span span)
    {
        if (types.isFunction(type)) return Expr(type, span, ExprKind(MakeClosure(constructor(decl, settled(type)), null)));
        return Expr(type, span, ExprKind(Construct(null)));
    }

    /// A function that builds a value of `decl`, for using its constructor as a value of the
    /// function type `type`. For a generic type, the instance it builds is the one `type` returns,
    /// or the member of that sum which `decl` declares.
    private size_t constructor(Id!(ast.TypeDecl) decl, Type type)
    {
        if (auto byType = decl in _constructors)
        {
            if (auto existing = type in *byType) return *existing;
        }
        auto slot = reserveSlot();
        _constructors[decl][type] = slot;
        auto signature = functionData(type);
        auto record = signature.ret;
        if (declOf(record) != decl)
        {
            auto members = _analysis.membersOf(record).filter!(m => declOf(m) == decl);
            assert(!members.empty, "a constructor builds its type, or a member of its sum");
            record = members.front;
        }
        Local[] params;
        foreach (field; _analysis.fieldsOf(record)) params ~= new Local(field.name, field.type);
        Expr body = construct(record, params.map!(p => use(p, _span)).array, _span);
        if (signature.ret != record) body = inject(_analysis.memberIndexFor(signature.ret, record), body, signature.ret);
        auto name = typeName(record) ~ typeArgumentsOf(record);
        functions[slot] = Function(name, _moduleName, params, null, signature.ret, body, FunctionOrigin.derived, name);
        return slot;
    }

    private Id!(ast.TypeDecl) declOf(Type type)
    {
        return types[type].match!((const NominalData nominal) => nominal.decl, _ => Id!(ast.TypeDecl).init);
    }

    /// `<Int>` for `Box<Int>`, or nothing for a type that isn't generic.
    private string typeArgumentsOf(Type type)
    {
        auto args = types[type].match!((const NominalData nominal) => nominal.args, _ => (immutable(Type)[]).init);
        return args.length == 0 ? "" : "<%-(%s, %)>".format(args.map!(a => types.describe(a)));
    }

    /// A use of `constant`: its value, built afresh as a literal or a construction. A part that
    /// sema's value holds more than once, as `t` in `Node(t, t)`, is built once and named, so a
    /// constant built from others by repeating them doesn't grow exponentially here.
    private Expr constantValue(Id!(ast.ConstDecl) constant, Span span)
    {
        return constantUse(_analysis.valueOf(constant), _analysis.typeOf(constant), span);
    }

    /// `value`, a constant's or a marker's value for a shared field, as an expression of `type`.
    private Expr constantUse(const ConstValue value, Type type, Span span)
    {
        size_t[const(void)*] counts;
        countConstantParts(value, counts);
        auto building = ConstantBuild(counts);
        auto made = constantExpr(value, type, span, building);
        if (building.statements.length == 0) return made;
        return Expr(made.type, span, ExprKind(Block(building.statements, boxed(made))));
    }

    /// The shared field `index` of `object`, a value of a sum with shared fields or of one of its
    /// markers: on a sum, a call of the function that reads it; on a marker, the value it gives.
    private Expr sharedField(Expr object, size_t index, Type type, Span span)
    {
        if (_analysis.membersOf(object.type).length > 0)
        {
            return Expr(type, span, ExprKind(Call(sharedFieldFunction(object.type, index), [object])));
        }
        auto marker = declOf(object.type);
        auto sum = _analysis.sumOfMarker(marker);
        auto member = _analysis.membersOf(_analysis.base.typeOf(sum)).countUntil(object.type);
        auto provider = _analysis.sharedProvidersOf(sum)[member];
        auto held = new Local("held", object.type);
        return Expr(type, span, ExprKind(Block([let(held, object)], boxed(provided(use(held, span), provider, index, type, span)))));
    }

    /// Shared field `index` of `value`, a value of a member that provides it as `provider` says, as
    /// an expression of `type`.
    private Expr provided(Expr value, const SharedProvider provider, size_t index, Type type, Span span)
    {
        final switch (provider.provision)
        {
            case Provision.none:
                assert(0, "sema reports a member that can't provide the shared fields");
            case Provision.markerValues:
                return constantUse(_analysis.markerValuesOf(declOf(value.type))[index], type, span);
            case Provision.ownFields:
                return field(value, provider.fields[index], type);
        }
    }

    /// The function reading shared field `index` of a value of the sum `sum`: what its member gives,
    /// by which member it is, built afresh at each call.
    private size_t sharedFieldFunction(Type sum, size_t index)
    {
        sum = settled(sum);
        auto key = SharedFieldKey(sum, index);
        if (auto existing = key in _sharedFieldReads) return *existing;
        auto slot = reserveSlot();
        _sharedFieldReads[key] = slot;

        auto span = _span;
        auto field = sharedFieldType(sum, index);
        auto value = new Local("value", sum);
        auto members = _analysis.membersOf(sum);
        auto providers = _analysis.sharedProvidersOf(declOf(sum));
        Expr arm(size_t i) => provided(payload(use(value, span), i), providers[i], index, field, span);
        Expr body = arm(members.length - 1);
        foreach_reverse (i; 0 .. members.length - 1)
        {
            body = Expr(field, span, ExprKind(If(boxed(isMember(use(value, span), i)), boxed(arm(i)), boxed(body))));
        }
        auto name = _analysis.sharedFieldsOf(declOf(sum))[index].name;
        functions[slot] = Function("shared." ~ types.describe(sum) ~ "." ~ name, _moduleName, [value], null, field, body,
            FunctionOrigin.derived);
        return slot;
    }

    /// What one use of a constant has built of the parts it holds more than once.
    private static struct ConstantBuild
    {
        /// How many times each part is held, by the identity `partKey` gives it.
        size_t[const(void)*] counts;
        Local[const(void)*] built;
        Stmt[] statements;
    }

    /// What identifies a part of a constant's value that sema shares, or null for one too small
    /// to be worth naming. Values are immutable, so a part held twice is the same value.
    private static const(void)* partKey(const ConstValue value)
    {
        return value.match!(
            (const ConstBuilt v) => cast(const(void)*) v.parts.ptr,
            (const ConstPromoted v) => cast(const(void)*) v.value.ptr,
            _ => null,
        );
    }

    /// Counts how many times `value` holds each of its parts, looking inside each part once.
    private void countConstantParts(const ConstValue value, ref size_t[const(void)*] counts)
    {
        auto key = partKey(value);
        if (key is null) return;
        if (auto count = key in counts)
        {
            ++*count;
            return;
        }
        counts[key] = 1;
        value.match!(
            (const ConstBuilt v) { foreach (part; v.parts) countConstantParts(part, counts); },
            (const ConstPromoted v) => countConstantParts(v.value[0], counts),
            (_) {},
        );
    }

    /// `value` as an expression of `type`, made the way lowering makes the expression it came from.
    private Expr constantExpr(const ConstValue value, Type type, Span span, ref ConstantBuild building)
    {
        auto key = partKey(value);
        auto shared_ = key !is null && building.counts[key] > 1;
        if (shared_)
        {
            if (auto local = key in building.built) return use(*local, span);
        }
        Expr made(ExprKind kind) => Expr(type, span, kind);
        auto result = value.match!(
            (const ConstInt v) => made(types.isFloat(type) ? floatLiteral(v.value, type) : ExprKind(IntLit(cast(ulong) v.value))),
            (const ConstUInt v) => made(types.isFloat(type) ? floatLiteral(v.value, type) : ExprKind(IntLit(v.value))),
            (const bool v) => made(ExprKind(BoolLit(v))),
            (const double v) => made(ExprKind(FloatLit(v))),
            (const ConstFloat32 v) => made(ExprKind(FloatLit(v.value))),
            (const string v) => made(ExprKind(StringLit(v))),
            (const ConstUnit _) => made(ExprKind(UnitLit())),
            (const ConstChar v) => made(ExprKind(IntLit(v.value))),
            (const ConstPromoted v) => promote(constantExpr(v.value[0], v.from, span, building), v.from, v.to),
            (const ConstBuilt v) => builtExpr(v, span, building),
        );
        // A `None` is made where it's promoted, as a bare unit, so it isn't named.
        if (!shared_ || result.type != type) return result;
        auto local = temp("constant", type);
        building.statements ~= let(local, result);
        building.built[key] = local;
        return use(local, span);
    }

    /// What `constantExpr` makes of a constructed value, which carries its own type.
    private Expr builtExpr(const ConstBuilt value, Span span, ref ConstantBuild building)
    {
        auto type = value.type;
        // A `None` becomes the option it's promoted to, as in `lowerRaw`.
        if (type == types.none) return unit(span);
        if (types.isOption(type))
        {
            return Expr(type, span, ExprKind(Inject(1, boxed(constantExpr(value.parts[0], types.optionInner(type), span, building)))));
        }
        const(Type)[] partTypes = types.isTuple(type) ? types.tupleElements(type)
            : _analysis.fieldsOf(type).map!(f => f.type).array;
        Expr[] parts;
        foreach (i, part; value.parts) parts ~= constantExpr(part, partTypes[i], span, building);
        if (types.isTuple(type)) return Expr(type, span, ExprKind(Construct(parts)));
        return construct(type, parts, span);
    }

    /// A literal of `type`, which may be `Float` when an integer literal adapted to one.
    private ExprKind numberLiteral(const ast.IntLiteral literal, bool negative, Type type)
    {
        // Sema has reported one too large for 64 bits unless only a float fits it.
        if (literal.tooLarge) return floatLiteral(floatOfInteger(literal), type, negative);
        auto magnitude = literal.value;
        if (type == types.float32)
        {
            float value = magnitude;
            return ExprKind(FloatLit(negative ? -value : value));
        }
        if (type == types.float_)
        {
            double value = magnitude;
            return ExprKind(FloatLit(negative ? -value : value));
        }
        return ExprKind(IntLit(negative ? 0UL - magnitude : magnitude));
    }

    /// A float literal of `type`, which is `Float32` when it adapted to one: its value is then the
    /// `Float32` nearest the written text, held as the `double` it widens to. `negated` is a minus
    /// in front of it that the parser kept apart.
    private ExprKind floatLiteral(const ast.FloatLiteral literal, Type type, bool negated = false)
    {
        double value = type == types.float32 ? float32Of(literal) : literal.value;
        return ExprKind(FloatLit(negated ? -value : value));
    }

    /// A float constant of `type` from a whole number.
    private ExprKind floatLiteral(double value, Type type)
    {
        return ExprKind(FloatLit(type == types.float32 ? cast(double) cast(float) value : value));
    }

    private ExprKind lowerUnary(const ast.UnaryExpr unary, Type type)
    {
        final switch (unary.op)
        {
            case ast.UnaryOp.Plus:
                return lowerExpr(*unary.operand).kind;
            case ast.UnaryOp.Minus:
                // A negated literal is one value: `-128` is an Int8, though `128` alone isn't.
                auto negated = unary.operand.kind.match!(
                    (const ast.IntLiteral literal) => [numberLiteral(literal, true, type)],
                    (const ast.FloatLiteral literal) => [floatLiteral(literal, type, true)],
                    _ => null,
                );
                if (negated !is null) return negated[0];
                return ExprKind(Prim(PrimOp.Negate, [lowerExpr(*unary.operand)]));
            case ast.UnaryOp.Not:
                return ExprKind(Prim(PrimOp.Not, [lowerExpr(*unary.operand)]));
            case ast.UnaryOp.BitNot:
                return ExprKind(Prim(PrimOp.BitNot, [lowerExpr(*unary.operand)]));
        }
    }

    /// The operands of the `~` chain `head` starts, in either grouping, so that `a ~ b ~ c` is one
    /// allocation. The `~`s nested inside it are only reached through this.
    private const(ast.Expr)[] concatOperands(const ast.Expr head)
    {
        const(ast.Expr)[] operands;
        void add(const ast.Expr e)
        {
            e.kind.match!(
                (const ast.BinaryExpr binary) {
                    if (binary.op != ast.BinaryOp.Concat) operands ~= e;
                    else
                    {
                        add(*binary.left);
                        add(*binary.right);
                    }
                },
                (_) { operands ~= e; },
            );
        }
        add(head);
        return operands;
    }

    private Expr lowerBinary(const ast.BinaryExpr binary, const ast.Expr e, Type type)
    {
        auto span = e.span;
        switch (binary.op)
        {
            // Short-circuiting: the right side runs only when the left doesn't decide.
            case ast.BinaryOp.And:
                return Expr(type, span, ExprKind(If(boxed(lowerExpr(*binary.left)), boxed(lowerExpr(*binary.right)),
                    boxed(boolLiteral(false, span)))));
            case ast.BinaryOp.Or:
                return Expr(type, span, ExprKind(If(boxed(lowerExpr(*binary.left)), boxed(boolLiteral(true, span)),
                    boxed(lowerExpr(*binary.right)))));
            case ast.BinaryOp.Concat:
                return Expr(type, span, ExprKind(Prim(PrimOp.Concat, concatOperands(e).map!(o => lowerExpr(o)).array)));
            case ast.BinaryOp.Coalesce:
                return lowerCoalesce(binary, type, span);
            default:
                if (auto compared = _analysis.comparisonOf(e.id))
                {
                    return callUse(*compared, [lowerExpr(*binary.left), lowerExpr(*binary.right)], span);
                }
                if (auto called = _analysis.operatorOf(e.id))
                {
                    return callUse(*called, [lowerExpr(*binary.left), lowerExpr(*binary.right)], span);
                }
                return binaryOf(binary.op, lowerExpr(*binary.left), lowerExpr(*binary.right), type, span);
        }
    }

    /// `left op right` for an operator with no operands of its own to lower.
    private Expr binaryOf(ast.BinaryOp op, Expr left, Expr right, Type type, Span span)
    {
        auto isEquality = op == ast.BinaryOp.Equal || op == ast.BinaryOp.NotEqual;
        if (isEquality && !isPrimitive(left.type))
        {
            auto equal = equality(left, right);
            return op == ast.BinaryOp.Equal ? equal : not(equal);
        }
        return Expr(type, span, ExprKind(Prim(primOp(op), [left, right])));
    }

    private static bool isComparison(ast.BinaryOp op)
    {
        with (ast.BinaryOp) return op == Equal || op == NotEqual || op == Less || op == LessEqual || op == Greater
            || op == GreaterEqual;
    }

    private PrimOp primOp(ast.BinaryOp op)
    {
        final switch (op)
        {
            case ast.BinaryOp.Add: return PrimOp.Add;
            case ast.BinaryOp.Subtract: return PrimOp.Subtract;
            case ast.BinaryOp.Multiply: return PrimOp.Multiply;
            case ast.BinaryOp.Divide: return PrimOp.Divide;
            case ast.BinaryOp.Modulo: return PrimOp.Modulo;
            case ast.BinaryOp.WrappingAdd: return PrimOp.WrappingAdd;
            case ast.BinaryOp.WrappingSubtract: return PrimOp.WrappingSubtract;
            case ast.BinaryOp.WrappingMultiply: return PrimOp.WrappingMultiply;
            case ast.BinaryOp.BitAnd: return PrimOp.BitAnd;
            case ast.BinaryOp.BitOr: return PrimOp.BitOr;
            case ast.BinaryOp.BitXor: return PrimOp.BitXor;
            case ast.BinaryOp.ShiftLeft: return PrimOp.ShiftLeft;
            case ast.BinaryOp.ShiftRight: return PrimOp.ShiftRight;
            case ast.BinaryOp.Equal: return PrimOp.Equal;
            case ast.BinaryOp.NotEqual: return PrimOp.NotEqual;
            case ast.BinaryOp.Less: return PrimOp.Less;
            case ast.BinaryOp.LessEqual: return PrimOp.LessEqual;
            case ast.BinaryOp.Greater: return PrimOp.Greater;
            case ast.BinaryOp.GreaterEqual: return PrimOp.GreaterEqual;
            case ast.BinaryOp.Append: return PrimOp.Append;
            case ast.BinaryOp.And, ast.BinaryOp.Or, ast.BinaryOp.Coalesce, ast.BinaryOp.Concat:
                assert(0, "lowered without a primitive of its own");
        }
    }

    /// `a ?? b`: `a` itself where the result is an option of `a`'s type, otherwise its payload,
    /// and `b` only when `a` is `None`.
    private Expr lowerCoalesce(const ast.BinaryExpr binary, Type type, Span span)
    {
        auto left = lowerExpr(*binary.left);
        auto option = temp("option", left.type);
        auto present = left.type == type ? use(option, span) : payload(use(option, span), 1);
        // What a call gives is kept as an option when the fallback is one.
        if (types.isErrorUnion(left.type) && types.isOption(type) && present.type != type) present = inject(1, present, type);
        auto choice = Expr(type, span, ExprKind(If(boxed(isMember(use(option, span), 1)), boxed(present),
            boxed(lowerExpr(*binary.right)))));
        return Expr(type, span, ExprKind(Block([let(option, left)], boxed(choice))));
    }

    /// `x?`: the payload, or `None` returned from the function. In a test's own body, `None` stops the test.
    private Expr lowerPropagate(const ast.PropagateExpr propagate, Type type, Span span)
    {
        auto operand = lowerExpr(*propagate.operand);
        auto option = temp("option", operand.type);
        auto choice = Expr(type, span, ExprKind(If(boxed(isMember(use(option, span), 1)),
            boxed(payload(use(option, span), 1)), boxed(leave(option, *propagate.operand, span)))));
        return Expr(type, span, ExprKind(Block([let(option, operand)], boxed(choice))));
    }

    /// Leaves the function with the `None` or the error that `held`, the value of `operand`, is.
    private Expr leave(Local held, const ast.Expr operand, Span span)
    {
        auto source = _sources.text(operand.span);
        if (types.isErrorUnion(held.type))
        {
            auto error = payload(use(held, span), 0);
            if (!_testBody) return failWith(error, span);
            return testFailure(Expr(types.string_, span, ExprKind(Prim(PrimOp.Concat, [
                stringLiteral("%s: `%s` failed with ".format(located(span), source), span), formatted(error),
                stringLiteral(", so the test stopped", span)]))), true, span);
        }
        if (!_testBody) return Expr(types.never, span, ExprKind(Return(boxed(noneOf(_returnType, span)))));
        return testFailure(stringLiteral("%s: `%s` was None, so the test stopped".format(located(span), source), span), true, span);
    }

    /// Leaves the function with `error`, as one of those it can fail with.
    private Expr failWith(Expr error, Span span)
    {
        auto failed = inject(0, promote(error, error.type, types.errorOf(_returnType)), _returnType);
        return Expr(types.never, span, ExprKind(Return(boxed(failed))));
    }

    /// `value`, which the function's body or a `return` in it gives, as what the function returns:
    /// for one that can fail, the success of that, made in each branch `value` can come from.
    private Expr given(Expr value)
    {
        if (!types.isErrorUnion(_returnType) || isNever(value.type)) return coerce(value, _returnType);
        return value.kind.match!(
            (ref If choice) => Expr(_returnType, value.span,
                ExprKind(If(choice.condition, boxed(given(*choice.trueBody)), boxed(given(*choice.falseBody))))),
            (ref Block block) => block.result is null ? inject(1, coerce(value, types.successOf(_returnType)), _returnType)
                : Expr(_returnType, value.span, ExprKind(Block(block.statements, boxed(given(*block.result)), block.binding))),
            (ref _) => inject(1, coerce(value, types.successOf(_returnType)), _returnType),
        );
    }

    /// `x!`: the value, or a panic that shows `x` as written and its error, or that it was `None`.
    private Expr lowerAssert(const ast.AssertExpr assertion, Type type, Span span)
    {
        auto operand = lowerExpr(*assertion.operand);
        auto held = temp("checked", operand.type);
        auto source = _sources.text(assertion.operand.span);
        auto message = types.isErrorUnion(operand.type)
            ? Expr(types.string_, span, ExprKind(Prim(PrimOp.Concat, [stringLiteral("`%s` failed: ".format(source), span),
                formatted(payload(use(held, span), 0))])))
            : stringLiteral("`%s` was None".format(source), span);
        auto failure = Expr(types.never, span, ExprKind(IntrinsicCall(Intrinsic.panic, [message])));
        auto choice = Expr(type, span, ExprKind(If(boxed(isMember(use(held, span), 1)),
            boxed(payload(use(held, span), 1)), boxed(failure))));
        return Expr(type, span, ExprKind(Block([let(held, operand)], boxed(choice))));
    }

    /// `x?.f`: `None` if `x` is, and otherwise its field, which isn't wrapped again when it's an
    /// option already. On a call that can fail it's `(x?).f`.
    private Expr lowerSafeMember(const ast.Expr e, const ast.SafeMemberAccess access, Type type)
    {
        auto span = e.span;
        auto object = lowerExpr(*access.object);
        auto option = temp("option", object.type);
        auto record = payload(use(option, span), 1);
        auto shared_ = _analysis.sharedFieldOf(e.id);
        auto value = shared_ !is null ? sharedField(record, *shared_, sharedFieldType(record.type, *shared_), span)
            : field(record, _analysis.fieldIndexOf(e.id), fieldTypes(record.type)[_analysis.fieldIndexOf(e.id)]);
        auto choice = Expr(type, span, ExprKind(If(boxed(isMember(use(option, span), 1)),
            boxed(promote(value, value.type, type)), boxed(absentOf(option, *access.object, type, span)))));
        return Expr(type, span, ExprKind(Block([let(option, object)], boxed(choice))));
    }

    /// The type of the shared field `index` of a value of `type`.
    private Type sharedFieldType(Type type, size_t index)
    {
        return _analysis.sharedFieldsOf(declOf(type))[index].type;
    }

    /// `None` as a value of `type`, an option or a sum with an option member.
    private Expr noneOf(Type type, Span span)
    {
        if (types.isOption(type)) return Expr(type, span, ExprKind(Inject(0, null)));
        auto index = _analysis.memberIndexFor(type, types.none);
        return inject(index, noneOf(_analysis.membersOf(type)[index], span), type);
    }

    /// `value`, of type `from`, as `to`: injected into a sum, wrapped in as many `Some`s as the
    /// option types between them, or a `None`, `[]` or `[:]` taking on its type.
    private Expr promote(Expr value, Type from, Type to)
    {
        if (from == to || isNever(from)) return value;
        auto members = _analysis.membersOf(to);
        if (members.length > 0)
        {
            if (!members.canFind(from) && from != types.none && from != types.emptyArray)
            {
                return types.isErrorList(from) || isSum(from) && !members.any!(m => _analysis.membersOf(m).canFind(from))
                    ? reinject(value, from, to) : throughMember(value, from, to);
            }
            auto index = _analysis.memberIndexFor(to, from);
            return inject(index, promote(value, from, members[index]), to);
        }
        if (from == types.none)
        {
            // Anything but a bare `None`, like a block ending in one, still runs.
            auto bare = value.kind.match!((const UnitLit _) => true, _ => false);
            auto none = noneOf(to, value.span);
            if (bare) return none;
            return Expr(to, value.span, ExprKind(Block([eval(value)], boxed(none))));
        }
        if (from == types.emptyArray)
        {
            value.type = to;
            return value;
        }
        if (from == types.emptyDictionary)
        {
            auto empty = instanceOf(_analysis.emptyDictionaryFunction, types.nominalArgs(to).idup, null);
            auto made = retyped(callInstance(empty, [], value.span), to);
            auto bare = value.kind.match!((const UnitLit _) => true, _ => false);
            return bare ? made : Expr(to, value.span, ExprKind(Block([eval(value)], boxed(made))));
        }
        if (types.isOption(to)) return inject(1, promote(value, from, types.optionInner(to)), to);
        return value;
    }

    /// `value`, a sum or error list each of whose members fits the sum or error list `to`, as `to`:
    /// whichever member it is, promoted on its own.
    private Expr reinject(Expr value, Type from, Type to)
    {
        auto span = value.span;
        auto held = temp("error", from);
        auto members = _analysis.membersOf(from);
        Expr chain = promote(payload(use(held, span), members.length - 1), members[$ - 1], to);
        foreach_reverse (i; 0 .. members.length - 1)
        {
            chain = Expr(to, span, ExprKind(If(boxed(isMember(use(held, span), i)),
                boxed(promote(payload(use(held, span), i), members[i], to)), boxed(chain))));
        }
        return Expr(to, span, ExprKind(Block([let(held, value)], boxed(chain))));
    }

    /// `value` as the error list `to`, through the declared sum `to` names that has `from` as a member.
    private Expr throughMember(Expr value, Type from, Type to)
    {
        auto members = _analysis.membersOf(to);
        auto index = members.countUntil!(m => _analysis.membersOf(m).canFind(from));
        assert(index >= 0, "sema only widens through a sum the list names");
        return inject(index, promote(value, from, members[index]), to);
    }

    private Expr lowerInterpolated(const ast.InterpolatedString interpolated, Span span)
    {
        auto parts = interpolated.parts.map!(p => formatted(lowerExpr(p))).array;
        if (parts.length == 1) return parts[0];
        return Expr(types.string_, span, ExprKind(Prim(PrimOp.Concat, parts)));
    }

    private Expr lowerMember(const ast.Expr e, const ast.MemberAccess access, Type type)
    {
        // `std.math.pi` names a declaration.
        if (auto symbol = _analysis.resolutionOf(e.id)) return symbolValue(*symbol, type, e.span, e.id);
        auto object = lowerExpr(*access.object);
        if (auto shared_ = _analysis.sharedFieldOf(e.id)) return sharedField(object, *shared_, type, e.span);
        return field(object, _analysis.fieldIndexOf(e.id), type);
    }

    /// `x[i]` or `x[a..b]`: built in for an array, and otherwise a call of `opIndex`.
    private Expr lowerIndex(const ast.Expr e, const ast.IndexExpr index, Type type, Span span)
    {
        auto array = lowerExpr(*index.object);
        if (auto functions = _analysis.indexingOf(e.id)) return lowerIndexCall(*functions, index, array, type, span);
        if (auto range = ast.asRange(index.index))
        {
            auto start = range.start is null ? intLiteral(types.int_, 0, span) : lowerExpr(*range.start);
            if (range.end !is null)
            {
                return Expr(type, span, ExprKind(Slice(boxed(array), boxed(start), boxed(lowerExpr(*range.end)))));
            }
            // `xs[a..]` ends at the length of the array it slices, which is evaluated once.
            auto held = temp("sliced", array.type);
            auto end = Expr(types.int_, span, ExprKind(Length(boxed(use(held, span)))));
            auto slice = Expr(type, span, ExprKind(Slice(boxed(use(held, span)), boxed(start), boxed(end))));
            return Expr(type, span, ExprKind(Block([let(held, array)], boxed(slice))));
        }
        return Expr(type, span, ExprKind(Index(boxed(array), boxed(lowerExpr(*index.index)))));
    }

    /// `opIndex(x, i)`, where `x[a..b]` passes `a..b`, a left-out `a` is 0 and a left-out `b` is
    /// `length(x)`, with `x` evaluated once.
    private Expr lowerIndexCall(const IndexFunctions functions, const ast.IndexExpr index, Expr object, Type type, Span span)
    {
        if (!isOpenSlice(index)) return callUse(functions.read, [object, lowerExpr(*index.index)], span);
        auto held = temp("sliced", object.type);
        auto slice = callUse(functions.read, [use(held, span), openInterval(index, use(held, span), functions, span)], span);
        return Expr(type, span, ExprKind(Block([let(held, object)], boxed(slice))));
    }

    /// Whether `index` is `x[a..]` or `x[..b]` with nothing holding its interval already.
    private bool isOpenSlice(const ast.IndexExpr index)
    {
        auto range = ast.asRange(index.index);
        return range !is null && (range.start is null || range.end is null) && index.index.id !in _lowered;
    }

    /// The interval `x[a..]` or `x[..b]` means, ending at the `length` of `object`.
    private Expr openInterval(const ast.IndexExpr index, Expr object, const IndexFunctions functions, Span span)
    {
        auto range = ast.asRange(index.index);
        auto interval = _analysis.typeOf(index.index.id);
        auto start = range.start is null ? intLiteral(fieldTypes(interval)[0], 0, span) : lowerExpr(*range.start);
        auto end = range.end is null ? callUse(functions.length, [object], span) : lowerExpr(*range.end);
        return construct(interval, [start, end], span);
    }

    /// `object with (a.b = v, ...)`: a copy of the object, with the updates applied in order.
    private Expr lowerWith(const ast.Expr e, const ast.WithExpr with_, Type type)
    {
        auto span = e.span;
        auto result = temp("with", type, true);
        Stmt[] statements = [let(result, lowerExpr(*with_.object))];
        foreach (i, path; _analysis.updatePathsOf(e.id))
        {
            auto value = lowerExpr(with_.updates[i].value);
            auto steps = stepsOf(type, path);
            if (!replacesHeld(type, steps))
            {
                statements ~= assign(result, rebuild(use(result, span), steps, value));
                continue;
            }
            auto held = temp("value", value.type);
            statements ~= [let(held, value), dropOf(read(result, steps, span)),
                assign(result, rebuild(use(result, span), steps, moved(use(held, span))))];
        }
        return Expr(type, span, ExprKind(Block(statements, boxed(use(result, span)))));
    }

    /// The steps through a value of `type` that the field indexes `path` take.
    private Step[] stepsOf(Type type, const(size_t)[] path)
    {
        Step[] steps;
        foreach (index; path)
        {
            type = fieldTypes(type)[index];
            steps ~= Step(index, type);
        }
        return steps;
    }

    /// `object`, a pure expression, with the field at the end of `steps` replaced by `value`.
    private Expr rebuild(Expr object, const Step[] steps, Expr value)
    {
        if (steps.length == 0) return value;
        if (steps[0].payload)
        {
            auto held = payload(object, steps[0].index);
            return inject(steps[0].index, rebuild(held, steps[1 .. $], value), object.type);
        }
        auto inner = field(object, steps[0].index, steps[0].type);
        auto updated = Update(boxed(object), steps[0].index, boxed(rebuild(inner, steps[1 .. $], value)));
        return Expr(object.type, value.span, ExprKind(updated));
    }

    /// The local a place like `a.b.c` starts at, and the steps from it.
    private Local placeOf(const ast.Expr target, out Step[] steps)
    {
        if (auto place = target.id in _places)
        {
            steps = place.steps.dup;
            return place.root;
        }
        return target.kind.match!(
            (const ast.Identifier _) => localOf(target),
            (const ast.MemberAccess access) {
                auto root = placeOf(*access.object, steps);
                steps ~= Step(_analysis.fieldIndexOf(target.id), _analysis.typeOf(target.id));
                return root;
            },
            (_) => notLowered!Local("assigning to that kind of place"),
        );
    }

    private Local localOf(const ast.Expr use)
    {
        if (auto local = resolved(use) in _locals) return *local;
        return notLowered!Local("a reference to something other than a local or param");
    }

    /// An `if type`, which is decided for the instance being lowered: the branch it takes, and
    /// nothing of the other.
    private Expr lowerTest(Id!(ast.Expr) id, const ast.IfExpr if_, Type type, Span span)
    {
        auto self = settled(_analysis.concrete(_analysis.testedType(id)));
        Witness[] found;
        foreach (bound; _analysis.testBoundsOf(id))
        {
            Witness[] more;
            auto asked = Bound(bound.decl, bound.args.map!(a => settled(_analysis.concrete(a))).array);
            if (!_analysis.conforms(asked, self, more))
            {
                return if_.falseBody is null ? unit(span) : coerce(lowerExpr(*if_.falseBody), type);
            }
            found ~= more;
        }
        auto outer = _testWitnesses.dup;
        scope (exit) _testWitnesses = outer;
        foreach (i, func; _analysis.testFunctionsOf(id)) _testWitnesses[func] = witnessId(found[i]);
        return coerce(lowerExpr(*if_.trueBody), type);
    }

    private Expr lowerIf(Id!(ast.Expr) id, const ast.IfExpr if_, Type type, Span span)
    {
        if (if_.test !is null) return lowerTest(id, if_, type, span);
        auto otherwise = if_.falseBody is null ? unit(span) : coerce(lowerExpr(*if_.falseBody), type);
        if (if_.binding is null)
        {
            // The condition first, since the true branch reads what it binds.
            auto condition = lowerCondition(*if_.condition);
            auto trueBody = coerce(lowerExpr(*if_.trueBody), type);
            return Expr(type, span, ExprKind(If(boxed(condition), boxed(trueBody), boxed(otherwise))));
        }

        // `if val x = o`: `x` is `o`'s payload, in the true arm alone.
        auto value = lowerExpr(if_.binding.value);
        auto option = temp("option", value.type);
        auto binds = bindOrDrop(*if_.binding, payload(use(option, span), 1));
        auto trueBody = coerce(lowerExpr(*if_.trueBody), type);
        auto taken = Expr(trueBody.type, span, ExprKind(Block(binds, boxed(trueBody))));
        auto choice = Expr(type, span, ExprKind(If(boxed(isMember(use(option, span), 1)), boxed(taken), boxed(otherwise))));
        return Expr(type, span, ExprKind(Block([let(option, value)], boxed(choice))));
    }

    /// A block of `type`, which is `Never` when it has no value though sema gave it one, since
    /// it can only end by leaving.
    private Expr lowerBlock(const ast.BlockExpr block, Type type, Span span)
    {
        Stmt[] statements;
        foreach (ref statement; block.statements)
        {
            statements ~= lowerStmt(statement);
        }
        Expr* result;
        if (block.value !is null)
        {
            auto value = lowerExpr(*block.value);
            if (type == types.unit && value.type != types.unit && !isNever(value.type))
            {
                statements ~= eval(value);
            }
            else
            {
                result = boxed(value);
            }
        }
        if (result is null && type != types.unit) type = types.never;
        return Expr(type, span, ExprKind(Block(statements, result)));
    }

    private Stmt[] lowerStmt(const ast.Stmt statement)
    {
        auto outer = _span;
        _span = statement.span;
        scope (exit) _span = outer;
        return statement.kind.match!(
            (const ast.VarDecl decl) => lowerVar(decl),
            (const ast.AssignStmt assign) => lowerAssign(assign, statement.span),
            (const ast.ExprStmt stmt) => [eval(lowerExpr(stmt.expr))],
            (const ast.PatternDecl decl) => lowerPatternDecl(decl.pattern, decl.value),
            (const ast.FunctionDecl _) => notLowered!(Stmt[])("a nested function that isn't a lambda"),
        );
    }

    private Stmt[] lowerVar(const ast.VarDecl decl)
    {
        // The value goes first: `val x = x` can't see the new `x`.
        return bindOrDrop(decl, lowerExpr(decl.value));
    }

    /// `decl` bound to `value`, or `value` dropped for `_`.
    private Stmt[] bindOrDrop(const ast.VarDecl decl, Expr value)
    {
        if (decl.name == discardName) return [eval(value)];
        // A value that never arrives, like `{ return 1 }`, still binds a local of the declared type.
        auto local = new Local(decl.name, value.type == types.never ? _analysis.typeOf(decl.id) : value.type, decl.mutable);
        _locals[SymbolId(decl.id)] = local;
        return [let(local, value)];
    }

    /// `val (a, b) = value`. A tuple literal is taken apart element by element, so no tuple is built.
    private Stmt[] lowerPatternDecl(const ast.Pattern pattern, const ast.Expr value)
    {
        if (auto literal = ast.elementwise(pattern, value))
        {
            auto parts = pattern.kind.match!(
                (const ast.TuplePattern tuple) => tuple.elements,
                (_) => assert(0, "only a tuple pattern goes element by element"),
            );
            Stmt[] statements;
            foreach (i, ref element; literal.elements)
            {
                statements ~= lowerPatternDecl(parts[i], element);
            }
            return statements;
        }

        auto whole = lowerExpr(value);
        auto taken = pattern.kind.match!((const ast.VarDecl decl) => true, _ => false);
        if (taken)
        {
            return pattern.kind.match!((const ast.VarDecl decl) => bindOrDrop(decl, whole), _ => (Stmt[]).init);
        }
        auto held = temp("tuple", whole.type);
        // A value that never arrives has no parts, but each name still binds a local of its type.
        if (whole.type == types.never) return let(held, whole) ~ bindEach(pattern, use(held, whole.span));
        Expr[] tests;
        Stmt[] binds;
        takeApart(pattern, use(held, whole.span), tests, binds);
        assert(tests.length == 0, "a `val` pattern matches every value of its type");
        return let(held, whole) ~ binds;
    }

    /// Each name `pattern` binds, bound to `value`.
    private Stmt[] bindEach(const ast.Pattern pattern, Expr value)
    {
        return pattern.kind.match!(
            (const ast.VarDecl decl) => bindOrDrop(decl, value),
            (const ast.TuplePattern tuple) {
                Stmt[] binds;
                foreach (element; tuple.elements) binds ~= bindEach(element, value);
                return binds;
            },
            (_) => assert(0, "the grammar only allows names and tuples in a `val`"),
        );
    }

    /// `parts` as far as the first whose type is `Never`, or null when none is.
    private const(ast.Expr)[] asFarAsUnfinished(const(ast.Expr)[] parts)
    {
        auto unfinished = parts.countUntil!(p => _analysis.typeOf(p.id) == types.never);
        return unfinished < 0 ? null : parts[0 .. unfinished + 1];
    }

    /// `parts` run in order, the last of which can't finish.
    private Expr lowerUnfinished(const(ast.Expr)[] parts, Span span)
    {
        auto before = parts[0 .. $ - 1].map!(p => eval(lowerExpr(p))).array;
        auto last = lowerExpr(parts[$ - 1]);
        return before.length == 0 ? last : Expr(types.never, span, ExprKind(Block(before, boxed(last))));
    }

    private Stmt[] lowerAssign(const ast.AssignStmt assign, Span span)
    {
        // An assignment given a part that can't finish is never made.
        if (auto parts = asFarAsUnfinished(_analysis.partsInRunOrder(assign))) return parts.map!(p => eval(lowerExpr(p))).array;
        if (assign.target.kind.match!((const ast.TupleLiteral _) => true, _ => false))
        {
            return lowerTupleAssign(assign.target, assign.value, span);
        }
        if (!hasElement(assign.target)) return [Stmt(span, StmtKind(lowerAssignPlace(assign)))];
        auto element = assign.target.kind.match!((ref const ast.IndexExpr index) => &index, _ => null);
        auto local = element !is null && element.object.kind.match!((const ast.Identifier _) => true, _ => false);
        auto appends = assign.compound && assign.value.kind.match!(
            (const ast.BinaryExpr binary) => binary.op == ast.BinaryOp.Append,
            (_) => false);
        if (local && !appends && _analysis.indexingOf(assign.target.id) is null) return lowerAssignElement(assign, *element, span);

        // Each index on the way is evaluated once, from the root out, then the value, and only then
        // is the place read and written.
        Stmt[] statements;
        Id!(ast.Expr)[] held;
        scope (exit) foreach (id; held) _lowered.remove(id);
        holdIndices(assign.target, statements, held);
        Read[] reads;
        if (assign.compound) holdReads(assign.target, readOf(assign.value), statements, held, reads);
        auto value = lowerExpr(assign.value);
        // A field or an array's element on the way is read where the value reads it, and again by
        // the write. Sema refuses a value that writes the place's local, so both read the same thing.
        foreach (read; reads)
        {
            _lowered.remove(read.object);
            _lowered.remove(read.reread);
        }
        if (appends && isBuiltIn(assign.target))
        {
            auto taken = appendInPlace(assign.target, value, span);
            if (taken.length > 0) return statements ~ taken;
        }
        auto written = temp("value", value.type);
        statements ~= let(written, value);
        return statements ~ writePlace(assign.target, moved(use(written, span)), span);
    }

    /// Whether every step of `place` is a field or an array's own element, with no `opIndex`.
    private bool isBuiltIn(const ast.Expr place)
    {
        return place.kind.match!(
            (const ast.MemberAccess access) => isBuiltIn(*access.object),
            (const ast.IndexExpr index) => _analysis.indexingOf(place.id) is null && isBuiltIn(*index.object),
            (_) => true,
        );
    }

    /// `place ~= ys` for an array or a String inside an element, where `appended` is
    /// `Append(read of place, ys)`: it is taken out of the place, extended and put back, so it stays held once when it
    /// was, as `xs ~= ys` leaves `xs`. Nothing may run between
    /// taking it out and putting it back, so `ys` is evaluated first, after the read it follows,
    /// which is kept for its panic. Nothing when a box is in the way, which keeps what it holds.
    private Stmt[] appendInPlace(const ast.Expr place, Expr appended, Span span)
    {
        if (!layout.holdsCounted(settled(appended.type))) return null;
        auto parts = appended.kind.match!((ref Prim prim) => prim.op == PrimOp.Append ? prim.args : null, (ref _) => null);
        if (parts.length != 2) return null;

        Stmt[] before;
        Stmt[] after;
        auto opened = open(place, before, after, span);
        if (isBoxedPath(opened.local.type, opened.path)) return null;

        Stmt[] statements = [eval(parts[0])];
        Expr held(Expr value, string name)
        {
            auto local = temp(name, value.type);
            statements ~= let(local, value);
            return moved(use(local, value.span));
        }
        // A literal's elements still go straight into the buffer.
        auto added = parts[1].kind.match!(
            (ref ArrayLit literal) {
                Expr[] elements;
                foreach (ref element; literal.elements) elements ~= held(element, "element");
                return Expr(parts[1].type, parts[1].span, ExprKind(ArrayLit(elements)));
            },
            (ref _) {
                auto local = temp("added", parts[1].type);
                statements ~= let(local, parts[1]);
                return use(local, parts[1].span);
            },
        );
        auto grown = Expr(appended.type, span, ExprKind(Prim(PrimOp.Append, [moved(read(opened.local, opened.path, span)), added])));
        return statements ~ before ~ assignTo(opened, grown, span) ~ after;
    }

    /// The local a place starts at.
    private Local rootOf(const ast.Expr place)
    {
        return place.kind.match!(
            (const ast.MemberAccess access) => rootOf(*access.object),
            (const ast.IndexExpr index) => rootOf(*index.object),
            (_) => localOf(place),
        );
    }

    /// A field or an array's element that a compound assignment reads on the way to its place:
    /// the place and the read of it.
    private struct Read
    {
        Id!(ast.Expr) object;
        Id!(ast.Expr) reread;
    }

    /// `xs[i] = v` for an array in a local. In `xs[i] += v`, the value's read of `xs[i]` uses the
    /// index already evaluated.
    private Stmt[] lowerAssignElement(const ast.AssignStmt assign, const ast.IndexExpr target, Span span)
    {
        auto local = localOf(*target.object);
        auto index = lowerExpr(*target.index);
        if (!assign.compound) return [Stmt(span, StmtKind(AssignElement(local, index, lowerExpr(assign.value))))];

        auto read = readOf(assign.value).kind.match!(
            (ref const ast.IndexExpr index) => index.index.id,
            _ => assert(0, "a compound assignment reads its target"),
        );
        auto held = temp("index", index.type);
        _lowered[read] = use(held, index.span);
        scope (exit) _lowered.remove(read);
        auto value = lowerExpr(assign.value);
        return [let(held, index), Stmt(span, StmtKind(AssignElement(local, use(held, index.span), value)))];
    }

    /// The read of its target that a compound assignment's value starts with.
    private static const(ast.Expr) readOf(const ast.Expr value)
    {
        return value.kind.match!(
            (const ast.BinaryExpr binary) => *binary.left,
            (_) => assert(0, "a compound assignment is a binary operation"),
        );
    }

    private Assign lowerAssignPlace(const ast.AssignStmt assign)
    {
        auto value = lowerExpr(assign.value);
        if (!assign.compound) return assignPlace(assign.target, value);
        // `p.xs ~= ys` gives the place what it held, extended, so the left side is taken out of it.
        // Sema has refused a right side that writes the local the place starts at.
        Step[] steps;
        auto root = placeOf(assign.target, steps);
        auto taken = value.kind.match!(
            (ref Prim prim) {
                if (prim.op != PrimOp.Append || !layout.holdsCounted(settled(value.type)) || !isRead(prim.args[0], root, steps)) return false;
                if (isBoxedPath(root.type, steps)) return false;
                prim.args = [moved(prim.args[0]), prim.args[1]];
                return true;
            },
            (ref _) => false,
        );
        return assignPlace(assign.target, value, taken);
    }

    /// Whether `e` reads `root`, or its field at the end of `steps`.
    private static bool isRead(const Expr e, const Local root, const Step[] steps)
    {
        return e.kind.match!(
            (const LocalRef use) => steps.length == 0 && use.local is root,
            (const Field field) => steps.length > 0 && field.index == steps[$ - 1].index && isRead(*field.object, root, steps[0 .. $ - 1]),
            (_) => false,
        );
    }

    /// Whether a field on the way from a value of `type` through `steps` is boxed, so what's past
    /// it is held by the box and not by the value.
    private bool isBoxedPath(Type type, const Step[] steps)
    {
        foreach (step; steps)
        {
            if (!step.payload && layout.isBoxedField(settled(type), step.index)) return true;
            type = step.type;
        }
        return false;
    }

    /// Whether replacing the field at the end of `steps` in a local of `type` leaves counted buffers
    /// that the local held and no longer does.
    private bool replacesHeld(Type type, const Step[] steps)
    {
        return steps.length > 0 && layout.holdsCounted(settled(steps[$ - 1].type)) && !isBoxedPath(type, steps);
    }

    /// The field of `root` at the end of `steps`.
    private Expr read(Local root, const Step[] steps, Span span)
    {
        auto value = use(root, span);
        foreach (step; steps) value = step.payload ? payload(value, step.index) : field(value, step.index, step.type);
        return value;
    }

    /// `place` taken out of where it is, which matters only for what holds a counted buffer.
    private Expr moved(Expr place)
    {
        if (!layout.holdsCounted(settled(place.type))) return place;
        return Expr(place.type, place.span, ExprKind(Move(boxed(place))));
    }

    private static Stmt dropOf(Expr value)
    {
        return Stmt(value.span, StmtKind(Drop(value)));
    }

    /// Whether `place` has an element on its path, as `xs[i]`, `xs[i].x` and `p.xs[i]` do.
    private static bool hasElement(const ast.Expr place)
    {
        return place.kind.match!(
            (const ast.IndexExpr _) => true,
            (const ast.MemberAccess access) => hasElement(*access.object),
            _ => false,
        );
    }

    /// Evaluates each index on the way to `place`, from the root out, into a local that every
    /// later lowering of it uses, adding its ID to `held`.
    private void holdIndices(const ast.Expr place, ref Stmt[] statements, ref Id!(ast.Expr)[] held)
    {
        place.kind.match!(
            (const ast.MemberAccess access) => holdIndices(*access.object, statements, held),
            (const ast.IndexExpr index) {
                holdIndices(*index.object, statements, held);
                auto functions = _analysis.indexingOf(place.id);
                auto lowered = functions !is null && isOpenSlice(index)
                    ? openInterval(index, lowerExpr(*index.object), *functions, index.index.span)
                    : lowerExpr(*index.index);
                auto local = temp("index", lowered.type);
                statements ~= let(local, lowered);
                _lowered[index.index.id] = use(local, index.index.span);
                held ~= index.index.id;
            },
            (_) {},
        );
    }

    /// For a compound assignment, makes `read`, its read of `place`, use the indices held for
    /// `place`, and makes each value on the way that's both read and written back into the same
    /// in both: what an `opIndex` gives is evaluated once, into a local, so `g[y][x] += 1` calls
    /// `opIndex(g, y)` once, and a field or an array's element is added to `reads`.
    private void holdReads(const ast.Expr place, const ast.Expr read, ref Stmt[] statements, ref Id!(ast.Expr)[] held,
        ref Read[] reads)
    {
        const(ast.Expr)* object;
        const(ast.Expr)* reread;
        place.kind.match!(
            (const ast.MemberAccess access) {
                object = access.object;
                reread = read.kind.match!((const ast.MemberAccess m) => m.object, (_) => assert(0, "the read is the place"));
            },
            (const ast.IndexExpr index) {
                auto other = read.kind.match!((ref const ast.IndexExpr i) => &i, (_) => assert(0, "the read is the place"));
                _lowered[other.index.id] = _lowered[index.index.id];
                held ~= other.index.id;
                object = index.object;
                reread = other.object;
            },
            (_) {},
        );
        if (object is null) return;
        holdReads(*object, *reread, statements, held, reads);
        if (object.kind.match!((const ast.Identifier _) => true, _ => false)) return;
        auto value = lowerExpr(*object);
        held ~= [object.id, reread.id];
        auto called = object.kind.match!((const ast.IndexExpr _) => _analysis.indexingOf(object.id) !is null, _ => false);
        if (!called)
        {
            _lowered[object.id] = _lowered[reread.id] = value;
            reads ~= Read(object.id, reread.id);
            return;
        }
        auto local = temp("held", value.type);
        statements ~= let(local, value);
        _lowered[object.id] = _lowered[reread.id] = use(local, object.span);
    }

    /// A local, or the field of one at the end of `path`.
    private struct Opened
    {
        Local local;
        Step[] path;
    }

    /// Writes `value`, used once, to `place`, whose indices are held. Each element on the way is
    /// taken out of what holds it into a local of its own, from the root out, the last one is
    /// written, and each is put back, from the inside out: an array's element with `AssignElement`
    /// and anything else's with `opIndexAssign`. Taking an element out leaves its array held once
    /// when it was, so each write on the way back is in place.
    private Stmt[] writePlace(const ast.Expr place, Expr value, Span span)
    {
        Stmt[] before;
        Stmt[] after;
        auto last = place.kind.match!(
            (const ast.Identifier _) => Stmt(span, StmtKind(Assign(localOf(place), value))),
            (const ast.MemberAccess access) {
                auto outer = open(*access.object, before, after, span);
                auto step = Step(_analysis.fieldIndexOf(place.id), _analysis.typeOf(place.id));
                return assignTo(Opened(outer.local, outer.path ~ step), value, span);
            },
            (const ast.IndexExpr index) {
                auto at = lowerExpr(*index.index);
                auto functions = _analysis.indexingOf(place.id);
                auto outer = open(*index.object, before, after, span);
                if (functions !is null)
                {
                    return assignTo(outer, callUse(functions.write, [read(outer.local, outer.path, span), at, value], span), span);
                }
                return Stmt(span, StmtKind(AssignElement(arrayOf(outer, before, after, span), at, value)));
            },
            (_) => notLowered!Stmt("assigning to that kind of place"),
        );
        return before ~ last ~ after;
    }

    /// `place` as a local or a field of one, with whatever takes its elements out added to `before`
    /// and whatever puts them back at the start of `after`.
    private Opened open(const ast.Expr place, ref Stmt[] before, ref Stmt[] after, Span span)
    {
        /// `value` in a local of its own, which `back` makes the statement putting back.
        Opened element(Expr value, Stmt delegate(Local) back)
        {
            auto local = temp("element", value.type, true);
            before ~= let(local, value);
            after = back(local) ~ after;
            return Opened(local, null);
        }

        return place.kind.match!(
            (const ast.Identifier _) => Opened(localOf(place), null),
            (const ast.MemberAccess access) {
                auto outer = open(*access.object, before, after, span);
                return Opened(outer.local, outer.path ~ Step(_analysis.fieldIndexOf(place.id), _analysis.typeOf(place.id)));
            },
            (const ast.IndexExpr index) {
                auto at = lowerExpr(*index.index);
                auto outer = open(*index.object, before, after, span);
                if (auto functions = _analysis.indexingOf(place.id))
                {
                    // What `opIndex` gives, which a compound assignment has already read once.
                    auto held = place.id in _lowered;
                    auto given = held !is null ? moved(*held)
                        : callUse(functions.read, [read(outer.local, outer.path, span), at], span);
                    return element(given, local => assignTo(outer,
                        callUse(functions.write, [read(outer.local, outer.path, span), at, use(local, span)], span), span));
                }
                auto array = arrayOf(outer, before, after, span);
                auto taken = moved(Expr(types.arrayElement(array.type), span, ExprKind(Index(boxed(use(array, span)), boxed(at)))));
                return element(taken, local => Stmt(span, StmtKind(AssignElement(array, at, moved(use(local, span))))));
            },
            (_) => notLowered!Opened("assigning to that kind of place"),
        );
    }

    /// A mutable local holding the array at `place`: the local itself, or one the field is taken out
    /// into and put back from.
    private Local arrayOf(Opened place, ref Stmt[] before, ref Stmt[] after, Span span)
    {
        if (place.path.length == 0) return place.local;
        auto held = read(place.local, place.path, span);
        auto elements = temp("elements", held.type, true);
        // A box keeps what it holds, so nothing is taken out of one.
        before ~= let(elements, isBoxedPath(place.local.type, place.path) ? held : moved(held));
        after = assignTo(place, moved(use(elements, span)), span) ~ after;
        return elements;
    }

    private Stmt assignTo(Opened place, Expr value, Span span)
    {
        return Stmt(span, StmtKind(Assign(place.local, rebuild(use(place.local, span), place.path, value))));
    }

    /// `(a, xs[i], _) = value`. Each target's indices are evaluated, left to right, then every
    /// part of the value, and only then are the targets written, left to right, so `(a, b) = (b, a)`
    /// swaps. A tuple literal is taken apart element by element, so no tuple is built.
    private Stmt[] lowerTupleAssign(const ast.Expr target, const ast.Expr value, Span span)
    {
        Stmt[] statements;
        Id!(ast.Expr)[] held;
        scope (exit) foreach (id; held) _lowered.remove(id);
        const(ast.Expr)[] places;
        Expr[] parts;

        static const(ast.Expr)[] partsOf(const ast.Expr e) =>
            e.kind.match!((const ast.TupleLiteral t) => t.elements, _ => null);
        static bool isDiscard(const ast.Expr e) =>
            e.kind.match!((const ast.Identifier name) => name.name == discardName, _ => false);

        void holdAll(const ast.Expr t)
        {
            if (auto elements = partsOf(t))
            {
                foreach (ref element; elements) holdAll(element);
                return;
            }
            holdIndices(t, statements, held);
        }

        // `whole` is pure, so each place can take its part with a read of it.
        void distribute(const ast.Expr t, Expr whole)
        {
            if (auto elements = partsOf(t))
            {
                foreach (i, ref element; elements)
                {
                    distribute(element, field(whole, i, fieldTypes(whole.type)[i]));
                }
                return;
            }
            if (isDiscard(t)) return;
            places ~= t;
            parts ~= whole;
        }

        void evaluate(const ast.Expr t, const ast.Expr v)
        {
            auto elements = partsOf(t);
            auto literal = partsOf(v);
            if (elements !is null && literal.length == elements.length)
            {
                foreach (i, ref element; elements) evaluate(element, literal[i]);
                return;
            }
            auto lowered = lowerExpr(v);
            if (isDiscard(t))
            {
                statements ~= eval(lowered);
                return;
            }
            auto local = temp(elements is null ? "value" : "tuple", lowered.type);
            statements ~= let(local, lowered);
            distribute(t, use(local, lowered.span));
        }

        holdAll(target);
        evaluate(target, value);
        foreach (i, place; places)
        {
            statements ~= hasElement(place) ? writePlace(place, parts[i], span) : [Stmt(span, StmtKind(assignPlace(place, parts[i])))];
        }
        return statements;
    }

    /// `target = value` for a name or a chain of fields rooted at one.
    /// With `taken`, `value` took what the place held out of it, so there's nothing left to drop.
    private Assign assignPlace(const ast.Expr target, Expr value, bool taken = false)
    {
        Step[] steps;
        auto root = placeOf(target, steps);
        if (steps.length == 0) return Assign(root, value);
        // `p.x = v` gives `p` a copy of itself with `x` replaced, after `v` is evaluated.
        auto span = target.span;
        auto held = temp("value", value.type);
        auto before = [let(held, value)];
        // What an option's value is replaced by goes in an `Inject`, which counts can't tell from a
        // new value for the local, so the old one is taken out and counts leaves it out of the drop.
        if (!taken && replacesHeld(root.type, steps))
        {
            auto old = read(root, steps, span);
            before ~= dropOf(steps[$ - 1].payload ? moved(old) : old);
        }
        auto rebuilt = rebuild(use(root, span), steps, moved(use(held, span)));
        return Assign(root, Expr(root.type, span, ExprKind(Block(before, boxed(rebuilt)))));
    }

    /// `while c { body }` is `loop { if (!c) break; body }`, so `continue` re-checks `c`. A jump in
    /// `c` is the enclosing loop's, so only the body is lowered as this loop's.
    private Expr lowerWhile(const ast.WhileExpr while_, Span span)
    {
        auto label = newLabel();
        Stmt[] head;
        if (while_.binding is null && bindsInChain(ast.conditionOperands(*while_.condition)))
        {
            // What the condition binds is read in the body, so the body is the true branch of its `If`.
            auto condition = lowerCondition(*while_.condition);
            auto body = coerce(loopBody(*while_.body, label), types.unit);
            auto test = Expr(types.unit, span, ExprKind(If(boxed(condition), boxed(body), boxed(breakExpr(span, label)))));
            return loop(boxed(test), span, label);
        }
        if (while_.binding is null)
        {
            head = [breakUnless(lowerExpr(*while_.condition), label)];
        }
        else
        {
            // `while val x = o` ends when `o` is `None`, and otherwise binds its payload.
            auto value = lowerExpr(while_.binding.value);
            auto option = temp("option", value.type);
            head = [let(option, value), breakUnless(isMember(use(option, span), 1), label)]
                ~ bindOrDrop(*while_.binding, payload(use(option, span), 1));
        }
        return loop(boxed(block(span, head ~ statementsOf(loopBody(*while_.body, label)))), span, label);
    }

    /// `body` lowered as the body of the loop `label`, which its `break` and `continue` leave.
    private Expr loopBody(const ast.Expr body, size_t label)
    {
        auto outer = _loop;
        _loop = label;
        scope (exit) _loop = outer;
        return lowerExpr(body);
    }

    private Expr lowerFor(const ast.Expr e, const ast.ForExpr for_, Span span)
    {
        auto range = ast.asRange(&for_.binding.value);
        if (range is null && _analysis.isIntervalLoop(e.id))
        {
            auto source = lowerExpr(for_.binding.value);
            auto held = temp("interval", source.type);
            auto bound = _analysis.typeOf(for_.binding.id);
            return lowerForBounds(for_, [let(held, source)], field(use(held, span), 0, bound),
                field(use(held, span), 1, bound), span);
        }
        if (range is null)
        {
            auto functions = _analysis.loopOf(e.id);
            if (functions is null) return lowerForArray(for_, span);
            return lowerForStepped(for_, *functions, span);
        }
        return lowerForBounds(for_, null, lowerExpr(*range.start), lowerExpr(*range.end), span);
    }

    /// `for x in a..b`, or over an `Interval`, after `before`: steps from `start` while below `end`,
    /// both evaluated once, so an end at the type's maximum doesn't overflow.
    private Expr lowerForBounds(const ast.ForExpr for_, Stmt[] before, Expr start, Expr end, Span span)
    {
        auto type = _analysis.typeOf(for_.binding.id);

        auto next = temp("next", type, true);
        auto last = temp("end", type);

        auto bindingVar = temp(for_.binding.name, type);
        _locals[SymbolId(for_.binding.id)] = bindingVar;
        auto label = newLabel();
        auto forBody = loopBody(*for_.body, label);
        return block(span, before ~ [
            let(next, start),
            let(last, end),
            eval(loop(boxed(block(span, [
                breakUnless(prim(PrimOp.Less, types.bool_, use(next, span), use(last, span)), label),
                let(bindingVar, use(next, span)),
                assign(next, prim(PrimOp.Add, type, use(next, span), intLiteral(type, 1, span))),
            ] ~ statementsOf(forBody))), span, label)),
        ]);
    }

    /// `for x in xs` over an array evaluates `xs` and its length once, and steps an index before
    /// the body, so `continue` can't skip it. The element isn't read for `_`, since that can't be
    /// seen. It's what the array's `next` would do, which the program can't tell apart.
    private Expr lowerForArray(const ast.ForExpr for_, Span span)
    {
        auto source = lowerExpr(for_.binding.value);
        auto held = temp("array", source.type);
        auto count = temp("count", types.int_);
        auto next = temp("next", types.int_, true);
        auto element = types.isArray(source.type) ? types.arrayElement(source.type) : types.never;
        auto length = Expr(types.int_, span, ExprKind(Length(boxed(use(held, span)))));
        auto value = Expr(element, span, ExprKind(Index(boxed(use(held, span)), boxed(use(next, span)))));
        auto binds = for_.binding.name == discardName ? null : bindOrDrop(*for_.binding, value);
        auto label = newLabel();
        auto forBody = loopBody(*for_.body, label);
        return block(span, [
            let(held, source),
            let(count, length),
            let(next, intLiteral(types.int_, 0, span)),
            eval(loop(boxed(block(span, [
                breakUnless(prim(PrimOp.Less, types.bool_, use(next, span), use(count, span)), label),
            ] ~ binds ~ [
                assign(next, prim(PrimOp.Add, types.int_, use(next, span), intLiteral(types.int_, 1, span))),
            ] ~ statementsOf(forBody))), span, label)),
        ]);
    }

    /// `for x in r` with `next` is `while val step = next(rest)` over a mutable `rest` that starts
    /// as `r`, or as `iterate(r)` for an `Iterable`. `rest` moves on before the body, so `continue`
    /// can't skip it.
    private Expr lowerForStepped(const ast.ForExpr for_, const LoopFunctions functions, Span span)
    {
        auto source = lowerExpr(for_.binding.value);
        if (functions.iterate.found) source = callUse(functions.iterate, [source], span);
        auto rest = temp("rest", source.type, true);
        auto next = callUse(functions.next, [use(rest, span)], span);
        auto step = temp("step", next.type);
        auto stepped = payload(use(step, span), 1);
        auto pair = temp("pair", stepped.type);
        auto parts = fieldTypes(pair.type);
        auto binds = bindOrDrop(*for_.binding, field(use(pair, span), 0, parts[0]));
        auto label = newLabel();
        auto forBody = loopBody(*for_.body, label);
        return block(span, [
            let(rest, source),
            eval(loop(boxed(block(span, [
                let(step, next),
                breakUnless(isMember(use(step, span), 1), label),
                let(pair, stepped),
            ] ~ binds ~ [
                // The rest is taken out of the step, which nothing reads it from again.
                assign(rest, moved(field(payload(use(step, span), 1), 1, parts[1]))),
            ] ~ statementsOf(forBody))), span, label)),
        ]);
    }

    private Expr lowerMatch(const ast.MatchExpr match_, Type type, Span span)
    {
        auto subject = lowerExpr(*match_.subject);
        auto held = temp("subject", subject.type);
        auto chain = lowerArms(match_.arms, armSpan => use(held, armSpan), type, span);
        return Expr(type, span, ExprKind(Block([let(held, subject)], boxed(chain))));
    }

    /// The call's value, or what the arms make of its error.
    private Expr lowerCatch(const ast.CatchExpr catch_, Type type, Span span)
    {
        auto call = lowerExpr(catch_.call);
        auto held = temp("caught", call.type);
        _caught[catch_.value.id] = held;
        auto value = coerce(lowerExpr(*catch_.value), type);
        auto handled = lowerArms(catch_.arms, armSpan => payload(use(held, armSpan), 0), type, span);
        auto choice = Expr(type, span, ExprKind(If(boxed(isMember(use(held, span), 1)), boxed(value), boxed(handled))));
        return Expr(type, span, ExprKind(Block([let(held, call)], boxed(choice))));
    }

    /// Tries the arms in order on `subject`, which is pure. Each arm's tests are joined with `&&`,
    /// so a payload is only read once its tag has been checked, and the last arm needs none, since
    /// sema found the arms cover every value.
    private Expr lowerArms(const ast.MatchArm[] arms, scope Expr delegate(Span) subject, Type type, Span span)
    {
        Expr[] conditions;
        Expr[] bodies;
        foreach (ref arm; arms)
        {
            Expr[] tests;
            Stmt[] binds;
            takeApart(arm.pattern, subject(arm.span), tests, binds);
            auto body = coerce(lowerExpr(arm.body), type);
            conditions ~= allOf(tests, arm.span);
            bodies ~= binds.length == 0 ? body : Expr(body.type, arm.span, ExprKind(Block(binds, boxed(body))));
            if (tests.length == 0) break;
        }
        auto chain = bodies[$ - 1];
        foreach_reverse (i; 0 .. bodies.length - 1)
        {
            chain = Expr(type, span, ExprKind(If(boxed(conditions[i]), boxed(bodies[i]), boxed(chain))));
        }
        return chain;
    }

    /// `value is pattern`, where it binds nothing.
    private Expr lowerIs(const ast.IsExpr test, Span span)
    {
        auto value = lowerExpr(*test.value);
        auto held = temp("subject", value.type);
        Expr[] tests;
        Stmt[] binds;
        takeApart(*test.pattern, use(held, span), tests, binds);
        return Expr(types.bool_, span, ExprKind(Block([let(held, value)], boxed(allOf(tests, span)))));
    }

    /// An `if` or `while` condition. When an `is` in the `&&` chain at its top binds names, the chain
    /// is a `Bool` whose blocks that let what each `is` tests and binds are `binding`, so the true
    /// branch reads those locals: every way it can fail gives `false`, and the `If`'s one else.
    private Expr lowerCondition(const ast.Expr condition)
    {
        auto operands = ast.conditionOperands(condition);
        if (!bindsInChain(operands)) return lowerExpr(condition);
        return lowerChain(operands);
    }

    /// Whether an `is` among a condition's `operands` binds a name.
    private static bool bindsInChain(const(ast.Expr)[] operands)
    {
        return operands.any!(o => o.kind.match!((ref const ast.IsExpr i) => ast.bindsNames(*i.pattern), (ref const _) => false));
    }

    /// `operands`, an `&&` chain with at least one, each tested only once those before it pass.
    private Expr lowerChain(const(ast.Expr)[] operands)
    {
        auto first = operands[0];
        auto span = first.span;
        Expr rest() => operands.length == 1 ? boolLiteral(true, span) : lowerChain(operands[1 .. $]);
        Expr bool_(ExprKind kind) => Expr(types.bool_, span, kind);

        auto test = first.kind.match!((ref const ast.IsExpr i) => &i, (ref const _) => null);
        if (test is null)
        {
            auto lowered = lowerExpr(first);
            if (operands.length == 1) return lowered;
            return bool_(ExprKind(If(boxed(lowered), boxed(rest()), boxed(boolLiteral(false, span)))));
        }
        auto value = lowerExpr(*test.value);
        auto held = temp("subject", value.type);
        Expr[] tests;
        Stmt[] binds;
        takeApart(*test.pattern, use(held, span), tests, binds);
        auto after = rest();
        auto passed = binds.length == 0 ? after : bool_(ExprKind(Block(binds, boxed(after), true)));
        auto tested = bool_(ExprKind(If(boxed(allOf(tests, span)), boxed(passed), boxed(boolLiteral(false, span)))));
        return bool_(ExprKind(Block([let(held, value)], boxed(tested), true)));
    }

    /// What `value` has to pass to match `pattern`, appended to `tests` in the order they're
    /// checked, and the lets for what the pattern binds. `value` is pure, so it can be repeated.
    private void takeApart(const ast.Pattern pattern, Expr value, ref Expr[] tests, ref Stmt[] binds)
    {
        foreach (_; 0 .. _analysis.promotionsOf(pattern.id))
        {
            tests ~= isMember(value, 1);
            value = payload(value, 1);
        }
        Type list;
        if (auto through = _analysis.listMemberThrough(pattern.id, list))
        {
            value = listMember(value, _analysis.concrete(types.listed(list)[*through]), tests);
        }
        if (auto index = _analysis.memberTestOf(pattern.id))
        {
            auto subject = _analysis.subjectOf(pattern.id);
            if (types.isErrorList(subject)) value = listMember(value, _analysis.concrete(types.listed(subject)[*index]), tests);
            else
            {
                tests ~= isMember(value, *index);
                value = payload(value, *index);
            }
        }
        pattern.kind.match!(
            (const ast.VarDecl binding) {
                binds ~= bindOrDrop(binding, value);
            },
            (const ast.TuplePattern tuple) {
                foreach (i, ref element; tuple.elements)
                {
                    takeApart(element, field(value, i, fieldTypes(value.type)[i]), tests, binds);
                }
            },
            (const ast.ConstructorPattern constructor) {
                if (constructor.arguments.length == 0) return;
                auto fields = fieldTypes(value.type);
                foreach (i, ref argument; constructor.arguments)
                {
                    takeApart(argument, field(value, i, fields[i]), tests, binds);
                }
            },
            (const ast.SomePattern some) {
                tests ~= isMember(value, 1);
                takeApart(*some.inner, payload(value, 1), tests, binds);
            },
            (const ast.NonePattern _) {
                tests ~= isMember(value, 0);
            },
            (const ast.LiteralPattern literal) {
                auto expected = lowerExpr(*literal.value);
                tests ~= isPrimitive(value.type) ? prim(PrimOp.Equal, types.bool_, value, expected) : equality(value, expected);
            },
            (const ast.AlternativesPattern alternatives) {
                // One test that passes when any alternative's tests all do. An alternative that
                // tests nothing matches everything, so no test is needed at all. Sema allows no
                // binding in one, so there are no binds to keep.
                Expr[] each;
                foreach (ref alternative; alternatives.alternatives)
                {
                    Expr[] own;
                    Stmt[] none;
                    takeApart(alternative, value, own, none);
                    if (own.length == 0) return;
                    each ~= allOf(own, alternative.span);
                }
                tests ~= anyOf(each, alternatives.alternatives[0].span);
            },
        );
    }

    /// `value`, of a list of errors, as the `member` of it that a pattern names, with what it has to
    /// pass to be one appended to `tests`. They're matched by type, not by place: filling in a type
    /// parameter that the list names can reorder the list, make it one type, or make `member` a list.
    private Expr listMember(Expr value, Type member, ref Expr[] tests)
    {
        if (value.type == member) return value;
        auto members = _analysis.membersOf(value.type);
        auto index = members.countUntil(member);
        // One that the list also names a sum of is left out of it, and is found in the sum.
        if (index < 0) index = members.countUntil!(m => _analysis.membersOf(m).canFind(member));
        if (index >= 0)
        {
            tests ~= isMember(value, index);
            return listMember(payload(value, index), member, tests);
        }
        assert(types.isErrorList(member), "sema only lets a pattern name what the list does");
        Expr[] each;
        Expr chain;
        foreach_reverse (i, part; types.listed(member))
        {
            Expr[] own;
            auto held = promote(listMember(value, part, own), part, member);
            chain = each.length == 0 ? held
                : Expr(member, value.span, ExprKind(If(boxed(allOf(own, value.span)), boxed(held), boxed(chain))));
            each ~= allOf(own, value.span);
        }
        tests ~= anyOf(each, value.span);
        return chain;
    }

    /// `tests` joined with `||`; there is at least one.
    private Expr anyOf(Expr[] tests, Span span)
    {
        auto joined = tests[$ - 1];
        foreach_reverse (test; tests[0 .. $ - 1])
        {
            joined = Expr(types.bool_, span, ExprKind(If(boxed(test), boxed(boolLiteral(true, span)), boxed(joined))));
        }
        return joined;
    }

    /// `tests` joined with `&&`, or `true` for none.
    private Expr allOf(Expr[] tests, Span span)
    {
        if (tests.length == 0) return boolLiteral(true, span);
        auto joined = tests[$ - 1];
        foreach_reverse (test; tests[0 .. $ - 1])
        {
            joined = Expr(types.bool_, span, ExprKind(If(boxed(test), boxed(joined), boxed(boolLiteral(false, span)))));
        }
        return joined;
    }

    /// A lambda becomes a function of its own, and a closure that carries a copy of each value it
    /// captures.
    private Expr lowerLambda(const ast.Expr e, const ast.Lambda lambda, Type type)
    {
        auto span = e.span;
        auto signature = _analysis.signatureOf(e.id);
        auto captured = _analysis.capturesOf(e.id);
        auto captureValues = captured.map!(c => symbolValue(c, symbolType(c), span)).array;
        if (auto lowered = _current in _lambdas)
        {
            if (auto existing = e.id in *lowered) return Expr(type, span, ExprKind(MakeClosure(*existing, captureValues)));
        }

        auto slot = reserveSlot();
        _lambdas[_current][e.id] = slot;
        _lambdaTypes[slot] = type;
        auto outerLocals = _locals;
        auto outerSelves = _selves;
        auto outerReturn = _returnType;
        auto outerTestBody = _testBody;
        auto outerLoop = _loop;
        scope (exit)
        {
            _locals = outerLocals;
            _selves = outerSelves;
            _returnType = outerReturn;
            _testBody = outerTestBody;
            _loop = outerLoop;
        }
        _locals = null;
        _selves = null;
        _returnType = signature.ret;
        _loop = size_t.max;
        _testBody = false;

        Local[] captures;
        foreach (symbol; captured)
        {
            auto local = new Local(symbolName(symbol), symbolType(symbol));
            _locals[symbol] = local;
            captures ~= local;
        }
        Local[] params;
        foreach (i, ref param; lambda.params)
        {
            auto local = new Local(paramName(param.name, i), signature.params[i], signature.isMutable(i));
            _locals[SymbolId(param.id)] = local;
            params ~= local;
        }
        if (lambda.self.isValid) _selves[SymbolId(lambda.self)] = Self(slot, captures);

        auto body = given(lowerExpr(*lambda.body));
        auto name = lambda.name is null ? "lambda" : lambda.name;
        functions[slot] = Function(name, _moduleName, params, captures, signature.ret, body, FunctionOrigin.lambda,
            name);
        return Expr(type, span, ExprKind(MakeClosure(slot, captureValues)));
    }

    private Type symbolType(SymbolId symbol)
    {
        return symbol.match!(
            (const Id!(ast.Param) param) => _analysis.typeOf(param),
            (const Id!(ast.VarDecl) local) => _analysis.typeOf(local),
            (_) => assert(0, "only locals and params are captured"),
        );
    }

    private string symbolName(SymbolId symbol)
    {
        return symbol.match!(
            (const Id!(ast.Param) param) => _analysis.declarationOf(param).name,
            (const Id!(ast.VarDecl) local) => _analysis.declarationOf(local).name,
            (_) => assert(0, "only locals and params are captured"),
        );
    }

    /// `x.f(y)`: `f(x, y)`, which may be through `?.`, or a call of a module's function or of what a
    /// field holds.
    private Expr lowerMethodCall(const ast.Expr e, const ast.MethodCall call, Type type)
    {
        if (auto safe = _analysis.safeCallOf(e.id)) return lowerSafeCall(e, call, *safe, type);
        return lowerDirectCall(e, _analysis.passesReceiver(e.id) ? call.receiverFirst : call.asWritten, type);
    }

    /// A call to a function sema has picked, a constructor, a conversion, or a function value, with
    /// a method call's receiver as its first argument when it's passed to the function. One through
    /// `?.` is on the value it's made on.
    private Expr lowerDirectCall(const ast.Expr e, const ast.CallExpr call, Type type)
    {
        auto place = _analysis.fallbackOf(e.id);
        if (place is null) return lowerCalled(e, call, type);
        // `x&.f(args)` with an `f` that doesn't change `x`: `x = f(x, args)`.
        auto called = lowerCalled(e, call, *place);
        if (isNever(called.type)) return called;
        auto value = promote(called, called.type, *place);
        return Expr(type, e.span, ExprKind(Block([Stmt(e.span, StmtKind(assignPlace(call.args[0], value)))], boxed(unit(e.span)))));
    }

    private Expr lowerCalled(const ast.Expr e, const ast.CallExpr call, Type type)
    {
        auto span = e.span;
        if (_analysis.constructionOf(e.id) !is null)
        {
            return construct(type, call.args.map!(a => lowerExpr(a)).array, span);
        }
        if (_analysis.isConversion(e.id)) return lowerConversion(lowerExpr(call.args[0]), type, span);

        auto calleeId = _analysis.calleeOf(e.id);
        if (calleeId is null)
        {
            auto callee = lowerExpr(*call.callee);
            auto signature = functionData(callee.type);
            return callWith(call.args, signature, type, span, &callee,
                (Expr[] args, Expr* callee) => Expr(type, span, ExprKind(CallClosure(callee, args))));
        }

        auto callee = instanceOf(*calleeId, _analysis.typeArgumentsOf(call.callee.id), _analysis.witnessesOf(call.callee.id));
        auto signature = _analysis.signatureOf(callee.decl, callee.args);
        // What a bound supplies is called as its witness, which the arguments are promoted to fit.
        if (_analysis.witnessIndexOf(*calleeId) !is null || (*calleeId in _testWitnesses) !is null)
        {
            return callWith(call.args, signature, type, span, null,
                (Expr[] args, Expr* _) => retyped(callInstance(callee, args, span), type));
        }
        auto decl = _analysis.declarationOf(callee.decl);
        final switch (decl.kind)
        {
            case ast.FunctionKind.ordinary:
                auto target = slotFor(callee);
                return callWith(call.args, signature, type, span, null,
                    (Expr[] args, Expr* _) => Expr(signature.ret, span, ExprKind(Call(target, args))));
            case ast.FunctionKind.native:
                auto native = nativeFor(callee.decl, span);
                return callWith(call.args, signature, type, span, null,
                    (Expr[] args, Expr* _) => Expr(signature.ret, span, ExprKind(ForeignCall(native, args))));
            case ast.FunctionKind.intrinsic:
                return lowerIntrinsic(e.id, callee.decl, call.args, signature, span);
            case ast.FunctionKind.required:
                assert(0, "a function a bound supplies is replaced by its witness");
        }
    }

    /// `x?.f(y)`: `None` if `x` is, and otherwise the call on its value, which stands in for `x` as
    /// the receiver, or whose field is called. On a call that can fail it's `(x?).f(y)`.
    private Expr lowerSafeCall(const ast.Expr e, const ast.MethodCall call, const SafeCall safe, Type type)
    {
        if (call.receiverMarked) return lowerSafeChange(e, call, safe, type);
        auto span = e.span;
        auto receiver = call.receiver;
        auto object = lowerExpr(*receiver);
        auto held = temp("receiver", object.type);
        auto value = payload(use(held, span), 1);

        Expr called;
        if (_analysis.passesReceiver(e.id))
        {
            if (safe.promotion != Type.init) value = promote(value, value.type, safe.promotion);
            _lowered[receiver.id] = value;
            called = lowerCallOnValue(e, call.receiverFirst, safe.called);
            _lowered.remove(receiver.id);
        }
        else
        {
            auto index = _analysis.fieldIndexOf(call.callee.id);
            _lowered[call.callee.id] = field(value, index, fieldTypes(value.type)[index]);
            called = lowerCallOnValue(e, call.asWritten, safe.called);
            _lowered.remove(call.callee.id);
        }
        auto present = promote(called, called.type, type);
        auto choice = Expr(type, span, ExprKind(If(boxed(isMember(use(held, span), 1)), boxed(present),
            boxed(absentOf(held, *receiver, type, span)))));
        return Expr(type, span, ExprKind(Block([let(held, object)], boxed(choice))));
    }

    /// The call that `x?.f(y)` or `x?&.f(y)` makes on `x`'s value, giving a `type`. Given an argument
    /// that can't finish it's never made, as any other call isn't (`lowerRaw`), and then it may have
    /// no function: where several fit equally well, none is chosen.
    private Expr lowerCallOnValue(const ast.Expr e, const ast.CallExpr call, Type type)
    {
        auto given = call.args.length.iota.filter!(i => !call.isMarked(i)).map!(i => call.args[i]).array;
        if (auto parts = asFarAsUnfinished(given)) return lowerUnfinished(parts, e.span);
        return lowerDirectCall(e, call, type);
    }

    /// `x?&.f(y)`: nothing, and `x` not written, if `x` is `None`. Otherwise the value
    /// in `x` is taken out, changed by the call as the `&` argument that stands for it, and put
    /// back in `x`, as a call with a path as its `&` argument takes the field out and puts it back.
    private Expr lowerSafeChange(const ast.Expr e, const ast.MethodCall call, const SafeCall safe, Type type)
    {
        auto span = e.span;
        auto receiver = call.receiver;
        Step[] steps;
        auto root = placeOf(*receiver, steps);
        auto held = read(root, steps, span);
        auto inner = payload(held, 1);

        // The call takes the value out of `x` once its other arguments are evaluated, as it takes
        // any place; what it reads of `x` before then is `x`'s value, which is the payload.
        _places[receiver.id] = PlaceOf(root, steps ~ Step(1, inner.type, true));
        _lowered[receiver.id] = inner;
        auto called = lowerCallOnValue(e, call.receiverFirst, safe.called);
        _lowered.remove(receiver.id);
        _places.remove(receiver.id);
        auto present = promote(called, called.type, type);
        return Expr(type, span, ExprKind(If(boxed(isMember(read(root, steps, span), 1)), boxed(present),
            boxed(noneOf(type, span)))));
    }

    /// What `x?.f` or `x?.f(y)` of type `type` is when `held`, holding `x`, has no value: `None`, or
    /// when `x` is a call that failed, nothing, since it leaves the function.
    private Expr absentOf(Local held, const ast.Expr x, Type type, Span span)
    {
        return types.isErrorUnion(held.type) ? leave(held, x, span) : noneOf(type, span);
    }

    /// A call of a function that syntax uses, given its arguments as values.
    private Expr callUse(const FunctionUse f, Expr[] args, Span span)
    {
        auto supplied = _analysis.witnessIndexOf(f.func) !is null || f.func in _testWitnesses;
        auto type = supplied ? _analysis.signatureOf(f.func).ret : _analysis.signatureOf(f.func, f.typeArgs.idup).ret;
        return retyped(callInstance(instanceOf(f.func, f.typeArgs.idup, f.witnesses), args, span), type);
    }

    /// A call of the instance `callee`, given its arguments as values, each of which is its
    /// parameter's type or is promoted to it. The result's type is settled.
    private Expr callInstance(InstanceKey callee, Expr[] args, Span span)
    {
        callee = settled(callee);
        auto decl = _analysis.declarationOf(callee.decl);
        auto signature = _analysis.signatureOf(callee.decl, callee.args);
        foreach (i, ref arg; args)
        {
            if (!signature.isMutable(i)) arg = promote(settled(arg), settled(arg.type), signature.params[i]);
        }
        final switch (decl.kind)
        {
            case ast.FunctionKind.ordinary:
                return Expr(signature.ret, span, ExprKind(Call(slotFor(callee), args)));
            case ast.FunctionKind.native:
                return Expr(signature.ret, span, ExprKind(ForeignCall(nativeFor(callee.decl, span), args)));
            case ast.FunctionKind.intrinsic:
                auto intrinsic = _analysis.intrinsicOf(callee.decl);
                if (intrinsic == Intrinsic.assert_ || intrinsic == Intrinsic.expect) return notLowered!Expr("`%s` as a conformance".format(decl.name));
                return intrinsicCall(intrinsic, args, signature, span);
            case ast.FunctionKind.required:
                assert(0, "a function a bound supplies is replaced by its witness");
        }
    }

    /// Where the C function the native `func` binds is in `natives`, adding it, and its library to
    /// `libraries`, the first time. `span` is where it's called or used as a value.
    private size_t nativeFor(Id!(ast.FunctionDecl) func, Span span)
    {
        auto symbol = _analysis.declarationOf(func).symbol;
        auto library = _analysis.libraryOf(func);
        auto signature = _analysis.signatureOf(func);
        foreach (i, ref native; natives)
        {
            if (native.symbol == symbol && native.library == library && native.params == signature.params
                && native.result == signature.ret) return i;
        }
        if (library !is null && !libraries.canFind(library)) libraries ~= library;
        natives ~= Native(symbol, library, signature.params, signature.ret, span);
        return natives.length - 1;
    }

    private Expr lowerIntrinsic(Id!(ast.Expr) call, Id!(ast.FunctionDecl) callee, const ast.Expr[] written,
        FunctionData signature, Span span)
    {
        auto intrinsic = _analysis.intrinsicOf(callee);
        if (intrinsic == Intrinsic.assert_ || intrinsic == Intrinsic.expect) return lowerShown(intrinsic, written, span);
        if (intrinsic == Intrinsic.derivedCompare)
        {
            auto left = lowerExpr(written[0]), right = lowerExpr(written[1]);
            return derivedCompare(_analysis.derivedOrderOf(call), promote(left, left.type, signature.params[0]),
                promote(right, right.type, signature.params[1]), signature.ret, span);
        }
        return intrinsicCall(intrinsic, written.map!(a => lowerExpr(a)).array, signature, span);
    }

    /// `assert(condition)` or `assert(condition, message)`: a panic when the condition is false,
    /// showing it as written and the values of both sides of a comparison at its top. The panic
    /// says where it is. Each side is evaluated once, and the message only on failure. `expect`
    /// is the same, except that it records a failure of the test, and the message has its place.
    private Expr lowerShown(Intrinsic intrinsic, const ast.Expr[] written, Span span)
    {
        auto condition = written[0];
        const(ast.Expr)* left, right;
        ast.BinaryOp op;
        condition.kind.match!(
            (const ast.BinaryExpr binary) {
                if (!isComparison(binary.op)) return;
                left = binary.left;
                right = binary.right;
                op = binary.op;
            },
            (_) {},
        );

        Stmt[] held;
        Expr test;
        Expr[] values;
        if (left !is null)
        {
            auto leftValue = lowerExpr(*left);
            auto rightValue = lowerExpr(*right);
            auto heldLeft = temp("left", leftValue.type), heldRight = temp("right", rightValue.type);
            held = [let(heldLeft, leftValue), let(heldRight, rightValue)];
            if (auto compared = _analysis.comparisonOf(condition.id))
                test = callUse(*compared, [use(heldLeft, span), use(heldRight, span)], condition.span);
            else
                test = binaryOf(op, use(heldLeft, span), use(heldRight, span), types.bool_, condition.span);
            values = [stringLiteral("\n    left: ", span), formatted(use(heldLeft, span)),
                stringLiteral("\n    right: ", span), formatted(use(heldRight, span))];
        }
        else
        {
            test = lowerExpr(condition);
        }

        auto source = _sources.text(condition.span);
        auto expect = intrinsic == Intrinsic.expect;
        Expr[] parts = [stringLiteral(expect ? located(span) ~ ": Expectation failed: " : "Assertion failed: ", span)];
        if (written.length > 1) parts ~= [lowerExpr(written[1]), stringLiteral("\n    condition: " ~ source, span)];
        else parts ~= stringLiteral(source, span);
        parts ~= values;
        auto message = Expr(types.string_, span, ExprKind(Prim(PrimOp.Concat, parts)));
        auto failure = expect ? testFailure(message, false, span)
            : Expr(types.never, span, ExprKind(IntrinsicCall(Intrinsic.panic, [message])));
        return Expr(types.unit, span, ExprKind(Block(held ~ eval(when(not(test), failure)), null)));
    }

    /// `derivedCompare(a, b)`: which member each is, for a sum, and then the first field that
    /// differs. `ordering` is `lang`'s `Ordering`, whose second member is `Equal`.
    private Expr derivedCompare(const DerivedOrder order, Expr a, Expr b, Type ordering, Span span)
    {
        enum equal = 1;
        auto left = temp("left", a.type), right = temp("right", b.type);
        Expr[] noInts;
        Expr compared(const FunctionUse f, Expr x, Expr y) => callUse(f, [x, y], span);
        // A type with nothing to compare is equal to itself, which two equal tags say.
        Expr same() => compared(order.tags, intLiteral(types.int_, 0, span), intLiteral(types.int_, 0, span));

        Expr byFields(const DerivedPart part, Expr x, Expr y)
        {
            auto fields = fieldTypes(x.type);
            assert(fields.length == part.uses.length, "sema found a `compare` for each field");
            Expr at(size_t i) => compared(part.uses[i], field(x, i, fields[i]), field(y, i, fields[i]));
            auto result = at(fields.length - 1);
            foreach_reverse (i; 0 .. fields.length - 1)
            {
                auto step = temp("step", ordering);
                result = Expr(ordering, span, ExprKind(Block([let(step, at(i))], boxed(Expr(ordering, span,
                    ExprKind(If(boxed(isMember(use(step, span), equal)), boxed(result), boxed(use(step, span)))))))));
            }
            return result;
        }
        bool compares(const DerivedPart part) => part.whole || part.uses.length > 0;
        Expr byPart(const DerivedPart part, Expr x, Expr y) => part.whole ? compared(part.uses[0], x, y) : byFields(part, x, y);

        Expr body;
        if (!isSum(a.type))
        {
            body = compares(order.parts[0]) ? byPart(order.parts[0], use(left, span), use(right, span)) : same();
        }
        else
        {
            auto count = order.parts.length;
            Expr tagOf(Local value)
            {
                auto tag = intLiteral(types.int_, count - 1, span);
                foreach_reverse (i; 0 .. count - 1)
                {
                    tag = Expr(types.int_, span, ExprKind(If(boxed(isMember(use(value, span), i)),
                        boxed(intLiteral(types.int_, i, span)), boxed(tag))));
                }
                return tag;
            }
            auto tags = temp("tags", ordering);
            // Both are one member here, and one with nothing to compare leaves the tags' answer.
            auto within = use(tags, span);
            foreach_reverse (i, part; order.parts)
            {
                if (!compares(part)) continue;
                within = Expr(ordering, span, ExprKind(If(boxed(isMember(use(left, span), i)),
                    boxed(byPart(part, payload(use(left, span), i), payload(use(right, span), i))), boxed(within))));
            }
            body = Expr(ordering, span, ExprKind(Block([let(tags, compared(order.tags, tagOf(left), tagOf(right)))],
                boxed(Expr(ordering, span, ExprKind(If(boxed(isMember(use(tags, span), equal)), boxed(within),
                    boxed(use(tags, span)))))))));
        }
        return Expr(ordering, span, ExprKind(Block([let(left, a), let(right, b)], boxed(body))));
    }

    private Expr testFailure(Expr message, bool ends, Span span)
    {
        return Expr(ends ? types.never : types.unit, span, ExprKind(TestFailure(boxed(message), ends)));
    }

    /// `file(line,column)`, as a panic's message starts.
    private string located(Span span)
    {
        auto location = _sources.locate(span);
        return "%s(%s,%s)".format(span.file, location.line, location.column);
    }

    /// What `intrinsic` does with `args`, which are values. What `write` and `print` are given is
    /// formatted to a String first.
    private Expr intrinsicCall(Intrinsic intrinsic, Expr[] args, FunctionData signature, Span span)
    {
        final switch (intrinsic)
        {
            case Intrinsic.length:
                return Expr(types.int_, span, ExprKind(Length(boxed(args[0]))));
            case Intrinsic.get:
                return Expr(signature.ret, span, ExprKind(Cell(CellOp.Get, args)));
            case Intrinsic.set:
                return Expr(types.unit, span, ExprKind(Cell(CellOp.Set, args)));
            case Intrinsic.update:
                return updateCell(args[0], args[1], span);
            case Intrinsic.uncheckedChar:
                return Expr(types.char_, span, ExprKind(Convert(boxed(args[0]))));
            case Intrinsic.hash:
                // `hash.combine` ends in a multiply, which leaves the low bits weak, so the result
                // is mixed once more: a trie takes its first level from them.
                auto hash = hashOf(args[0]);
                return isNever(hash.type) ? hash : prim(PrimOp.Hash, types.uint_, hash);
            case Intrinsic.countOnes:
                return prim(PrimOp.CountOnes, types.int_, args[0]);
            case Intrinsic.assert_, Intrinsic.expect:
                assert(0, "`assert` and `expect` are expanded from what's written, and sema rejects them as values");
            case Intrinsic.derivedCompare:
                assert(0, "`derivedCompare` is expanded where it's called, and sema rejects it as a value");
            case Intrinsic.exitWithError, Intrinsic.programArguments:
                assert(0, "only the wrapper lowering makes for `main` calls `exitWithError` and `programArguments`");
            case Intrinsic.write, Intrinsic.print:
                return Expr(types.unit, span, ExprKind(IntrinsicCall(intrinsic, [formatted(args[0])])));
            case Intrinsic.exit:
                // Where it was called, for the failure it is in a test.
                return Expr(signature.ret, span, ExprKind(IntrinsicCall(intrinsic, args ~ stringLiteral(located(span), span))));
            case Intrinsic.readLine, Intrinsic.readCount, Intrinsic.writeStandard, Intrinsic.flushStandard:
            case Intrinsic.panic, Intrinsic.panics:
            case Intrinsic.readWhole, Intrinsic.writeWhole, Intrinsic.exists, Intrinsic.readEnvironment:
            case Intrinsic.bytes, Intrinsic.uncheckedString, Intrinsic.toCString, Intrinsic.fromCString:
            case Intrinsic.elementCopies:
            case Intrinsic.min, Intrinsic.max, Intrinsic.abs, Intrinsic.copySign, Intrinsic.sqrt, Intrinsic.fma:
            case Intrinsic.floor, Intrinsic.ceil, Intrinsic.trunc, Intrinsic.round:
                break;
        }
        return Expr(signature.ret, span, ExprKind(IntrinsicCall(intrinsic, args)));
    }

    /// `update(cell, change)`. The contents are taken out of the cell while `change` runs, so
    /// nothing else holds them and `change` can extend them in place.
    private Expr updateCell(Expr cell, Expr change, Span span)
    {
        auto heldCell = temp("ref", cell.type);
        auto heldChange = temp("change", change.type);
        auto contents = cellContents(cell.type);
        auto taken = Expr(contents, span, ExprKind(Cell(CellOp.Take, [use(heldCell, span)])));
        auto changed = Expr(contents, span, ExprKind(CallClosure(boxed(use(heldChange, span)), [taken])));
        auto fill = Expr(types.unit, span, ExprKind(Cell(CellOp.Fill, [use(heldCell, span), changed])));
        return Expr(types.unit, span, ExprKind(Block([let(heldCell, cell), let(heldChange, change), eval(fill)], null)));
    }

    /// A call of `signature` with `written` as its arguments, made by `call` from the lowered
    /// arguments and callee. A `mutable` argument that's a field path, like `p.rng`, is passed in
    /// a temporary written back after the call. The other arguments and the callee are then put
    /// in temporaries first, since a place is only read once every other argument is evaluated.
    private Expr callWith(const ast.Expr[] written, FunctionData signature, Type type, Span span, Expr* callee,
        Expr delegate(Expr[], Expr*) call)
    {
        auto hasPath = false;
        foreach (i, ref arg; written)
        {
            if (signature.isMutable(i)) hasPath |= arg.id in _places || arg.kind.match!((const ast.Identifier _) => false, _ => true);
        }
        if (!hasPath)
        {
            auto args = written.map!(a => lowerExpr(a)).array;
            return coerce(call(args, callee is null ? null : boxed(*callee)), type);
        }

        Stmt[] before;
        Expr hold(Expr value, string name)
        {
            auto local = temp(name, value.type);
            before ~= let(local, value);
            return use(local, value.span);
        }

        Expr* heldCallee = callee is null ? null : boxed(hold(*callee, "callee"));
        auto args = new Expr[written.length];
        foreach (i, ref arg; written)
        {
            if (signature.isMutable(i)) continue;
            args[i] = hold(lowerExpr(arg), "arg");
        }
        Stmt[] after;
        foreach (i, ref arg; written)
        {
            if (!signature.isMutable(i)) continue;
            Step[] steps;
            auto root = placeOf(arg, steps);
            if (steps.length == 0)
            {
                args[i] = use(root, arg.span);
                continue;
            }
            auto place = takeOut(root, steps, arg.span, before, after);
            args[i] = use(place, arg.span);
        }

        auto called = call(args, heldCallee);
        if (isNever(called.type))
        {
            return Expr(types.never, span, ExprKind(Block(before ~ eval(called), null)));
        }
        auto result = temp("result", called.type);
        auto whole = Expr(called.type, span, ExprKind(Block(before ~ let(result, called) ~ after, boxed(use(result, span)))));
        return coerce(whole, type);
    }

    /// A local holding the place at the end of `steps` from `root`, taken out for a call that changes
    /// it, with the statements that do that added to `before` and those that put it back to `after`.
    private Local takeOut(Local root, const Step[] steps, Span span, ref Stmt[] before, ref Stmt[] after)
    {
        auto place = temp("place", steps[$ - 1].type, true);
        auto held = read(root, steps, span);
        // Taken out for the call and put back after it, so the callee finds it held once. A
        // box keeps what it holds.
        auto takes = !isBoxedPath(root.type, steps);
        before ~= let(place, takes ? moved(held) : held);
        after ~= assign(root, rebuild(use(root, span), steps, takes ? moved(use(place, span)) : use(place, span)));
        return place;
    }

    /// `T(x)` for a number type `T`, or `String(x)`.
    private Expr lowerConversion(Expr value, Type type, Span span)
    {
        if (type == types.string_) return formatted(value);
        if (value.type == type) return value;
        return Expr(type, span, ExprKind(Convert(boxed(value))));
    }

    // Equality and formatting, which lowering writes as Core functions for anything that isn't a
    // primitive.

    /// Whether `a` and `b`, of one type, are equal.
    private Expr equality(Expr a, Expr b)
    {
        a = settled(a);
        b = settled(b);
        auto type = a.type;
        if (types.isFunction(type)) _comparesFunctions = true;
        if (isPrimitive(type) || types.isFunction(type) || isCellType(type)) return prim(PrimOp.Equal, types.bool_, a, b);
        auto own = _analysis.equalityOf(type);
        if (own.found) return Expr(types.bool_, a.span, ExprKind(Call(writtenFunction(own), [a, b])));
        if (isNativeType(type)) return prim(PrimOp.Equal, types.bool_, a, b);
        return Expr(types.bool_, a.span, ExprKind(Call(equalityFunction(type), [a, b])));
    }

    /// Where the instance of a type's own `opEquals`, `opHash` or `opString` that `use` names is.
    private size_t writtenFunction(const FunctionUse use)
    {
        return slotFor(InstanceKey(use.func, use.typeArgs.idup, null));
    }

    /// The function telling whether two values of `type` are equal: field by field, tag then
    /// payload, or element by element.
    private size_t equalityFunction(Type type)
    {
        if (auto existing = type in _equalities) return *existing;
        if (types.depth(type) > instanceNestingLimit) reportTypeNesting(type);
        auto slot = reserveSlot();
        _equalities[type] = slot;

        auto span = _span;
        auto a = new Local("a", type);
        auto b = new Local("b", type);
        Expr left() => use(a, span);
        Expr right() => use(b, span);
        auto no = boolLiteral(false, span);

        Expr body;
        if (types.isArray(type) || type == types.emptyArray)
        {
            auto lengthOf = (Expr array) => Expr(types.int_, span, ExprKind(Length(boxed(array))));
            Stmt[] statements = [eval(when(prim(PrimOp.NotEqual, types.bool_, lengthOf(left()), lengthOf(right())),
                returnExpr(no)))];
            if (type != types.emptyArray)
            {
                auto element = types.arrayElement(type);
                auto label = newLabel();
                auto i = temp("i", types.int_, true);
                Expr at(Expr array) => Expr(element, span, ExprKind(Index(boxed(array), boxed(use(i, span)))));
                statements ~= [
                    let(i, intLiteral(types.int_, 0, span)),
                    eval(loop(boxed(block(span, [
                        breakUnless(prim(PrimOp.Less, types.bool_, use(i, span), lengthOf(left())), label),
                        eval(when(not(equality(at(left()), at(right()))), returnExpr(no))),
                        assign(i, prim(PrimOp.Add, types.int_, use(i, span), intLiteral(types.int_, 1, span))),
                    ])), span, label)),
                ];
            }
            body = Expr(types.bool_, span, ExprKind(Block(statements, boxed(boolLiteral(true, span)))));
        }
        else if (isSum(type) || types.isOption(type))
        {
            // The arms test `a`'s tag, and the last needs no test.
            auto count = memberCount(type);
            Expr chain;
            foreach_reverse (i; 0 .. count)
            {
                auto payloads = hasPayload(type, i) ? equality(payload(left(), i), payload(right(), i)) : boolLiteral(true, span);
                auto same = Expr(types.bool_, span, ExprKind(If(boxed(isMember(right(), i)), boxed(payloads), boxed(no))));
                chain = i == count - 1 ? same
                    : Expr(types.bool_, span, ExprKind(If(boxed(isMember(left(), i)), boxed(same), boxed(chain))));
            }
            body = chain;
        }
        else
        {
            auto fields = fieldTypes(type);
            Expr[] tests;
            foreach (i, fieldType; fields)
            {
                tests ~= equality(field(left(), i, fieldType), field(right(), i, fieldType));
            }
            body = allOf(tests, span);
        }
        functions[slot] = Function("equal." ~ types.describe(type), _moduleName, [a, b], null, types.bool_, body,
            FunctionOrigin.derived);
        return slot;
    }

    /// `value` as a String, as `print` shows it.
    private Expr formatted(Expr value)
    {
        value = settled(value);
        auto type = value.type;
        auto span = value.span;
        if (type == types.string_ || type == types.never) return value;
        if (type == types.unit) return Expr(types.string_, span, ExprKind(Block([eval(value)], boxed(stringLiteral("()", span)))));
        if (isPrimitive(type) || types.isFunction(type))
        {
            return Expr(types.string_, span, ExprKind(Prim(PrimOp.Format, [value])));
        }
        auto own = _analysis.stringOf(type);
        if (own.found) return Expr(types.string_, span, ExprKind(Call(writtenFunction(own), [value])));
        return Expr(types.string_, span, ExprKind(Call(formatFunction(type), [value])));
    }

    /// The function that formats a value of `type`: `Point(1, 2)`, `Red`, `(1, 2)`, `Some(1)`,
    /// `[1, 2]`, or for a sum, its member.
    private size_t formatFunction(Type type)
    {
        if (auto existing = type in _formats) return *existing;
        if (types.depth(type) > instanceNestingLimit) reportTypeNesting(type);
        auto slot = reserveSlot();
        _formats[type] = slot;

        auto span = _span;
        auto v = new Local("value", type);
        Expr value() => use(v, span);
        Expr text(string s) => stringLiteral(s, span);
        Expr concat(Expr[] parts...) => Expr(types.string_, span, ExprKind(Prim(PrimOp.Concat, parts.dup)));

        /// `open`, then each part formatted with `, ` between them, then `close`.
        Expr listed(string open, Expr[] parts, string close)
        {
            Expr[] pieces = [text(open)];
            foreach (i, part; parts)
            {
                if (i > 0) pieces ~= text(", ");
                pieces ~= formatted(part);
            }
            return concat(pieces ~ text(close));
        }

        Expr body;
        if (type == types.emptyArray)
        {
            body = text("[]");
        }
        else if (types.isArray(type))
        {
            auto element = types.arrayElement(type);
            auto s = temp("text", types.string_, true);
            auto label = newLabel();
            auto i = temp("i", types.int_, true);
            Expr appended(Expr part) => prim(PrimOp.Append, types.string_, moved(use(s, span)), part);
            auto at = Expr(element, span, ExprKind(Index(boxed(value()), boxed(use(i, span)))));
            auto lengthOf = Expr(types.int_, span, ExprKind(Length(boxed(value()))));
            body = Expr(types.string_, span, ExprKind(Block([
                let(s, text("[")),
                let(i, intLiteral(types.int_, 0, span)),
                eval(loop(boxed(block(span, [
                    breakUnless(prim(PrimOp.Less, types.bool_, use(i, span), lengthOf), label),
                    eval(when(prim(PrimOp.Greater, types.bool_, use(i, span), intLiteral(types.int_, 0, span)),
                        block(span, [assign(s, appended(text(", ")))]))),
                    assign(s, appended(formatted(at))),
                    assign(i, prim(PrimOp.Add, types.int_, use(i, span), intLiteral(types.int_, 1, span))),
                ])), span, label)),
            ], boxed(concat(use(s, span), text("]"))))));
        }
        else if (types.isOption(type))
        {
            auto some = concat(text("Some("), formatted(payload(value(), 1)), text(")"));
            body = Expr(types.string_, span, ExprKind(If(boxed(isMember(value(), 1)), boxed(some), boxed(text("None")))));
        }
        else if (isSum(type))
        {
            auto count = memberCount(type);
            Expr chain = formatted(payload(value(), count - 1));
            foreach_reverse (i; 0 .. count - 1)
            {
                chain = Expr(types.string_, span, ExprKind(If(boxed(isMember(value(), i)),
                    boxed(formatted(payload(value(), i))), boxed(chain))));
            }
            body = chain;
        }
        else if (isNativeType(type))
        {
            body = concat(text(typeName(type) ~ "("), Expr(types.string_, span, ExprKind(Prim(PrimOp.Format, [value()]))),
                text(")"));
        }
        else if (isCellType(type))
        {
            auto contents = Expr(cellContents(type), span, ExprKind(Cell(CellOp.Get, [value()])));
            body = concat(text(typeName(type) ~ "("), formatted(contents), text(")"));
        }
        else
        {
            auto fields = fieldTypes(type);
            Expr[] parts;
            foreach (i, fieldType; fields) parts ~= field(value(), i, fieldType);
            if (types.isTuple(type))
            {
                body = listed("(", parts, ")");
            }
            else
            {
                auto name = typeName(type);
                body = parts.length == 0 ? text(name) : listed(name ~ "(", parts, ")");
            }
        }
        functions[slot] = Function("format." ~ types.describe(type), _moduleName, [v], null, types.string_, body,
            FunctionOrigin.derived);
        return slot;
    }

    /// `value`'s hash, a `UInt` that's the same for equal values.
    private Expr hashOf(Expr value)
    {
        value = settled(value);
        auto type = value.type;
        auto span = value.span;
        if (type == types.never) return value;
        if (type == types.unit)
        {
            return Expr(types.uint_, span, ExprKind(Block([eval(value)], boxed(intLiteral(types.uint_, 0, span)))));
        }
        if (types.isFunction(type)) _hashesFunctions = true;
        if (isPrimitive(type) || types.isFunction(type) || isCellType(type)) return prim(PrimOp.Hash, types.uint_, value);
        auto own = _analysis.hashOf(type);
        if (own.found) return Expr(types.uint_, span, ExprKind(Call(writtenFunction(own), [value])));
        if (isNativeType(type)) return prim(PrimOp.Hash, types.uint_, value);
        return Expr(types.uint_, span, ExprKind(Call(hashFunction(type), [value])));
    }

    /// `parts`, each a hash, mixed in order into one.
    private Expr combined(Expr[] parts, Span span)
    {
        auto hash = intLiteral(types.uint_, 0, span);
        foreach (part; parts) hash = combine(hash, part);
        return hash;
    }

    private Expr combine(Expr hash, Expr part)
    {
        return Expr(types.uint_, part.span, ExprKind(Call(hashCombineFunction(), [hash, part])));
    }

    /// The function mixing a part's hash into the hash so far, as FxHash does: rotate, xor with
    /// the part, multiply. `Hash` has already mixed each primitive's bits, so this needn't.
    private size_t hashCombineFunction()
    {
        if (_hashCombine != noFunction) return _hashCombine;
        auto span = _span;
        _hashCombine = reserveSlot();
        auto hash = new Local("hash", types.uint_);
        auto part = new Local("part", types.uint_);
        Expr n(ulong value) => intLiteral(types.uint_, value, span);
        Expr op(PrimOp o, Expr a, Expr b) => prim(o, types.uint_, a, b);
        auto rotated = op(PrimOp.BitOr, op(PrimOp.ShiftLeft, use(hash, span), n(5)),
            op(PrimOp.ShiftRight, use(hash, span), n(59)));
        auto body = op(PrimOp.WrappingMultiply, op(PrimOp.BitXor, rotated, use(part, span)), n(0x517cc1b727220a95));
        functions[_hashCombine] = Function("hash.combine", _moduleName, [hash, part], null, types.uint_, body,
            FunctionOrigin.derived);
        return _hashCombine;
    }

    /// The function hashing a value of `type`: its fields or elements in order, or a sum's tag
    /// and then its payload.
    private size_t hashFunction(Type type)
    {
        if (auto existing = type in _hashes) return *existing;
        if (types.depth(type) > instanceNestingLimit) reportTypeNesting(type);
        auto slot = reserveSlot();
        _hashes[type] = slot;

        auto span = _span;
        auto v = new Local("value", type);
        Expr value() => use(v, span);
        Expr n(ulong x) => intLiteral(types.uint_, x, span);

        Expr body;
        if (types.isArray(type) || type == types.emptyArray)
        {
            auto lengthOf = Expr(types.int_, span, ExprKind(Length(boxed(value()))));
            auto hash = temp("hash", types.uint_, true);
            Stmt[] statements = [let(hash, combine(n(0), Expr(types.uint_, span, ExprKind(Convert(boxed(lengthOf))))))];
            if (type != types.emptyArray)
            {
                auto element = types.arrayElement(type);
                auto label = newLabel();
                auto i = temp("i", types.int_, true);
                auto at = Expr(element, span, ExprKind(Index(boxed(value()), boxed(use(i, span)))));
                statements ~= [
                    let(i, intLiteral(types.int_, 0, span)),
                    eval(loop(boxed(block(span, [
                        breakUnless(prim(PrimOp.Less, types.bool_, use(i, span), lengthOf), label),
                        assign(hash, combine(use(hash, span), hashOf(at))),
                        assign(i, prim(PrimOp.Add, types.int_, use(i, span), intLiteral(types.int_, 1, span))),
                    ])), span, label)),
                ];
            }
            body = Expr(types.uint_, span, ExprKind(Block(statements, boxed(use(hash, span)))));
        }
        else if (isSum(type) || types.isOption(type))
        {
            auto count = memberCount(type);
            Expr chain;
            foreach_reverse (i; 0 .. count)
            {
                auto member = hasPayload(type, i) ? combine(n(i), hashOf(payload(value(), i))) : n(i);
                chain = i == count - 1 ? member
                    : Expr(types.uint_, span, ExprKind(If(boxed(isMember(value(), i)), boxed(member), boxed(chain))));
            }
            body = chain;
        }
        else if (types.isTuple(type) || types[type].match!((const NominalData _) => true, _ => false))
        {
            Expr[] parts;
            foreach (i, fieldType; fieldTypes(type)) parts ~= hashOf(field(value(), i, fieldType));
            body = combined(parts, span);
        }
        else
        {
            return notLowered!size_t("hashing a `%s`".format(types.describe(type)));
        }
        functions[slot] = Function("hash." ~ types.describe(type), _moduleName, [v], null, types.uint_, body,
            FunctionOrigin.derived);
        return slot;
    }

    // Types

    private const(TypeTable) types()
    {
        return _analysis.types;
    }

    /// Whether `type` is built in and has no structure, so comparing two is one primitive.
    private bool isPrimitive(Type type)
    {
        return types[type].match!((const Primitive _) => true, _ => false);
    }

    /// Whether `type` is a `Ref`, the one intrinsic type.
    private bool isCellType(Type type)
    {
        return types[type].match!(
            (const NominalData nominal) => _analysis.declarationOf(nominal.decl).intrinsic,
            _ => false,
        );
    }

    /// Whether `type` is a native type with no fields, a pointer that a library owns.
    private bool isNativeType(Type type)
    {
        return types[type].match!(
            (const NominalData nominal) {
                auto declared = _analysis.declarationOf(nominal.decl);
                return declared.native && declared.fields.length == 0;
            },
            _ => false,
        );
    }

    /// Whether `type` is a native type with fields, a C structure.
    private bool isStructureType(Type type)
    {
        return types[type].match!(
            (const NominalData nominal) {
                auto declared = _analysis.declarationOf(nominal.decl);
                return declared.native && declared.fields.length > 0;
            },
            _ => false,
        );
    }

    /// What a value of the `Ref` type `type` holds.
    private Type cellContents(Type type)
    {
        return _analysis.fieldsOf(type)[0].type;
    }

    private bool isSum(Type type)
    {
        return _analysis.membersOf(type).length > 0;
    }

    /// How many members a sum or option has.
    private size_t memberCount(Type type)
    {
        return types.isOption(type) ? 2 : _analysis.membersOf(type).length;
    }

    /// The type of member `index` of a sum or option.
    private Type memberType(Type type, size_t index)
    {
        if (types.isErrorUnion(type)) return index == 0 ? types.errorOf(type) : types.successOf(type);
        if (types.isOption(type))
        {
            assert(index == 1, "an option's None has no payload");
            return types.optionInner(type);
        }
        return _analysis.membersOf(type)[index];
    }

    private bool hasPayload(Type type, size_t index)
    {
        return !types.isOption(type) || index == 1;
    }

    /// The types of a tuple's elements, or of a declared type's fields.
    private const(Type)[] fieldTypes(Type type)
    {
        if (types.isTuple(type)) return types.tupleElements(type);
        return types[type].match!(
            (const NominalData _) => _analysis.fieldsOf(type).map!(f => f.type).array,
            (_) => assert(0, "only a tuple or a declared type has fields"),
        );
    }

    private string typeName(Type type)
    {
        return types[type].match!(
            (const NominalData nominal) => _analysis.declarationOf(nominal.decl).name,
            (_) => types.describe(type),
        );
    }

    private FunctionData functionData(Type type)
    {
        return types[type].match!(
            (const FunctionData data) => data,
            (_) => assert(0, "only a function value can be called"),
        );
    }

    // Helpers for building Core. The nodes lowering makes up have no AST node to ask sema about,
    // so these supply the types.

    /// `value` as a value of `type`: dropped when `type` is `Unit` and `value` has another type,
    /// and otherwise unchanged. Sema leaves only the `Unit?` of a `?.` call to be dropped this way.
    private Expr coerce(Expr value, Type type)
    {
        if (type != types.unit || value.type == types.unit || isNever(value.type)) return value;
        return Expr(types.unit, value.span, ExprKind(Block([eval(value)], null)));
    }

    /// A local no declaration in the source stands behind.
    private Local temp(string name, Type type, bool mutable = false)
    {
        return new Local(name, type, mutable);
    }

    private Expr use(Local local, Span span)
    {
        return Expr(local.type, span, ExprKind(LocalRef(local)));
    }

    private Expr prim(PrimOp op, Type type, Expr[] args...)
    {
        return Expr(type, args[0].span, ExprKind(Prim(op, args.dup)));
    }

    private Expr not(Expr operand)
    {
        return prim(PrimOp.Not, types.bool_, operand);
    }

    private Expr unit(Span span)
    {
        return Expr(types.unit, span, ExprKind(UnitLit()));
    }

    private Expr intLiteral(Type type, ulong value, Span span)
    {
        return Expr(type, span, ExprKind(IntLit(value)));
    }

    private Expr boolLiteral(bool value, Span span)
    {
        return Expr(types.bool_, span, ExprKind(BoolLit(value)));
    }

    private Expr stringLiteral(string value, Span span)
    {
        return Expr(types.string_, span, ExprKind(StringLit(value)));
    }

    private Expr field(Expr object, size_t index, Type type)
    {
        return Expr(type, object.span, ExprKind(Field(boxed(object), index)));
    }

    private Expr inject(size_t member, Expr value, Type type)
    {
        return Expr(type, value.span, ExprKind(Inject(member, boxed(value))));
    }

    private Expr isMember(Expr subject, size_t member)
    {
        return Expr(types.bool_, subject.span, ExprKind(IsMember(boxed(subject), member)));
    }

    private Expr payload(Expr subject, size_t member)
    {
        return Expr(memberType(subject.type, member), subject.span, ExprKind(Payload(boxed(subject), member)));
    }

    private size_t newLabel()
    {
        return _nextLabel++;
    }

    private Expr breakExpr(Span span, size_t label)
    {
        return Expr(types.never, span, ExprKind(Break(label)));
    }

    private Expr continueExpr(Span span, size_t label)
    {
        return Expr(types.never, span, ExprKind(Continue(label)));
    }

    /// `tail f(args)`, or `tail f(args)?` where `f` can fail as the function does, which passes on all that
    /// `f` gives, its error included.
    private Expr lowerTail(const ast.Expr operand, Span span)
    {
        auto call = operand.kind.match!((ref const ast.PropagateExpr p) => p.operand, _ => &operand);
        auto value = lowerExpr(*call);
        // A call that's never made, because an argument can't finish, is only that argument.
        if (value.type != _returnType)
        {
            assert(isNever(value.type), "sema lets `tail` go only before what gives exactly what the function returns");
            return value;
        }
        return tailOf(value, span);
    }

    /// Leaves the function with the value of `e`, whose call takes the function's place. What a type
    /// parameter's bound supplies can instead be a native or an operation of the backends', which calls
    /// nothing back, so its value is returned.
    private Expr tailOf(Expr e, Span span)
    {
        Expr left(K)(K kind) => Expr(types.never, span, ExprKind(kind));
        return e.kind.match!(
            (ref Call _) => left(TailCall(boxed(e))),
            (ref CallClosure _) => left(TailCall(boxed(e))),
            (ref Block block) => block.result is null ? left(Return(boxed(e)))
                : left(Block(block.statements, boxed(tailOf(*block.result, span)))),
            (ref _) => left(Return(boxed(e))),
        );
    }

    private Expr returnExpr(Expr value)
    {
        return Expr(types.never, value.span, ExprKind(Return(boxed(value))));
    }

    /// `if (condition) then else ()`, for when only one arm does anything.
    private Expr when(Expr condition, Expr then)
    {
        return Expr(types.unit, condition.span, ExprKind(If(boxed(condition), boxed(coerce(then, types.unit)),
            boxed(unit(condition.span)))));
    }

    private Expr loop(Expr* body, Span span, size_t label)
    {
        return Expr(types.unit, span, ExprKind(Loop(body, label)));
    }

    /// Leaves the loop `label` when `condition` is false.
    private Stmt breakUnless(Expr condition, size_t label)
    {
        return eval(when(not(condition), breakExpr(condition.span, label)));
    }

    /// A block of `statements` with no value.
    private Expr block(Span span, Stmt[] statements)
    {
        return Expr(types.unit, span, ExprKind(Block(statements, null)));
    }

    /// `e` as statements to splice into another block: a block's own statements when it has no
    /// value, so loops don't print a block inside a block. Splicing can't change what a name
    /// means, since Core's locals are objects rather than names.
    private Stmt[] statementsOf(Expr e)
    {
        return e.kind.match!(
            (Block b) => b.result is null && e.type == types.unit ? b.statements : [eval(e)],
            _ => [eval(e)],
        );
    }

    private Stmt let(Local local, Expr value)
    {
        return Stmt(value.span, StmtKind(Let(local, value)));
    }

    private Stmt assign(Local local, Expr value)
    {
        assert(local.mutable, "only a mutable local is assigned");
        return Stmt(value.span, StmtKind(Assign(local, value)));
    }

    private Stmt eval(Expr e)
    {
        return Stmt(e.span, StmtKind(Eval(e)));
    }

    private Expr* boxed(Expr value)
    {
        auto p = new Expr;
        *p = value;
        return p;
    }

    private Result notLowered(Result = ExprKind)(string what)
    {
        import silver.ast : Diagnostic, DiagnosticCode, DiagnosticException;

        throw new DiagnosticException(Diagnostic(DiagnosticCode.CompilerFailure, _span,
            "The compiler doesn't handle this yet: " ~ what ~ ", in lowering to Core"));
    }
}

version (unittest)
{
    import fluent.asserts;
    import std.algorithm : map;
    import std.array : join;
    import std.typecons : Tuple;
    import silver.ast : formatDiagnostic, SourceContext;
    import silver.core.print : print;
    import silver.loader : load, Packages;
    import silver.sema : analyze, Intrinsic;

    alias Lowered = Tuple!(Program, "program", Analysis, "analysis");

    /// The function `name` in `source` and everything it calls, lowered, with the analysis it
    /// was lowered from.
    package Lowered loweredFunction(string source, string name)
    {
        auto context = new SourceContext;
        auto program = load(source ~ "\ndef main(): () { }", "test", Packages([]), null, context);
        assert(!context.collector.hasErrors, context.collector.errors
                .map!(d => formatDiagnostic(d, context.sources)).join("\n"));
        auto analysis = analyze(program, context.collector);
        assert(!context.collector.hasErrors, context.collector.errors
                .map!(d => formatDiagnostic(d, context.sources)).join("\n"));
        foreach (decl; program.modules["test"].declarations)
        {
            Id!(ast.FunctionDecl)[] found;
            decl.kind.match!(
                (ref const ast.FunctionDecl func) {
                    if (func.name == name) found = [func.id];
                },
                (ref _) {},
            );
            if (found.length > 0) return Lowered(lowerFrom(found[0], analysis, program.sources), analysis);
        }
        assert(0, "no function " ~ name);
    }
}

@("a literal that adapted to Float32 is a float literal, rounded to a Float32")
unittest
{
    import std.sumtype : get;

    auto result = loweredFunction(`def f(x: Float32): Float32 => x * 0.1 + 3`, "f");

    auto body_ = result.program.functions[result.program.functions.countUntil!(f => f.name == "f")].body;
    auto sum = body_.kind.get!Prim;
    auto product = sum.args[0].kind.get!Prim;
    auto tenth = product.args[1].kind.get!FloatLit.value;
    assert(tenth != 0.1 && tenth == cast(double) cast(float) tenth);
}

@("a chain of ~ is one Concat, and ~= is an Append")
unittest
{
    auto chain = loweredFunction(`def f(a: String, b: String, c: String): String => a ~ b ~ c`, "f");
    print(chain.program).should.equal(
        `def f(a: String, b: String, c: String): String Concat(a, b, c)`);

    auto append = loweredFunction(`
def f(a: String, b: String): String {
    mutable val s = a
    s ~= b
    s
}
`, "f");
    print(append.program).should.equal(
`def f(a: String, b: String): String {
    let mutable s: String = dup(a)
    s = Append(move(s), b)
    s
}`);
}

@("a ~ chain is one Concat in either grouping, and checking and lowering it stay linear in its length")
unittest
{
    import silver.sema.cputime : CpuTimer;
    import std.range : repeat;

    auto grouped = loweredFunction(`def f(a: String, b: String, c: String): String => a ~ (b ~ c)`, "f");
    print(grouped.program).should.equal(`def f(a: String, b: String, c: String): String Concat(a, b, c)`);

    // std.string's powersOfFive is a chain of 651; recording each node's flattened subtree was cubic.
    enum links = 2000;
    auto timer = CpuTimer.started();
    auto long_ = loweredFunction(format("def f(a: String): String => %-(%s ~ %)", "a".repeat(links)), "f");
    print(long_.program).should.equal(format("def f(a: String): String Concat(%-(%s, %))", "a".repeat(links)));
    assert(timer.peek.total!"seconds" < 5, format("took %s", timer.peek));
}

@("a function nothing calls isn't lowered")
unittest
{
    auto result = loweredFunction(`
def unused(): Int { 1 }

def f(): Int { 2 }
`, "f");
    result.program.functions.length.should.equal(1);
}

@("a call to a native is a foreign call of its symbol, and its module's library is linked")
unittest
{
    auto result = loweredFunction(`
native library "m"
native def hypot(x: Float, y: Float): Float
native("atan2") def angle(y: Float, x: Float): Float
def f(x: Float): Float => hypot(x, angle(x, 1))
`, "f");
    result.program.libraries.length.should.equal(1);
    // Each C function once, with the library to find it in.
    result.program.natives.length.should.equal(2);
    foreach (native; result.program.natives) native.library.should.equal("m");
}

@("a library is linked only when one of its natives is called")
unittest
{
    auto result = loweredFunction(`
native library "m"
native def hypot(x: Float, y: Float): Float
def f(x: Float): Float => x
`, "f");
    result.program.libraries.length.should.equal(0);
}

@("each instance of a generic function is lowered once")
unittest
{
    auto result = loweredFunction(`
def identity<T>(x: T): T => x

def f(): Int {
    val a = identity(1)
    val b = identity(2)
    val s = identity("s")
    a + b
}
`, "f");
    // f, and identity at Int and at String.
    result.program.functions.length.should.equal(3);
}

@("an instance's body, lambdas and types have no type parameter left in them")
unittest
{
    auto result = loweredFunction(`
type Box<T>(value: T)

def boxAll<T>(values: [T]): [Box<T>?] {
    mutable val out: [Box<T>?] = []
    for value in values {
        val make = (v: T) => Box(v)
        out ~= [make(value)]
    }
    out
}

def f(): [Box<UInt8>?] => boxAll<UInt8>([1])
`, "f");
    auto printed = print(result.program);
    printed.canFind("T").should.equal(false);
    result.program.recordFields.length.should.equal(1);
}

@("the functions lowering derives are made once per instance of a generic type")
unittest
{
    auto result = loweredFunction(`
type Box<T>(value: T)

def f(): Bool => Box(1) == Box(2) && Box("a") == Box("b")
`, "f");
    // f, and equality for Box<Int> and for Box<String>.
    result.program.functions.length.should.equal(3);
}

@("type arguments nested past the limit by a finite program are an error that doesn't say the instances are endless")
unittest
{
    import std.exception : collectException;
    import std.range : repeat;
    import silver.ast : DiagnosticCode, DiagnosticException;

    auto deep = "[".repeat(66).join ~ "Int" ~ "]".repeat(66).join;
    auto error = collectException!DiagnosticException(loweredFunction(`
def id<T>(x: T): T => x

def f(): Unit {
    val a: ` ~ deep ~ ` = []
    _ = id(a)
}
`, "f"));
    assert(error !is null, "expected the nesting limit");
    error.diagnostic.code.should.equal(DiagnosticCode.InstanceNestingTooDeep);
    error.diagnostic.message.canFind("endlessly").should.equal(false);
}

@("a param is owned where its function hands it on as it ends, and where functions ending with calls of each other pass on what they hold")
unittest
{
    import std.algorithm : canFind, filter, startsWith;
    import std.string : lineSplitter;

    /// Each function's first line up to its result, in the order they're printed.
    static string[] heads(string source)
    {
        import std.string : indexOf;

        return print(loweredFunction(source, "f").program).lineSplitter.filter!(line => line.startsWith("def "))
            .map!(line => line[0 .. line.indexOf("): ") + 1]).array;
    }

    // Reading one, giving back a part of one and keeping a copy of one while it runs all borrow.
    heads(`
def size(xs: [Int]): Int => length(xs)
def item(rows: [[Int]]): [Int] => rows[0]
def changed(xs: [Int]): Int {
    mutable val ys = xs
    ys[0] = 1
    ys[0] + xs[0]
}
def f(xs: [Int]): Int => size(xs) + length(item([xs])) + changed(xs)
`).should.equal(["def f(xs: [Int])", "def size(xs: [Int])", "def item(rows: [[Int]])", "def changed(xs: [Int])"]);

    // Returned, stored in what's returned, and handed on to a function that does.
    heads(`
def same(xs: [Int]): [Int] => xs
def boxed(xs: [Int], n: Int): ([Int], Int)? => if n > 0 => (xs, n) else None
def f(xs: [Int]): ([Int], Int)? => if length(xs) > 0 => boxed(xs, 1) else boxed(same(xs), 2)
`).should.equal(["def f(owned xs: [Int])", "def boxed(owned xs: [Int], n: Int)", "def same(owned xs: [Int])"]);

    // A loop that passes the same array on borrows it, and one that makes the next owns it.     // What only reads it at the end borrows it either way.
    heads(`
def size(xs: [Int]): Int => length(xs)
def through(xs: [Int], n: Int): Int => if n == 0 => size(xs) else through(xs, n - 1)
def grow(xs: [Int], n: Int): Int => if n == 0 => size(xs) else grow(xs ~ [n], n - 1)
def f(xs: [Int]): Int => through(xs, 2) + grow(xs, 2)
`).should.equal(["def f(xs: [Int])", "def through(xs: [Int], n: Int)", "def grow(owned xs: [Int], n: Int)", "def size(xs: [Int])"]);

    // A lambda owns its params. A named function used as a value is called through an adapter that does.
    heads(`
def size(xs: [Int]): Int => length(xs)
def f(xs: [Int], pick: Bool): Int {
    val g: ([Int]) -> Int = if pick => size else ys => length(ys) + 1
    g(xs) + size(xs)
}
`).should.equal(["def f(xs: [Int], pick: Bool)", "def lambda(owned ys: [Int])", "def size(xs: [Int])", "def size(owned xs: [Int])"]);
}

@("the test helper fails on a module that doesn't load, rather than resolving without it")
unittest
{
    import core.exception : AssertError;
    import std.exception : collectException;

    auto e = collectException!Throwable(loweredFunction("import std.nosuch\ndef f(): Int => nosuch.g()", "f"));
    assert(cast(AssertError) e !is null && e.msg.canFind("nosuch"),
            "expected the helper's assertion naming the missing module, got " ~ (e is null ? "nothing" : typeid(e).name ~ ": " ~ e.msg));
}
