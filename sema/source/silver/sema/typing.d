/// What type checking learned about a program: the side tables lowering reads, by node ID.
module silver.sema.typing;

import silver.ast;
import silver.sema.constant : ConstValue;
import silver.sema.resolve : Resolution, SymbolId;
import silver.sema.table : SideTable;
import silver.sema.type;
import silver.sema.table : SideTable;
import std.algorithm : all, any, filter;

package struct Typing
{
    TypeTable types;
    SideTable!(Id!Expr, Type) exprTypes;
    SideTable!(SymbolId, Type) symbolTypes;
    SideTable!(Id!TypeDecl, FieldInfo[]) fields;
    SideTable!(Id!Expr, size_t) fieldIndexes;
    /// The shared fields of each sum that has them, by the sum.
    SideTable!(Id!TypeDecl, FieldInfo[]) sharedFields;
    /// How each member of a sum with shared fields provides them, by the sum, in the order of its
    /// members.
    SideTable!(Id!TypeDecl, SharedProvider[]) sharedProviders;
    /// The sum each marker with values gives them for, by the marker.
    SideTable!(Id!TypeDecl, Id!TypeDecl) markerSums;
    /// For each read of a shared field, by the read, which of its sum's shared fields it is.
    SideTable!(Id!Expr, size_t) sharedFieldReads;
    /// The values each marker of a sum with shared fields gives them, by the marker, for a marker
    /// whose values have been checked without error.
    SideTable!(Id!TypeDecl, const(Expr)[]) markerValueExprs;
    /// What `markerValueExprs` evaluate to, for a marker whose values all have one.
    SideTable!(Id!TypeDecl, ConstValue[]) markerValues;
    SideTable!(Id!Expr, size_t[][]) updatePaths;
    SideTable!(Id!ConstDecl, ConstValue) constants;
    /// Where a value becomes an option, by the option type it's wrapped into.
    SideTable!(Id!Expr, Type) promotions;
    /// For each use of a generic function, by the expression naming it, what its type parameters stand
    /// for, in terms of the type parameters of the function the use is in.
    SideTable!(Id!Expr, Type[]) typeArguments;
    /// For each use of a function with bounds, by the expression naming it, the function found for
    /// each function its bounds declare, in the order of `Resolution.boundFunctions`.
    SideTable!(Id!Expr, Witness[]) witnesses;
    /// What each bound of a type parameter names, in the order written. One that couldn't be
    /// resolved is there too, and isn't `valid`.
    SideTable!(Id!TypeParam, Bound[]) bounds;
    /// What each interface requires, in the order written, in terms of its own type parameters.
    /// One that couldn't be resolved is there too, and isn't `valid`.
    SideTable!(Id!InterfaceDecl, Bound[]) requires;
    /// Every conformance the program declares, by interface, in declaration order.
    SideTable!(Id!InterfaceDecl, Conforming[]) conformances;
    /// What each `if type` asks its type to satisfy, by the `if`: the bounds written, then what
    /// they require, in the order of its functions.
    SideTable!(Id!Expr, Bound[]) testBounds;
    /// The calls `x.f(args)` made as `f(x, args)`, passing the receiver to a function, whether or
    /// not one fits; `methodCallees` has the function when one does.
    SideTable!(Id!Expr, bool) receiverPassed;
    SideTable!(Id!Expr, Id!FunctionDecl) methodCallees;
    /// The calls `x&.f(args)` that mean `x = f(x, args)`, since `f` doesn't change its first
    /// argument, by the call, with the type of `x`.
    SideTable!(Id!Expr, Type) fallbacks;
    /// What each call that can fail returns, a `T ! E`, where something is done about its error.
    SideTable!(Id!Expr, Type) failing;
    /// For each `a?.f(...)` with `a` an option, by the call, what the call gives on `a`'s value.
    SideTable!(Id!Expr, SafeCall) safeCalls;
    /// For a `for` over something other than an array or `a..b`, the functions it calls, by the `for`.
    SideTable!(Id!Expr, LoopFunctions) loops;
    /// For `<`, `<=`, `>` or `>=` on anything but two numbers, Strings or Chars, `lang`'s
    /// function it calls, by the comparison.
    SideTable!(Id!Expr, FunctionUse) comparisons;
    /// For `+`, `-`, `*`, `/`, `%`, `&`, `|`, `^`, `<<`, `>>` and prefix `-` and `~` on anything but two numbers, the operator
    /// function it calls, by the operation.
    SideTable!(Id!Expr, FunctionUse) operators;
    /// For each call of `derivedCompare`, how it orders its type, by the call.
    SideTable!(Id!Expr, DerivedOrder) derivedOrders;
    /// The `for`s over an `Interval` value, which loop over its bounds as `for` over `a..b` does.
    SideTable!(Id!Expr, bool) intervalLoops;
    /// For each indexing of something other than an array, the functions it calls, by the indexing.
    SideTable!(Id!Expr, IndexFunctions) indexing;
    /// For each dictionary literal, `lang`'s functions that build it, by the literal.
    SideTable!(Id!Expr, DictionaryFunctions) dictionaryLiterals;
    /// `lang`'s `empty`, which makes the dictionary a `[:]` with no type of its own is promoted to.
    Id!FunctionDecl emptyDictionary;
    /// For each overloaded name, the function chosen, by the name's expression.
    SideTable!(Id!Expr, SymbolId) chosenSymbols;
    /// For each call of an overloaded name, the function chosen, by the call.
    SideTable!(Id!Expr, Id!FunctionDecl) chosenCallees;
    /// The functions that share their name with another of their module.
    SideTable!(Id!FunctionDecl, bool) overloaded;
    SideTable!(Id!TypeDecl, Type) nominalTypes;
    /// The `opEquals`, `opHash` and `opString` a declared type's module wrote for it, by the type.
    SideTable!(Id!TypeDecl, Id!FunctionDecl) equalsFunctions;
    SideTable!(Id!TypeDecl, Id!FunctionDecl) hashFunctions;
    SideTable!(Id!TypeDecl, Id!FunctionDecl) stringFunctions;
    /// What each sum's values can be, in declaration order.
    SideTable!(Id!TypeDecl, Type[]) members;
    /// For a construction that produces its owner, the member it builds on the way.
    SideTable!(Id!Expr, Type) constructedMembers;
    SideTable!(Id!Pattern, Type) patternSubjects;
    SideTable!(Id!Pattern, size_t) patternMembers;
    /// For a pattern on an option that is written as one for what the option holds, how many
    /// options it's read inside. Its `patternSubjects` entry is what's inside them.
    SideTable!(Id!Pattern, size_t) patternPromotions;
    /// For a pattern on an error list that reaches through a declared sum the list names, which
    /// member that sum is, and the list. Its `patternSubjects` entry is the sum.
    SideTable!(Id!Pattern, size_t) patternsThrough;
    SideTable!(Id!Pattern, Type) patternListSubjects;
    SideTable!(Id!Pattern, Id!TypeDecl) patternConstructors;
}

struct FieldInfo { string name; Type type; }

/// How a member of a sum provides its shared fields.
struct SharedProvider
{
    Provision provision;
    /// For `Provision.ownFields`, the index of the member's own field for each shared field.
    size_t[] fields;
}

enum Provision
{
    /// A member that can't provide them, which is reported.
    none,
    /// A marker, by the values it gives, which `Typing.markerValues` holds.
    markerValues,
    /// A product, by its own fields of the shared fields' names and types.
    ownFields,
}

/// A function that syntax calls, such as `for` or `x[i]`, and what its type parameters stand for,
/// in terms of the type parameters of the function the syntax is in.
struct FunctionUse
{
    Id!FunctionDecl func;
    Type[] typeArgs;
    Witness[] witnesses;

    bool found() const => func.isValid;
}

/// What a `conform` declares for one of its interfaces: `self`, in terms of the declaration's type
/// parameters, which `holder` holds with their `when` bounds, satisfies `bound`
/// through `witnesses`, one for each of the interface's functions.
struct Conforming
{
    Id!ConformDecl decl;
    Bound bound;
    Type self;
    Witness[] witnesses;
    Id!FunctionDecl holder;
    /// The module the declaration is in, where its functions are found.
    string module_;
    /// Where the interface is written in the declaration.
    Span span;
}

/// An interface with its type arguments, as a bound names it.
struct Bound
{
    Id!InterfaceDecl decl;
    Type[] args;

    bool valid() const => decl.isValid;
}

/// The function found for a function that a bound declares: which one, what its type parameters
/// stand for, and the witnesses its own bounds need, all in terms of the function the search was
/// made in. When `func` is one a bound of that function supplies, it stands for whichever function
/// the instance being compiled was given for it.
struct Witness
{
    Id!FunctionDecl func;
    Type[] typeArgs;
    /// The witnesses its bounds need.
    Witness[] witnesses;
}

/// How a `for` steps a value that isn't an array or an interval: with the `next` of its type's
/// conformance to `Range`. For a value that's an `Iterable` and no `Range`, `iterate` is found, and
/// `next` steps what it gives.
struct LoopFunctions
{
    FunctionUse next;
    FunctionUse iterate;
}

/// `a?.f(...)`, which calls `f` on `a`'s value. `called` is the call's type there, before it's
/// made an option or error union again. `promotion` is what `a`'s value is promoted to as the
/// receiver, or `Type.init`; it's kept here rather than as `a`'s, since `a` itself isn't promoted.
struct SafeCall
{
    Type called;
    Type promotion;
}

/// How `derivedCompare` orders two values of a declared type: for a sum, by which member each is,
/// compared as `Int`s with `tags`, and then by `parts`, one for each member in order. A type that
/// isn't a sum has one part.
struct DerivedOrder
{
    FunctionUse tags;
    DerivedPart[] parts;
}

/// One member of a sum, or a whole type that isn't one, as `derivedCompare` orders it: `whole`
/// through the one `compare` of its own conformance, and otherwise field by field, with a
/// `compare` for each.
struct DerivedPart
{
    bool whole;
    FunctionUse[] uses;
}

/// The functions `x[i]` calls when `x` isn't an array. Any of them can be missing: `read` is
/// `opIndex`, which `x[a..b]` calls too; `write` is `opIndexAssign`, for an assignment to it or
/// through it; `length` gives a slice its left-out end.
struct IndexFunctions
{
    FunctionUse read;
    FunctionUse write;
    FunctionUse length;
}

/// How a dictionary literal is built: from `empty()`, with `write`, which is `opIndexAssign`, for
/// each entry in turn.
struct DictionaryFunctions
{
    FunctionUse empty;
    FunctionUse write;
}

/// One bound of a type parameter of a generic function, and where the functions it supplies are
/// among the function's (`Resolution.boundFunctions`): `start` to `end`, empty for an interface
/// with no functions.
package struct BoundSlot
{
    Id!TypeParam param;
    size_t bound;
    size_t start;
    size_t end;
}

/// Every bound of every type parameter of `func`, in the order its functions are supplied.
package BoundSlot[] boundSlots(const Resolution resolution, const ref Typing typing, Id!FunctionDecl func)
{
    auto supplied = resolution.boundFunctions.get(func, null);
    BoundSlot[] slots;
    size_t at;
    foreach (param; resolution.typeParamsOf(func))
    {
        foreach (b; 0 .. typing.bounds.get(param.id, null).length)
        {
            auto start = at;
            while (at < supplied.length && resolution.requirements[supplied[at]].param == param.id
                && resolution.requirements[supplied[at]].bound == b) at++;
            slots ~= BoundSlot(param.id, b, start, at);
        }
    }
    assert(at == supplied.length, "every function a bound supplies is in a slot");
    return slots;
}

/// Whether `Never` meets each bound of `param`, by a conformance of its own. One for every type that
/// meets a bound doesn't count, or nearly every bound would be met.
package bool neverMeetsBounds(const ref Typing typing, const TypeTable types, Id!TypeParam param)
{
    return typing.bounds.get(param, null).filter!(b => b.valid)
        .all!(b => typing.conformances.get(b.decl, null).any!(e => e.self == types.never));
}

/// Whether a conformance for `pattern` is for the type it is with `s` for its type parameters, where
/// one of them is an error that's a `Never` there: `conform<T, E> (T ! E): Show when E: Show` isn't
/// for an `Int`, unless a `Never` is a `Show`.
package bool coversWithNever(const ref Typing typing, const TypeTable types, Type pattern, const Substitution s)
{
    return s.byKeyValue.all!(p => p.value != types.never || !types.isErrorParameter(pattern, p.key)
        || neverMeetsBounds(typing, types, p.key));
}

/// The parts of `e` that run every time it does, before it uses their values, in the order they
/// run: the parts of a form that builds a value of them (an array, dictionary, tuple, range and `Some`)
/// and of an interpolated string; the callee that's a value, the receiver and the
/// arguments of a call or an operator, but not a `mutable` argument, which is a place, nor the right
/// of `&&`, `||` and `??` or the arguments of `x?.f(y)`, which run only when the left says to; the
/// object of a field read, also with `?.`, the operand of `!` and `?`, an index's object and index
/// (a slice's bounds), and a `with`'s object and new values; and an `if`'s or `while`'s condition,
/// a `match`'s subject and what a `for` loops over. Empty for anything else, as a block or an
/// `if`'s arms, which run only some of the time.
package const(Expr)[] partsInRunOrder(const Expr e, const ref Resolution resolution, const ref Typing typing)
{
    return partsOf(e, resolution, typing);
}

/// The parts of `assign` that run every time it does, before it assigns, in the order they run:
/// each index of its target, from the root out and target by target, then its value, or `v` in
/// `x op= v`, whose read of `x` uses the indices already evaluated.
package const(Expr)[] partsInRunOrder(const AssignStmt assign)
{
    import std.sumtype : match;

    const(Expr)[] indices(const Expr place) => place.kind.match!(
        (const TupleLiteral targets) {
            const(Expr)[] all;
            foreach (target; targets.elements) all ~= indices(target);
            return all;
        },
        (const MemberAccess access) => indices(*access.object),
        (const IndexExpr index) => indices(*index.object) ~ index.index.kind.match!(
            (const RangeExpr range) => (range.start is null ? null : [*range.start]) ~ (range.end is null ? null : [*range.end]),
            _ => [*index.index]),
        _ => null,
    );
    auto value = !assign.compound ? assign.value
        : assign.value.kind.match!((const BinaryExpr binary) => *binary.right, _ => assign.value);
    return indices(assign.target) ~ value;
}

private const(Expr)[] partsOf(const Expr e, const ref Resolution resolution, const ref Typing typing)
{
    import std.algorithm : filter, map;
    import std.array : array;
    import std.range : iota;
    import std.sumtype : match;

    const(Expr)[] bounds(const RangeExpr range) => (range.start is null ? null : [*range.start]) ~ (range.end is null ? null : [*range.end]);
    // A range that's indexed by or looped over is typed by its bounds.
    const(Expr)[] valueOrBounds(const Expr value) => value.kind.match!((const RangeExpr range) => bounds(range), _ => [value]);
    const(Expr)[] given(const CallExpr call) => call.args.length.iota.filter!(i => !call.isMarked(i)).map!(i => call.args[i]).array;
    return e.kind.match!(
        (const SomeExpr some) => [*some.value],
        (const ArrayLiteral literal) => literal.elements,
        (const TupleLiteral literal) => literal.elements,
        (const MapLiteral literal) {
            const(Expr)[] entries;
            foreach (i, key; literal.keys) entries ~= [key, literal.values[i]];
            return entries;
        },
        (const RangeExpr range) => bounds(range),
        (const InterpolatedString interpolated) => interpolated.parts,
        (const MemberAccess member) => (e.id in resolution.resolutions) !is null || (e.id in resolution.overloads) !is null
            || (member.object.id in resolution.modulePaths) !is null ? null : [*member.object],
        (const SafeMemberAccess access) => [*access.object],
        (const AssertExpr assertion) => [*assertion.operand],
        (const PropagateExpr propagate) => [*propagate.operand],
        (const IndexExpr index) => *index.object ~ valueOrBounds(*index.index),
        (const WithExpr with_) => *with_.object ~ with_.updates.map!(u => u.value).array,
        (const IfExpr if_) => if_.condition !is null ? [*if_.condition] : if_.binding !is null ? [if_.binding.value] : null,
        (const WhileExpr while_) => while_.condition !is null ? [*while_.condition] : [while_.binding.value],
        (const ForExpr for_) => valueOrBounds(for_.binding.value),
        (const MatchExpr match_) => [*match_.subject],
        (const CatchExpr catch_) => [catch_.call],
        (const IsExpr test) => [*test.value],
        (const UnaryExpr unary) => [*unary.operand],
        (const BinaryExpr binary) => binary.op == BinaryOp.And || binary.op == BinaryOp.Or || binary.op == BinaryOp.Coalesce
            ? [*binary.left] : [*binary.left, *binary.right],
        (const CallExpr call) {
            auto named = (call.callee.id in resolution.overloads) !is null || (e.id in resolution.callees) !is null
                || (e.id in resolution.constructions) !is null || (e.id in resolution.conversions) !is null;
            return named ? given(call) : *call.callee ~ given(call);
        },
        (const MethodCall call) {
            // `x?.f(y)` makes the call only when `x` has a value.
            if (call.safe) return [*call.receiver];
            if ((e.id in typing.receiverPassed) !is null) return given(call.receiverFirst);
            auto named = (call.callee.id in resolution.overloads) !is null || (e.id in resolution.callees) !is null
                || (e.id in resolution.constructions) !is null || (e.id in resolution.conversions) !is null;
            return named ? given(call.asWritten) : *call.callee ~ given(call.asWritten);
        },
        _ => null,
    );
}
