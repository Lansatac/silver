module silver.ast.nodes;

import std.range : iota;
import std.sumtype;
import std.traits : EnumMembers;

import silver.ast.span;

import silver.ast.id;

/// The node kinds that get IDs. Each module has its own NodeIds, made with the module's key.
alias NodeIds = IdSource!(Module, Expr, TypeExpr, VarDecl, Param, FunctionDecl, ImportStmt, TypeDecl, Field, ConstDecl, Pattern, AliasDecl, ConformDecl,
    TypeParam, InterfaceDecl);

/// The types every module can name, which no declaration can take the name of.
enum Builtin
{
    Never, Unit, Bool, Int, Float, Float32, Float64, String, Char,
    Int8, Int16, Int32, Int64,
    UInt, UInt8, UInt16, UInt32, UInt64,
}

struct Module
{
    Id!Module id;
    string name;
    Span span;
    Decl[] declarations;
    /// null when the file has no `module` line, which only a file that's never imported may omit.
    ModuleDeclaration* declaration;
    /// `native library "name"`, or null.
    NativeLibrary* library;
    /// For a companion test file, the name of the module it's part of, and null for a module.
    string companionOf;
}

/// `native library "name"`: where every native function in a module is found.
struct NativeLibrary
{
    string name;
    Span span;
}

/// `module a.b`, the first line of a file. `path` must match the file's path under its root.
struct ModuleDeclaration
{
    string[] path;
    Span span;
}

/// A top-level declaration. Modules hold only these; statements live in function bodies.
struct Decl
{
    Span span;
    DeclKind kind;
}

alias DeclKind = SumType!(ImportStmt, FunctionDecl, TypeDecl, ConstDecl, AliasDecl, InterfaceDecl, ConformDecl);

/// A type as written in source. Names aren't resolved, so `Int` is a NamedType
/// like any other; the checker's resolved types are a separate representation.
struct TypeExpr
{
    Id!TypeExpr id;
    Span span;
    TypeExprKind kind;
}

/// `T?`.
struct OptionType
{
    TypeExpr* inner;
}

/// `[T]`.
struct ArrayType
{
    TypeExpr* element;
}

/// `[K: V]`.
struct DictionaryType
{
    TypeExpr* key;
    TypeExpr* value;
}

/// `Int`, `math.Vector`, `List<Int>`; `path` is the dotted name split into parts.
struct NamedType
{
    string[] path;
    /// Empty when there are no type arguments.
    TypeExpr[] args;
}

/// `(Int, Int) -> Int`.
struct FunctionType
{
    TypeExpr[] params;
    /// Whether each param is `mutable`, or empty when none is.
    bool[] mutableParams;
    TypeExpr* returnType;

    bool isMutable(size_t i) const => mutableParams.length > 0 && mutableParams[i];
}

/// `()`.
struct UnitType
{
}

/// `(Int, String)`, with at least two elements.
struct TupleType
{
    TypeExpr[] elements;
}

/// `T ! E`, or `T ! A | B` with `errors` in the order written.
struct ErrorUnionType
{
    TypeExpr* success;
    TypeExpr[] errors;
}

/// `Range<Int> & Indexed<Int>`: interfaces joined, each a NamedType.
struct JoinedType
{
    TypeExpr[] parts;
}

alias TypeExprKind = SumType!(OptionType, ArrayType, DictionaryType, NamedType, FunctionType, UnitType, TupleType, ErrorUnionType, JoinedType);

/// Prints a type the way it's written in source.
string printTypeExpr(const TypeExpr t)
{
    import std.algorithm : map;
    import std.array : join;

    return t.kind.match!(
        (const OptionType o) => printOptionInner(*o.inner) ~ "?",
        (const ArrayType a) => "[" ~ printTypeExpr(*a.element) ~ "]",
        (const DictionaryType d) => "[" ~ printTypeExpr(*d.key) ~ ": " ~ printTypeExpr(*d.value) ~ "]",
        (const NamedType n) => n.path.join(".")
            ~ (n.args.length > 0 ? "<" ~ n.args.map!printTypeExpr.join(", ") ~ ">" : ""),
        (const FunctionType f) => "(" ~ f.params.length.iota.map!(i => (f.isMutable(i) ? "mutable " : "") ~ printTypeExpr(f.params[i])).join(", ") ~ ") -> "
            ~ printTypeExpr(*f.returnType),
        (const UnitType u) => "()",
        (const TupleType t) => "(" ~ t.elements.map!printTypeExpr.join(", ") ~ ")",
        (const ErrorUnionType u) => printErrorPart(*u.success) ~ " ! " ~ u.errors.map!printErrorPart.join(" | "),
        (const JoinedType j) => j.parts.map!printTypeExpr.join(" & "),
    );
}

/// `<Int, String>`, or nothing when `args` is empty.
string printTypeArgs(const(TypeExpr)[] args)
{
    import std.algorithm : map;
    import std.array : join;

    return args.length == 0 ? "" : "<" ~ args.map!printTypeExpr.join(", ") ~ ">";
}

/// `(Int) -> Int?` returns an option and `Int??` doesn't parse, so an optional
/// function or option needs its inner type parenthesized.
private string printOptionInner(const TypeExpr inner)
{
    auto needsParens = inner.kind.match!(
        (const FunctionType _) => true,
        (const OptionType _) => true,
        (const ErrorUnionType _) => true,
        (const JoinedType _) => true,
        _ => false,
    );
    return needsParens ? "(" ~ printTypeExpr(inner) ~ ")" : printTypeExpr(inner);
}

/// A type carries one `!`, and `(Int) -> Int ! E` returns an error union, so either side of `!`
/// needs parentheses when it's one of those.
private string printErrorPart(const TypeExpr part)
{
    auto needsParens = part.kind.match!(
        (const FunctionType _) => true,
        (const ErrorUnionType _) => true,
        _ => false,
    );
    return needsParens ? "(" ~ printTypeExpr(part) ~ ")" : printTypeExpr(part);
}

struct Expr
{
    Id!Expr id;

    Span span;
    ExprKind kind;
}

alias ExprKind = SumType!(BoolLiteral, IntLiteral, FloatLiteral, StringLiteral, CharLiteral, InterpolatedString, Identifier,
    UnaryExpr, BinaryExpr, CallExpr, MethodCall, MemberAccess, WhileExpr, ForExpr, IfExpr, BlockExpr, UnitLiteral,
    SomeExpr, NoneLiteral, PropagateExpr, SafeMemberAccess, ArrayLiteral, MapLiteral, IndexExpr, RangeExpr,
    TupleLiteral, WithExpr, MatchExpr, CatchExpr, CaughtExpr, IsExpr, Lambda, OkExpr, ErrorExpr, AssertExpr, ReturnExpr, BreakExpr, ContinueExpr);

/// `(x, y) => body`. A `def` inside a block is one of these bound to a local.
struct Lambda
{
    Param[] params;
    /// null when it's inferred.
    TypeExpr* returnType;
    Expr* body;
    /// For a nested `def`, its name and the local it's bound to, which its body can call.
    string name;
    Id!VarDecl self;
    /// Whether it's a nested `def` whose body is a block rather than `=>` and an expression.
    bool blockBody;
}

/// `()`, the only value of type Unit.
struct UnitLiteral
{
}

struct BoolLiteral
{
    bool value;
}

/// A sign is a UnaryExpr around this, so the value is a magnitude. Sema checks that it fits the
/// type the literal ends up with.
struct IntLiteral
{
    ulong value;
    /// The text doesn't fit 64 bits, whatever the type.
    bool tooLarge;
    /// For one that's `tooLarge`, its digits without a prefix or `_`, so it can be read as a float.
    string digits;
    uint radix = 10;
}

struct FloatLiteral
{
    double value;
    /// As written, with any sign that touches it, so a `Float32` can be rounded from the text and not from `value`.
    string text;
}

/// `"..."`, with escapes already decoded.
struct StringLiteral
{
    string value;
}

/// `'a'`, with an escape already decoded.
struct CharLiteral
{
    dchar value;
}

/// `"a{x}b"`: each part is the StringLiteral for a run of text or a hole's expression, and the
/// value is every part formatted as `print` would show it, joined. No holes means a StringLiteral.
struct InterpolatedString
{
    Expr[] parts;
}

struct Identifier
{
    string name;
    /// `empty<Int>`'s, or empty when none are written.
    TypeExpr[] typeArgs;
}

enum BinaryOp
{
    Add = "+",
    Subtract = "-",
    Multiply = "*",
    Divide = "/",
    Modulo = "%",
    BitAnd = "&",
    BitOr = "|",
    BitXor = "^",
    ShiftLeft = "<<",
    ShiftRight = ">>",
    WrappingAdd = "+%",
    WrappingSubtract = "-%",
    WrappingMultiply = "*%",
    Equal = "==",
    NotEqual = "!=",
    And = "&&",
    Or = "||",
    Less = "<",
    LessEqual = "<=",
    Greater = ">",
    GreaterEqual = ">=",
    Coalesce = "??",
    Concat = "~",
    /// `xs ~= ys` lowers to `xs = xs ~= ys`: a `~` that may leave room to grow, and only ever
    /// appears as the value of that assignment.
    Append = "~=",
}

enum UnaryOp
{
    Plus = "+",
    Minus = "-",
    Not = "!",
    BitNot = "~",
}

/// The operator function that `op` calls when its operands aren't both built-in numbers, or null
/// for an operator that has none.
string operatorFunction(BinaryOp op)
{
    switch (op)
    {
        case BinaryOp.Add: return "opAdd";
        case BinaryOp.Subtract: return "opSub";
        case BinaryOp.Multiply: return "opMul";
        case BinaryOp.Divide: return "opDiv";
        case BinaryOp.Modulo: return "opRem";
        case BinaryOp.BitAnd: return "opAnd";
        case BinaryOp.BitOr: return "opOr";
        case BinaryOp.BitXor: return "opXor";
        case BinaryOp.ShiftLeft: return "opShl";
        case BinaryOp.ShiftRight: return "opShr";
        default: return null;
    }
}

/// ditto
string operatorFunction(UnaryOp op)
{
    switch (op)
    {
        case UnaryOp.Minus: return "opNeg";
        case UnaryOp.BitNot: return "opNot";
        default: return null;
    }
}

/// How many operands the operator function `name` takes, or 0 when `name` isn't one.
size_t operatorFunctionArity(string name)
{
    foreach (op; EnumMembers!UnaryOp)
    {
        if (operatorFunction(op) == name) return 1;
    }
    foreach (op; EnumMembers!BinaryOp)
    {
        if (operatorFunction(op) == name) return 2;
    }
    return 0;
}

struct UnaryExpr
{
    UnaryOp op;
    Expr* operand;
}

struct BinaryExpr
{
    BinaryOp op;
    Expr* left;
    Expr* right;
}

/// `callee(args...)`. The callee is any expression, so `f()()` and `(m.f)()` work; `x.f()` is a
/// `MethodCall`.
struct CallExpr
{
    Expr* callee;
    Expr[] args;
    /// Whether each argument is marked `&`, or empty when none is.
    bool[] marked;

    bool isMarked(size_t i) const => marked.length > 0 && marked[i];

    /// This call with its first argument passed as a value rather than marked `&`, as `x&.f(args)`
    /// passes its receiver when it means `x = f(x, args)`.
    const(CallExpr) firstUnmarked() const => firstMarkedAs(false);

    /// This call with its first argument marked `&` or not.
    const(CallExpr) firstMarkedAs(bool mark) const
    {
        auto marks = marked.length > 0 ? marked.dup : new bool[args.length];
        if (marks.length > 0) marks[0] = mark;
        return const CallExpr(callee, args, marks);
    }
}

/// Whether `e` is a call, `f(args)` or `x.f(args)`.
bool isCall(const Expr e) => e.kind.match!((const CallExpr _) => true, (const MethodCall _) => true, _ => false);

/// The arguments the call `e` is written with, without a method call's receiver, or null when `e`
/// isn't a call.
const(Expr)[] callArgs(const Expr e) => e.kind.match!((const CallExpr c) => c.args, (const MethodCall c) => c.args, _ => null);

/// The callee of the call `e`, a method call's `x.f`, or null when `e` isn't a call.
const(Expr)* calleeOfCall(const Expr e) => e.kind.match!((const CallExpr c) => c.callee, (const MethodCall c) => c.callee, _ => null);

/// `x.f(args)`, `x&.f(args)` or `x?.f(args)`. Which it calls, a function with the receiver `x` as
/// its first argument, a function named through the module `x`, or the function a field `f` holds,
/// is for sema to decide. `callee` is `x.f` as it would be without the call, a `MemberAccess` that
/// holds the receiver, the name and its type arguments, or a `SafeMemberAccess` for `?.`, since
/// a module's function and a field are called as that callee.
struct MethodCall
{
    Expr* callee;
    Expr[] args;
    /// Whether each argument is marked `&`, or empty when none is.
    bool[] marked;
    /// Whether it's written `x&.f(args)`, passing the receiver as a `&` argument.
    bool receiverMarked;

    bool isMarked(size_t i) const => marked.length > 0 && marked[i];

    const(Expr)* receiver() const => callee.kind.match!(
        (const MemberAccess m) => m.object,
        (const SafeMemberAccess m) => m.object,
        (_) => assert(0, "a method call's callee is a member access"),
    );

    string name() const => callee.kind.match!(
        (const MemberAccess m) => m.member,
        (const SafeMemberAccess m) => m.member,
        (_) => assert(0, "a method call's callee is a member access"),
    );

    const(TypeExpr)[] typeArgs() const => callee.kind.match!((const MemberAccess m) => m.typeArgs, (const SafeMemberAccess m) => m.typeArgs, _ => null);

    /// Whether it's written `x?.f(args)`.
    bool safe() const => callee.kind.match!((const SafeMemberAccess _) => true, _ => false);

    /// The call of its callee, as a call of a module's function or of what a field holds.
    const(CallExpr) asWritten() const => const CallExpr(callee, args, marked);

    /// `f(x, args)`, the call it makes of a function with its receiver as the first argument,
    /// marked `&` when it's written `x&.f(args)`.
    const(CallExpr) receiverFirst() const
    {
        auto marks = receiverMarked || marked.length > 0
            ? receiverMarked ~ (marked.length > 0 ? marked.dup : new bool[args.length]) : null;
        return const CallExpr(callee, *receiver ~ args, marks);
    }
}

/// `object with (a = 1, b.c = 2)`.
struct WithExpr
{
    Expr* object;
    FieldUpdate[] updates;
}

/// `b.c = 2` in a `with`.
struct FieldUpdate
{
    string[] path;
    Span span;
    Expr value;
}

/// `object.member`, e.g. a function in an imported module.
struct MemberAccess
{
    Expr* object;
    string member;
    /// `std.x.empty<Int>`'s, or empty when none are written.
    TypeExpr[] typeArgs;
}

/// `Some(x)`.
struct SomeExpr
{
    Expr* value;
}

/// `None`.
struct NoneLiteral
{
}

/// `x?`: `x`'s payload, or a `None` returned from the enclosing function.
struct PropagateExpr
{
    Expr* operand;
}

/// `Ok(x)`.
struct OkExpr
{
    Expr* value;
}

/// `Error(e)`.
struct ErrorExpr
{
    Expr* value;
}

/// `x!`: the value of an option or error union, or a panic.
struct AssertExpr
{
    Expr* operand;
}

/// `object?.member`.
struct SafeMemberAccess
{
    Expr* object;
    string member;
    /// The type arguments written after the member's name, as in `x?.f<Int>(y)`.
    TypeExpr[] typeArgs;
}

/// `[a, b]`.
struct ArrayLiteral
{
    Expr[] elements;
}

/// `(a, b)`, with at least two elements.
struct TupleLiteral
{
    Expr[] elements;
}

/// `[k: v]`, whose entries are `keys[i]: values[i]`, or `[:]` with none.
struct MapLiteral
{
    Expr[] keys;
    Expr[] values;
}

/// `object[index]`, or a slice when `index` is a RangeExpr.
struct IndexExpr
{
    Expr* object;
    Expr* index;
}

/// `start..end`, half open. Only a slice or a `for` takes one for now. In a slice, either bound
/// can be left out (null), as in `xs[a..]` and `xs[..b]`.
struct RangeExpr
{
    Expr* start;
    Expr* end;
}

/// The range `expr` is, or null if it's anything else.
const(RangeExpr)* asRange(const(Expr)* expr)
{
    return (*expr).kind.match!(
        (ref const RangeExpr range) => &range,
        (_) => cast(const(RangeExpr)*) null,
    );
}

/// `if c => a else b` or `if c { ... } else { ... }`.
/// `falseBody` is null when there's no else, and the if's value is then (). Names an `is` in the
/// condition binds are in scope in `trueBody` (see IsExpr).
/// `if val x = opt ...` sets `binding` instead of `condition`: its value is the option, and
/// `x` is in scope only in `trueBody`. `if type R: I ...` sets `test` instead.
struct IfExpr
{
    Expr* condition;
    Expr* trueBody;
    Expr* falseBody;
    VarDecl* binding;
    TypeTest* test;
}

/// `type R: I & J` after `if`: whether the type parameter `name` satisfies `bounds`, which then
/// hold for it in the `if`'s true branch.
struct TypeTest
{
    string name;
    Span span;
    TypeExpr[] bounds;
}

/// `while c { ... }`, whose value is `()`.
/// `while val x = opt { ... }` sets `binding` instead of `condition`: its value is evaluated before
/// each iteration, the loop ends on `None`, and `x` is in scope only in `body`.
struct WhileExpr
{
    Expr* condition;
    Expr* body;
    VarDecl* binding;
}

/// `for x in xs { ... }`, whose value is `()`. `binding`'s value is what's looped over, an array or
/// a RangeExpr, evaluated once before the loop, and `x` is in scope only in `body`.
struct ForExpr
{
    VarDecl* binding;
    Expr* body;
}

/// `match subject { pattern => body ... }`. Arms are tried in order.
struct MatchExpr
{
    Expr* subject;
    MatchArm[] arms;
}

/// `call catch { pattern => body ... }`. Its value is `value`, a CaughtExpr that holds the call,
/// unless the call fails, and then the body of the first arm whose pattern takes the error.
struct CatchExpr
{
    Expr* value;
    MatchArm[] arms;

    const(Expr) call() const => value.kind.match!(
        (const CaughtExpr caught) => *caught.call,
        (_) => assert(0, "a catch's value is a CaughtExpr"),
    );
}

/// The value of `call`, before a `catch`, where it hasn't failed.
struct CaughtExpr
{
    Expr* call;
}

/// `value is pattern`, a `Bool`. The names the pattern binds are in scope only when it is an operand
/// of the `&&` chain at the top of an `if` or `while` condition: in the operands after it and in the
/// true branch or body.
struct IsExpr
{
    Expr* value;
    Pattern* pattern;
}

/// The operands of the `&&` chain at the top of an `if` or `while` condition, in order. An `is`
/// among them binds its names for the operands after it and the true branch or body. Parentheses
/// aren't in the tree, so `(a is P(x) && b) && c` is one chain.
const(Expr)[] conditionOperands(ref const Expr condition)
{
    const(Expr)[] operands;
    void gather(ref const Expr e)
    {
        auto and = e.kind.match!((ref const BinaryExpr b) => b.op == BinaryOp.And ? &b : null, (ref const _) => null);
        if (and is null)
        {
            operands ~= e;
            return;
        }
        gather(*and.left);
        gather(*and.right);
    }
    gather(condition);
    return operands;
}

/// Whether `pattern` binds a name: one that isn't `_`, outside alternatives, which can't bind any.
bool bindsNames(ref const Pattern pattern)
{
    return pattern.kind.match!(
        (ref const VarDecl binding) => binding.name != discardName,
        (ref const TuplePattern tuple) {
            foreach (ref element; tuple.elements) if (bindsNames(element)) return true;
            return false;
        },
        (ref const ConstructorPattern constructor) {
            foreach (ref argument; constructor.arguments) if (bindsNames(argument)) return true;
            return false;
        },
        (ref const SomePattern some) => bindsNames(*some.inner),
        (ref const NonePattern _) => false,
        (ref const OkPattern ok) => bindsNames(*ok.inner),
        (ref const ErrorPattern error) => bindsNames(*error.inner),
        (ref const LiteralPattern _) => false,
        (ref const AlternativesPattern _) => false,
    );
}

struct MatchArm
{
    Span span;
    Pattern pattern;
    Expr body;
}

/// `{ statements }`, which has its own scope. `value` is the last statement when
/// that's an expression, and null otherwise, in which case the block's value is ().
struct BlockExpr
{
    Stmt[] statements;
    Expr* value;
}

string printExpr(const Expr e)
{
    import std.algorithm : map;
    import std.array : join;
    import std.conv : to;
    import std.format : format;
    return e.kind.match!(
        (const BoolLiteral b) => b.value.to!string,
        (const IntLiteral l) => l.value.to!string,
        (const FloatLiteral f) => f.value.to!string,
        // %(%s%) writes a one-element array's string quoted and escaped.
        (const StringLiteral s) => format("%(%s%)", [s.value]),
        (const CharLiteral c) => format("%(%s%)", [c.value]),
        (const InterpolatedString s) => format("(interpolate%s)", s.parts.map!(p => " " ~ printExpr(p)).join),
        (const Identifier i) => i.name ~ printTypeArgs(i.typeArgs),
        (const BinaryExpr b) => format("(%s %s %s)", b.op, printExpr(*b.left), printExpr(*b.right)),
        (const UnaryExpr u) => format("(%s %s)", u.op, printExpr(*u.operand)),
        (const CallExpr c) => format("(call %s%s)", printExpr(*c.callee),
            c.args.length.iota.map!(i => (c.isMarked(i) ? " &" : " ") ~ printExpr(c.args[i])).join),
        (const MethodCall c) => format("(call %s%s)", c.receiverMarked
                ? c.callee.kind.match!((const MemberAccess m) => format("(&. %s %s%s)", printExpr(*m.object), m.member, printTypeArgs(m.typeArgs)),
                    (const SafeMemberAccess m) => format("(?&. %s %s%s)", printExpr(*m.object), m.member, printTypeArgs(m.typeArgs)),
                    _ => assert(0, "only `.` and `?.` are marked"))
                : printExpr(*c.callee),
            c.args.length.iota.map!(i => (c.isMarked(i) ? " &" : " ") ~ printExpr(c.args[i])).join),
        (const MemberAccess m) => format("(. %s %s%s)", printExpr(*m.object), m.member, printTypeArgs(m.typeArgs)),
        (const WhileExpr w) => format("(while %s %s)", w.binding is null
            ? printExpr(*w.condition)
            : format("(val %s %s)", w.binding.name, printExpr(w.binding.value)), printExpr(*w.body)),
        (const ForExpr f) => format("(for %s %s %s)", f.binding.name, printExpr(f.binding.value), printExpr(*f.body)),
        (const IfExpr i) {
            auto head = i.test !is null
                ? format("(type %s %-(%s %))", i.test.name, i.test.bounds.map!printTypeExpr)
                : i.binding is null
                ? printExpr(*i.condition)
                : format("(val %s %s)", i.binding.name, printExpr(i.binding.value));
            return i.falseBody is null
                ? format("(if %s %s)", head, printExpr(*i.trueBody))
                : format("(if %s %s %s)", head, printExpr(*i.trueBody), printExpr(*i.falseBody));
        },
        (const BlockExpr b) => format("(block%s%s)", b.statements.map!(s => " " ~ printStmt(s)).join,
            b.value is null ? "" : " => " ~ printExpr(*b.value)),
        (const UnitLiteral u) => "()",
        (const SomeExpr s) => format("(Some %s)", printExpr(*s.value)),
        (const NoneLiteral _) => "None",
        (const PropagateExpr p) => format("(? %s)", printExpr(*p.operand)),
        (const OkExpr o) => format("(Ok %s)", printExpr(*o.value)),
        (const ErrorExpr e) => format("(Error %s)", printExpr(*e.value)),
        (const AssertExpr a) => format("(! %s)", printExpr(*a.operand)),
        (const ReturnExpr r) => format("(return %s)", printExpr(*r.value)),
        (const BreakExpr _) => "(break)",
        (const ContinueExpr _) => "(continue)",
        (const SafeMemberAccess m) => format("(?. %s %s%s)", printExpr(*m.object), m.member, printTypeArgs(m.typeArgs)),
        (const ArrayLiteral a) => format("(array%s)", a.elements.map!(e => " " ~ printExpr(e)).join),
        (const MapLiteral m) {
            string entries;
            foreach (i, key; m.keys)
            {
                entries ~= format(" (%s %s)", printExpr(key), printExpr(m.values[i]));
            }
            return "(map" ~ entries ~ ")";
        },
        (const IndexExpr i) => format("(index %s %s)", printExpr(*i.object), printExpr(*i.index)),
        (const RangeExpr r) => format("(.. %s %s)", r.start is null ? "_" : printExpr(*r.start),
            r.end is null ? "_" : printExpr(*r.end)),
        (const TupleLiteral t) => format("(tuple%s)", t.elements.map!(e => " " ~ printExpr(e)).join),
        (const WithExpr w) => format("(with %s%s)", printExpr(*w.object),
            w.updates.map!(u => format(" (%-(%s.%) %s)", u.path, printExpr(u.value))).join),
        (const Lambda l) => format("(lambda (%-(%s %)) %s)", l.params.map!(p => p.name), printExpr(*l.body)),
        (const MatchExpr m) => format("(match %s%s)", printExpr(*m.subject),
            m.arms.map!(a => format(" (%s %s)", printPattern(a.pattern), printExpr(a.body))).join),
        (const CatchExpr c) => format("(catch %s%s)", printExpr(*c.value),
            c.arms.map!(a => format(" (%s %s)", printPattern(a.pattern), printExpr(a.body))).join),
        (const CaughtExpr c) => printExpr(*c.call),
        (const IsExpr i) => format("(is %s %s)", printExpr(*i.value), printPattern(*i.pattern)),
    );
}

@("Build and match an expression")
unittest
{
    // a + b * 2
    Span span;
    auto ids = new NodeIds;
    auto a = new Expr(ids.next!Expr, span, ExprKind(Identifier("a")));
    auto b = new Expr(ids.next!Expr, span, ExprKind(Identifier("b")));
    auto two = new Expr(ids.next!Expr, span, ExprKind(IntLiteral(2)));
    auto product = new Expr(ids.next!Expr, span, ExprKind(BinaryExpr(BinaryOp.Multiply, b, two)));
    auto sum = Expr(ids.next!Expr, span, ExprKind(BinaryExpr(BinaryOp.Add, a, product)));

    assert(printExpr(sum) == "(Add a (Multiply b 2))");
}

struct Stmt
{
    Span span;
    StmtKind kind;
}

alias StmtKind = SumType!(VarDecl, AssignStmt, ExprStmt, FunctionDecl, PatternDecl);

/// The name of a VarDecl that binds nothing: its value is evaluated and dropped, and no name is
/// declared, so any number of them can share a scope.
enum discardName = "_";

struct VarDecl
{
    Id!VarDecl id;
    string name;
    Span nameSpan;
    /// Unused in a Pattern, where the binding holds the part of the PatternDecl's value at its place.
    Expr value;
    /// null when the type isn't annotated.
    TypeExpr* type;
    bool mutable;
}

/// `val (a, b) = value`, which takes `value` apart. Each binding is a VarDecl in `pattern`, which
/// says whether it's mutable.
struct PatternDecl
{
    Pattern pattern;
    Expr value;
}

/// What a value is taken apart by. A PatternDecl only holds bindings and tuples, which match every
/// value of their type; the rest only appear in a `match`. A binding with a type in a `match` tests
/// for that member of a sum.
struct Pattern
{
    Id!Pattern id;
    Span span;
    PatternKind kind;
}

/// `(p, q)`, with at least two elements.
struct TuplePattern
{
    Pattern[] elements;
}

/// `Literal(text)`, or `Red` with no arguments. `type` names a declared type.
struct ConstructorPattern
{
    TypeExpr type;
    Pattern[] arguments;
}

/// `Some(p)`.
struct SomePattern
{
    Pattern* inner;
}

/// `None`.
struct NonePattern
{
}

/// `1`, `"a"` or `true`, which matches a value equal to it.
struct LiteralPattern
{
    Expr* value;
}

/// `Ok(p)`.
struct OkPattern
{
    Pattern* inner;
}

/// `Error(p)`.
struct ErrorPattern
{
    Pattern* inner;
}

/// `p | q`, with at least two alternatives, none of which is itself one. It matches a value that
/// any alternative matches, and binds no names.
struct AlternativesPattern
{
    Pattern[] alternatives;
}

alias PatternKind = SumType!(VarDecl, TuplePattern, ConstructorPattern, SomePattern, NonePattern, LiteralPattern,
    OkPattern, ErrorPattern, AlternativesPattern);

/// The tuple literal `value` is when `pattern` takes it apart element by element, so each element is
/// bound as its own `val` would be and no tuple is built; null when the whole value is taken apart.
const(TupleLiteral)* elementwise(ref const Pattern pattern, ref const Expr value)
{
    auto count = pattern.kind.match!(
        (ref const TuplePattern tuple) => tuple.elements.length,
        _ => size_t(0),
    );
    if (count == 0) return null;
    return value.kind.match!(
        (ref const TupleLiteral literal) => literal.elements.length == count ? &literal : null,
        _ => cast(const(TupleLiteral)*) null,
    );
}

/// `target = value`. Lowering rewrites `a += 1` to `a = a + 1` with `compound` set, since
/// `xs[f()] += 1` calls `f` once.
struct AssignStmt
{
    Expr target;
    Expr value;
    bool compound;
}

/// An expression evaluated for its effect, e.g. a call or an if.
struct ExprStmt
{
    Expr expr;
}

/// `import a.b` or `import a.b : first, second`; `path` is the dotted name split into parts,
/// e.g. ["a", "b"].
struct ImportStmt
{
    Id!ImportStmt id;
    string[] path;
    /// What a selective import lists, empty for any other import.
    ImportedName[] names;
    /// `forward import`, which also gives the names to this module's importers.
    bool forward;
}

/// One name a selective import lists.
struct ImportedName
{
    string name;
    Span span;
}

/// `name: Type` in a function declaration.
struct Param
{
    Id!Param id;
    string name;
    Span nameSpan;
    TypeExpr type;
    bool mutable;
    /// False for a lambda's parameter that takes its type from the context; `type` is unset then.
    bool annotated = true;
    /// Whether it was written as a tuple pattern, as in `((a, b)) => a`. Its name is one that
    /// can't be written, and the function's body starts by taking it apart.
    bool takenApart;
}

/// `T` in `def first<T>(...)` or `type Box<T>(...)`, or `T: Json & Sized`.
struct TypeParam
{
    Id!TypeParam id;
    string name;
    Span span;
    /// The interfaces the type has to satisfy, as written.
    TypeExpr[] bounds;
}

/// `def name(params): Type => expr` or `def name(params): Type { ... }`.
/// A block body is a BlockExpr, so either way the body is one expression.
/// `native def` and `intrinsic def` have no body.
struct FunctionDecl
{
    Id!FunctionDecl id;
    string name;
    Span nameSpan;
    Param[] params;
    /// null unless the kind is `ordinary`.
    Expr* body;
    /// null when it's left out, which only a function with a body can do.
    TypeExpr* returnType;
    FunctionKind kind;
    /// The C symbol a native binds, which is its name unless `native("...")` gives another.
    string symbol;
    bool isPrivate;
    TypeParam[] typeParams;
    /// For a `test`, its name, which the function's own name can't be written as; otherwise null.
    string testName;
    /// Whether the body is a block rather than `=>` and an expression, which with no result type
    /// makes the result `Unit`.
    bool blockBody;
}

enum FunctionKind
{
    ordinary,
    /// `native def`, a C function.
    native,
    /// `intrinsic def`, which the compiler implements.
    intrinsic,
    /// A function an interface declares, or one a bound supplies inside a generic function. It
    /// has a signature only, and a call of it is a call of whatever conforms.
    required,
}

/// `name: Type` in a type declaration.
struct Field
{
    Id!Field id;
    string name;
    Span nameSpan;
    TypeExpr type;
}

/// `type Name(fields)`, or `type Name` for a marker type, whose only value is `Name`.
struct TypeDecl
{
    Id!TypeDecl id;
    string name;
    Span nameSpan;
    Field[] fields;
    /// `type Name()`, which must be written `type Name`.
    bool emptyParens;
    /// What a sum type's values can be; empty for any other type. A member the sum declares is its
    /// own TypeDecl in the module, beside this one.
    SumMember[] members;
    /// Declared by being named bare in a sum, with no declaration of that name in the module.
    bool implicitMarker;
    /// On a sum, also set on each member it declares.
    bool isPrivate;
    TypeParam[] typeParams;
    /// For a member a generic sum declares inline: `typeParams` are the sum's own nodes, the ones
    /// its fields mention, in the sum's order.
    bool inheritsParams;
    /// `intrinsic type Name(params)`, which the compiler implements. `fields` are its
    /// constructor's parameters; a value of it has no fields.
    bool intrinsic;
    /// `native type Name`, a handle to something a library owns, with no fields, constructor or
    /// patterns; or with fields, a C structure, which is otherwise an ordinary product.
    bool native;
    /// A sum's shared fields, `type Planet(mass: Float) = ...`: what every member provides. With
    /// `emptyParens`, a sum written with `()` before its `=`.
    Field[] sharedFields;
}

/// `alias Name = Type`, a second name for a type. Sema expands it, so the backends never see one.
struct AliasDecl
{
    Id!AliasDecl id;
    string name;
    Span nameSpan;
    /// For an intrinsic alias, a placeholder naming the alias itself, which sema gives the
    /// type the alias stands for on the target.
    TypeExpr target;
    bool isPrivate;
    /// `intrinsic alias Name`, written with no target.
    bool intrinsic;
}

/// `interface Name<T> { def f(value: Self): T }`: the functions a type has to have to satisfy it.
struct InterfaceDecl
{
    Id!InterfaceDecl id;
    string name;
    Span nameSpan;
    TypeParam[] typeParams;
    /// `Self`, the type that conforms, which each function's signature can name.
    TypeParam self;
    /// Each has the kind `required`.
    FunctionDecl[] functions;
    /// The interfaces it requires, as written after its name.
    TypeExpr[] requires;
    bool isPrivate;
}

/// `conform<T> Type: I & J when T: K`: `type` satisfies each interface. `when` gives some of the
/// type parameters bounds, each naming one of them.
struct ConformDecl
{
    Id!ConformDecl id;
    TypeExpr type;
    TypeExpr[] interfaces;
    TypeParam[] when;
    /// Written in `<>` after `conform`, where they have no bounds.
    TypeParam[] typeParams;
}

/// One alternative of `type Name = A(x: Int) | B | geo.C`.
struct SumMember
{
    TypeExpr type;
    /// Whether the sum declares this member, rather than naming a type that already exists.
    bool owned;
    /// A marker's values for the sum's shared fields, as `Mercury(3.3e23, 2.44e6)`.
    Expr[] values;
    /// Written with parentheses holding values, which may be none.
    bool hasValues;
}

/// `val name: Type = value` at the top level of a module. Sema evaluates `value`, so it never runs.
struct ConstDecl
{
    Id!ConstDecl id;
    string name;
    Span nameSpan;
    /// null when the type isn't annotated, which sema reports.
    TypeExpr* type;
    Expr value;
    bool isPrivate;
}

/// `return value`, of type Never like `break` and `continue`. A bare `return` has a UnitLiteral value.
struct ReturnExpr
{
    Expr* value;
}

/// `break`, which ends the innermost loop whose body holds it.
struct BreakExpr
{
}

/// `continue`, which starts the next iteration of the innermost loop whose body holds it.
struct ContinueExpr
{
}

string printModule(const Module m)
{
    import std.algorithm : map;
    import std.array : array, join;

    string[] lines;
    if (m.declaration !is null) lines ~= printModuleDeclaration(*m.declaration);
    if (m.library !is null) lines ~= printNativeLibrary(*m.library);
    return (lines ~ m.declarations.map!(printDecl).array).join("\n");
}

string printNativeLibrary(const NativeLibrary library)
{
    return "(native library \"" ~ library.name ~ "\")";
}

string printModuleDeclaration(const ModuleDeclaration d)
{
    import std.array : join;

    return "(module " ~ d.path.join(".") ~ ")";
}

string printDecl(const Decl d)
{
    static string marked(bool isPrivate, string printed) => isPrivate ? "(private " ~ printed ~ ")" : printed;

    return d.kind.match!(
        (const ImportStmt i) => printImport(i),
        (const FunctionDecl f) => marked(f.isPrivate && f.testName is null, printFunctionDecl(f)),
        (const TypeDecl t) => marked(t.isPrivate, printTypeDecl(t)),
        (const ConstDecl c) => marked(c.isPrivate, printConstDecl(c)),
        (const AliasDecl a) => marked(a.isPrivate, a.intrinsic
            ? "(intrinsic alias " ~ a.name ~ ")"
            : "(alias " ~ a.name ~ " = " ~ printTypeExpr(a.target) ~ ")"),
        (const InterfaceDecl i) => marked(i.isPrivate, printInterfaceDecl(i)),
        (const ConformDecl c) => printConformDecl(c),
    );
}

string printStmt(const Stmt s)
{
    import std.algorithm : map;
    import std.array : join;
    import std.format : format;
    return s.kind.match!(
        (const VarDecl v) => format("(%s %s%s %s)", v.mutable ? "mutable val" : "val", v.name,
            v.type is null ? "" : ": " ~ printTypeExpr(*v.type), printExpr(v.value)),
        (const ExprStmt e) => printExpr(e.expr),
        (const AssignStmt a) => format("(assign %s %s)", printExpr(a.target), printExpr(a.value)),
        (const FunctionDecl f) => printFunctionDecl(f),
        (const PatternDecl p) => format("(%s %s %s)", isMutable(p.pattern) ? "mutable val" : "val",
            printPattern(p.pattern), printExpr(p.value)),
    );
}

/// Whether `pattern`'s bindings are mutable, which they all are or none are.
private bool isMutable(const Pattern pattern)
{
    return pattern.kind.match!(
        (const VarDecl v) => v.mutable,
        (const TuplePattern t) => isMutable(t.elements[0]),
        (_) => false,
    );
}

string printPattern(const Pattern pattern)
{
    import std.algorithm : map;
    import std.array : join;

    return pattern.kind.match!(
        (const VarDecl v) => v.name ~ (v.type is null ? "" : ": " ~ printTypeExpr(*v.type)),
        (const TuplePattern t) => "(" ~ t.elements.map!printPattern.join(", ") ~ ")",
        (const ConstructorPattern c) => printTypeExpr(c.type)
            ~ (c.arguments.length > 0 ? "(" ~ c.arguments.map!printPattern.join(", ") ~ ")" : ""),
        (const SomePattern s) => "Some(" ~ printPattern(*s.inner) ~ ")",
        (const NonePattern _) => "None",
        (const OkPattern o) => "Ok(" ~ printPattern(*o.inner) ~ ")",
        (const ErrorPattern e) => "Error(" ~ printPattern(*e.inner) ~ ")",
        (const LiteralPattern l) => printExpr(*l.value),
        (const AlternativesPattern a) => a.alternatives.map!printPattern.join(" | "),
    );
}

private string printImport(const ImportStmt i)
{
    import std.array : join;
    import std.format : format;

    import std.algorithm : map;

    auto form = i.forward ? "forward import" : "import";
    auto path = i.path.join(".");
    if (i.names.length > 0) return format("(%s %s : %s)", form, path, i.names.map!(n => n.name).join(" "));
    return format("(%s %s)", form, path);
}

private string printFunctionDecl(const FunctionDecl f)
{
    import std.format : format;

    final switch (f.kind)
    {
        case FunctionKind.ordinary:
            if (f.testName !is null) return format("(test \"%s\" %s)", f.testName, printExpr(*f.body));
            return format("(def %s%s %s %s)", f.name, printTypeParams(f.typeParams), printSignature(f), printExpr(*f.body));
        case FunctionKind.native:
            auto symbol = f.symbol == f.name ? "" : "(\"" ~ f.symbol ~ "\")";
            return format("(native%s def %s %s)", symbol, f.name, printSignature(f));
        case FunctionKind.intrinsic:
            return format("(intrinsic def %s%s %s)", f.name, printTypeParams(f.typeParams), printSignature(f));
        case FunctionKind.required:
            return format("(def %s %s)", f.name, printSignature(f));
    }
}

private string printInterfaceDecl(const InterfaceDecl i)
{
    import std.algorithm : map;
    import std.array : join;
    import std.format : format;

    auto requires = i.requires.length == 0 ? "" : ": " ~ i.requires.map!(r => printTypeExpr(r)).join(" & ");
    return format("(interface %s%s%s%-( %s%))", i.name, printTypeParams(i.typeParams), requires, i.functions.map!(f => printFunctionDecl(f)));
}

private string printConformDecl(const ConformDecl c)
{
    import std.algorithm : map;
    import std.array : join;

    auto when = c.when.length == 0 ? "" : " when " ~ printTypeParams(c.when)[1 .. $ - 1];
    return "(conform" ~ printTypeParams(c.typeParams) ~ " " ~ printTypeExpr(c.type) ~ ": " ~ c.interfaces.map!(i => printTypeExpr(i)).join(" & ") ~ when ~ ")";
}

/// `<T, U>`, or nothing when `params` is empty.
private string printTypeParams(const(TypeParam)[] params)
{
    import std.algorithm : map;
    import std.array : join;

    static string bounded(const TypeParam p) => p.bounds.length == 0 ? p.name
        : p.name ~ ": " ~ p.bounds.map!(b => printTypeExpr(b)).join(" & ");
    return params.length == 0 ? "" : "<" ~ params.map!(p => bounded(p)).join(", ") ~ ">";
}

private string printTypeDecl(const TypeDecl t)
{
    import std.algorithm : map;
    import std.array : join;

    auto name = t.name ~ printTypeParams(t.typeParams);
    if (t.native && t.fields.length == 0) return "(native type " ~ name ~ ")";
    if (t.native)
    {
        return "(native type " ~ name ~ " (" ~ t.fields.map!(f => f.name ~ ": " ~ printTypeExpr(f.type)).join(", ") ~ "))";
    }
    if (t.intrinsic)
    {
        return "(intrinsic type " ~ name ~ " (" ~ t.fields.map!(f => f.name ~ ": " ~ printTypeExpr(f.type)).join(", ") ~ "))";
    }
    if (t.members.length > 0)
    {
        string member(const SumMember m) => printTypeExpr(m.type)
            ~ (m.hasValues ? "(" ~ m.values.map!(v => printExpr(v)).join(", ") ~ ")" : "");
        auto shared_ = t.sharedFields.length > 0 || t.emptyParens
            ? " (" ~ t.sharedFields.map!(f => f.name ~ ": " ~ printTypeExpr(f.type)).join(", ") ~ ")" : "";
        return "(type " ~ name ~ shared_ ~ " = " ~ t.members.map!member.join(" | ") ~ ")";
    }
    if (t.fields.length == 0)
    {
        return t.emptyParens ? "(type " ~ name ~ " ())" : "(type " ~ name ~ ")";
    }
    return "(type " ~ name ~ " (" ~ t.fields.map!(f => f.name ~ ": " ~ printTypeExpr(f.type)).join(", ") ~ "))";
}

private string printConstDecl(const ConstDecl c)
{
    import std.format : format;

    return format("(val %s%s %s)", c.name, c.type is null ? "" : ": " ~ printTypeExpr(*c.type), printExpr(c.value));
}

/// `(a: Int, b: Int): Int`, as written in source.
private string printSignature(const FunctionDecl f)
{
    import std.algorithm : map;
    import std.array : join;

    return "(" ~ f.params.map!(p => (p.mutable ? "mutable " : "") ~ p.name ~ ": " ~ printTypeExpr(p.type)).join(", ") ~ ")"
        ~ (f.returnType is null ? "" : ": " ~ printTypeExpr(*f.returnType));
}

@("Build and match a statement")
unittest
{
    Span span;
    auto ids = new NodeIds;
    auto one = Expr(ids.next!Expr, span, ExprKind(IntLiteral(1)));
    auto decl = Stmt(span, StmtKind(VarDecl(ids.next!VarDecl, "x", span, one, null, false)));

    assert(printStmt(decl) == "(val x 1)");
}
