/// The D parser's side of the comparison that holds silver.syntax to it, run by run.sh and
/// run.ps1 beside this file, which build it with -unittest so the D parser's test cases are compiled in;
/// none of its tests runs.
///
///     syntaxdump-d files <directory> <list>  lists every .ag file git has, then each of the D parser's
///                                            own test cases, which it writes to a file in <directory>
///     syntaxdump-d dump <list> <output>      the tree the D parser makes of each file the list names
///     syntaxdump-d compare <d> <silver>      which files the two dumps disagree on, and where
///
/// The dump prints a declaration to a line, in the form compiler/tests/syntaxdump prints silver.syntax's.
module syntaxdump;

import std.algorithm : map;
import std.array : appender, array, join;
import std.conv : to;
import std.format : format;
import std.stdio;
import std.string : lineSplitter;
import std.sumtype : match;

import silver.ast;
import silver.syntax.parse : parse, ParseException;

/// The case tables are compiled only with -unittest, whose tests mustn't run before main.
shared static this()
{
    import core.runtime : Runtime, UnitTestResult;

    Runtime.extendedModuleUnitTester = () => UnitTestResult(0, 0, true, false);
}

/// A deeply nested expression takes more stack than a Windows program starts with.
int main(string[] args)
{
    import core.thread : Thread;

    int status;
    auto thread = new Thread(() { status = run(args); }, 512 * 1024 * 1024);
    thread.start();
    thread.join();
    return status;
}

int run(string[] args)
{
    if (args.length == 4 && args[1] == "dump") return dumpAll(args[2], args[3]);
    if (args.length == 4 && args[1] == "files") return listFiles(args[2], args[3]);
    if (args.length == 4 && args[1] == "compare") return compare(args[2], args[3]);
    stderr.writeln("usage: syntaxdump-d files <directory> <list> | dump <list> <output> | compare <d dump> <silver dump>");
    return 2;
}

int listFiles(string directory, string list)
{
    import std.file : exists, rmdirRecurse, write;
    import std.process : execute;

    auto git = execute(["git", "ls-files", "*.ag"]);
    if (git.status != 0)
    {
        stderr.writeln("git ls-files failed: ", git.output);
        return 1;
    }
    if (exists(directory)) rmdirRecurse(directory);
    auto paths = git.output.lineSplitter.array ~ writeCases(directory);
    write(list, paths.join("\n") ~ "\n");
    return 0;
}

int dumpAll(string list, string to)
{
    import std.file : read, write;
    import std.utf : validate;

    auto output = appender!string;
    scope (success) write(to, output[]);
    foreach (path; (cast(string) read(list)).lineSplitter)
    {
        if (path.length == 0) continue;
        output.put("=== " ~ path ~ "\n");
        string source;
        try
        {
            source = cast(string) read(path);
            validate(source);
        }
        catch (Exception e)
        {
            output.put("unreadable\n");
            continue;
        }
        try
        {
            output.put(dumpModule(parse(source, "main", new NodeIds, path)));
        }
        catch (ParseException e)
        {
            output.put("error %s %s\n".format(at(e.diagnostic.span), quoted(e.diagnostic.message)));
        }
    }
    return 0;
}

/// Writes each case as the module the D parser's tests parse it as, and gives the files' paths.
string[] writeCases(string directory)
{
    import std.file : mkdirRecurse, write;
    static import silver.syntax.cases.control_flow;
    static import silver.syntax.cases.functions;
    static import silver.syntax.cases.layout;
    static import silver.syntax.cases.literals;
    static import silver.syntax.cases.operators;
    static import silver.syntax.cases.postfix;
    static import silver.syntax.cases.statements;
    static import silver.syntax.cases.types;
    import silver.syntax.cases.core : Case, moduleSource;

    string[] paths;
    mkdirRecurse(directory);
    static foreach (m; ["control_flow", "functions", "layout", "literals", "operators", "postfix", "statements", "types"])
    {
        static foreach (name; __traits(allMembers, mixin("silver.syntax.cases." ~ m)))
        {
            static if (is(typeof(mixin("silver.syntax.cases." ~ m ~ "." ~ name)) : const(Case)[]))
            {
                foreach (i, c; mixin("silver.syntax.cases." ~ m ~ "." ~ name))
                {
                    auto path = "%s/%s-%03d-%s.ag".format(directory, name, i, c.outcome);
                    write(path, moduleSource(Case(c.source, c.outcome, c.level)));
                    paths ~= path;
                }
            }
        }
    }
    return paths;
}

/// The sections of a dump, by path.
string[][string] sections(string path, out string[] order)
{
    import std.file : read;
    import std.array : replace, split;

    string[][string] result;
    auto text = (cast(string) read(path)).replace("\r\n", "\n");
    foreach (part; text.split("=== ")[1 .. $])
    {
        import std.string : indexOf;

        auto newline = part.indexOf('\n');
        auto name = newline < 0 ? part : part[0 .. newline];
        auto body = newline < 0 ? "" : part[newline + 1 .. $];
        result[name] = body.split("\n");
        order ~= name;
    }
    return result;
}

int compare(string dPath, string silverPath)
{
    import std.algorithm : max, min;

    string[] order, silverOrder;
    auto d = sections(dPath, order);
    auto silver = sections(silverPath, silverOrder);
    size_t differing, rejected, unreadable;
    enum limit = 10;
    foreach (name; order)
    {
        auto expected = d[name];
        if (expected.length > 0 && expected[0].length > 6 && expected[0][0 .. 6] == "error ") rejected++;
        auto found = name in silver;
        // Every file listed is meant to be read, so one that can't be is a broken run, even when both agree.
        if ((expected.length > 0 && expected[0] == "unreadable") || (found !is null && (*found).length > 0 && (*found)[0] == "unreadable"))
        {
            if (++unreadable <= limit) writeln("unreadable: ", name);
        }
        if (found is null)
        {
            if (++differing <= limit) writeln("missing from silver.syntax's dump: ", name);
            continue;
        }
        if (*found == expected) continue;
        if (++differing > limit) continue;
        writeln("differs: ", name);
        auto actual = *found;
        foreach (i; 0 .. max(expected.length, actual.length))
        {
            auto x = i < expected.length ? expected[i] : "<nothing>";
            auto y = i < actual.length ? actual[i] : "<nothing>";
            if (x == y) continue;
            size_t column = 0;
            while (column < x.length && column < y.length && x[column] == y[column]) column++;
            auto from = column > 80 ? column - 80 : 0;
            writefln("  line %s, column %s", i + 1, column);
            writeln("    D:      ", x[from .. min(x.length, column + 120)]);
            writeln("    silver: ", y[from .. min(y.length, column + 120)]);
            break;
        }
    }
    foreach (name; silverOrder)
    {
        if (name !in d && ++differing <= limit) writeln("only in silver.syntax's dump: ", name);
    }
    writefln("%s files, %s of them rejected, %s differing, %s unreadable", order.length, rejected, differing, unreadable);
    return differing == 0 && unreadable == 0 ? 0 : 1;
}

string dumpModule(Module m)
{
    auto header = m.declaration is null ? "_" : "(path %s %s)".format(strings(m.declaration.path), at(m.declaration.span));
    auto library = m.library is null ? "_" : "(%s %s)".format(quoted(m.library.name), at(m.library.span));
    auto text = "(module %s header=%s library=%s)\n".format(at(m.span), header, library);
    foreach (ref declaration; m.declarations)
    {
        text ~= "(decl %s %s)\n".format(at(declaration.span), dumpDeclKind(declaration.kind));
    }
    return text;
}

string at(Span s) => "@%s-%s".format(s.start, s.end);

string quoted(string text)
{
    auto result = appender!string;
    result.put('"');
    foreach (char b; text)
    {
        if (b == '\\' || b == '"')
        {
            result.put('\\');
            result.put(b);
        }
        else if (b < 32 || b == 127) result.put("\\x%02X".format(cast(ubyte) b));
        else result.put(b);
    }
    result.put('"');
    return result[];
}

string strings(const string[] items) => "[" ~ items.map!quoted.join(" ") ~ "]";

string bools(const bool[] items) => "[" ~ items.map!(b => b ? "true" : "false").join(" ") ~ "]";

string each(T)(T[] items, string function(T) dump)
{
    string[] parts;
    foreach (ref item; items) parts ~= dump(item);
    return "[" ~ parts.join(" ") ~ "]";
}

string optional(T)(T* item, string function(T) dump) => item is null ? "_" : dump(*item);

string optionalString(string text) => text is null ? "_" : quoted(text);

string dumpDeclKind(DeclKind kind)
{
    return kind.match!(
        (ImportStmt i) => "(import %s %s forward=%s)".format(strings(i.path), each(i.names, &dumpImportedName), i.forward),
        (FunctionDecl f) => dumpFunction(f),
        (TypeDecl t) => ("(type %s %s fields=%s emptyParens=%s members=%s implicit=%s private=%s typeParams=%s inherits=%s"
            ~ " intrinsic=%s native=%s shared=%s)").format(quoted(t.name), at(t.nameSpan), each(t.fields, &dumpField),
            t.emptyParens, each(t.members, &dumpMember), t.implicitMarker, t.isPrivate, each(t.typeParams, &dumpTypeParam),
            t.inheritsParams, t.intrinsic, t.native, each(t.sharedFields, &dumpField)),
        (ConstDecl c) => "(const %s %s %s %s private=%s)".format(quoted(c.name), at(c.nameSpan),
            optional(c.type, &dumpType), dumpExpr(c.value), c.isPrivate),
        (AliasDecl a) => "(alias %s %s %s private=%s intrinsic=%s)".format(quoted(a.name), at(a.nameSpan),
            dumpType(a.target), a.isPrivate, a.intrinsic),
        (InterfaceDecl i) => "(interface %s %s typeParams=%s self=%s functions=%s requires=%s private=%s)".format(
            quoted(i.name), at(i.nameSpan), each(i.typeParams, &dumpTypeParam), dumpTypeParam(i.self),
            each(i.functions, &dumpFunction), each(i.requires, &dumpType), i.isPrivate),
        (ConformDecl c) => "(conform typeParams=%s %s %s when=%s)".format(each(c.typeParams, &dumpTypeParam),
            dumpType(c.type), each(c.interfaces, &dumpType),
            each(c.when, &dumpTypeParam)),
    );
}

string dumpImportedName(ImportedName n) => "(%s %s)".format(quoted(n.name), at(n.span));

string dumpField(Field f) => "(field %s %s %s)".format(quoted(f.name), at(f.nameSpan), dumpType(f.type));

string dumpMember(SumMember m) => "(member %s owned=%s values=%s %s)".format(dumpType(m.type), m.owned,
    m.hasValues, each(m.values, &dumpExpr));

string dumpTypeParam(TypeParam t) => "(tp %s %s %s)".format(quoted(t.name), at(t.span), each(t.bounds, &dumpType));

string dumpParam(Param p) => "(param %s %s %s mutable=%s apart=%s)".format(quoted(p.name), at(p.nameSpan),
    p.annotated ? dumpType(p.type) : "_", p.mutable, p.takenApart);

string dumpFunction(FunctionDecl f)
{
    return "(function %s %s kind=%s symbol=%s private=%s typeParams=%s params=%s returns=%s body=%s block=%s test=%s)".format(
        quoted(f.name), at(f.nameSpan), f.kind, optionalString(f.symbol), f.isPrivate, each(f.typeParams, &dumpTypeParam),
        each(f.params, &dumpParam), optional(f.returnType, &dumpType), optional(f.body, &dumpExpr), f.blockBody,
        optionalString(f.testName));
}

string dumpType(TypeExpr t)
{
    auto where = at(t.span);
    return t.kind.match!(
        (OptionType o) => "(option%s %s)".format(where, dumpType(*o.inner)),
        (ArrayType a) => "(array%s %s)".format(where, dumpType(*a.element)),
        (DictionaryType d) => "(dict%s %s %s)".format(where, dumpType(*d.key), dumpType(*d.value)),
        (NamedType n) => "(named%s %s %s)".format(where, strings(n.path), each(n.args, &dumpType)),
        (FunctionType f) => "(fn%s %s %s %s)".format(where, each(f.params, &dumpType), bools(f.mutableParams),
            dumpType(*f.returnType)),
        (UnitType u) => "(unit%s)".format(where),
        (TupleType u) => "(tuple%s %s)".format(where, each(u.elements, &dumpType)),
        (ErrorUnionType u) => "(errors%s %s %s)".format(where, dumpType(*u.success), each(u.errors, &dumpType)),
        (JoinedType j) => "(joined%s %s)".format(where, each(j.parts, &dumpType)),
    );
}

/// `value` is absent for a binding in a pattern, which the parser leaves as an Expr with no ID.
string dumpVar(VarDecl v) => "(var %s %s %s %s mutable=%s)".format(quoted(v.name), at(v.nameSpan),
    v.value.id.isValid ? dumpExpr(v.value) : "_", optional(v.type, &dumpType), v.mutable);

string dumpTest(TypeTest t) => "(test %s %s %s)".format(quoted(t.name), at(t.span), each(t.bounds, &dumpType));

string dumpUpdate(FieldUpdate u) => "(update %s %s %s)".format(strings(u.path), at(u.span), dumpExpr(u.value));

string dumpArm(MatchArm arm) => "(arm %s %s %s)".format(at(arm.span), dumpPattern(arm.pattern), dumpExpr(arm.body));

/// A float is printed as written, since its value is a later stage's.
string dumpExpr(Expr e)
{
    auto where = at(e.span);
    return e.kind.match!(
        (BoolLiteral b) => "(bool%s %s)".format(where, b.value),
        (IntLiteral l) => "(int%s %s tooLarge=%s %s %s)".format(where, l.value, l.tooLarge, quoted(l.digits), l.radix),
        (FloatLiteral f) => "(float%s %s)".format(where, quoted(f.text)),
        (StringLiteral s) => "(string%s %s)".format(where, quoted(s.value)),
        (CharLiteral c) => "(char%s %s)".format(where, cast(uint) c.value),
        (InterpolatedString s) => "(interp%s %s)".format(where, each(s.parts, &dumpExpr)),
        (Identifier i) => "(id%s %s %s)".format(where, quoted(i.name), each(i.typeArgs, &dumpType)),
        (UnaryExpr u) => "(unary%s %s %s)".format(where, u.op.to!string, dumpExpr(*u.operand)),
        (BinaryExpr b) => "(binary%s %s %s %s)".format(where, b.op.to!string, dumpExpr(*b.left), dumpExpr(*b.right)),
        (CallExpr c) => "(call%s %s %s %s)".format(where, dumpExpr(*c.callee), each(c.args, &dumpExpr), bools(c.marked)),
        (MethodCall c) => "(methodcall%s %s %s %s%s)".format(where, dumpExpr(*c.callee), each(c.args, &dumpExpr), bools(c.marked),
            c.receiverMarked ? " &" : ""),
        (MemberAccess m) => "(member%s %s %s %s)".format(where, dumpExpr(*m.object), quoted(m.member), each(m.typeArgs, &dumpType)),
        (WhileExpr w) => "(while%s %s %s %s)".format(where, optional(w.condition, &dumpExpr), dumpExpr(*w.body),
            optional(w.binding, &dumpVar)),
        (ForExpr f) => "(for%s %s %s)".format(where, dumpVar(*f.binding), dumpExpr(*f.body)),
        (IfExpr i) => "(if%s %s %s %s %s %s)".format(where, optional(i.condition, &dumpExpr), dumpExpr(*i.trueBody),
            optional(i.falseBody, &dumpExpr), optional(i.binding, &dumpVar), optional(i.test, &dumpTest)),
        (BlockExpr b) => "(block%s %s %s)".format(where, each(b.statements, &dumpStmt), optional(b.value, &dumpExpr)),
        (UnitLiteral u) => "(unitlit%s)".format(where),
        (SomeExpr s) => "(some%s %s)".format(where, dumpExpr(*s.value)),
        (NoneLiteral n) => "(none%s)".format(where),
        (PropagateExpr p) => "(propagate%s %s)".format(where, dumpExpr(*p.operand)),
        (SafeMemberAccess m) => "(safemember%s %s %s %s)".format(where, dumpExpr(*m.object), quoted(m.member), each(m.typeArgs, &dumpType)),
        (ArrayLiteral a) => "(arraylit%s %s)".format(where, each(a.elements, &dumpExpr)),
        (MapLiteral m) => "(map%s %s %s)".format(where, each(m.keys, &dumpExpr), each(m.values, &dumpExpr)),
        (IndexExpr i) => "(index%s %s %s)".format(where, dumpExpr(*i.object), dumpExpr(*i.index)),
        (RangeExpr r) => "(range%s %s %s)".format(where, optional(r.start, &dumpExpr), optional(r.end, &dumpExpr)),
        (TupleLiteral t) => "(tuplelit%s %s)".format(where, each(t.elements, &dumpExpr)),
        (WithExpr w) => "(with%s %s %s)".format(where, dumpExpr(*w.object), each(w.updates, &dumpUpdate)),
        (CatchExpr c) => "(catch%s %s %s)".format(where, dumpExpr(*c.value), each(c.arms, &dumpArm)),
        (CaughtExpr c) => dumpExpr(*c.call),
        (MatchExpr m) => "(match%s %s %s)".format(where, dumpExpr(*m.subject), each(m.arms, &dumpArm)),
        (IsExpr i) => "(is%s %s %s)".format(where, dumpExpr(*i.value), dumpPattern(*i.pattern)),
        (Lambda l) => "(lambda%s %s %s %s %s block=%s)".format(where, each(l.params, &dumpParam), optional(l.returnType, &dumpType),
            dumpExpr(*l.body), optionalString(l.name), l.blockBody),
        (OkExpr o) => "(ok%s %s)".format(where, dumpExpr(*o.value)),
        (ErrorExpr x) => "(error%s %s)".format(where, dumpExpr(*x.value)),
        (AssertExpr a) => "(assert%s %s)".format(where, dumpExpr(*a.operand)),
        (ReturnExpr r) => "(return%s %s)".format(where, dumpExpr(*r.value)),
        (BreakExpr b) => "(break%s)".format(where),
        (ContinueExpr c) => "(continue%s)".format(where),
    );
}

string dumpStmt(Stmt s)
{
    auto what = s.kind.match!(
        (VarDecl v) => dumpVar(v),
        (AssignStmt a) => "(assign %s %s compound=%s)".format(dumpExpr(a.target), dumpExpr(a.value), a.compound),
        (ExprStmt e) => "(exprstmt %s)".format(dumpExpr(e.expr)),
        (FunctionDecl f) => dumpFunction(f),
        (PatternDecl p) => "(patterndecl %s %s)".format(dumpPattern(p.pattern), dumpExpr(p.value)),
    );
    return "(stmt %s %s)".format(at(s.span), what);
}

string dumpPattern(Pattern p)
{
    auto what = p.kind.match!(
        (VarDecl v) => dumpVar(v),
        (TuplePattern t) => "(tuplepat %s)".format(each(t.elements, &dumpPattern)),
        (ConstructorPattern c) => "(ctor %s %s)".format(dumpType(c.type), each(c.arguments, &dumpPattern)),
        (SomePattern s) => "(somepat %s)".format(dumpPattern(*s.inner)),
        (NonePattern n) => "(nonepat)",
        (LiteralPattern l) => "(lit %s)".format(dumpExpr(*l.value)),
        (OkPattern o) => "(okpat %s)".format(dumpPattern(*o.inner)),
        (ErrorPattern x) => "(errorpat %s)".format(dumpPattern(*x.inner)),
        (AlternativesPattern a) => "(alts %s)".format(each(a.alternatives, &dumpPattern)),
    );
    return "(pat%s %s)".format(at(p.span), what);
}
