module silver.codegen.gen;

import std.algorithm : all, any, canFind, count, filter, fold, map;
import std.array : array, join;
import std.format : format;
import std.sumtype : match;

import silver.ast : Diagnostic, DiagnosticCode, DiagnosticException, SourceMap, Span;
import silver.codegen.frames : CallGraph, checkedFunctions, definitionBound, frameBound;
import silver.codegen.runtime_bindings : runtime;
import silver.core;
import silver.core.layout : narrowest, passedByAddress, ValueLayout;
import silver.sema : FunctionData, IntegerInfo, Intrinsic, Type;

/// The LLVM IR for `program`, as text. `sources` locates spans for panic messages.
/// Throws: DiagnosticException (`CompilerFailure`) at the first construct codegen doesn't handle yet.
string generate(const Program program, const SourceMap sources)
{
    return new Generator(program, sources).emitProgram();
}

/// The code for one expression and the operands holding its value. Fragments are values: an
/// expression's fragment is built from its children's, and the parent decides where each one
/// goes. Evaluation order is the order they're sequenced with `then`. A fragment starts in
/// whatever block the parent places it in and ends in `endBlock`.
private struct Fragment
{
    /// Instructions and labels in order, instructions already indented.
    string[] code;
    /// An operand for each scalar the value is made of, in the order `scalarsOf` gives its type's:
    /// each a temp (`%.t3`), a constant (`42`) or a global (`@.str.0`). A struct is never one
    /// operand. None for a value made of nothing, like `()`, and for a statement.
    const(string)[] operands;
    /// The block control is in after `code` runs, or null when the code opened no block and so
    /// ends in the one it started in.
    string endBlock;

    /// The operand of a value that is one scalar, or null for one made of nothing.
    string value() const
    {
        assert(operands.length <= 1, "a value of several scalars has an operand for each");
        return operands.length == 0 ? null : operands[0];
    }

    /// A value that needs no code.
    static Fragment constant(string operand)
    {
        return Fragment(null, [operand]);
    }

    static Fragment instruction(string text, string value = null)
    {
        return Fragment(["  " ~ text], value is null ? null : [value]);
    }

    static Fragment store(string type, string value, string pointer)
    {
        return instruction("store %s %s, ptr %s".format(type, value, pointer));
    }

    /// Starts block `name`: everything sequenced after this is in it.
    static Fragment label(string name)
    {
        return Fragment([name ~ ":"], null, name);
    }

    /// Ends the current block by branching on the `i1` operand `condition`.
    static Fragment branch(string condition, string ifTrue, string ifFalse)
    {
        return instruction("br i1 %s, label %%%s, label %%%s".format(condition, ifTrue, ifFalse));
    }

    /// Ends the current block by going to `target`.
    static Fragment jump(string target)
    {
        return instruction("br label %%%s".format(target));
    }

    /// Ends the current block, which control can't reach the end of.
    static Fragment unreachable()
    {
        return instruction("unreachable");
    }

    /// Returns `value`, which is `type`; a `void` function returns nothing.
    static Fragment ret(string type, string value)
    {
        return instruction(type == "void" ? "ret void" : "ret %s %s".format(type, value));
    }

    /// This fragment followed by `next`, with `next`'s value. Appending extends the array in place
    /// when this fragment is the only one that ends there, so building code a step at a time
    /// doesn't copy what's there at every step. Lines are never changed once written.
    Fragment then(Fragment next) const
    {
        auto joined = cast(string[]) code;
        if (joined.length == 0) joined = next.code;
        else joined ~= next.code;
        return Fragment(joined, next.operands, next.endBlock !is null ? next.endBlock : endBlock);
    }

    /// The same code, with another value of one scalar, or none for a statement.
    Fragment withValue(string newValue) const
    {
        return Fragment(cast(string[]) code, newValue is null ? null : [newValue], endBlock);
    }

    /// The same code, with another value.
    Fragment withOperands(const string[] newOperands) const
    {
        return Fragment(cast(string[]) code, newOperands, endBlock);
    }
}

/// How a value is laid out in memory: its scalars, which are its operands, held by an LLVM type
/// that is nothing, the one scalar, or a named struct. A part wider than `narrowest` scalars (a
/// field, a tuple's element, an option's or an error union's payload) is a struct of its own inside
/// it, so the part has an address and is copied whole; a narrower part's scalars are the struct's
/// own fields, so a type with no wide part is laid out as if it had no parts at all. Layouts are
/// made once for each LLVM type (`Generator.layoutOfParts`), so two are the same exactly when they
/// are one object.
private final class Layout
{
    /// The scalars, in order.
    const(string)[] scalars;
    /// `void`, the one scalar, or the struct holding them.
    string type;
    /// For each scalar, the indices after the first of the `getelementptr` reaching it from a
    /// pointer to the whole (`i32 2, i32 0`); none when the whole is one scalar.
    const(string)[] paths;
    /// Each part that is a struct of its own, at any depth.
    InnerLayout[] inner;

    this(const(string)[] scalars, string type, const(string)[] paths, InnerLayout[] inner)
    {
        this.scalars = scalars;
        this.type = type;
        this.paths = paths;
        this.inner = inner;
    }

    size_t width() const => scalars.length;
}

/// A part of a `Layout` that is a struct of its own: where its scalars start among the whole's, and
/// the indices after the first of the `getelementptr` reaching it.
private struct InnerLayout
{
    size_t offset;
    Layout layout;
    string path;
}

/// What a `Layout` is made of, in order: a scalar, or a part that is a struct of its own.
private struct LayoutPart
{
    string scalar;
    Layout layout;
}

/// Where each local of one function lives: a pointer for every local that is made of something,
/// which is a stack slot, or for a mutable param, its caller's. Locals whose lifetimes don't
/// overlap share a slot of their type, so a frame grows with how many values are live at once
/// rather than with how many locals there are: at -O0 LLVM gives every alloca its own memory, and
/// ignores lifetime markers.
private struct Slots
{
    string[const Local] pointers;
    /// The params that are their caller's place and aren't `mutable`, which nothing here writes.
    bool[const Local] borrowed;
    /// The slot each argument copied for a param passed by address is copied to, by the argument.
    string[const(Expr)*] temporaries;
    /// The `alloca` of each stack slot, for the top of the entry block.
    string[] allocas;
    /// What `keepAlive` keeps where each loop is left, by label, and which loops can be left: what
    /// `Lifetimes` found.
    const(Local)[][size_t] kept;
    bool[size_t] left;
    private Slot[] _slots;
    /// How many slots are named after each local name, so a reused name gets a slot of its own.
    private int[string] _named;

    private struct Slot
    {
        string pointer;
        string type;
        /// Where the last lifetime of a local in it ends.
        size_t free;
    }

    /// A stack slot of `type` for `local`, which is in use from `start` to `end`: one of the slots
    /// already made that is free by `start`, or a new one. Locals come in order of `start`.
    void allocate(const Local local, string type, size_t start, size_t end)
    {
        foreach (ref slot; _slots)
        {
            if (slot.type != type || slot.free >= start) continue;
            slot.free = end;
            pointers[local] = slot.pointer;
            return;
        }
        auto count = _named.require(local.name, 0);
        _named[local.name] = count + 1;
        auto pointer = count == 0 ? "%%%s.addr".format(local.name) : "%%%s.addr.%s".format(local.name, count);
        _slots ~= Slot(pointer, type, end);
        pointers[local] = pointer;
        allocas ~= "  %s = alloca %s".format(pointer, type);
    }

    /// `pointer`, which already points at a slot of `local`'s type, as where it lives.
    void bind(const Local local, string pointer)
    {
        pointers[local] = pointer;
    }

    /// Where `local` lives, or null for one made of nothing.
    string opIndex(const Local local) const
    {
        auto pointer = local in pointers;
        return pointer is null ? null : *pointer;
    }
}

/// When each local that gets a slot is in use, measured by a clock that ticks at the start and end
/// of every statement and loop, in the order the code is generated. A local's lifetime starts with
/// its `Let`, whose value may be written into the slot while it's worked out, and ends with the
/// statement that last names it, since an expression may read a local in place after evaluating
/// its other parts. A local named in a loop it was declared outside is in use until the loop ends,
/// since the next iteration can read it again.
private struct Lifetimes
{
    const(Local)[] locals;
    string[] types;
    size_t[] starts;
    size_t[] ends;
    private size_t[const Local] _index;
    private size_t _clock;
    /// The locals named in each statement being walked, innermost last.
    private size_t[][] _statements;
    private OpenLoop[] _loops;
    /// For each loop, by label, the locals declared before it that it names, which are what
    /// `keepAlive` keeps where it's left.
    size_t[][size_t] kept;
    /// The loops something leaves other than by an error: a `Break` to or past it, a `Continue`
    /// past it, or a `Return` in it.
    bool[size_t] left;
    /// The local standing for each argument that is copied to a slot of its own to be passed by
    /// address, by the argument.
    Local[const(Expr)*] temporaries;

    private struct OpenLoop
    {
        size_t label;
        size_t entry;
        size_t[] named;
    }

    /// `local`, which has a slot of `type`, starting now and lasting at least as long as the
    /// statement declaring it. A mutable param has no slot of its own and a null `type`: it's
    /// declared only so a loop that names it keeps it.
    void declare(const Local local, string type)
    {
        auto at = locals.length;
        _index[local] = at;
        locals ~= local;
        types ~= type;
        starts ~= _clock;
        ends ~= _clock;
        if (_statements.length > 0) _statements[$ - 1] ~= at;
    }

    /// A slot for `argument`, for a param of `type` laid out as `llvm`, which it's copied to. It is
    /// in use from now until `release`, once its call has returned.
    size_t temporary(const(Expr)* argument, Type type, string llvm)
    {
        assert(argument !in temporaries, "lowering puts each argument in one place in a function, which temporaries are keyed by");
        auto local = new Local(".arg", type);
        temporaries[argument] = local;
        _clock++;
        auto at = locals.length;
        _index[local] = at;
        locals ~= local;
        types ~= llvm;
        starts ~= _clock;
        ends ~= _clock;
        return at;
    }

    /// The temporaries `indices`, whose call has returned, no longer in use.
    void release(const size_t[] indices)
    {
        _clock++;
        foreach (i; indices) ends[i] = _clock;
    }

    /// A read or write of `local`. A local that wasn't declared (one made of nothing) is ignored.
    void use(const Local local)
    {
        auto at = local in _index;
        if (at is null) return;
        if (_statements.length == 0) ends[*at] = size_t.max;
        else _statements[$ - 1] ~= *at;
        if (_loops.length > 0) _loops[$ - 1].named ~= *at;
    }

    void beginStatement()
    {
        _clock++;
        _statements ~= null;
    }

    void endStatement()
    {
        import std.algorithm : max;

        _clock++;
        foreach (i; _statements[$ - 1]) ends[i] = max(ends[i], _clock);
        _statements.length--;
    }

    void beginLoop(size_t label)
    {
        _clock++;
        _loops ~= OpenLoop(label, _clock);
    }

    void endLoop()
    {
        import std.algorithm : canFind, max;

        _clock++;
        auto loop = _loops[$ - 1];
        _loops.length--;
        size_t[] outside;
        foreach (i; loop.named)
        {
            if (starts[i] >= loop.entry) continue;
            ends[i] = max(ends[i], _clock);
            if (_loops.length > 0) _loops[$ - 1].named ~= i;
            if (!outside.canFind(i)) outside ~= i;
        }
        kept[loop.label] = outside;
    }

    /// A `Break` to the loop `label` (`inclusive`) or a `Continue` of it, which leaves every loop
    /// inside it.
    void jump(size_t label, bool inclusive)
    {
        foreach_reverse (ref loop; _loops)
        {
            if (loop.label == label && !inclusive) return;
            left[loop.label] = true;
            if (loop.label == label) return;
        }
    }

    /// A `Return`, which leaves every loop.
    void leaveAll()
    {
        foreach (ref loop; _loops) left[loop.label] = true;
    }
}

/// The blocks a `Loop` jumps to: `head` starts its body again, and `end` leaves it.
private struct LoopTargets
{
    string head;
    string end;
}

/// What's unique within one function: the names it has handed out, and where each local lives.
/// A fresh one per function.
private final class FunctionState
{
    /// Where every local lives, fixed before any of the function's code is generated.
    const Slots slots;
    /// How the function's result is laid out in its slot, which `Return` needs.
    Layout returnLayout;
    /// The blocks of each loop being generated, by its label.
    LoopTargets[size_t] loops;
    /// The labels of the loops the code being generated is in, innermost last.
    size_t[] open;
    /// For a recursive function, its params, which are kept where it returns (`keptOnReturn`).
    const(Local)[] tailKept;
    /// The function's index in the program.
    size_t index;
    /// Whether the function starts again in place of a call of itself that it ends with (`emitAgain`).
    bool again;
    /// Whether the function has the runtime hand back a String or buffer, which comes through
    /// these two slots, allocated once at the top of the function.
    bool usesOutSlots;
    /// The `alloca` of the memory each C structure crossing at a native's call is put into or read
    /// out of, for the top of the entry block.
    string[] cImages;
    /// The `alloca` of each slot that `Slots` didn't plan, for the top of the entry block.
    string[] unplanned;
    /// Each check's block that goes to `panicBlock`, and the location and message it panics with.
    string[3][] panics;
    private int _nextTemp;
    private int _nextLabel;

    enum outData = "%.out.data";
    enum outLength = "%.out.length";
    enum outHeader = "%.out.header";
    /// Where a function returning several scalars keeps its result, which a tail function can be given by
    /// what called it, and the block that returns it.
    enum resultSlot = "%.result";
    enum returnBlock = ".return";
    /// Where a function that starts again does, once it has what it was given in its slots.
    enum againBlock = ".again";
    /// The block holding the function's one call of `silver_panic` for its checks.
    enum panicBlock = ".panic";

    this(Slots slots, Layout returnLayout)
    {
        this.slots = slots;
        this.returnLayout = returnLayout;
    }

    /// A fresh SSA name. Silver identifiers can't contain `.`, so names that start with one
    /// never clash with anything taken from source.
    string newTemp()
    {
        return "%%.t%s".format(_nextTemp++);
    }

    /// A fresh block name, which starts with `.` for the same reason.
    string newLabel(string hint)
    {
        return ".%s.%s".format(hint, _nextLabel++);
    }

    /// `text` as an instruction whose result goes in a new temp, or in `name` if given, which is
    /// the fragment's value.
    Fragment result(string text, string name = null)
    {
        if (name is null) name = newTemp();
        return Fragment.instruction(name ~ " = " ~ text, name);
    }

    /// Memory for the C structure `type`, aligned to at least 8 so each 8-byte piece can be loaded
    /// and stored as the convention's types. An image C reads from the caller is zeroed with
    /// `zeroCImage` each time it is filled.
    string newCImage(const CType type)
    {
        auto name = "%%.c%s".format(cImages.length);
        cImages ~= "  %s = alloca [%s x i8], align %s".format(name, type.size, type.alignment > 8 ? type.alignment : 8);
        return name;
    }

    /// A slot of `type` that nothing else uses.
    string newUnplanned(string type)
    {
        auto name = "%%.copy%s".format(unplanned.length);
        unplanned ~= "  %s = alloca %s".format(name, type);
        return name;
    }

    /// Zeroes `image` before a structure is packed into it, as the interpreter's fresh buffer is, so
    /// the padding C reads is zero on every call, though C may have changed the copy it was given
    /// the time before.
    Fragment zeroCImage(string image, const CType type)
    {
        return Fragment.instruction("store [%s x i8] zeroinitializer, ptr %s, align 1".format(type.size, image));
    }

    Fragment load(string type, string pointer)
    {
        return result("load %s, ptr %s".format(type, pointer));
    }

    /// `value` of `from` converted to `to` by the cast instruction `op`, e.g. `sext` or `trunc`.
    Fragment convert(string op, string from, string value, string to)
    {
        return result("%s %s %s to %s".format(op, from, value, to));
    }

    /// Element `index` of `aggregate`, a value of the struct type `type`.
    Fragment extract(string type, string aggregate, size_t index)
    {
        return result("extractvalue %s %s, %s".format(type, aggregate, index));
    }

    /// Calls `callee` with `arguments`, each already written with its type (`i64 %x`). The value
    /// is the result's temp, or null for a `void` function. `convention` is written before the
    /// return type when given, and `kind` before the instruction, as `musttail ` is.
    Fragment call(string returnType, string callee, const string[] arguments, string convention = null, string kind = null)
    {
        auto text = "%scall %s%s %s(%s)".format(kind, convention is null ? "" : convention ~ " ", returnType, callee,
            arguments.join(", "));
        return returnType == "void" ? Fragment.instruction(text) : result(text);
    }
}

/// The scalars of every String and array: where element zero is, a String's being its first byte, how
/// many elements, and the header of the buffer they're in, which has its count. One in no buffer, as
/// a literal's text, an array made of nothing and what's empty are, has `uncounted` there.
private immutable sliceScalars = ["ptr", "i64", "ptr"];
/// A header that is no buffer's. Its count is zero, which nothing raises or lowers, so it's read-only,
/// and since it's never one, what points to it is never written in place.
private enum uncounted = "@silver.uncounted";
private enum uncountedDefinition = "@silver.uncounted = internal constant { i64, i64, i64 } zeroinitializer";
/// The scalars of every function value: its function's descriptor, then the environment the code
/// takes after its params.
private immutable closureScalars = ["ptr", "ptr"];
/// A constant for each function used as a value: the code a closure calls, the String a function
/// value prints as, then its `captureEquality` and its `captureHash`, each or null. Two closures
/// are of one function when they point to one descriptor.
private immutable descriptorScalars = ["ptr", "ptr", "i64", "ptr", "ptr"];

private final class Generator
{
    private const Program _program;
    private const SourceMap _sources;
    private FunctionState _function;

    /// The runtime functions and intrinsics used, each declared once at the top of the module.
    private bool[string] _usedRuntime;
    private bool[string] _usedIntrinsics;
    /// The declaration of each C function a native binds, by its symbol.
    private string[string] _foreign;
    private string[] _globals;
    private string[string] _stringGlobals;
    private const(string)[][Type] _scalars;
    /// The thunk letting a function that isn't a lambda be called through a closure, by the
    /// function's index, once one has been asked for.
    private string[size_t] _thunks;
    private string[] _thunkDefinitions;
    /// The guard for `panics` calls, by the LLVM type their work returns.
    private string[string] _panicsGuards;
    /// The descriptor of each function used as a value, by the function's index.
    private string[size_t] _descriptors;
    /// Whether `@silver.function.equal` has been defined.
    private bool _functionEquality;
    /// Whether `@silver.function.hash` and `@silver.hash.mix` have been defined.
    private bool _functionHash, _hashMix;
    /// What each type holds by value and what through a pointer, as lowering and the interpreter see it.
    private ValueLayout _layout;
    /// Where a value of each type holds the headers of Strings and counted arrays, among its scalars.
    private CountedAt[][Type] _countedAt;
    /// The function raising the counts of a buffer's elements, by their type.
    private string[Type] _elementDups;
    /// The zeros a boxed `None` reads its payload from, by the payload's LLVM type.
    private string[string] _nones;
    /// The name of each struct type, by what it's made of, and their definitions.
    private string[immutable(string)[]] _structs;
    /// Each layout, by its LLVM type, and the layout of each type.
    private Layout[string] _layouts;
    private Layout[Type] _typeLayouts;
    private string[] _structDefinitions;
    private bool[Type] _scalarsPending;
    /// The tail functions, and the types of function values that are all called as tail functions are
    /// (`planTails`), each as `signatureOf` writes it.
    private bool[size_t] _tails;
    private bool[string] _tailSignatures;
    /// The functions with a `TailCall` of themselves, which start again in its place (`emitAgain`).
    private bool[size_t] _loops;
    /// The global each layout of arguments goes through to a tail function, by its LLVM type.
    private string[string] _areas;
    /// The functions on a cycle of calls (`recursiveFunctions`), and their LLVM names.
    private bool[size_t] _recursive;
    private bool[string] _recursiveNames;
    /// The fields of each struct type, by its name, for `frameBound`.
    private const(string)[][string] _structFields;

    this(const ref Program program, const SourceMap sources)
    {
        _program = program;
        _sources = sources;
        _layout = new ValueLayout(program);
    }

    string emitProgram()
    {
        planTails();
        _recursive = recursiveFunctions();
        foreach (index; _recursive.byKey) _recursiveNames[mangled(index)] = true;
        // Which functions check the stack depends on their frames, which the emitted code decides.
        EmittedFunction[] emitted;
        foreach (i, ref func; _program.functions) emitted ~= emitFunction(i, func);
        auto checked = checkedFunctions(callGraph(emitted.map!(f => f.frame).array));
        // The checks are made outside any function's emission, so none of their state.
        _function = new FunctionState(Slots.init, null);
        string[] functions;
        foreach (i, ref func; _program.functions)
        {
            functions ~= emitted[i].text(checked[i] ? emitStackCheck(func.body.span) : Fragment.init);
        }
        auto entry = emitEntry();
        // After the functions and the entry, so every runtime call and string literal has been seen.
        return _structDefinitions.map!(s => s ~ "\n").join ~ emitDeclares() ~ functionAttributes
            ~ _globals.map!(s => s ~ "\n").join ~ "\n"
            ~ functions.join("\n") ~ "\n"
            ~ _thunkDefinitions.join("\n") ~ "\n" ~ entry;
    }

    /// On every Silver function. Nothing unwinds through one: a panic exits, or in a test jumps,
    /// and the runtime's functions are `nothrow`. The unwind tables stay, for a debugger and for
    /// a D `Error` leaving the runtime, which `nothrow` doesn't rule out.
    private enum functionAttributes = "attributes #0 = { nounwind uwtable }\n"
        // `keepAlive`'s asm for values in registers, and `keepInMemory`'s for values in memory.
        ~ "attributes #1 = { nounwind willreturn memory(inaccessiblemem: readwrite) }\n"
        ~ "attributes #2 = { nounwind willreturn memory(argmem: read, inaccessiblemem: readwrite) }\n";

    /// `silver_main`, which the runtime calls once druntime has started, and the C `main` that starts it.
    private string emitEntry()
    {
        auto main = _program.entryPoint == size_t.max ? emitTestEntry()
            : "define void @silver_main() #0 {\n.entry:\n  call %svoid %s()\n  ret void\n}\n".format(
                _program.entryPoint in _tails ? "tailcc " : "", mangled(_program.entryPoint));
        return main ~ "\ndeclare i32 @silver_start(i32, ptr)\n\n"
            ~ "define i32 @main(i32 %argc, ptr %argv) #0 {\n.entry:\n"
            ~ "  %status = call i32 @silver_start(i32 %argc, ptr %argv)\n  ret i32 %status\n}\n";
    }

    /// `silver_main` for running the tests: each runs through a guard, which a panic in it or `?`
    /// on `None` jumps back to, using LLVM's own setjmp and longjmp. Those only save and restore the
    /// frame, stack and resume address, and unwind nothing, which suits frames with no unwind
    /// information. The guard is the setjmp's own function, so it's live while the test runs.
    private string emitTestEntry()
    {
        foreach (declaration; ["declare ptr @llvm.frameaddress.p0(i32 immarg)", "declare ptr @llvm.stacksave.p0()",
            "declare i32 @llvm.eh.sjlj.setjmp(ptr)", "declare void @llvm.eh.sjlj.longjmp(ptr)"])
        {
            useIntrinsic(declaration);
        }
        foreach (name; ["silver_test_start", "silver_test_begin", "silver_test_end"]) _usedRuntime[name] = true;

        auto text = "@silver.test.jump = internal global [5 x ptr] zeroinitializer\n\n"
            ~ "define private void @silver.test.escape() #0 noinline {\n.entry:\n"
            ~ "  call void @llvm.eh.sjlj.longjmp(ptr @silver.test.jump)\n  unreachable\n}\n\n"
            // No tail calls: a sibling call would free the frame the setjmp buffer points into
            // before the test runs, so a test that panics would jump into a frame that's gone. That
            // holds for the calls of a test inlined here too, which keep their own `tail` markers.
            ~ "define private void @silver.test.guard(ptr %test) #0 noinline \"disable-tail-calls\"=\"true\" {\n.entry:\n"
            ~ "  %frame = call ptr @llvm.frameaddress.p0(i32 0)\n"
            ~ "  store ptr %frame, ptr @silver.test.jump\n"
            ~ "  %stack = call ptr @llvm.stacksave.p0()\n"
            ~ "  %slot = getelementptr [5 x ptr], ptr @silver.test.jump, i64 0, i64 2\n"
            ~ "  store ptr %stack, ptr %slot\n"
            ~ "  %jumped = call i32 @llvm.eh.sjlj.setjmp(ptr @silver.test.jump)\n"
            ~ "  %fresh = icmp eq i32 %jumped, 0\n"
            ~ "  br i1 %fresh, label %run, label %done\nrun:\n  notail call void %test()\n  br label %done\ndone:\n  ret void\n}\n\n"
            ~ "define void @silver_main() #0 {\n.entry:\n  call void @silver_test_start(ptr @silver.test.escape)\n";
        string adapters;
        foreach (i, test; _program.tests)
        {
            auto code = mangled(test.function_);
            if (test.function_ in _tails)
            {
                // The guard calls every test alike.
                auto adapter = "@silver.test.%s".format(i);
                adapters ~= "define private void %s() #0 {\n.entry:\n  call tailcc void %s()\n  ret void\n}\n\n".format(adapter, code);
                code = adapter;
            }
            text ~= ("  %%begin.%1$s = call i1 @silver_test_begin(i64 %1$s)\n"
                ~ "  br i1 %%begin.%1$s, label %%run.%1$s, label %%next.%1$s\nrun.%1$s:\n"
                ~ "  call void @silver.test.guard(ptr %2$s)\n  call void @silver_test_end()\n"
                ~ "  br label %%next.%1$s\nnext.%1$s:\n").format(i, code);
        }
        return adapters ~ text ~ "  ret void\n}\n";
    }

    private string emitDeclares()
    {
        string text;
        foreach (name; _usedRuntime.byKey)
        {
            auto f = runtime[name];
            text ~= "declare %s%s @%s(%s) nounwind %s\n".format(f.returnAttributes, f.returnType, name, f.params.join(", "),
                f.attributes);
        }
        foreach (line; _foreign.byValue)
        {
            text ~= line ~ "\n";
        }
        foreach (line; _usedIntrinsics.byKey)
        {
            text ~= line ~ "\n";
        }
        return text;
    }

    /// A function's IR, waiting to learn whether it checks the stack.
    private static struct EmittedFunction
    {
        /// The `define` line.
        string head;
        /// The entry block's allocas.
        string[] allocas;
        /// The body, from the `.entry` label.
        string[] body;
        /// A bound on its frame at -O0 (`frameBound`).
        size_t frame;

        /// The function's text, with `check` made first. The allocas stay in the first block, as
        /// LLVM wants, which is then the check's, and the check goes on to `.entry`.
        string text(Fragment check) const
        {
            auto lines = check.code.length == 0 ? body[0 .. 1] ~ allocas ~ body[1 .. $]
                : ".stack:" ~ allocas ~ check.code ~ body;
            return "%s\n%-(%s\n%)\n}\n".format(head, lines);
        }
    }

    private EmittedFunction emitFunction(size_t index, const Function func)
    {
        auto span = func.body.span;
        auto returnType = resultTypeOf(func.returnType, span);
        auto severalScalars = isStruct(returnType);
        auto tail = (index in _tails) !is null;
        auto startsAgain = endsWithItself(index, func);
        _function = new FunctionState(planSlots(index, func, startsAgain), layoutOf(func.returnType, span));
        _function.index = index;
        _function.again = startsAgain;

        string[] params;
        Fragment receive;
        // Where each param's arguments are: LLVM parameters, or what a tail function has read from its area.
        const(string)[][] given;
        foreach (param; func.params) given ~= incoming(param, paramTypes(param, span).length);
        if (tail)
        {
            auto passing = passingOf(func);
            receive = receiveTail(passing, func, given, params);
            if (passing.resultInPlace) returnType = "void";
        }
        foreach (at, param; func.params)
        {
            auto passed = paramTypes(param, span);
            auto names = given[at];
            if (!param.mutable && isPassedByAddress(param.type, span))
            {
                // A tail function has copied it out of the area already.
                if (tail) continue;
                params ~= "ptr noalias nocapture nonnull readonly " ~ names[0];
                // A param passed by address is read in its caller's place, which nothing writes until
                // the call returns, and copied out wherever it's kept, unless it's given another value here.
                if (param in _function.slots.borrowed) continue;
                receive = receive.then(move(layoutOf(param.type, span), _function.slots[param], names[0]));
                continue;
            }
            if (!tail) foreach (i, type; passed) params ~= type ~ " " ~ names[i];
            // A mutable param's slot is its caller's, which it was passed.
            if (!param.mutable) receive = receive.then(storeScalars(layoutOf(param.type, span), _function.slots[param], 0, names));
        }
        if (func.origin == FunctionOrigin.lambda)
        {
            if (!tail) params ~= "ptr %.env";
            receive = receive.then(receiveCaptures(func));
        }
        if (startsAgain)
        {
            receive = receive.then(Fragment.jump(FunctionState.againBlock)).then(Fragment.label(FunctionState.againBlock));
        }

        if (index in _recursive) _function.tailKept = func.params;
        auto body = severalScalars
            ? emitInto(func.body, _function.returnLayout, FunctionState.resultSlot, true)
            : emitTail(func.body);
        auto whole = Fragment.label(".entry")
            .then(receive)
            .then(body)
            .then(emitEnding(body.operands, func.body.type == _program.types.never, returnType))
            .then(emitPanicBlock());

        // The allocas go right after the entry label.
        auto allocas = _function.slots.allocas.dup;
        if (isStruct(returnType)) allocas ~= "  %s = alloca %s".format(FunctionState.resultSlot, _function.returnLayout.type);
        if (_function.usesOutSlots)
        {
            allocas ~= ["  %s = alloca ptr".format(FunctionState.outData), "  %s = alloca i64".format(FunctionState.outLength),
                "  %s = alloca ptr".format(FunctionState.outHeader)];
        }
        allocas ~= _function.cImages ~ _function.unplanned;
        // Only `silver_main` is called from outside the module.
        auto linkage = func.origin == FunctionOrigin.declared ? "internal " : "private ";
        auto head = "define %s%s%s %s(%s) #0 {".format(linkage, tail ? "tailcc " : "", returnType, mangled(index), params.join(", "));
        auto code = whole.code.dup;
        // The check's own values and its call of `silver_panic`, which every function is allowed.
        auto frame = frameBound(allocas ~ code, params.length, _structFields) + checkFrame;
        return EmittedFunction(head, allocas, code, frame);
    }

    /// What the stack check adds to a frame by `frameBound`: three values, and a call with two
    /// arguments, which no smaller call's area hides.
    private enum checkFrame = 3 * 8 + 48;

    /// How the function ends, `operands` being its body's value. LLVM returns one value, so several
    /// scalars go back as a struct, which the caller takes apart at once. The body and every
    /// `Return` have written them to the result slot, and the struct is built from it in one block,
    /// so that a caller the function is inlined into gets each scalar and not a phi of structs. A tail
    /// function given a place for a wide result, whose `returnType` is then `void`, has left it there.
    private Fragment emitEnding(const string[] operands, bool neverEnds, string returnType)
    {
        auto layout = _function.returnLayout;
        auto scalars = layout.scalars;
        if (!isStruct(structOf(scalars)))
        {
            return neverEnds ? Fragment.unreachable() : Fragment.ret(returnType, operands.length == 0 ? null : operands[0]);
        }
        auto last = neverEnds ? Fragment.unreachable() : Fragment.jump(FunctionState.returnBlock);
        if (!isStruct(returnType)) return last.then(Fragment.label(FunctionState.returnBlock)).then(Fragment.ret("void", null));
        auto built = Fragment.constant("undef");
        foreach (i, scalar; scalars)
        {
            auto field = scalarPointer(layout, FunctionState.resultSlot, i);
            auto held = _function.load(stored(scalar), field.value);
            built = built.then(field).then(held)
                .then(_function.result("insertvalue %s %s, %s %s, %s".format(returnType, built.value, stored(scalar), held.value, i)));
        }
        return last.then(Fragment.label(FunctionState.returnBlock)).then(built).then(Fragment.ret(returnType, built.value));
    }

    /// The LLVM type holding `members`, each a scalar or a struct: nothing, the one member, or a
    /// struct of them in order. A struct is how a value is laid out in memory and returned, and
    /// nothing else: LLVM's passes don't see through a struct that is an operand, so every other
    /// value is its scalars. Each struct is defined once and used by name, or every instruction that
    /// reaches into a wide one would spell out all of it. An `i1` is an `i8` in one: copying a
    /// struct moves bytes, and LLVM keeps a slot in memory when it's written as a bit and copied as
    /// a byte.
    private string structOf(const string[] members)
    {
        if (members.length == 0) return "void";
        if (members.length == 1) return members[0];
        if (auto known = cast(immutable(string)[]) members in _structs) return *known;
        auto name = "%%T.%s".format(_structs.length);
        _structs[members.idup] = name;
        _structFields[name] = members.map!(s => stored(s)).array;
        _structDefinitions ~= "%s = type { %-(%s, %) }".format(name, members.map!(s => stored(s)));
        return name;
    }

    /// The type a scalar has as a struct's field.
    private static string stored(string scalar)
    {
        return scalar == "i1" ? "i8" : scalar;
    }

    /// The scalar `field` holds, a struct's field of the type `scalar` is stored as.
    private Fragment fromStored(string scalar, string field)
    {
        return scalar == "i1" ? _function.convert("trunc", "i8", field, "i1") : Fragment.constant(field);
    }

    /// `operand`, a `scalar`, as a struct's field holds it.
    private Fragment toStored(string scalar, string operand)
    {
        if (scalar != "i1") return Fragment.constant(operand);
        if (operand == "true") return Fragment.constant("1");
        if (operand == "false") return Fragment.constant("0");
        if (operand == "undef") return Fragment.constant("undef");
        return _function.convert("zext", "i1", operand, "i8");
    }

    private static bool isStruct(string type)
    {
        import std.algorithm : startsWith;

        return type.startsWith("%T.");
    }

    /// How a value of `type` is laid out in memory.
    private Layout layoutOf(Type type, Span span)
    {
        if (auto known = type in _typeLayouts) return *known;
        auto scalars = scalarsOf(type, span);
        auto types = _program.types;
        LayoutPart[] parts;
        if (types.isOption(type))
        {
            parts = LayoutPart("i1") ~ partsOf(types.optionInner(type), span);
        }
        else if (types.isErrorUnion(type))
        {
            parts = LayoutPart("i1") ~ partsOf(types.successOf(type), span) ~ partsOf(types.errorOf(type), span);
        }
        else if (types.isTuple(type) || type in _program.recordFields)
        {
            foreach (i, field; fieldTypes(type)) parts ~= isBoxedField(type, i) ? [LayoutPart("ptr")] : partsOf(field, span);
        }
        else
        {
            foreach (scalar; scalars) parts ~= LayoutPart(scalar);
        }
        auto layout = layoutOfParts(parts);
        assert(layout.scalars == scalars, "a type's layout holds its scalars in order");
        _typeLayouts[type] = layout;
        return layout;
    }

    /// What a value of `type` is as a part of another's layout: a struct of its own when it's
    /// wider than `narrowest`, and otherwise its scalars.
    private LayoutPart[] partsOf(Type type, Span span)
    {
        auto layout = layoutOf(type, span);
        if (layout.width > narrowest) return [LayoutPart(null, layout)];
        // A narrow layout has no struct of its own inside it, since any would be wider.
        return layout.scalars.map!(scalar => LayoutPart(scalar)).array;
    }

    /// The layout of `scalars`, none of them a struct of its own.
    private Layout flatLayout(const string[] scalars)
    {
        return layoutOfParts(scalars.map!(scalar => LayoutPart(scalar)).array);
    }

    /// The layout made of `parts`. A value around one part that is a struct of its own is laid out
    /// as that part, so a record around one value is still laid out as that value.
    private Layout layoutOfParts(const LayoutPart[] parts)
    {
        if (parts.length == 1 && parts[0].layout !is null) return cast(Layout) parts[0].layout;
        string[] members;
        foreach (part; parts) members ~= part.layout is null ? part.scalar : part.layout.type;
        auto type = structOf(members);
        if (auto known = type in _layouts) return *known;

        const(string)[] scalars;
        const(string)[] paths;
        InnerLayout[] inner;
        foreach (i, part; parts)
        {
            if (part.layout is null)
            {
                scalars ~= part.scalar;
                paths ~= parts.length == 1 ? null : "i32 %s".format(i);
                continue;
            }
            auto at = scalars.length;
            auto nested = cast(Layout) part.layout;
            auto path = "i32 %s".format(i);
            scalars ~= nested.scalars;
            paths ~= nested.paths.map!(p => path ~ ", " ~ p).array;
            inner ~= InnerLayout(at, nested, path);
            foreach (deeper; nested.inner) inner ~= InnerLayout(at + deeper.offset, deeper.layout, path ~ ", " ~ deeper.path);
        }
        auto layout = new Layout(scalars, type, paths, inner);
        _layouts[type] = layout;
        return layout;
    }

    /// The address of scalar `at` of the value `pointer` points to, which is laid out as `layout`.
    private Fragment scalarPointer(Layout layout, string pointer, size_t at)
    {
        if (layout.width == 1) return Fragment.constant(pointer);
        return _function.result("getelementptr %s, ptr %s, i32 0, %s".format(layout.type, pointer, layout.paths[at]));
    }

    /// The address of the value at `place`, once its code has run, when that value is laid out as
    /// `part` and is a struct of its own, which only a value wider than `narrowest` can be: it is
    /// then copied whole rather than a scalar at a time. When it isn't, the fragment has no value
    /// and no code.
    private Fragment addressOf(Place place, Layout part)
    {
        if (part.width <= narrowest) return Fragment.init;
        assert(place.count == part.width, "a place holds as many scalars as its layout");
        if (place.offset == 0 && place.layout is part) return Fragment.constant(place.pointer);
        foreach (inner; place.layout.inner)
        {
            if (inner.offset != place.offset || inner.layout !is part) continue;
            return _function.result("getelementptr %s, ptr %s, i32 0, %s".format(place.layout.type, place.pointer, inner.path));
        }
        return Fragment.init;
    }

    /// The `count` scalars from `offset` on of the value `pointer` points to, which is laid out as
    /// `layout`.
    private Fragment loadScalars(Layout layout, string pointer, size_t offset, size_t count)
    {
        if (count == 0) return Fragment.init;
        if (layout.width == 1) return _function.load(layout.scalars[0], pointer);
        Fragment code;
        string[] operands;
        foreach (at; offset .. offset + count)
        {
            auto field = scalarPointer(layout, pointer, at);
            auto held = _function.load(stored(layout.scalars[at]), field.value);
            auto value = fromStored(layout.scalars[at], held.value);
            code = code.then(field).then(held).then(value);
            operands ~= value.value;
        }
        return code.withOperands(operands);
    }

    /// Writes `operands` from `offset` on of the value `pointer` points to, which is laid out as
    /// `layout`.
    private Fragment storeScalars(Layout layout, string pointer, size_t offset, const string[] operands)
    {
        if (operands.length == 0) return Fragment.init;
        if (layout.width == 1) return Fragment.store(layout.scalars[0], operands[0], pointer);
        Fragment code;
        foreach (i, operand; operands)
        {
            auto scalar = layout.scalars[offset + i];
            auto field = scalarPointer(layout, pointer, offset + i);
            auto held = toStored(scalar, operand);
            code = code.then(field).then(held).then(Fragment.store(stored(scalar), held.value, field.value));
        }
        return code.withValue(null);
    }

    /// Copies a whole value laid out as `layout` from `source` to `target`, both in memory. A wide
    /// one never becomes operands, so it costs one instruction. A narrow one is moved a scalar at a
    /// time: unoptimized, `memcpy` is a call, since its size isn't a literal here.
    private Fragment move(Layout layout, string target, string source)
    {
        if (layout.width <= narrowest)
        {
            auto value = loadScalars(layout, source, 0, layout.width);
            return value.then(storeScalars(layout, target, 0, value.operands));
        }
        useIntrinsic(memcpyDeclaration);
        return Fragment.instruction("call void @llvm.memcpy.p0.p0.i64(ptr %s, ptr %s, i64 %s, i1 false)".format(
            target, source, elementSizeOf(layout.type)));
    }

    private enum memcpyDeclaration = "declare void @llvm.memcpy.p0.p0.i64(ptr, ptr, i64, i1 immarg)";

    /// A value on its way to memory, once `code` has run: still where it was, at `pointer`, or in
    /// `operands`.
    private struct Source
    {
        Fragment code;
        string pointer;
        const(string)[] operands;
    }

    /// Evaluates `e`, whose value is laid out as `layout`, for `write` to put somewhere. A value that
    /// is already in memory stays there until then, so nothing that assigns a local may run in
    /// between.
    private Source sourceOf(const Expr e, Layout layout)
    {
        return e.kind.match!(
            (const Block block) {
                if (block.result is null) return sourceOfValue(e, layout);
                Fragment statements;
                foreach (statement; block.statements) statements = statements.then(emitStmt(statement));
                auto result = sourceOf(*block.result, layout);
                return Source(statements.then(result.code), result.pointer, result.operands);
            },
            (const Dup dup) {
                auto held = sourceOf(*dup.value, layout);
                if (e.type == _program.types.never) return held;
                auto counted = held.pointer is null
                    ? countOperands(1, e.type, operandsOf(*dup.value, held.operands, layout.width), e.span)
                    : countStored(1, e.type, layout, held.pointer, 0, e.span);
                return Source(held.code.then(counted).withValue(null), held.pointer, held.operands);
            },
            _ => sourceOfValue(e, layout),
        );
    }

    private Source sourceOfValue(const Expr e, Layout layout)
    {
        auto place = placeOf(e);
        if (place.pointer is null)
        {
            auto value = emitExpr(e);
            return Source(value, null, value.operands);
        }
        auto whole = addressOf(place, layout);
        if (whole.value !is null) return Source(place.code.then(whole).withValue(null), whole.value);
        auto value = read(place);
        return Source(value, null, value.operands);
    }

    private Fragment write(Source source, Layout layout, string pointer)
    {
        if (source.pointer !is null) return move(layout, pointer, source.pointer);
        // A `Never` has no operands, and what follows it is never reached.
        if (source.operands.length == 0) return Fragment.init;
        return storeScalars(layout, pointer, 0, source.operands);
    }

    /// Evaluates `e` and writes its value, which is laid out as `layout`, to `pointer`, which nothing
    /// `e` runs can read: a new local's slot, or memory that has just been allocated. So a record
    /// with a field replaced is copied there whole and the field written over it, a record with a
    /// field that is a struct of its own has each field written in its place, and each arm of an
    /// `If` writes its own value there.
    private Fragment emitInto(const Expr e, Layout layout, string pointer, bool tail = false)
    {
        import std.range : iota;

        Fragment leaf(Fragment code) => tail ? keepingOnReturn(e, code) : code;

        Fragment whole()
        {
            auto source = sourceOf(e, layout);
            return leaf(source.code.then(write(source, layout, pointer)));
        }

        if (tail && _function.again && callsItself(_function.index, e)) return emitAgain(e).withValue(null);

        // A tail function that leaves a wide result where it's told can leave it right here. What a tail
        // function keeps where it returns is kept before a call it ends with, as `emitTail` does, not after.
        Fragment called(bool callsTail, scope Callee delegate() calleeOf)
        {
            auto inPlace = callsTail && isResultInPlace(e.type, e.span);
            if (!inPlace && _function.index !in _tails) return whole();
            auto callee = calleeOf();
            if (!inPlace)
            {
                auto value = emitCall(e, callee, tail);
                return value.then(write(Source(Fragment.init, null, value.operands), layout, pointer)).withValue(null);
            }
            auto arguments = emitArguments(callee.args, callee.signature, e.span);
            auto kept = tail ? keptOnReturn(e.span) : Fragment.init;
            return callee.code.then(arguments.code).then(kept)
                .then(callTail(callee, arguments.operands, pointer, e.span)).withValue(null);
        }

        return e.kind.match!(
            (const Call call) => called((call.target in _tails) !is null, () => calleeOf(call)),
            (const CallClosure call) =>
                called(isTailSignature(signatureOf(call.callee.type), call.callee.span), () => calleeOf(call)),
            (const Update update) {
                if (layout.width == 1) return whole();
                auto object = emitInto(*update.object, layout, pointer);
                return leaf(object.then(emitField(e.type, update.index, *update.value, layout, pointer, e.span)));
            },
            (const Construct construct) {
                auto fields = fieldTypes(e.type);
                // A record around one value is laid out as that value is.
                if (fields.count!(f => !isEmpty(f)) == 1 && !iota(fields.length).any!(i => isBoxedField(e.type, i)))
                {
                    Fragment code;
                    foreach (i, ref field; construct.fields)
                    {
                        code = code.then(isEmpty(fields[i]) ? emitExpr(field).withValue(null) : emitInto(field, layout, pointer));
                    }
                    return leaf(code);
                }
                if (layout.inner.length == 0) return whole();
                Fragment code;
                foreach (i, ref field; construct.fields) code = code.then(emitField(e.type, i, field, layout, pointer, e.span));
                return leaf(code);
            },
            (const Inject inject) {
                auto types = _program.types;
                auto type = e.type;
                if (inject.payload is null || !(isOption(type) || isErrorUnion(type))) return whole();
                auto held = isOption(type) ? types.optionInner(type) : inject.member == 1 ? types.successOf(type) : types.errorOf(type);
                auto part = layoutOf(held, e.span);
                auto offset = heldAt(type, inject.member, e.span);
                auto inside = addressOf(Place(Fragment.init, pointer, layout, offset, part.width), part);
                if (inside.value is null) return whole();
                auto code = storeScalars(layout, pointer, 0, [inject.member == 1 ? "true" : "false"])
                    .then(inside).then(emitInto(*inject.payload, part, inside.value));
                if (isErrorUnion(type))
                {
                    // The side it isn't is zero, as it is when the union is its scalars.
                    auto other = scalarsOf(inject.member == 1 ? types.errorOf(type) : types.successOf(type), e.span);
                    code = code.then(storeScalars(layout, pointer, heldAt(type, 1 - inject.member, e.span), zeros(other)));
                }
                return leaf(code.withValue(null));
            },
            (const Block block) {
                if (block.result is null) return whole();
                Fragment statements;
                foreach (statement; block.statements) statements = statements.then(emitStmt(statement));
                return statements.then(emitInto(*block.result, layout, pointer, tail));
            },
            (const If if_) {
                auto condition = emitExpr(*if_.condition);
                auto thenLabel = _function.newLabel("then");
                auto elseLabel = _function.newLabel("else");
                auto mergeLabel = _function.newLabel("merge");
                return condition
                    .then(Fragment.branch(condition.value, thenLabel, elseLabel))
                    .then(Fragment.label(thenLabel)).then(emitInto(*if_.trueBody, layout, pointer, tail)).then(Fragment.jump(mergeLabel))
                    .then(Fragment.label(elseLabel)).then(emitInto(*if_.falseBody, layout, pointer, tail)).then(Fragment.jump(mergeLabel))
                    .then(Fragment.label(mergeLabel));
            },
            _ => whole(),
        );
    }

    /// Evaluates `e` and writes it as field `index` of the record of `type` that `pointer` points
    /// to, which is laid out as `layout` and which nothing `e` runs can read. A field that is a
    /// struct of its own is written in its place, so one already in memory is copied there whole.
    private Fragment emitField(Type type, size_t index, const Expr e, Layout layout, string pointer, Span span)
    {
        auto at = storedAt(type, index, span);
        if (!isBoxedField(type, index))
        {
            auto field = layoutOf(fieldTypes(type)[index], span);
            auto inside = addressOf(Place(Fragment.init, pointer, layout, at.offset, field.width), field);
            if (inside.value !is null) return inside.then(emitInto(e, field, inside.value)).withValue(null);
        }
        auto held = emitHeld(type, index, e, span);
        if (at.count == 0) return held.withValue(null);
        return held.then(storeScalars(layout, pointer, at.offset, held.operands));
    }

    /// A value of `scalars` that is `first` when control comes from the block `firstBlock`, and
    /// `second` from `secondBlock`.
    private Fragment merge(const string[] scalars, const string[] first, string firstBlock, const string[] second,
        string secondBlock)
    {
        Fragment code;
        string[] operands;
        foreach (i, scalar; scalars)
        {
            auto phi = _function.result("phi %s [ %s, %%%s ], [ %s, %%%s ]".format(scalar, first[i], firstBlock,
                second[i], secondBlock));
            code = code.then(phi);
            operands ~= phi.value;
        }
        return code.withOperands(operands);
    }

    /// A zero for each of `scalars`.
    private static string[] zeros(const string[] scalars)
    {
        return scalars.map!(s => s == "ptr" ? "null" : s == "double" || s == "float" ? "0.0" : s == "i1" ? "false" : "0").array;
    }

    /// The LLVM parameters that receive `param`, which is passed as `count` arguments.
    private static string[] incoming(const Local param, size_t count)
    {
        import std.range : iota;

        if (count == 1) return ["%" ~ param.name];
        return iota(count).map!(i => "%%%s.%s".format(param.name, i)).array;
    }

    /// What a closure's environment points to: each capture that is made of something, in order,
    /// laid out as it is in a slot, so that one is copied to the other whole.
    private const(string)[] environmentFields(const Function func)
    {
        const(string)[] fields;
        foreach (capture; func.captures)
        {
            auto type = llvmType(capture.type, func.body.span);
            if (type != "void") fields ~= type;
        }
        return fields;
    }

    /// Where field `index` is in the environment `pointer` points to, which holds `fields`.
    private Fragment environmentField(const string[] fields, string pointer, size_t index)
    {
        return fields.length == 1 ? Fragment.constant(pointer) : fieldPointer(structOf(fields), pointer, index);
    }

    /// A lambda's captures, copied from its environment into their slots.
    private Fragment receiveCaptures(const Function func)
    {
        auto fields = environmentFields(func);
        Fragment code;
        size_t at = 0;
        foreach (capture; func.captures)
        {
            auto layout = layoutOf(capture.type, func.body.span);
            if (layout.width == 0) continue;
            auto held = environmentField(fields, "%.env", at++);
            code = code.then(held).then(move(layout, _function.slots[capture], held.value));
        }
        return code.withValue(null);
    }

    /// Where every local of `func` lives. Slots are allocated in the order lifetimes start, so a
    /// reused name is numbered as its `Let` is met, and a `Let`'s comes before those in its value. A param
    /// passed by address stays in its caller's place, except where the function starts again with another
    /// value for it (`startsAgain`), or nothing of its caller's is left.
    private Slots planSlots(size_t index, const Function func, bool startsAgain)
    {
        Slots slots;
        Lifetimes lifetimes;
        auto replaced = new bool[func.params.length];
        if (index in _tails) replaced[] = true;
        else if (startsAgain)
        {
            eachAgain(index, func, (const Expr[] args) {
                foreach (i, ref arg; args)
                {
                    if (!arg.kind.match!((const LocalRef use) => use.local is func.params[i], _ => false)) replaced[i] = true;
                }
            });
        }
        foreach (i, param; func.params)
        {
            auto passed = paramTypes(param, func.body.span);
            if (passed.length == 0) continue;
            auto lent = !param.mutable && !replaced[i] && isPassedByAddress(param.type, func.body.span);
            if (lent) slots.borrowed[param] = true;
            if (param.mutable || lent) slots.bind(param, incoming(param, 1)[0]);
            lifetimes.declare(param, param.mutable || lent ? null : llvmType(param.type, func.body.span));
        }
        foreach (capture; func.captures)
        {
            auto type = llvmType(capture.type, func.body.span);
            if (type != "void") lifetimes.declare(capture, type);
        }
        trace(lifetimes, func.body);
        foreach (i, local; lifetimes.locals)
        {
            if (lifetimes.types[i] !is null) slots.allocate(local, lifetimes.types[i], lifetimes.starts[i], lifetimes.ends[i]);
        }
        foreach (argument, local; lifetimes.temporaries) slots.temporaries[argument] = slots[local];
        foreach (label, indices; lifetimes.kept) slots.kept[label] = indices.map!(i => lifetimes.locals[i]).array;
        slots.left = lifetimes.left;
        return slots;
    }

    /// Every node is listed, so a new kind of Core node can't be skipped by accident.
    private void trace(ref Lifetimes lifetimes, const Expr e)
    {
        void all(const Expr[] exprs)
        {
            foreach (ref expr; exprs) trace(lifetimes, expr);
        }

        e.kind.match!(
            (const UnitLit _) {},
            (const BoolLit _) {},
            (const IntLit _) {},
            (const FloatLit _) {},
            (const StringLit _) {},
            (const LocalRef use) => lifetimes.use(use.local),
            (const Break jump) => lifetimes.jump(jump.label, true),
            (const Continue jump) => lifetimes.jump(jump.label, false),
            (const Call call) {
                auto params = _program.functions[call.target].params;
                traceArguments(lifetimes, call.args, params.map!(p => p.type).array, params.map!(p => p.mutable).array, e.span);
            },
            (const CallClosure call) {
                trace(lifetimes, *call.callee);
                auto signature = functionData(call.callee.type);
                bool[] mutables;
                foreach (i; 0 .. signature.params.length) mutables ~= signature.isMutable(i);
                traceArguments(lifetimes, call.args, signature.params, mutables, e.span);
            },
            (const MakeClosure closure) => all(closure.captures),
            (const ForeignCall call) => all(call.args),
            (const IntrinsicCall call) => all(call.args),
            (const Prim prim) => all(prim.args),
            (const Convert convert) => trace(lifetimes, *convert.value),
            (const If if_) {
                trace(lifetimes, *if_.condition);
                trace(lifetimes, *if_.trueBody);
                trace(lifetimes, *if_.falseBody);
            },
            (const Block block) {
                foreach (ref statement; block.statements) trace(lifetimes, statement);
                if (block.result !is null) trace(lifetimes, *block.result);
            },
            (const Loop loop) {
                lifetimes.beginLoop(loop.label);
                trace(lifetimes, *loop.body);
                lifetimes.endLoop();
            },
            (const Return return_) {
                lifetimes.leaveAll();
                trace(lifetimes, *return_.value);
            },
            (const TailCall tail) {
                lifetimes.leaveAll();
                trace(lifetimes, *tail.call);
            },
            (const Construct construct) => all(construct.fields),
            (const Field field) => trace(lifetimes, *field.object),
            (const Update update) {
                trace(lifetimes, *update.object);
                trace(lifetimes, *update.value);
            },
            (const Inject inject) {
                if (inject.payload !is null) trace(lifetimes, *inject.payload);
            },
            (const IsMember test) => trace(lifetimes, *test.subject),
            (const Payload payload) => trace(lifetimes, *payload.subject),
            (const ArrayLit literal) => all(literal.elements),
            (const Index index) {
                trace(lifetimes, *index.array);
                trace(lifetimes, *index.index);
            },
            (const Slice slice) {
                trace(lifetimes, *slice.array);
                trace(lifetimes, *slice.start);
                trace(lifetimes, *slice.end);
            },
            (const Length length) => trace(lifetimes, *length.array),
            (const Cell cell) => all(cell.args),
            (const Capture capture) => trace(lifetimes, *capture.closure),
            (const TestFailure failure) => trace(lifetimes, *failure.message),
            (const Dup dup) => trace(lifetimes, *dup.value),
            (const Move move) => trace(lifetimes, *move.place),
        );
    }

    /// A call's arguments. Each passed by address and not lent in place gets a slot of its own,
    /// before anything in it is declared, since it's written while it's worked out, and in use
    /// until the call returns, so the calls of one statement can share one.
    private void traceArguments(ref Lifetimes lifetimes, const Expr[] args, const Type[] types, const bool[] mutables, Span span)
    {
        size_t[] temporaries;
        foreach (i, ref arg; args)
        {
            if (!mutables[i] && isPassedByAddress(types[i], span) && !lentInPlace(args, i, mutables))
            {
                temporaries ~= lifetimes.temporary(&arg, types[i], llvmType(types[i], span));
            }
            trace(lifetimes, arg);
        }
        if (temporaries.length > 0) lifetimes.release(temporaries);
    }

    private void trace(ref Lifetimes lifetimes, const Stmt s)
    {
        lifetimes.beginStatement();
        s.kind.match!(
            (const Let let) {
                auto type = llvmType(let.local.type, s.span);
                if (type != "void") lifetimes.declare(let.local, type);
                trace(lifetimes, let.value);
            },
            (const Assign assign) {
                lifetimes.use(assign.local);
                trace(lifetimes, assign.value);
            },
            (const AssignElement assign) {
                lifetimes.use(assign.local);
                trace(lifetimes, assign.index);
                trace(lifetimes, assign.value);
            },
            (const Eval eval) => trace(lifetimes, eval.expr),
            (const Drop drop) => trace(lifetimes, drop.value),
        );
        lifetimes.endStatement();
    }

    private Fragment emitExpr(const Expr e)
    {
        return e.kind.match!(kind => emit(e, kind));
    }

    /// Each of `exprs` in order, with the operands of each.
    private Fragment emitAll(const Expr[] exprs, out const(string)[][] operands)
    {
        Fragment code;
        foreach (ref expr; exprs)
        {
            auto value = emitExpr(expr);
            code = code.then(value);
            operands ~= value.operands;
        }
        return code.withValue(null);
    }

    /// The operands of `e`'s value, as a parent that wants `count` scalars uses them. A `Never` has
    /// none, and the code after it is never reached, so `undef` stands in for each.
    private const(string)[] operandsOf(const Expr e, const string[] operands, size_t count)
    {
        import std.range : repeat;

        if (operands.length == count) return operands;
        assert(operands.length == 0 && e.type == _program.types.never, "lowering gives every value its type's scalars");
        return "undef".repeat(count).array;
    }

    /// The operand of `e`'s value, for a parent that wants one scalar.
    private string operandOf(const Expr e, Fragment value)
    {
        return operandsOf(e, value.operands, 1)[0];
    }

    private Fragment emit(const Expr e, const UnitLit)
    {
        return Fragment.init;
    }

    private Fragment emit(const Expr e, const BoolLit literal)
    {
        return Fragment.constant(literal.value ? "true" : "false");
    }

    /// Signed, since a negative literal is its two's complement and LLVM accepts a negative
    /// constant for an integer of any width. An unsigned value too large for the signed type of
    /// its width is written as the negative number with the same bits.
    private Fragment emit(const Expr e, const IntLit literal)
    {
        import std.conv : to;

        auto info = _program.types.integerOf(e.type);
        auto value = cast(long) literal.value;
        if (info.bits < 64 && !info.signed && value >= (1L << (info.bits - 1))) value -= 1L << info.bits;
        return Fragment.constant(value.to!string);
    }

    /// As its bits, since a decimal constant has to be exact in LLVM. LLVM writes a `float` constant
    /// as the bits of the `double` of the same value, and refuses one that isn't exactly a `float`,
    /// so a `Float32` is rounded first.
    private Fragment emit(const Expr e, const FloatLit literal)
    {
        auto value = e.type == _program.types.float32 ? cast(double) cast(float) literal.value : literal.value;
        return Fragment.constant(floatConstant(value));
    }

    private static string floatConstant(double value)
    {
        return "0x%016X".format(*cast(ulong*) &value);
    }

    private Fragment emit(const Expr e, const StringLit literal)
    {
        return Fragment.init.withOperands(stringConstant(literal.value) ~ uncountedHeader());
    }

    /// The bytes of a String constant and how many: a private global holding `text`'s, with no terminator.
    private string[] stringConstant(string text)
    {
        import std.conv : to;

        if (text.length == 0) return ["null", "0"];
        if (auto existing = text in _stringGlobals) return [*existing, text.length.to!string];
        auto name = "@.str.%s".format(_globals.length);
        _globals ~= "%s = private unnamed_addr constant [%s x i8] c\"%s\"".format(name, text.length, escaped(text));
        _stringGlobals[text] = name;
        return [name, text.length.to!string];
    }

    /// The body of an LLVM `c"..."`: printable ASCII as is, every other byte as `\XX`.
    private static string escaped(string text)
    {
        string result;
        foreach (char c; text)
        {
            if (c >= ' ' && c <= '~' && c != '"' && c != '\\') result ~= c;
            else result ~= "\\%02X".format(cast(ubyte) c);
        }
        return result;
    }

    /// A local's value, loaded from its slot. A local made of nothing, like a Unit one, has no slot.
    private Fragment emit(const Expr e, const LocalRef use)
    {
        auto place = placeOf(e);
        return place.pointer is null ? Fragment.init : read(place);
    }

    private Fragment emit(const Expr e, const Call call)
    {
        return emitCall(e, calleeOf(call), false);
    }

    /// What a call calls: a function, or the code of a function value, which takes its environment too.
    private static struct Callee
    {
        /// What works out a function value and its code.
        Fragment code;
        string name;
        /// A function value's environment, or null for a function.
        string env;
        /// Whether it's called as a tail function.
        bool tail;
        Signature signature;
        const(Expr)[] args;
    }

    /// What decides how a call is passed.
    private static struct Signature
    {
        const(Type)[] params;
        const(bool)[] mutables;
        Type ret;
    }

    private static Signature signatureOf(const Function func)
    {
        return Signature(func.params.map!(p => cast(const) p.type).array, func.params.map!(p => p.mutable).array, func.returnType);
    }

    private Signature signatureOf(Type function_)
    {
        import std.range : iota;

        auto data = functionData(function_);
        return Signature(data.params, data.params.length.iota.map!(i => data.isMutable(i)).array, data.ret);
    }

    private Callee calleeOf(const Call call)
    {
        auto func = _program.functions[call.target];
        return Callee(Fragment.init, mangled(call.target), null, (call.target in _tails) !is null, signatureOf(func), call.args);
    }

    /// A function value's code takes the arguments, then its environment. The function value is worked out
    /// before the arguments are.
    private Callee calleeOf(const CallClosure call)
    {
        auto signature = signatureOf(call.callee.type);
        auto closure = emitExpr(*call.callee);
        auto parts = operandsOf(*call.callee, closure.operands, 2);
        auto code = _function.load("ptr", parts[0]);
        return Callee(closure.then(code), code.value, parts[1], isTailSignature(signature, call.callee.span), signature, call.args);
    }

    /// A call, which for one in tail position (`last`) is preceded by `keptOnReturn`.
    private Fragment emitCall(const Expr e, Callee callee, bool last)
    {
        auto arguments = emitArguments(callee.args, callee.signature, e.span);
        auto kept = last ? keptOnReturn(e.span) : Fragment.init;
        auto env = callee.env is null ? null : ["ptr " ~ callee.env];
        auto called = callee.tail ? callTail(callee, arguments.operands, null, e.span)
            : callFunction(callee.signature.ret, callee.name, arguments.operands ~ env, e.span);
        return endIfNever(callee.code.then(arguments.code).then(kept).then(called), e.type);
    }

    /// Calls `callee`, which returns a value of `type`. Several scalars come back as a struct,
    /// which is taken apart at once.
    private Fragment callFunction(Type type, string callee, const string[] arguments, Span span, string convention = null)
    {
        auto scalars = scalarsOf(type, span);
        auto returned = structOf(scalars);
        auto called = _function.call(returned, callee, arguments, convention);
        if (!isStruct(returned)) return called;
        auto fields = called;
        string[] operands;
        foreach (i; 0 .. scalars.length)
        {
            auto held = _function.extract(returned, called.value, i);
            auto field = fromStored(scalars[i], held.value);
            fields = fields.then(held).then(field);
            operands ~= field.value;
        }
        return fields.withOperands(operands);
    }

    private struct Arguments
    {
        Fragment code;
        string[] operands;
    }

    /// Arguments as a call of `signature` passes them, each written with its type, and their code.
    private Arguments emitArguments(const Expr[] args, Signature signature, Span span)
    {
        auto types = signature.params;
        auto mutables = signature.mutables;
        Arguments result;
        foreach (i, ref arg; args)
        {
            auto passed = passedAs(types[i], mutables[i], span);
            if (mutables[i])
            {
                // Core passes a mutable local here, and the callee writes through its slot.
                if (passed.length == 0) continue;
                auto local = arg.kind.match!((const LocalRef use) => use.local, _ => cast(const(Local)) null);
                assert(local !is null, "lowering passes a local to a mutable param");
                result.operands ~= "ptr " ~ _function.slots[local];
                continue;
            }
            if (isPassedByAddress(types[i], span))
            {
                auto layout = layoutOf(types[i], span);
                if (auto temporary = &arg in _function.slots.temporaries)
                {
                    result.code = result.code.then(emitInto(arg, layout, *temporary));
                    result.operands ~= "ptr " ~ *temporary;
                    continue;
                }
                const(Expr)* value = &arg;
                for (auto inner = blockResult(*value); inner !is null; inner = blockResult(*value))
                {
                    result.code = result.code.then(blockStatements(*value));
                    value = inner;
                }
                auto raised = dupped(*value);
                if (raised !is null) value = raised;
                auto place = placeOf(*value);
                assert(place.pointer !is null, "`lentInPlace` reads what `placeOf` starts from");
                result.code = result.code.then(place.code);
                if (raised !is null)
                {
                    result.code = result.code.then(countStored(1, types[i], place.layout, place.pointer, place.offset, span));
                }
                auto address = addressOf(place, layout);
                if (address.value is null)
                {
                    // A place that isn't a struct of its own, which is copied from where it is.
                    auto copy = _function.newUnplanned(layout.type);
                    auto scalars = loadScalars(place.layout, place.pointer, place.offset, place.count);
                    result.code = result.code.then(scalars).then(storeScalars(layout, copy, 0, scalars.operands));
                    result.operands ~= "ptr " ~ copy;
                    continue;
                }
                result.code = result.code.then(address);
                result.operands ~= "ptr " ~ address.value;
                continue;
            }
            // Evaluated even when it's made of nothing, for what it does.
            auto value = emitExpr(arg);
            result.code = result.code.then(value);
            foreach (at, operand; operandsOf(arg, value.operands, passed.length)) result.operands ~= passed[at] ~ " " ~ operand;
        }
        result.code = result.code.withValue(null);
        return result;
    }

    /// The LLVM types of the arguments `param` is passed as. Definitions and calls agree because
    /// both ask this.
    private const(string)[] paramTypes(const Local param, Span span)
    {
        return passedAs(param.type, param.mutable, span);
    }

    /// How a param of `type` is passed: an argument for each of its scalars, or one `ptr` to a
    /// place holding the value when it's mutable, where it's the caller's slot, or wide
    /// (`passedByAddress`). A type made of nothing isn't passed at all.
    private const(string)[] passedAs(Type type, bool mutable, Span span)
    {
        auto scalars = scalarsOf(type, span);
        return (mutable && scalars.length > 0) || passedByAddress(scalars.length) ? ["ptr"] : scalars;
    }

    private bool isPassedByAddress(Type type, Span span)
    {
        return passedByAddress(scalarsOf(type, span).length);
    }

    /// Whether argument `i` of a call, for a param passed by address that isn't `mutable`, is lent
    /// where it already is rather than copied to a slot of its own. It is when its place is reached
    /// from a local that nothing can write until the call returns: no later argument writes the
    /// local and the call doesn't pass it to a `mutable` param. A place in an array's element is
    /// lent only when nothing later writes anything, since a buffer another local holds alone can
    /// be written in place, and only from a local that isn't `mutable`. A copy is always right, so
    /// anything else is copied, what a `Ref` holds among them. A block's place is its result's once
    /// its statements have run, and a `Dup`'s is what it raises the counts of, as `emitArguments` takes
    /// them: the callee then holds what's there, but only reads the place.
    private bool lentInPlace(const Expr[] args, size_t i, const bool[] mutables)
    {
        const(Expr)* value = &args[i];
        for (auto inner = blockResult(*value); inner !is null; inner = blockResult(*value)) value = inner;
        if (auto raised = dupped(*value)) value = raised;
        auto where = whereabouts(*value);
        auto root = where.root;
        if (!where.exists || root is null) return false;
        auto element = where.element;
        if (element && (root.mutable || mutables.any)) return false;
        foreach (j, ref other; args)
        {
            if (mutables[j])
            {
                if (other.kind.match!((const LocalRef use) => use.local is root, _ => false)) return false;
            }
            else if (j > i && (element ? writesAnything(other) : writesAny(other, [root], &isMutableArgument))) return false;
        }
        return true;
    }

    /// Whether evaluating `e` can change what any local holds, or anything in a buffer one holds.
    private bool writesAnything(const Expr e)
    {
        auto found = false;
        walk(e, (const Expr inner) {
            inner.kind.match!(
                (const Call call) {
                    foreach (i; 0 .. call.args.length) found |= isMutableArgument(inner, i);
                },
                (const CallClosure call) {
                    foreach (i; 0 .. call.args.length) found |= isMutableArgument(inner, i);
                },
                (const Move _) { found = true; },
                (_) {},
            );
        }, (const Stmt s) {
            s.kind.match!(
                (const Assign _) { found = true; },
                (const AssignElement _) { found = true; },
                (_) {},
            );
        });
        return found;
    }

    /// Whether `e`'s value has a place in memory (`placeOf`, which starts from this), the local
    /// whose memory it's reached from, or null when it isn't reached from one, and whether it's in
    /// an array's element. Worked out without generating code, so planning slots can ask it.
    private struct Whereabouts
    {
        bool exists;
        const(Local) root;
        bool element;
    }

    /// ditto
    private Whereabouts whereabouts(const Expr e)
    {
        // A place in what `holder`'s value points to: a box, an element or a sum's payload.
        Whereabouts pointedTo(const Expr holder) => Whereabouts(true, rootOf(holder), throughElement(holder));
        return e.kind.match!(
            (const LocalRef use) => Whereabouts(layoutOf(use.local.type, e.span).width > 0, use.local, false),
            (const Field field) {
                if (!isBoxedField(field.object.type, field.index)) return whereabouts(*field.object);
                return isOption(e.type) ? Whereabouts.init : pointedTo(*field.object);
            },
            (const Index index) {
                if (layoutOf(e.type, e.span).width == 0) return Whereabouts.init;
                return Whereabouts(true, rootOf(*index.array), true);
            },
            (const Payload payload) {
                auto type = payload.subject.type;
                auto member = layoutOf(e.type, e.span);
                if (member.width == 0) return Whereabouts.init;
                if (isBoxedOption(*payload.subject)) return pointedTo(*payload.subject);
                if (isOption(type) || isErrorUnion(type)) return whereabouts(*payload.subject);
                return member.scalars == ["ptr"] ? Whereabouts.init : pointedTo(*payload.subject);
            },
            // Taking a local or a field of one is reading it; an element may be left where it is.
            (const Move move) => move.place.kind.match!(
                (const Index _) => Whereabouts.init,
                _ => whereabouts(*move.place)),
            _ => Whereabouts.init,
        );
    }

    /// Whether `e`, a place, is in an array's element.
    private static bool throughElement(const Expr e)
    {
        return e.kind.match!(
            (const Field field) => throughElement(*field.object),
            (const Index _) => true,
            (const Payload payload) => throughElement(*payload.subject),
            (const Move move) => throughElement(*move.place),
            _ => false,
        );
    }

    private bool isMutableArgument(const Expr call, size_t i)
    {
        return call.kind.match!(
            (const Call direct) => _program.functions[direct.target].params[i].mutable,
            (const CallClosure through) => functionData(through.callee.type).isMutable(i),
            (_) => assert(0, "only a call has arguments"),
        );
    }

    /// `code`, followed by the end of its block when `type` is `Never`: whatever follows is never
    /// reached, but it still needs a block to be in.
    private Fragment endIfNever(Fragment code, Type type)
    {
        if (type != _program.types.never) return code;
        return code.then(Fragment.unreachable()).then(Fragment.label(_function.newLabel("after.noreturn")));
    }

    private Fragment emit(const Expr e, const CallClosure call)
    {
        return emitCall(e, calleeOf(call), false);
    }

    // Tail calls. LLVM makes a call take the place of its caller for certain (`musttail`) only when it
    // returns what the caller does in registers and, on Windows, needs no more of the stack for arguments
    // than the caller was given. So the functions a `TailCall` can leave or reach, the tail functions, are
    // called in a way that needs none: what doesn't fit in registers goes through memory that is no
    // function's, and a wide result goes where the first caller that isn't leaving says. Every other
    // function is called as before. A call of the function that makes it is a jump back to its start.

    /// The registers a tail function's arguments can be in: on Windows four, whatever their types, and
    /// elsewhere six for integers and pointers and eight for floats.
    private static struct FreeRegisters
    {
        version (Windows) private int _any = 4;
        else private int _integers = 6, _floats = 8;

        /// Takes one for an argument of the LLVM type `type`, if there is one.
        bool take(string type)
        {
            version (Windows) auto left = &_any;
            else auto left = type == "double" || type == "float" ? &_floats : &_integers;
            if (*left == 0) return false;
            --*left;
            return true;
        }
    }

    /// Whether a tail function that returns a `type` is given the place for its result: LLVM returns up to
    /// three scalars in registers on every platform, whatever their types.
    private bool isResultInPlace(Type type, Span span)
    {
        return scalarsOf(type, span).length > 3;
    }

    /// Works out the functions that start again in place of a call of themselves, and the tail functions: one
    /// that makes any other `TailCall`, the one it calls, and, for a call through a function value, every
    /// function used as a value that is passed the same. What holds a function value doesn't know which
    /// function it is, so one tail function used as a value makes every one passed the same one too.
    private void planTails()
    {
        // The functions used as values, each with where one is.
        Span[size_t] values;
        foreach (i, ref func; _program.functions)
        {
            walk(func.body, (const Expr e) {
                e.kind.match!(
                    (const MakeClosure closure) { values[closure.target] = e.span; },
                    (const TailCall tail) {
                        if (callsItself(i, *tail.call))
                        {
                            _loops[i] = true;
                            return;
                        }
                        _tails[i] = true;
                        tail.call.kind.match!(
                            (const Call call) { _tails[call.target] = true; },
                            (const CallClosure call) {
                                _tailSignatures[written(signatureOf(call.callee.type), e.span)] = true;
                            },
                            (_) => assert(0, "a `TailCall` is a call"),
                        );
                    },
                    (_) {},
                );
            }, (const Stmt _) {});
        }
        foreach (i; passedTooMuch()) _tails[i] = true;
        foreach (target, span; values)
        {
            if (target in _tails) _tailSignatures[written(signatureOf(_program.functions[target]), span)] = true;
        }
        foreach (target, span; values)
        {
            if (isTailSignature(signatureOf(_program.functions[target]), span)) _tails[target] = true;
        }
    }

    /// The functions that end by calling each other in a cycle where LLVM can't make a jump of each call,
    /// since an argument or a result doesn't fit in registers. Called as tail functions, they run at any
    /// depth optimized, as the cycles that do fit there do, though nothing promises it without a `TailCall`.
    /// A cycle that passes on a value by address is left as it is: a tail function copies each of those.
    private size_t[] passedTooMuch()
    {
        auto callees = new size_t[][](_program.functions.length);
        foreach (i, ref func; _program.functions)
        {
            eachEnding(func, (const Expr e) {
                auto target = e.kind.match!((const Call call) => call.target, _ => size_t.max);
                if (target != size_t.max && !callsItself(i, e)) callees[i] ~= target;
            });
        }
        bool[size_t] tooMuch, byAddress;
        auto cycles = cyclesOf(callees);
        foreach (i, cycle; cycles)
        {
            if (cycle == size_t.max) continue;
            auto passing = passingOf(_program.functions[i]);
            if (passing.resultInPlace || passing.area !is null) tooMuch[cycle] = true;
            if (passing.arguments.any!(argument => argument.wide !is null)) byAddress[cycle] = true;
        }
        size_t[] found;
        foreach (i, cycle; cycles) if (cycle != size_t.max && cycle in tooMuch && cycle !in byAddress) found ~= i;
        return found;
    }

    private bool isTailSignature(Signature signature, Span span)
    {
        return _tailSignatures.length > 0 && (written(signature, span) in _tailSignatures) !is null;
    }

    /// `signature` as what is passed for it and returned, which is the same for two that are called alike.
    private string written(Signature signature, Span span)
    {
        string[] passed;
        foreach (i, type; signature.params)
        {
            passed ~= !signature.mutables[i] && isPassedByAddress(type, span) ? [layoutOf(type, span).type]
                : passedAs(type, signature.mutables[i], span);
        }
        return "%-(%s, %) -> %s".format(passed, resultTypeOf(signature.ret, span));
    }

    /// How a tail function is passed what it's given: the place for a wide result and then a function
    /// value's environment, where it has them, and as many arguments as fit go in registers, and the other
    /// arguments, every value passed by address among them, in `area`. A caller writes that once every
    /// argument is worked out and the function reads it before anything else, so nothing is made or called
    /// while it holds anything, and one for each layout is enough.
    private static struct TailPassing
    {
        bool resultInPlace;
        Argument[] arguments;
        /// The global, and the LLVM type it's laid out as, or null when everything fits in registers.
        string area;
        string areaType;
        size_t areaFields;

        static struct Argument
        {
            string type;
            /// For a value that is otherwise passed by address, how it's laid out.
            Layout wide;
            bool inRegister;
            /// Which field of the area it is, when it isn't in a register.
            size_t field;
        }
    }

    private TailPassing passingOf(const Function func)
    {
        return passingOf(signatureOf(func), func.origin == FunctionOrigin.lambda, func.body.span);
    }

    private TailPassing passingOf(Signature signature, bool takesEnvironment, Span span)
    {
        TailPassing passing;
        passing.resultInPlace = isResultInPlace(signature.ret, span);
        FreeRegisters free;
        if (passing.resultInPlace) free.take("ptr");
        if (takesEnvironment) free.take("ptr");
        string[] fields;
        foreach (i, type; signature.params)
        {
            auto wide = !signature.mutables[i] && isPassedByAddress(type, span) ? layoutOf(type, span) : null;
            foreach (scalar; passedAs(type, signature.mutables[i], span))
            {
                auto argument = TailPassing.Argument(scalar, wide, wide is null && free.take(scalar));
                if (!argument.inRegister)
                {
                    argument.field = fields.length;
                    fields ~= wide is null ? stored(scalar) : wide.type;
                }
                passing.arguments ~= argument;
            }
        }
        if (fields.length > 0)
        {
            passing.areaType = structOf(fields);
            passing.areaFields = fields.length;
            passing.area = areaOf(passing.areaType);
        }
        return passing;
    }

    /// The global that arguments laid out as `type` go through.
    private string areaOf(string type)
    {
        if (auto existing = type in _areas) return *existing;
        auto name = "@silver.arguments.%s".format(_areas.length);
        _areas[type] = name;
        _globals ~= "%s = internal global %s zeroinitializer".format(name, type);
        return name;
    }

    private Fragment areaField(TailPassing passing, size_t field)
    {
        return passing.areaFields == 1 ? Fragment.constant(passing.area) : fieldPointer(passing.areaType, passing.area, field);
    }

    /// The LLVM `params` of the tail function `func`, passed as `passing` says, and the code that reads the
    /// rest from its area: `given`, by param, has an operand for each argument once it has run, and a
    /// param passed by address is copied to its slot.
    private Fragment receiveTail(TailPassing passing, const Function func, ref const(string)[][] given, ref string[] params)
    {
        if (passing.resultInPlace) params ~= "ptr " ~ FunctionState.resultSlot;
        if (func.origin == FunctionOrigin.lambda) params ~= "ptr %.env";
        Fragment code;
        size_t next = 0;
        foreach (at, param; func.params)
        {
            auto names = given[at].dup;
            foreach (ref name; names)
            {
                auto argument = passing.arguments[next++];
                if (argument.inRegister)
                {
                    params ~= argument.type ~ " " ~ name;
                    continue;
                }
                auto field = areaField(passing, argument.field);
                code = code.then(field);
                if (argument.wide !is null)
                {
                    code = code.then(move(argument.wide, _function.slots[param], field.value));
                    continue;
                }
                // A mutable param's slot is its caller's place, by the name the LLVM parameter would have.
                auto held = _function.result("load %s, ptr %s".format(stored(argument.type), field.value), param.mutable ? name : null);
                auto value = fromStored(argument.type, held.value);
                code = code.then(held).then(value);
                name = value.value;
            }
            given[at] = names;
        }
        return code.withValue(null);
    }

    /// The `arguments` a call of the tail function `callee` passes in registers, `operands` being what
    /// `emitArguments` gives and `result` the place for a wide result, and the code that writes the others
    /// to its area.
    private Fragment passTail(TailPassing passing, Callee callee, const string[] operands, string result, out string[] arguments)
    {
        if (passing.resultInPlace) arguments ~= "ptr " ~ result;
        if (callee.env !is null) arguments ~= "ptr " ~ callee.env;
        Fragment code;
        assert(operands.length == passing.arguments.length, "a call passes what its signature says");
        foreach (i, argument; passing.arguments)
        {
            if (argument.inRegister)
            {
                arguments ~= operands[i];
                continue;
            }
            auto value = operands[i][argument.type.length + 1 .. $];
            auto field = areaField(passing, argument.field);
            code = code.then(field);
            if (argument.wide !is null)
            {
                code = code.then(move(argument.wide, field.value, value));
                continue;
            }
            auto held = toStored(argument.type, value);
            code = code.then(held).then(Fragment.store(stored(argument.type), held.value, field.value));
        }
        return code.withValue(null);
    }

    /// A call of the tail function `callee` that it returns from as any other does. A wide result is left
    /// at `into`, or given back from a slot of its own when that is null.
    private Fragment callTail(Callee callee, const string[] operands, string into, Span span)
    {
        auto passing = passingOf(callee.signature, callee.env !is null, span);
        auto layout = layoutOf(callee.signature.ret, span);
        auto place = passing.resultInPlace && into is null ? _function.newUnplanned(layout.type) : into;
        string[] arguments;
        auto passed = passTail(passing, callee, operands, place, arguments);
        if (!passing.resultInPlace) return passed.then(callFunction(callee.signature.ret, callee.name, arguments, span, "tailcc"));
        auto called = passed.then(_function.call("void", callee.name, arguments, "tailcc"));
        return into is null ? called.then(loadScalars(layout, place, 0, layout.width)) : called;
    }

    /// Leaves the function with the call in its place. The function's own slots are gone once it starts, and
    /// nothing it's passed is in one: what would be is in its area.
    private Fragment emit(const Expr e, const TailCall tail)
    {
        auto call = tail.call;
        if (callsItself(_function.index, *call)) return emitAgain(*call).withValue(null);
        assert(_function.index in _tails, "`planTails` finds every function that makes a `TailCall`");
        auto callee = call.kind.match!(
            (const Call direct) => calleeOf(direct),
            (const CallClosure through) => calleeOf(through),
            (_) => assert(0, "a `TailCall` is a call"),
        );
        assert(callee.tail, "`planTails` finds every function that a `TailCall` can reach");
        auto passed = emitArguments(callee.args, callee.signature, e.span);
        auto passing = passingOf(callee.signature, callee.env !is null, e.span);
        string[] arguments;
        auto code = callee.code.then(passed.code).then(keptOnReturn(e.span))
            .then(passTail(passing, callee, passed.operands, FunctionState.resultSlot, arguments));
        auto returned = passing.resultInPlace ? "void" : resultTypeOf(callee.signature.ret, e.span);
        auto made = _function.call(returned, callee.name, arguments, "tailcc", "musttail ");
        return code.then(made).then(Fragment.ret(returned, made.value))
            .then(Fragment.label(_function.newLabel("after.tail"))).withValue(null);
    }

    /// Whether `e`, where function `index` ends with it, is a call of that function that can start it again
    /// instead: of it by name, or for a nested one as the function value with what it captures itself. What
    /// it changes has to be its own mutable params, each in its place, since those stay where they are.
    private bool callsItself(size_t index, const Expr e)
    {
        auto func = _program.functions[index];

        static bool isOf(const Expr e, const Local local)
        {
            return e.kind.match!(
                (const LocalRef use) => use.local is local,
                // Another holder of what the environment holds, which there's no need of without another one.
                (const Dup dup) => dup.value.kind.match!((const LocalRef use) => use.local is local, _ => false),
                _ => false,
            );
        }

        bool stay(const Expr[] args)
        {
            foreach (i, param; func.params) if (param.mutable && !isOf(args[i], param)) return false;
            return true;
        }

        return e.kind.match!(
            (const Call call) => call.target == index && stay(call.args),
            (const CallClosure call) => call.callee.kind.match!(
                (const MakeClosure closure) {
                    if (closure.target != index || !stay(call.args)) return false;
                    foreach (i, ref capture; closure.captures) if (!isOf(capture, func.captures[i])) return false;
                    return true;
                },
                _ => false,
            ),
            _ => false,
        );
    }

    /// Calls `found` with the arguments of each call that starts `func`, which is function `index`, again:
    /// every one it ends with, marked or not, if one is a `TailCall` or it's a tail function. Of any other
    /// function a call of itself is a call like another, which LLVM makes a loop of optimized.
    private void eachAgain(size_t index, const Function func, scope void delegate(const Expr[]) found)
    {
        if (index !in _loops && index !in _tails) return;
        eachEnding(func, (const Expr e) { if (callsItself(index, e)) found(argumentsOf(e)); });
    }

    /// Calls `found` with each expression whose value is what `func` returns, other than an `If` or a
    /// `Block`, whose own are found.
    private static void eachEnding(const Function func, scope void delegate(const Expr) found)
    {
        void ending(const Expr e)
        {
            e.kind.match!(
                (const If if_) {
                    ending(*if_.trueBody);
                    ending(*if_.falseBody);
                },
                (const Block block) {
                    if (block.result !is null) ending(*block.result);
                },
                (_) => found(e),
            );
        }

        ending(func.body);
        walk(func.body, (const Expr e) {
            e.kind.match!(
                (const Return return_) => ending(*return_.value),
                (const TailCall tail) => ending(*tail.call),
                (_) {},
            );
        }, (const Stmt _) {});
    }

    private bool endsWithItself(size_t index, const Function func)
    {
        auto found = false;
        eachAgain(index, func, (const Expr[] _) { found = true; });
        return found;
    }

    private static const(Expr)[] argumentsOf(const Expr call)
    {
        return call.kind.match!(
            (const Call direct) => direct.args,
            (const CallClosure through) => through.args,
            (_) => assert(0, "only a call has arguments"),
        );
    }

    /// Starts the function again in place of `e`, a call of it that it ends with (`eachAgain`). Every argument
    /// is worked out before any param is given its next value.
    private Fragment emitAgain(const Expr e)
    {
        import std.range : repeat;

        static struct Moved
        {
            Layout layout;
            string from;
            string to;
        }

        auto func = _program.functions[_function.index];
        auto arguments = emitArguments(argumentsOf(e), signatureOf(func), e.span);
        auto code = arguments.code.then(keptOnReturn(e.span));
        auto operands = arguments.operands;
        Moved[] moves;
        foreach (param; func.params)
        {
            auto passed = paramTypes(param, e.span);
            auto values = operands[0 .. passed.length].dup;
            operands = operands[passed.length .. $];
            if (param.mutable || passed.length == 0) continue;
            foreach (i, ref value; values) value = value[passed[i].length + 1 .. $];
            auto layout = layoutOf(param.type, e.span);
            auto slot = _function.slots[param];
            if (!isPassedByAddress(param.type, e.span)) code = code.then(storeScalars(layout, slot, 0, values));
            else if (values[0] != slot) moves ~= Moved(layout, values[0], slot);
        }
        // One may be read from where another goes.
        if (moves.length > 1)
        {
            foreach (ref moved; moves)
            {
                auto copy = _function.newUnplanned(moved.layout.type);
                code = code.then(move(moved.layout, copy, moved.from));
                moved.from = copy;
            }
        }
        foreach (moved; moves) code = code.then(move(moved.layout, moved.to, moved.from));
        return code.then(Fragment.jump(FunctionState.againBlock))
            .then(Fragment.label(_function.newLabel("after.again")))
            .withOperands("undef".repeat(scalarsOf(e.type, e.span).length).array);
    }

    /// A function value. A lambda's environment is a copy of its captures on the heap; any other
    /// function goes through a thunk that takes an environment and ignores it.
    private Fragment emit(const Expr e, const MakeClosure closure)
    {
        auto func = _program.functions[closure.target];
        auto descriptor = descriptorOf(closure.target, e.span);
        if (func.origin != FunctionOrigin.lambda) return Fragment.init.withOperands([descriptor, "null"]);
        auto fields = environmentFields(func);
        if (fields.length == 0)
        {
            const(string)[][] operands;
            return emitAll(closure.captures, operands).withOperands([descriptor, "null"]);
        }

        auto env = alloc(structOf(fields));
        auto result = env;
        size_t at = 0;
        foreach (i, capture; func.captures)
        {
            auto layout = layoutOf(capture.type, e.span);
            if (layout.width == 0)
            {
                result = result.then(emitExpr(closure.captures[i]));
                continue;
            }
            auto held = environmentField(fields, env.value, at++);
            result = result.then(held).then(emitInto(closure.captures[i], layout, held.value));
        }
        return result.withOperands([descriptor, env.value]);
    }

    /// The descriptor of function `target`, which a closure of it points to. A lambda's code takes
    /// its environment itself; any other function's goes through a thunk.
    private string descriptorOf(size_t target, Span span)
    {
        if (auto existing = target in _descriptors) return *existing;
        auto func = _program.functions[target];
        auto code = func.origin == FunctionOrigin.lambda ? mangled(target) : thunk(target, span);
        auto name = "@\".fn.%s\"".format(target);
        _descriptors[target] = name;
        auto printed = stringConstant(func.printedName);
        auto compare = func.captureEquality == noFunction ? "null" : mangled(func.captureEquality);
        auto hasher = func.captureHash == noFunction ? "null" : mangled(func.captureHash);
        _globals ~= "%s = private constant %s { ptr %s, ptr %s, i64 %s, ptr %s, ptr %s }".format(name,
            structOf(descriptorScalars), code, printed[0], printed[1], compare, hasher);
        return name;
    }

    /// Whether the function values `a` and `b` are equal: closures of one function, whose
    /// `captureEquality`, if it has one, says their captures are.
    private Fragment emitFunctionEquality(const string[] a, const string[] b)
    {
        enum name = "@silver.function.equal";
        if (!_functionEquality)
        {
            _functionEquality = true;
            _thunkDefinitions ~= "define private i1 %s(ptr %%a, ptr %%a.env, ptr %%b, ptr %%b.env) {\n.entry:\n".format(name)
                ~ "  %same = icmp eq ptr %a, %b\n"
                ~ "  br i1 %same, label %same.function, label %unequal\nsame.function:\n"
                ~ "  %%field = getelementptr %s, ptr %%a, i32 0, i32 3\n".format(structOf(descriptorScalars))
                ~ "  %compare = load ptr, ptr %field\n"
                ~ "  %none = icmp eq ptr %compare, null\n"
                ~ "  br i1 %none, label %equal, label %captures\ncaptures:\n"
                ~ "  %result = call i1 %compare(ptr %a, ptr %a.env, ptr %b, ptr %b.env)\n"
                ~ "  ret i1 %result\nequal:\n  ret i1 true\nunequal:\n  ret i1 false\n}\n";
        }
        return _function.result("call i1 %s(ptr %s, ptr %s, ptr %s, ptr %s)".format(name, a[0], a[1], b[0], b[1]));
    }

    /// The hash of the function value `f`: its descriptor's address, with what its `captureHash`,
    /// if it has one, gives, mixed.
    private Fragment emitFunctionHash(const string[] f)
    {
        enum name = "@silver.function.hash";
        auto mix = hashMix();
        if (!_functionHash)
        {
            _functionHash = true;
            _thunkDefinitions ~= "define private i64 %s(ptr %%f, ptr %%f.env) {\n.entry:\n".format(name)
                ~ "  %%field = getelementptr %s, ptr %%f, i32 0, i32 4\n".format(structOf(descriptorScalars))
                ~ "  %hasher = load ptr, ptr %field\n"
                ~ "  %none = icmp eq ptr %hasher, null\n"
                ~ "  br i1 %none, label %done, label %captures\ncaptures:\n"
                ~ "  %held = call i64 %hasher(ptr %f, ptr %f.env)\n"
                ~ "  br label %done\ndone:\n"
                ~ "  %captured = phi i64 [ 0, %.entry ], [ %held, %captures ]\n"
                ~ "  %code = ptrtoint ptr %f to i64\n"
                ~ "  %both = xor i64 %code, %captured\n"
                ~ "  %%hash = call i64 %s(i64 %%both)\n".format(mix)
                ~ "  ret i64 %hash\n}\n";
        }
        return _function.result("call i64 %s(ptr %s, ptr %s)".format(name, f[0], f[1]));
    }

    /// MurmurHash3's finalizer, which `PrimOp.Hash` mixes a primitive's bits with, as the
    /// interpreter's `mixHash` does.
    private string hashMix()
    {
        enum name = "@silver.hash.mix";
        if (!_hashMix)
        {
            _hashMix = true;
            _thunkDefinitions ~= "define private i64 %s(i64 %%x) {\n.entry:\n".format(name)
                ~ "  %s1 = lshr i64 %x, 33\n  %x1 = xor i64 %x, %s1\n  %m1 = mul i64 %x1, -49064778989728563\n"
                ~ "  %s2 = lshr i64 %m1, 33\n  %x2 = xor i64 %m1, %s2\n  %m2 = mul i64 %x2, -4265267296055464877\n"
                ~ "  %s3 = lshr i64 %m2, 33\n  %x3 = xor i64 %m2, %s3\n  ret i64 %x3\n}\n";
        }
        return name;
    }

    /// `PrimOp.Hash` of `value`, of the primitive, `Ref`, native or function type `type`.
    private Fragment emitHash(Type type, const string[] value, Span span)
    {
        auto types = _program.types;
        if (type == types.string_) return callRuntime("silver_hash_string", value[0 .. 2]);
        if (types.isFunction(type)) return emitFunctionHash(value);
        Fragment bits;
        if (type in _program.cellContents || type in _program.nativeTypes)
        {
            bits = _function.convert("ptrtoint", "ptr", value[0], "i64");
        }
        else if (types.isInteger(type)) bits = widened(type, value[0], span);
        else if (type == types.bool_) bits = _function.convert("zext", "i1", value[0], "i64");
        else if (type == types.char_) bits = _function.convert("zext", llvmType(type, span), value[0], "i64");
        else
        {
            assert(types.isFloat(type), "lowering hashes only primitives, Refs, native types and function values with `Hash`");
            // A `Float32` hashes as the `Float` it widens to, as the interpreter holds it.
            Fragment widen;
            string x = value[0];
            if (type == types.float32)
            {
                widen = _function.convert("fpext", "float", x, "double");
                x = widen.value;
            }
            // `0.0 == -0.0`, so both hash as `0.0`.
            auto zero = _function.result("fcmp oeq double %s, 0.0".format(x));
            auto chosen = _function.result("select i1 %s, double 0.0, double %s".format(zero.value, x));
            bits = widen.then(zero).then(chosen).then(_function.convert("bitcast", "double", chosen.value, "i64"));
        }
        return bits.then(_function.result("call i64 %s(i64 %s)".format(hashMix(), bits.value)));
    }

    /// Capture `capture.index` of a closure of the lambda `capture.target`, from its environment.
    private Fragment emit(const Expr e, const Capture capture)
    {
        auto func = _program.functions[capture.target];
        auto closure = emitExpr(*capture.closure);
        auto layout = layoutOf(func.captures[capture.index].type, e.span);
        if (layout.width == 0) return closure.withValue(null);
        size_t at = 0;
        foreach (before; func.captures[0 .. capture.index])
        {
            if (scalarsOf(before.type, e.span).length > 0) at++;
        }
        auto env = operandsOf(*capture.closure, closure.operands, 2)[1];
        auto held = environmentField(environmentFields(func), env, at);
        return closure.then(held).then(loadScalars(layout, held.value, 0, layout.width));
    }

    /// The thunk for calling function `target` through a closure. Where a `TailCall` can be of it, it
    /// passes on all it's given to `target` with one of its own.
    private string thunk(size_t target, Span span)
    {
        if (auto existing = target in _thunks) return *existing;
        auto name = "@\".thunk.%s\"".format(target);
        _thunks[target] = name;

        auto func = _program.functions[target];
        auto signature = signatureOf(func);
        auto tail = isTailSignature(signature, span);
        auto returned = resultTypeOf(func.returnType, span);
        string[] params;
        string[] operands;
        Fragment body;
        if (tail)
        {
            auto passing = passingOf(signature, true, span);
            auto callee = Callee(Fragment.init, mangled(target), null, true, signature);
            auto onward = passingOf(signature, false, span);
            if (passing.resultInPlace)
            {
                returned = "void";
                params ~= "ptr " ~ FunctionState.resultSlot;
            }
            params ~= "ptr %.env";
            foreach (i, argument; passing.arguments)
            {
                auto value = "%%.a%s".format(i);
                if (argument.inRegister) params ~= argument.type ~ " " ~ value;
                else
                {
                    auto field = areaField(passing, argument.field);
                    body = body.then(field);
                    if (argument.wide !is null) value = field.value;
                    else
                    {
                        auto held = _function.load(stored(argument.type), field.value);
                        auto loaded = fromStored(argument.type, held.value);
                        body = body.then(held).then(loaded);
                        value = loaded.value;
                    }
                }
                operands ~= argument.type ~ " " ~ value;
            }
            string[] arguments;
            // Two layouts that are the same have each value in the same place, which is then copied to itself.
            body = body.then(passTail(onward, callee, operands, FunctionState.resultSlot, arguments));
            auto called = _function.call(returned, callee.name, arguments, "tailcc", "musttail ");
            body = body.then(called).then(Fragment.ret(returned, called.value));
        }
        else
        {
            foreach (param; func.params)
            {
                foreach (type; paramTypes(param, span)) params ~= "%s %%.a%s".format(type, params.length);
            }
            auto called = _function.call(returned, mangled(target), params);
            body = called.then(Fragment.ret(returned, called.value));
            params ~= "ptr %.env";
        }
        _thunkDefinitions ~= "define private %s%s %s(%s) #0 {\n.entry:\n%-(%s\n%)\n}\n".format(tail ? "tailcc " : "", returned, name,
            params.join(", "), body.code);
        return name;
    }

    /// A call to a C function, declared with the types the platform's convention gives the native's
    /// declared parameters and result. A structure is put into C's layout in memory of the function's
    /// own, and passed from there as the convention says; one that comes back is read out of it.
    private Fragment emit(const Expr e, const ForeignCall call)
    {
        auto native = &_program.natives[call.native];
        auto description = describeCall(_program, *native, hostConvention);
        Fragment code;
        string[] params;
        string[] operands;
        string resultImage;
        if (description.result.passing == Passing.hidden)
        {
            resultImage = _function.newCImage(description.result.type);
            auto param = inMemory("sret", description.result.type);
            params ~= param;
            operands ~= param ~ " " ~ resultImage;
        }
        foreach (i, ref arg; call.args)
        {
            auto value = emitExpr(arg);
            code = code.then(value);
            auto crossing = description.arguments[i];
            if (crossing.type.kind != CKind.structure)
            {
                assert(crossing.parts.length == 1, "a scalar crosses whole, as one part");
                string scalar;
                if (isNullableHandle(native.params[i]))
                {
                    // `None` is null, whatever its pointer scalar holds.
                    auto option = operandsOf(arg, value.operands, 2);
                    auto pointer = _function.result("select i1 %s, ptr %s, ptr null".format(option[0], option[1]));
                    code = code.then(pointer);
                    scalar = pointer.value;
                }
                else scalar = operandOf(arg, value);
                params ~= llvmParam(crossing.parts[0]);
                operands ~= llvmParam(crossing.parts[0]) ~ " " ~ scalar;
                continue;
            }

            auto image = _function.newCImage(crossing.type);
            auto given = operandsOf(arg, value.operands, scalarsOf(native.params[i], e.span).length);
            code = code.then(_function.zeroCImage(image, crossing.type));
            code = code.then(packStructure(native.params[i], crossing.type, given, image, 0, e.span));
            final switch (crossing.passing)
            {
                case Passing.value:
                    foreach (part; crossing.parts)
                    {
                        auto address = byteAddress(image, part.offset);
                        auto piece = _function.load(llvmPart(part), address.value);
                        code = code.then(address).then(piece);
                        params ~= llvmPart(part);
                        operands ~= llvmPart(part) ~ " " ~ piece.value;
                    }
                    break;
                case Passing.copy:
                    params ~= "ptr";
                    operands ~= "ptr " ~ image;
                    break;
                case Passing.stack:
                    auto param = inMemory("byval", crossing.type);
                    params ~= param;
                    operands ~= param ~ " " ~ image;
                    break;
                case Passing.nothing, Passing.hidden:
                    assert(0, "only a result passes nothing or through a hidden pointer");
            }
        }

        auto result = description.result;
        string returnType;
        final switch (result.passing)
        {
            case Passing.nothing, Passing.hidden:
                returnType = "void";
                break;
            case Passing.value:
                if (result.type.kind != CKind.structure) returnType = llvmResult(result.parts[0]);
                else returnType = result.parts.length == 1 ? llvmPart(result.parts[0])
                    : "{ %s }".format(result.parts.map!(part => llvmPart(part)).join(", "));
                break;
            case Passing.copy, Passing.stack:
                assert(0, "a result comes back in registers or through a hidden pointer");
        }

        // `nobuiltin`, or LLVM takes a native named like a C library function for that function, and
        // works out or rewrites calls to it with arithmetic of its own, which rounds differently.
        auto symbol = native.symbol;
        auto declaration = "declare ccc %s @%s(%s) nobuiltin%s".format(returnType, symbol, params.join(", "),
            e.type == _program.types.never ? " noreturn" : "");
        if (symbol in runtime) return notImplemented("a native named like the runtime's own " ~ symbol, e.span);
        assert((symbol in _foreign) is null || _foreign[symbol] == declaration,
            "lowering refuses natives that bind one symbol with signatures C passes differently");
        _foreign[symbol] = declaration;

        auto called = code.then(_function.call(returnType, "@" ~ symbol, operands, "ccc"));
        if (result.type.kind == CKind.structure)
        {
            auto image = resultImage;
            if (result.passing == Passing.value)
            {
                image = _function.newCImage(result.type);
                auto returned = called.value;
                foreach (i, part; result.parts)
                {
                    auto address = byteAddress(image, part.offset);
                    called = called.then(address);
                    auto piece = returned;
                    if (result.parts.length > 1)
                    {
                        auto taken = _function.extract(returnType, returned, i);
                        called = called.then(taken);
                        piece = taken.value;
                    }
                    called = called.then(Fragment.store(llvmPart(part), piece, address.value));
                }
            }
            auto unpacked = unpackStructure(e.type, result.type, image, 0, e.span);
            return called.then(unpacked);
        }
        if (isNullableHandle(e.type))
        {
            auto present = _function.result("icmp ne ptr %s, null".format(called.value));
            return called.then(present).withOperands([present.value, called.value]);
        }
        return endIfNever(called, e.type);
    }

    /// A `byval` or `sret` pointer parameter to C memory of the structure `type`, which LLVM needs
    /// only the size and alignment of. A copy on the stack is in whole 8-byte words, and aligned so,
    /// as clang declares it.
    private static string inMemory(string attribute, const CType type)
    {
        auto alignment = attribute == "byval" && type.alignment < 8 ? 8 : type.alignment;
        return "ptr %s([%s x i8]) align %s".format(attribute, type.size, alignment);
    }

    /// The address `offset` bytes into `image`.
    private Fragment byteAddress(string image, uint offset)
    {
        if (offset == 0) return Fragment.constant(image);
        return _function.result("getelementptr inbounds i8, ptr %s, i64 %s".format(image, offset));
    }

    /// Code writing `operands`, a value of the native structure `type`, into C's layout `layout` at
    /// `at` bytes into `image`: a `Bool` as a byte, and an option of a handle as a pointer that's
    /// null for `None`.
    private Fragment packStructure(Type type, const CType layout, const(string)[] operands, string image, uint at, Span span)
    {
        Fragment code;
        size_t next;
        foreach (i, field; _program.recordFields[type])
        {
            auto count = scalarsOf(field, span).length;
            auto held = operands[next .. next + count];
            next += count;
            auto c = layout.fields[i];
            if (c.type.kind == CKind.structure)
            {
                code = code.then(packStructure(field, c.type, held, image, at + c.offset, span));
                continue;
            }
            auto address = byteAddress(image, at + c.offset);
            code = code.then(address);
            if (c.type.kind == CKind.bool_)
            {
                auto byte_ = _function.convert("zext", "i1", held[0], "i8");
                code = code.then(byte_).then(Fragment.store("i8", byte_.value, address.value));
            }
            else if (isNullableHandle(field))
            {
                auto pointer = _function.result("select i1 %s, ptr %s, ptr null".format(held[0], held[1]));
                code = code.then(pointer).then(Fragment.store("ptr", pointer.value, address.value));
            }
            else code = code.then(Fragment.store(llvmScalar(c.type.kind), held[0], address.value));
        }
        return code;
    }

    /// Code reading a value of the native structure `type` out of C's layout `layout` at `at` bytes
    /// into `image`, with an operand for each of its scalars: a `Bool` is a byte that isn't 0, and an
    /// option of a handle is `None` for null.
    private Fragment unpackStructure(Type type, const CType layout, string image, uint at, Span span)
    {
        Fragment code;
        string[] operands;
        foreach (i, field; _program.recordFields[type])
        {
            auto c = layout.fields[i];
            if (c.type.kind == CKind.structure)
            {
                auto inner = unpackStructure(field, c.type, image, at + c.offset, span);
                code = code.then(inner);
                operands ~= inner.operands;
                continue;
            }
            auto address = byteAddress(image, at + c.offset);
            code = code.then(address);
            if (c.type.kind == CKind.bool_)
            {
                auto byte_ = _function.load("i8", address.value);
                auto set = _function.result("icmp ne i8 %s, 0".format(byte_.value));
                code = code.then(byte_).then(set);
                operands ~= set.value;
            }
            else if (isNullableHandle(field))
            {
                auto pointer = _function.load("ptr", address.value);
                auto present = _function.result("icmp ne ptr %s, null".format(pointer.value));
                code = code.then(pointer).then(present);
                operands ~= [present.value, pointer.value];
            }
            else
            {
                auto loaded = _function.load(llvmScalar(c.type.kind), address.value);
                code = code.then(loaded);
                operands ~= loaded.value;
            }
        }
        return code.withOperands(operands);
    }

    /// Whether `type` is an option of a native type, which crosses into C as a pointer that may be null.
    private bool isNullableHandle(Type type)
    {
        auto types = _program.types;
        return types.isOption(type) && (types.optionInner(type) in _program.nativeTypes) !is null;
    }

    /// The LLVM type of a C parameter, with the attribute that has the caller extend it after it.
    private static string llvmParam(Part part)
    {
        auto extension = extensionAttribute(part.extension);
        return extension is null ? llvmPart(part) : llvmPart(part) ~ " " ~ extension;
    }

    /// The LLVM type of a C result, with the attribute saying the callee extended it before it, as
    /// clang requires.
    private static string llvmResult(Part part)
    {
        auto extension = extensionAttribute(part.extension);
        return extension is null ? llvmPart(part) : extension ~ " " ~ llvmPart(part);
    }

    private static string extensionAttribute(Extension extension)
    {
        final switch (extension)
        {
            case Extension.none: return null;
            case Extension.zero: return "zeroext";
            case Extension.sign: return "signext";
        }
    }

    /// The LLVM type of `part` as it's passed: a structure's bytes as the integer of their size, or
    /// two of its floats as a vector, as clang passes them.
    private static string llvmPart(Part part)
    {
        if (part.type == CKind.integer) return "i%s".format(part.size * 8);
        if (part.type == CKind.floatPair) return "<2 x float>";
        return llvmScalar(part.type);
    }

    private static string llvmScalar(CKind kind)
    {
        final switch (kind)
        {
            case CKind.void_: return "void";
            case CKind.bool_: return "i1";
            case CKind.int8, CKind.uint8: return "i8";
            case CKind.int16, CKind.uint16: return "i16";
            case CKind.int32, CKind.uint32: return "i32";
            case CKind.int64, CKind.uint64: return "i64";
            case CKind.pointer: return "ptr";
            case CKind.float_: return "float";
            case CKind.double_: return "double";
            case CKind.structure, CKind.integer, CKind.floatPair: assert(0, "not a scalar");
        }
    }

    private Fragment emit(const Expr e, const IntrinsicCall call)
    {
        final switch (call.intrinsic)
        {
            case Intrinsic.write, Intrinsic.print:
                return emitPrint(call);
            case Intrinsic.readLine:
                return emitWithStatus("silver_readLine", call);
            case Intrinsic.readCount:
                return emitWithStatus("silver_readCount", call);
            case Intrinsic.writeStandard:
                return emitWithStatus("silver_writeStandard", call);
            case Intrinsic.flushStandard:
                return emitWithStatus("silver_flushStandard", call);
            case Intrinsic.readWhole:
                return emitWithStatus("silver_readWhole", call);
            case Intrinsic.writeWhole:
                return emitWithStatus("silver_writeWhole", call);
            case Intrinsic.exists:
                auto path = emitExpr(call.args[0]);
                return path.then(callRuntime("silver_exists", textOf(call.args[0], path.operands)));
            case Intrinsic.readEnvironment:
                return emitWithStatus("silver_readEnvironment", call);
            case Intrinsic.exit:
                return emitExit(call.args[0], call.args[1]);
            case Intrinsic.panic:
                return emitExplicitPanic(call.args[0], e.span);
            case Intrinsic.exitWithError:
                return emitExitWithError(call.args[0]);
            case Intrinsic.programArguments:
                // A `[String]`, handed back through the out slots as a String is.
                return callRuntimeForSlice("silver_arguments", []);
            case Intrinsic.bytes, Intrinsic.uncheckedString:
                // A String and an array of its bytes are the same slice of the same buffer.
                return emitExpr(call.args[0]);
            case Intrinsic.elementCopies:
                return callRuntime("silver_element_copies", []);
            case Intrinsic.toCString:
                auto text = emitExpr(call.args[0]);
                return text.then(callRuntime("silver_toCString", textOf(call.args[0], text.operands)));
            case Intrinsic.fromCString:
                return emitFromCString(call.args[0]);
            case Intrinsic.length, Intrinsic.get, Intrinsic.set, Intrinsic.update, Intrinsic.assert_, Intrinsic.expect, Intrinsic.uncheckedChar:
            case Intrinsic.hash, Intrinsic.countOnes:
                assert(0, "lowering makes `length` a Length, `assert` and `expect` a test, `uncheckedChar` a Convert, `hash` a derived function, `countOnes` a CountOnes, and the others operations on a Cell");
            case Intrinsic.min, Intrinsic.max, Intrinsic.abs, Intrinsic.copySign, Intrinsic.sqrt, Intrinsic.fma:
            case Intrinsic.floor, Intrinsic.ceil, Intrinsic.trunc, Intrinsic.round:
                return emitFloatOperation(e, call);
            case Intrinsic.derivedCompare:
                assert(0, "lowering expands `derivedCompare` into calls of `compare`");
            case Intrinsic.panics:
                return emitPanics(call.args[0], e.span);
        }
    }

    /// One of the float intrinsics as the LLVM intrinsic that does it, at `f64` or `f32`.
    private Fragment emitFloatOperation(const Expr e, const IntrinsicCall call)
    {
        import std.algorithm : all;
        import std.conv : to;

        auto types = _program.types;
        auto type = e.type;
        // Sema checks an intrinsic only by its name, so `lang` declares these only for floats.
        assert(type == types.float_ || type == types.float32, "the float intrinsics are declared only for Float and Float32");
        assert(call.args.all!(a => a.type == type || a.type == types.never), "a float intrinsic's arguments are of its type");
        string name;
        switch (call.intrinsic)
        {
            case Intrinsic.min: name = "minimum"; break;
            case Intrinsic.max: name = "maximum"; break;
            case Intrinsic.abs: name = "fabs"; break;
            case Intrinsic.copySign: name = "copysign"; break;
            default: name = call.intrinsic.to!string; break;
        }
        const(string)[][] operands;
        auto arguments = emitAll(call.args, operands);
        auto llType = llvmType(type, e.span);
        auto full = "llvm.%s.%s".format(name, type == types.float32 ? "f32" : "f64");
        string[] params, passed;
        foreach (i, held; operands)
        {
            params ~= llType;
            passed ~= "%s %s".format(llType, operandsOf(call.args[i], held, 1)[0]);
        }
        useIntrinsic("declare %s @%s(%s)".format(llType, full, params.join(", ")));
        return arguments.then(_function.result("call %s @%s(%s)".format(llType, full, passed.join(", "))));
    }

    /// `silver_write` or `silver_print` of the String lowering formatted the value to.
    private Fragment emitPrint(const IntrinsicCall call)
    {
        import std.conv : to;

        auto arg = call.args[0];
        auto value = emitExpr(arg);
        if (arg.type == _program.types.never) return value;
        auto name = "silver_" ~ call.intrinsic.to!string;
        return value.then(callRuntime(name, textOf(arg, value.operands))).withValue(null);
    }

    /// A call of the runtime's `name` with `call`'s arguments, as the `(Int32, String)` of the status it
    /// returns and the String it hands back through the out slots.
    private Fragment emitWithStatus(string name, const IntrinsicCall call)
    {
        Fragment arguments;
        string[] operands;
        foreach (arg; call.args)
        {
            auto value = emitExpr(arg);
            arguments = arguments.then(value);
            operands ~= scalarsOf(arg.type, arg.span) == sliceScalars ? textOf(arg, value.operands)
                : operandsOf(arg, value.operands, 1);
        }
        auto status = callRuntime(name, operands ~ outSlots());
        auto text = loadOutSlice();
        return arguments.then(status).then(text).withOperands(status.value ~ text.operands);
    }

    /// `fromCString(s)`: the runtime says whether the bytes are UTF-8, and hands back the String
    /// through the out slots, which makes the `String?`.
    private Fragment emitFromCString(const Expr pointer)
    {
        auto value = emitExpr(pointer);
        auto valid = callRuntime("silver_fromCString", operandOf(pointer, value) ~ outSlots());
        auto text = loadOutSlice();
        return value.then(valid).then(text).withOperands(valid.value ~ text.operands);
    }

    /// The out slots, as the arguments of a runtime call that hands back a String or array.
    private string[] outSlots()
    {
        _function.usesOutSlots = true;
        return [FunctionState.outData, FunctionState.outLength, FunctionState.outHeader];
    }

    /// The String or array a runtime call has just written to the out slots.
    private Fragment loadOutSlice()
    {
        auto data = _function.load("ptr", FunctionState.outData);
        auto length = _function.load("i64", FunctionState.outLength);
        auto header = _function.load("ptr", FunctionState.outHeader);
        return data.then(length).then(header).withOperands([data.value, length.value, header.value]);
    }

    /// The bytes of `e`'s value, a String or an array, as the runtime takes them: where they are and
    /// how many, without the buffer's header.
    private const(string)[] textOf(const Expr e, const string[] operands)
    {
        return operandsOf(e, operands, sliceScalars.length)[0 .. 2];
    }

    /// The header of what has no buffer to count.
    private string uncountedHeader()
    {
        useIntrinsic(uncountedDefinition);
        return uncounted;
    }

    /// A call to the runtime function `name`, which hands back a String or array through the out slots.
    private Fragment callRuntimeForSlice(string name, const string[] operands)
    {
        return callRuntime(name, operands ~ outSlots()).then(loadOutSlice());
    }

    /// A failure of the running test, which the runtime records. One that ends the test returns to
    /// its guard.
    private Fragment emit(const Expr e, const TestFailure failure)
    {
        auto text = emitExpr(*failure.message);
        auto parts = textOf(*failure.message, text.operands);
        if (!failure.ends) return text.then(callRuntime("silver_test_failed", parts)).withValue(null);
        return text.then(callRuntime("silver_test_stopped", parts))
            .then(Fragment.unreachable())
            .then(Fragment.label(_function.newLabel("after.stop")))
            .withValue(null);
    }

    /// `panics(work)`: `Some` of the message of the panic that ended `work`, or `None` if it returned.
    /// The work runs through a guard nested in the running test's.
    private Fragment emitPanics(const Expr work, Span span)
    {
        auto signature = signatureOf(work.type);
        auto returned = resultTypeOf(signature.ret, span);
        auto closure = emitExpr(work);
        auto parts = operandsOf(work, closure.operands, 2);
        auto code = _function.load("ptr", parts[0]);
        auto passing = isTailSignature(signature, span) ? [passingOf(signature, true, span)] : null;
        auto panicked = _function.call("i1", panicsGuard(returned, passing), ["ptr " ~ code.value, "ptr " ~ parts[1]]);

        auto noneLabel = _function.newLabel("panics.none");
        auto caughtLabel = _function.newLabel("panics.caught");
        auto doneLabel = _function.newLabel("panics.done");
        auto message = callRuntimeForSlice("silver_panics_message", []);
        auto scalars = ["i1"] ~ sliceScalars;
        auto result = merge(scalars, zeros(scalars), noneLabel, "true" ~ message.operands, caughtLabel);
        return closure.then(code).then(panicked)
            .then(Fragment.jump(noneLabel)).then(Fragment.label(noneLabel))
            .then(Fragment.branch(panicked.value, caughtLabel, doneLabel))
            .then(Fragment.label(caughtLabel)).then(message)
            .then(Fragment.jump(doneLabel))
            .then(Fragment.label(doneLabel)).then(result);
    }

    /// The guard for a `panics` call whose work returns the LLVM type `returned`, which says whether
    /// the work panicked. The runtime keeps the guard it runs under and puts it back afterwards,
    /// since nothing the guard computed before a jump back to it can be relied on after. Work that is called
    /// as a tail function has its `passing`.
    private string panicsGuard(string returned, const TailPassing[] passing)
    {
        auto key = passing.length > 0 ? "tail " ~ returned : returned;
        if (auto existing = key in _panicsGuards) return *existing;
        auto name = "@silver.panics.guard.%s".format(_panicsGuards.length);
        _panicsGuards[key] = name;
        auto inPlace = passing.length > 0 && passing[0].resultInPlace;
        auto call = (inPlace || returned == "void" ? "" : "%.r = ") ~ "call " ~ (passing.length > 0 ? "tailcc " : "")
            ~ (inPlace ? "void" : returned) ~ " %code(" ~ (inPlace ? "ptr %.result, " : "") ~ "ptr %env)";
        foreach (used; ["silver_panics_enter", "silver_panics_leave"]) _usedRuntime[used] = true;
        _thunkDefinitions ~= "define private i1 %s(ptr %%code, ptr %%env) #0 noinline {\n.entry:\n".format(name)
            ~ (inPlace ? "  %%.result = alloca %s\n".format(returned) : "")
            ~ "  call void @silver_panics_enter(ptr @silver.test.jump)\n"
            ~ "  %frame = call ptr @llvm.frameaddress.p0(i32 0)\n"
            ~ "  store ptr %frame, ptr @silver.test.jump\n"
            ~ "  %stack = call ptr @llvm.stacksave.p0()\n"
            ~ "  %slot = getelementptr [5 x ptr], ptr @silver.test.jump, i64 0, i64 2\n"
            ~ "  store ptr %stack, ptr %slot\n"
            ~ "  %jumped = call i32 @llvm.eh.sjlj.setjmp(ptr @silver.test.jump)\n"
            ~ "  %fresh = icmp eq i32 %jumped, 0\n"
            ~ "  br i1 %fresh, label %run, label %done\nrun:\n"
            ~ "  " ~ call ~ "\n"
            ~ "  br label %done\ndone:\n"
            ~ "  %panicked = phi i1 [ false, %run ], [ true, %.entry ]\n"
            ~ "  call void @silver_panics_leave(ptr @silver.test.jump)\n"
            ~ "  ret i1 %panicked\n}\n";
        return name;
    }

    /// `panic(message)`, which says where it is as other panics do.
    private Fragment emitExplicitPanic(const Expr message, Span span)
    {
        auto text = emitExpr(message);
        return text
            .then(callRuntime("silver_panic_message", cString(located(span)) ~ textOf(message, text.operands)))
            .then(Fragment.unreachable())
            .then(Fragment.label(_function.newLabel("after.panic")))
            .withValue(null);
    }

    /// `exit(status)`: the runtime writes out the program's output and ends it. `location` is where it was called.
    private Fragment emitExit(const Expr status, const Expr location)
    {
        auto value = emitExpr(status);
        auto where = emitExpr(location);
        return value.then(where)
            .then(callRuntime("silver_exit", operandsOf(status, value.operands, 1) ~ textOf(location, where.operands)))
            .then(Fragment.unreachable())
            .then(Fragment.label(_function.newLabel("after.exit")))
            .withValue(null);
    }

    /// `main` returned an error, which `message` is, formatted.
    private Fragment emitExitWithError(const Expr message)
    {
        auto text = emitExpr(message);
        return text
            .then(callRuntime("silver_exit_error", textOf(message, text.operands)))
            .then(Fragment.unreachable())
            .then(Fragment.label(_function.newLabel("after.exit")))
            .withValue(null);
    }

    /// An integer as the runtime takes it: 64 bits, sign- or zero-extended.
    private Fragment widened(Type type, string value, Span span)
    {
        auto info = _program.types.integerOf(type);
        if (info.bits == 64) return Fragment.constant(value);
        return _function.convert(info.signed ? "sext" : "zext", llvmType(type, span), value, "i64");
    }

    /// A Prim's operands share one type, except a shift's amount, so the first one's type says
    /// which instruction each operation is.
    private Fragment emit(const Expr e, const Prim prim)
    {
        auto types = _program.types;
        auto operandType = prim.args[0].type;

        if (prim.op == PrimOp.Append)
        {
            auto element = scalarsOf(elementOf(e.type), e.span);
            auto appended = prim.args[1].kind.match!(
                (const ArrayLit literal) => element.length > 0 && literal.elements.length > 0
                    ? emitAppendElements(prim.args[0], literal, elementOf(e.type), e.span) : Fragment.init,
                _ => Fragment.init,
            );
            if (appended.operands.length > 0) return appended;
        }

        const(string)[][] operands;
        auto arguments = emitAll(prim.args, operands);
        /// Each argument as a parent that wants `count` scalars of each uses it.
        const(string)[][] each(size_t count)
        {
            const(string)[][] result;
            foreach (i, held; operands) result ~= operandsOf(prim.args[i], held, count);
            return result;
        }

        switch (prim.op)
        {
            case PrimOp.Concat:
                return arguments.then(emitConcat(each(sliceScalars.length), elementOf(e.type), e.span));
            case PrimOp.Append:
                auto slices = each(sliceScalars.length);
                return arguments.then(emitAppend(slices[0], slices[1], elementOf(e.type), e.span));
            case PrimOp.Format:
                return arguments.then(emitFormat(operandType, operands[0], e.span));
            case PrimOp.Hash:
                auto width = operandType == types.never ? 1 : scalarsOf(operandType, e.span).length;
                return arguments.then(emitHash(operandType, each(width)[0], e.span));
            default:
                break;
        }

        // `()` has one value, so comparing two is a constant. A `Never`, which `None` can be an option of,
        // has none, so two are never compared.
        if (operandType == types.unit || operandType == types.never) return arguments.then(Fragment.constant(prim.op == PrimOp.Equal ? "true" : "false"));
        if (types.isFunction(operandType) || operandType in _program.cellContents || operandType in _program.nativeTypes)
        {
            assert(prim.op == PrimOp.Equal || prim.op == PrimOp.NotEqual,
                "function values, Refs and native types are only compared for equality");
            Fragment same;
            if (types.isFunction(operandType))
            {
                auto closures = each(2);
                same = emitFunctionEquality(closures[0], closures[1]);
            }
            else
            {
                auto cells = each(1);
                same = _function.result("icmp eq ptr %s, %s".format(cells[0][0], cells[1][0]));
            }
            if (prim.op == PrimOp.Equal) return arguments.then(same);
            return arguments.then(same).then(_function.result("xor i1 %s, true".format(same.value)));
        }
        if (operandType == types.string_)
        {
            auto strings = each(sliceScalars.length);
            return arguments.then(emitStringComparison(prim.op, strings[0][0 .. 2], strings[1][0 .. 2]));
        }
        return arguments.then(operation(prim, operandType, each(1).map!(held => held[0]).array, e.span));
    }

    /// `prim.op` on `operands`, which have been evaluated already.
    private Fragment operation(const Prim prim, Type operandType, const string[] operands, Span span)
    {
        auto types = _program.types;
        auto type = llvmType(operandType, span);
        auto isFloat = types.isFloat(operandType);
        auto isInteger = types.isInteger(operandType);
        auto signed = isInteger && types.integerOf(operandType).signed;
        /// `op` on the operands, written after it, into a new temp.
        Fragment instruction(string op, string operands)
        {
            return _function.result("%s %s %s".format(op, type, operands));
        }
        auto both = operands.length == 2 ? operands[0] ~ ", " ~ operands[1] : null;

        final switch (prim.op)
        {
            case PrimOp.Add, PrimOp.Subtract, PrimOp.Multiply:
                if (!isFloat) return emitChecked(prim.op, operandType, operands[0], operands[1], span);
                return instruction(prim.op == PrimOp.Add ? "fadd" : prim.op == PrimOp.Subtract ? "fsub" : "fmul", both);
            case PrimOp.Divide, PrimOp.Modulo:
                auto isDivide = prim.op == PrimOp.Divide;
                if (isFloat) return instruction(isDivide ? "fdiv" : "frem", both);
                auto checks = emitDivisionChecks(operandType, operands[0], operands[1], span);
                return checks.then(instruction(isDivide ? (signed ? "sdiv" : "udiv") : (signed ? "srem" : "urem"), both));
            case PrimOp.Negate:
                // `fneg` rather than `fsub -0.0, x`, which gets -0.0 wrong.
                if (!isFloat) return emitChecked(PrimOp.Subtract, operandType, "0", operands[0], span);
                return instruction("fneg", operands[0]);
            case PrimOp.WrappingAdd: return instruction("add", both);
            case PrimOp.WrappingSubtract: return instruction("sub", both);
            case PrimOp.WrappingMultiply: return instruction("mul", both);
            case PrimOp.BitAnd: return instruction("and", both);
            case PrimOp.BitOr: return instruction("or", both);
            case PrimOp.BitXor: return instruction("xor", both);
            case PrimOp.BitNot: return instruction("xor", operands[0] ~ ", -1");
            case PrimOp.Not: return instruction("xor", operands[0] ~ ", true");
            case PrimOp.ShiftLeft, PrimOp.ShiftRight:
                auto count = emitShiftAmount(operandType, prim.args[1].type, operands[1], span);
                return count.then(instruction(prim.op == PrimOp.ShiftLeft ? "shl" : signed ? "ashr" : "lshr",
                    operands[0] ~ ", " ~ count.value));
            // `!=` is unordered so that comparing with NaN is true, as IEEE says it is.
            case PrimOp.Equal, PrimOp.NotEqual, PrimOp.Less, PrimOp.LessEqual, PrimOp.Greater, PrimOp.GreaterEqual:
                auto predicate = comparison(prim.op, isFloat, isInteger && !signed);
                return instruction((isFloat ? "fcmp " : "icmp ") ~ predicate, both);
            case PrimOp.CountOnes:
                useIntrinsic("declare i64 @llvm.ctpop.i64(i64)");
                return _function.result("call i64 @llvm.ctpop.i64(i64 %s)".format(operands[0]));
            case PrimOp.Concat, PrimOp.Append, PrimOp.Format, PrimOp.Hash:
                assert(0, "handled by the caller");
        }
    }

    private static string comparison(PrimOp op, bool isFloat, bool unsigned)
    {
        switch (op)
        {
            case PrimOp.Equal: return isFloat ? "oeq" : "eq";
            case PrimOp.NotEqual: return isFloat ? "une" : "ne";
            case PrimOp.Less: return isFloat ? "olt" : unsigned ? "ult" : "slt";
            case PrimOp.LessEqual: return isFloat ? "ole" : unsigned ? "ule" : "sle";
            case PrimOp.Greater: return isFloat ? "ogt" : unsigned ? "ugt" : "sgt";
            case PrimOp.GreaterEqual: return isFloat ? "oge" : unsigned ? "uge" : "sge";
            default: assert(0, "not a comparison");
        }
    }

    /// `lhs op rhs` for two Strings, from the sign of the runtime's answer.
    private Fragment emitStringComparison(PrimOp op, const string[] lhs, const string[] rhs)
    {
        auto order = callRuntime("silver_string_compare", lhs ~ rhs);
        return order.then(_function.result("icmp %s i32 %s, 0".format(comparison(op, false, false), order.value)));
    }

    /// A primitive or function value as a String, as `print` shows it.
    private Fragment emitFormat(Type type, const string[] value, Span span)
    {
        auto types = _program.types;
        if (types.isInteger(type))
        {
            auto wide = widened(type, value[0], span);
            return wide.then(callRuntimeForSlice(types.integerOf(type).signed ? "silver_format_int" : "silver_format_uint",
                [wide.value]));
        }
        if (type == types.float_) return callRuntimeForSlice("silver_format_float", value);
        if (type == types.float32) return callRuntimeForSlice("silver_format_float32", value);
        if (type == types.bool_) return callRuntimeForSlice("silver_format_bool", value);
        if (type == types.char_) return callRuntimeForSlice("silver_format_char", value);
        if (type in _program.nativeTypes) return callRuntimeForSlice("silver_format_address", value);
        assert(types.isFunction(type), "lowering formats anything but a primitive or a function itself");
        auto name = loadScalars(flatLayout(descriptorScalars), value[0], 1, 2);
        return name.withOperands(name.operands ~ uncountedHeader());
    }

    /// `lhs op rhs` through LLVM's overflow intrinsic, panicking if the result doesn't fit.
    private Fragment emitChecked(PrimOp op, Type type, string lhs, string rhs, Span span)
    {
        auto llType = llvmType(type, span);
        auto name = op == PrimOp.Add ? "add" : op == PrimOp.Subtract ? "sub" : "mul";
        auto intrinsic = "llvm.%s%s.with.overflow.%s".format(_program.types.integerOf(type).signed ? "s" : "u", name, llType);
        auto pairType = "{ %s, i1 }".format(llType);
        useIntrinsic("declare %s @%s(%s, %s)".format(pairType, intrinsic, llType, llType));

        auto pair = _function.call(pairType, "@" ~ intrinsic, [llType ~ " " ~ lhs, llType ~ " " ~ rhs]);
        auto value = _function.extract(pairType, pair.value, 0);
        auto overflowed = _function.extract(pairType, pair.value, 1);
        auto check = emitPanicIf(overflowed.value, span, "Integer overflow");
        return pair.then(value).then(overflowed).then(check).withValue(value.value);
    }

    /// Dividing by zero, and the most negative value by -1, are undefined in LLVM, so both panic first.
    private Fragment emitDivisionChecks(Type type, string lhs, string rhs, Span span)
    {
        auto info = _program.types.integerOf(type);
        auto llType = llvmType(type, span);
        auto isZero = _function.result("icmp eq %s %s, 0".format(llType, rhs));
        auto byZero = isZero.then(emitPanicIf(isZero.value, span, "Division by zero"));
        if (!info.signed) return byZero;

        auto isMin = _function.result("icmp eq %s %s, -%s".format(llType, lhs, info.minMagnitude));
        auto isMinusOne = _function.result("icmp eq %s %s, -1".format(llType, rhs));
        auto overflows = _function.result("and i1 %s, %s".format(isMin.value, isMinusOne.value));
        auto check = emitPanicIf(overflows.value, span, "Integer overflow");
        return byZero.then(isMin).then(isMinusOne).then(overflows).then(check).withValue(null);
    }

    /// The amount can be of any integer type, so it's checked at 64 bits, unsigned: a negative
    /// amount sign-extends to a huge one and fails the same check. Then it's made `type`'s width,
    /// which is the fragment's value.
    private Fragment emitShiftAmount(Type type, Type amountType, string amount, Span span)
    {
        auto bits = _program.types.integerOf(type).bits;
        auto wide = widened(amountType, amount, span);
        auto tooFar = _function.result("icmp uge i64 %s, %s".format(wide.value, bits));
        auto checked = wide.then(tooFar).then(emitPanicIf(tooFar.value, span, "Shift amount is out of range"));
        if (bits == 64) return checked.withValue(wide.value);
        return checked.then(_function.convert("trunc", "i64", wide.value, llvmType(type, span)));
    }

    /// `T(x)`: a number made another number type, panicking if it doesn't fit.
    private Fragment emit(const Expr e, const Convert convert)
    {
        auto types = _program.types;
        auto value = emitExpr(*convert.value);
        auto source = convert.value.type;
        auto target = e.type;
        if (source == target) return value;

        if (types.isFloat(target))
        {
            auto result = llvmType(target, e.span);
            if (types.isFloat(source))
            {
                auto opcode = target == types.float32 ? "fptrunc" : "fpext";
                return value.then(_function.convert(opcode, llvmType(source, e.span), value.value, result));
            }
            auto signed = types.integerOf(source).signed;
            return value.then(_function.convert(signed ? "sitofp" : "uitofp", llvmType(source, e.span), value.value, result));
        }

        auto to = types.integerOf(target);
        auto message = "Value is out of range for %sInt%s".format(to.signed ? "" : "U", to.bits);
        if (types.isFloat(source))
        {
            // Checked as a `double`, which holds every `float` exactly, so the limits are the same
            // exact values for both.
            Fragment widen;
            auto operand = value.value;
            if (source == types.float32)
            {
                widen = _function.convert("fpext", "float", operand, "double");
                operand = widen.value;
            }
            return value.then(widen).then(emitFloatToIntegerCheck(operand, to, e.span, message))
                .then(_function.convert(to.signed ? "fptosi" : "fptoui", "double", operand, llvmType(target, e.span)));
        }

        auto from = types.integerOf(source);
        auto checks = emitIntegerRangeCheck(value.value, llvmType(source, e.span), from, to, e.span, message);
        auto converted = value.then(checks);
        if (from.bits == to.bits) return converted.withValue(value.value);
        auto opcode = to.bits < from.bits ? "trunc" : from.signed ? "sext" : "zext";
        return converted.then(_function.convert(opcode, llvmType(source, e.span), value.value, llvmType(target, e.span)));
    }

    /// Panics unless `value` of `from`'s type is between `to`'s bounds. Each bound is only
    /// compared when `from` can get past it, so the constant always fits `from`'s type.
    private Fragment emitIntegerRangeCheck(string value, string llType, IntegerInfo from, IntegerInfo to,
        Span span, string message)
    {
        Fragment checks;
        if (from.minMagnitude > to.minMagnitude)
        {
            auto inRange = _function.result("icmp sge %s %s, %s%s".format(llType, value,
                to.minMagnitude == 0 ? "" : "-", to.minMagnitude));
            auto outOfRange = _function.result("xor i1 %s, true".format(inRange.value));
            checks = checks.then(inRange).then(outOfRange).then(emitPanicIf(outOfRange.value, span, message));
        }
        if (from.maxValue > to.maxValue)
        {
            auto tooLarge = _function.result("icmp %s %s %s, %s".format(from.signed ? "sgt" : "ugt", llType, value, to.maxValue));
            checks = checks.then(tooLarge).then(emitPanicIf(tooLarge.value, span, message));
        }
        return checks.withValue(null);
    }

    /// Panics unless `value`, truncated toward zero, fits `to`. The comparisons are ordered,
    /// so NaN fails them, and `fptosi`/`fptoui` are undefined for anything that gets past them.
    private Fragment emitFloatToIntegerCheck(string value, IntegerInfo to, Span span, string message)
    {
        double limit = 2.0 ^^ (to.signed ? to.bits - 1 : to.bits);
        // The lowest value that fits, or the highest one below that doesn't.
        auto lowest = to.signed && to.bits == 64;
        double lower = !to.signed ? -1.0 : lowest ? -limit : -limit - 1;
        auto aboveLower = _function.result("fcmp %s double %s, %s".format(lowest ? "oge" : "ogt", value, floatConstant(lower)));
        auto belowUpper = _function.result("fcmp olt double %s, %s".format(value, floatConstant(limit)));
        auto fits = _function.result("and i1 %s, %s".format(aboveLower.value, belowUpper.value));
        auto fails = _function.result("xor i1 %s, true".format(fits.value));
        return aboveLower.then(belowUpper).then(fits).then(fails).then(emitPanicIf(fails.value, span, message))
            .withValue(null);
    }

    /// Panics with `message` and the location of `span` if the `i1` operand `condition` is true,
    /// through the function's one call of `silver_panic` (`emitPanicBlock`).
    private Fragment emitPanicIf(string condition, Span span, string message)
    {
        auto panicLabel = _function.newLabel("panic");
        auto okLabel = _function.newLabel("ok");
        _function.panics ~= [panicLabel, cString(located(span)), cString(message)];
        return Fragment.branch(condition, panicLabel, okLabel)
            .then(Fragment.label(panicLabel))
            .then(Fragment.jump(FunctionState.panicBlock))
            .then(Fragment.label(okLabel));
    }

    /// The call of `silver_panic` that each of the function's checks goes to, with the location
    /// and message of the one that failed. LLVM's inliner counts every call in a function, so a
    /// call for each check would make a small function with several too costly to inline.
    private Fragment emitPanicBlock()
    {
        auto panics = _function.panics;
        if (panics.length == 0) return Fragment.init;
        string incoming(size_t at) => panics.map!(p => "[ %s, %%%s ]".format(p[at], p[0])).join(", ");
        auto location = _function.result("phi ptr " ~ incoming(1));
        auto message = _function.result("phi ptr " ~ incoming(2));
        return Fragment.label(FunctionState.panicBlock).then(location).then(message)
            .then(callRuntime("silver_panic", [location.value, message.value]))
            .then(Fragment.unreachable());
    }

    /// Panics with `message` and the location of `span`, ending the current block.
    private Fragment emitPanic(Span span, string message)
    {
        return callRuntime("silver_panic", [cString(located(span)), cString(message)])
            .then(Fragment.unreachable());
    }

    /// Either arm's value, through a phi for each scalar. An arm that leaves, being `Never`, has
    /// none, and the phis take `undef` from wherever its dead block ends.
    private Fragment emit(const Expr e, const If if_)
    {
        return emitIf(e, if_, &emitExpr);
    }

    /// An `If` whose arms are generated by `arm`.
    private Fragment emitIf(const Expr e, const If if_, Fragment delegate(const Expr) arm)
    {
        auto condition = emitExpr(*if_.condition);
        auto thenLabel = _function.newLabel("then");
        auto elseLabel = _function.newLabel("else");
        auto mergeLabel = _function.newLabel("merge");
        auto trueBody = Fragment.label(thenLabel).then(arm(*if_.trueBody));
        auto falseBody = Fragment.label(elseLabel).then(arm(*if_.falseBody));
        auto code = condition
            .then(Fragment.branch(condition.value, thenLabel, elseLabel))
            .then(trueBody).then(Fragment.jump(mergeLabel))
            .then(falseBody).then(Fragment.jump(mergeLabel))
            .then(Fragment.label(mergeLabel));

        auto scalars = scalarsOf(e.type, e.span);
        if (scalars.length == 0) return code.withValue(null);
        return code.then(merge(scalars, operandsOf(*if_.trueBody, trueBody.operands, scalars.length), trueBody.endBlock,
            operandsOf(*if_.falseBody, falseBody.operands, scalars.length), falseBody.endBlock));
    }

    private Fragment emit(const Expr e, const Block block)
    {
        Fragment statements;
        foreach (statement; block.statements)
        {
            statements = statements.then(emitStmt(statement));
        }
        return block.result is null ? statements.withValue(null) : statements.then(emitExpr(*block.result));
    }

    /// `e` where its value is what the function returns, followed by what is kept where it returns
    /// (`keptOnReturn`). A call there gets them once its arguments are worked out and before it's
    /// made, so it stays in tail position, which LLVM needs to make it a jump.
    private Fragment emitTail(const Expr e)
    {
        if (_function.again && callsItself(_function.index, e)) return emitAgain(e);
        if (_function.tailKept.length == 0 && _function.open.length == 0 && !_function.again) return emitExpr(e);
        return e.kind.match!(
            (const If if_) => emitIf(e, if_, &emitTail),
            (const Block block) {
                Fragment statements;
                foreach (statement; block.statements) statements = statements.then(emitStmt(statement));
                if (block.result is null) return statements.then(keptOnReturn(e.span)).withValue(null);
                return statements.then(emitTail(*block.result));
            },
            (const Call call) => emitCall(e, calleeOf(call), true),
            (const CallClosure call) => emitCall(e, calleeOf(call), true),
            (_) => keepingOnReturn(e, emitExpr(e)),
        );
    }

    /// `value`, the value of `e`, which the function returns, then what's kept there.
    private Fragment keepingOnReturn(const Expr e, Fragment value)
    {
        return value.then(keptOnReturn(e.span)).withOperands(value.operands);
    }

    /// What's kept where the function returns from the code being generated. A recursive function
    /// can be made a loop by LLVM, and then its params are locals of that loop and are kept where
    /// it's left; and every loop being generated is left without passing its end.
    private Fragment keptOnReturn(Span span)
    {
        const(Local)[] locals = _function.tailKept;
        foreach_reverse (open; _function.open) locals ~= keptBy(open);
        return keepAlive(locals, span);
    }

    private Fragment emit(const Expr e, const Loop loop)
    {
        auto targets = LoopTargets(_function.newLabel("loop"), _function.newLabel("loop.end"));
        _function.loops[loop.label] = targets;
        _function.open ~= loop.label;
        auto body = emitExpr(*loop.body);
        _function.open.length--;
        auto kept = keptBy(loop.label);
        // A loop nothing leaves has no end to keep them at, and LLVM can remove every way out of
        // one that can, leaving its end unreachable. Only a loop that calls something can
        // allocate, and one that calls something it can't inline isn't vectorized anyway.
        auto leaves = (loop.label in _function.slots.left) !is null;
        auto atHead = !leaves || callsOutside(body) ? keepAlive(kept, e.span) : Fragment.init;
        return Fragment.jump(targets.head)
            .then(Fragment.label(targets.head))
            .then(atHead)
            .then(body)
            .then(Fragment.jump(targets.head))
            .then(Fragment.label(targets.end))
            .then(keepAlive(kept, e.span))
            .withValue(null);
    }

    private Fragment emit(const Expr e, const Break jump)
    {
        return keepLeaving(jump.label, e.span).then(leaveTo(_function.loops[jump.label].end));
    }

    private Fragment emit(const Expr e, const Continue jump)
    {
        return keepLeaving(jump.label, e.span).then(leaveTo(_function.loops[jump.label].head));
    }

    /// Whether `code` calls something that returns and that LLVM won't inline away: the runtime
    /// other than its panics, a native, a function value, or a recursive function. Other Silver
    /// functions are left out, since a loop calling one may vectorize once it's inlined.
    private bool callsOutside(const Fragment code)
    {
        import std.algorithm : startsWith;
        import std.string : indexOf;

        // What doesn't return, and what only reads a number, which can't collect.
        static immutable noReturn = ["@silver_panic(", "@silver_panic_message(", "@silver_exit_error(", "@silver_exit(",
            "@silver_test_stopped(", "@silver_element_copies("];
        foreach (line; code.code)
        {
            // `call [convention ]type callee(arguments)`, as `FunctionState.call` writes it.
            auto at = line.indexOf("call ");
            if (at < 0) continue;
            auto rest = line[at + "call ".length .. $];
            if (rest.startsWith("asm ")) continue;
            foreach (convention; ["ccc ", "tailcc "]) if (rest.startsWith(convention)) rest = rest[convention.length .. $];
            auto typeEnd = rest.startsWith("{") ? rest.indexOf("} ") + 1 : rest.indexOf(" ");
            auto name = rest[typeEnd + 1 .. $];
            if (name.startsWith("%")) return true;
            if (name.startsWith("@\""))
            {
                auto end = name.indexOf("\"(", 2);
                if (end > 0 && (name[0 .. end + 1] in _recursiveNames) !is null) return true;
                continue;
            }
            if (["@llvm.", "@.", "@silver."].any!(p => name.startsWith(p))) continue;
            if (noReturn.any!(n => name.startsWith(n))) continue;
            return true;
        }
        return false;
    }

    private const(Local)[] keptBy(size_t label)
    {
        auto kept = label in _function.slots.kept;
        return kept is null ? null : *kept;
    }

    /// What the loops inside the one labelled `label` keep, for a jump that leaves them all
    /// without passing their ends.
    private Fragment keepLeaving(size_t label, Span span)
    {
        const(Local)[] locals;
        foreach_reverse (open; _function.open)
        {
            if (open == label) break;
            locals ~= keptBy(open);
        }
        return keepAlive(locals, span);
    }

    /// Makes LLVM keep each of `locals`' pointers, as its slot holds them now, somewhere until this
    /// point. The collector is conservative and finds an object only through a pointer into it,
    /// while LLVM may keep only a pointer derived from one: a loop reading `xs[i - k]` can hold
    /// `xs - 8k`, which is in no block of ours, and drop `xs`. Each `asm` is opaque, so the value
    /// it's given has to be kept in a register or the frame up to it, which the collector scans;
    /// it touches no memory LLVM can see but what it's given, so nothing else is held back. A loop
    /// keeps the locals declared before it that it names where it's left, which is outside it, and
    /// at its head only when it calls something that stays a call, so a loop that becomes free of
    /// calls is optimized as before. This covers the shapes known to need it; it isn't a proof.
    ///
    /// A value wider than `narrowest` is in memory already, so its memory is kept (`keepInMemory`).
    /// A narrower one's pointers are loaded and go to as few `asm`s as their registers allow, which
    /// leaves the slot free to be promoted, as a range's state must be to be optimized; LLVM's
    /// inliner counts each `asm` as a call, and a range's `next` that's left a loop is otherwise
    /// too costly to inline.
    private Fragment keepAlive(const(Local)[] locals, Span span)
    {
        import std.range : iota;

        enum perAsm = 6;
        Fragment code;
        string[] values;
        void flush()
        {
            if (values.length == 0) return;
            code = code.then(Fragment.instruction("call void asm sideeffect \"\", \"%-(%s,%)\"(%-(ptr %s, %)) #1"
                .format(values.map!(_ => "r"), values)));
            values = null;
        }
        bool[const(Local)] seen;
        foreach (local; locals)
        {
            if (local in seen) continue;
            seen[local] = true;
            auto slot = _function.slots[local];
            if (slot is null) continue;
            auto layout = layoutOf(local.type, span);
            // Where the elements are is kept; their buffer's header is in the same block.
            auto headers = countedAt(local.type, span).map!(counted => counted.header).array;
            auto pointers = layout.scalars.length.iota.filter!(i => layout.scalars[i] == "ptr" && !headers.canFind(i));
            if (pointers.empty) continue;
            if (layout.width > narrowest)
            {
                code = code.then(keepInMemory(layout, slot));
                continue;
            }
            foreach (i; pointers)
            {
                auto value = loadScalars(layout, slot, i, 1);
                code = code.then(value);
                values ~= value.value;
                if (values.length == perAsm) flush();
            }
        }
        flush();
        return code.withValue(null);
    }

    /// Makes LLVM keep the value laid out as `layout` at `pointer` in that memory, as it is now,
    /// until this point. The `asm` reads it, so every store before it stays, and writes nothing,
    /// so what's loaded from it before can be used after: a loop's pointers aren't loaded again
    /// on each iteration. Without the read, LLVM deletes the stores, and the memory it keeps holds
    /// nothing.
    private Fragment keepInMemory(Layout layout, string pointer)
    {
        return Fragment.instruction("call void asm sideeffect \"\", \"*m\"(ptr readonly nocapture elementtype(%s) %s) #2"
            .format(layout.type, pointer));
    }

    private Fragment emit(const Expr e, const Return return_)
    {
        auto scalars = _function.returnLayout.scalars;
        Fragment value;
        Fragment leave;
        if (scalars.length > 1)
        {
            value = emitInto(*return_.value, _function.returnLayout, FunctionState.resultSlot, true);
            leave = Fragment.jump(FunctionState.returnBlock);
        }
        else
        {
            value = emitTail(*return_.value);
            auto operands = operandsOf(*return_.value, value.operands, scalars.length);
            leave = Fragment.ret(structOf(scalars), operands.length == 0 ? null : operands[0]);
        }
        return value.then(leave)
            .then(Fragment.label(_function.newLabel("after.return")))
            .withValue(null);
    }

    /// Goes to `target`. What follows is never reached, but needs a block to be in.
    private Fragment leaveTo(string target)
    {
        return Fragment.jump(target).then(Fragment.label(_function.newLabel("after.jump")));
    }

    /// A statement's code, which has no value.
    private Fragment emitStmt(const Stmt s)
    {
        return s.kind.match!(kind => emit(s, kind)).withValue(null);
    }

    /// A value that is only looked at where it already is isn't loaded, and one that only has its counts
    /// raised there has no more than its headers loaded.
    private Fragment emit(const Stmt s, const Eval eval)
    {
        if (auto raised = dupped(eval.expr))
        {
            auto at = placeOf(*raised);
            if (at.pointer !is null) return at.code.then(countStored(1, raised.type, at.layout, at.pointer, at.offset, s.span));
        }
        auto place = placeOf(eval.expr);
        return place.pointer is null ? emitExpr(eval.expr) : place.code;
    }

    /// A local that is itself with one field replaced, or a field of that field and so on down one
    /// path, has only the field at the end of the path written, when working out its value can't
    /// assign the local. That value is worked out before anything is written, and a field that is a
    /// struct of its own is copied from where its value already is, which is the field itself or
    /// apart from it, since a struct can't hold itself. Any other value, the local with two fields
    /// replaced included, might read the local while it's being evaluated, so it's evaluated first
    /// and then written; lowering replaces a `with`'s fields one at a time in a temporary.
    private Fragment emit(const Stmt s, const Assign assign)
    {
        assert(assign.local !in _function.slots.borrowed, "lowering assigns no param that isn't mutable");
        auto slot = _function.slots[assign.local];
        if (slot is null) return emitExpr(assign.value);
        auto layout = layoutOf(assign.local.type, s.span);

        // A block's statements run before anything is written, as they would before its value was
        // worked out: `a.b.c = v` is the local with a field replaced after `v` is in a `let`.
        Fragment code;
        const(Expr)* value = &assign.value;
        for (auto result = blockResult(*value); result !is null; result = blockResult(*value))
        {
            code = code.then(blockStatements(*value));
            value = result;
        }

        Replaced leaf;
        if (layout.width > 1 && replacesPath(*value, assign.local, assign.local.type, null, 0, leaf, s.span))
        {
            if (!isBoxedField(leaf.holder, leaf.index))
            {
                auto part = layoutOf(fieldTypes(leaf.holder)[leaf.index], s.span);
                auto inside = addressOf(Place(Fragment.init, slot, layout, leaf.offset, part.width), part);
                if (inside.value !is null)
                {
                    auto source = sourceOf(*leaf.value, part);
                    return code.then(inside).then(source.code).withValue(null).then(write(source, part, inside.value));
                }
            }
            auto held = emitHeld(leaf.holder, leaf.index, *leaf.value, s.span);
            return code.then(held).withValue(null).then(storeScalars(layout, slot, leaf.offset, held.operands));
        }
        auto source = sourceOf(*value, layout);
        return code.then(source.code).withValue(null).then(write(source, layout, slot));
    }

    /// The value at the end of `e` when it is a block, and otherwise nothing.
    private static const(Expr)* blockResult(const Expr e)
    {
        return e.kind.match!(
            (const Block block) => block.result,
            _ => null,
        );
    }

    /// What `e` raises the counts of when it's a `Dup`, and otherwise nothing.
    private static const(Expr)* dupped(const Expr e)
    {
        return e.kind.match!(
            (const Dup dup) => dup.value,
            _ => null,
        );
    }

    /// The code of the statements of `e`, which is a block.
    private Fragment blockStatements(const Expr e)
    {
        Fragment code;
        e.kind.match!(
            (const Block block) {
                foreach (statement; block.statements) code = code.then(emitStmt(statement));
            },
            (_) {},
        );
        return code;
    }

    /// The field a local with a field replaced has replaced: field `index` of the record of type
    /// `holder`, whose scalars start at `offset` among the local's, and its new value.
    private struct Replaced
    {
        Type holder;
        size_t index;
        size_t offset;
        const(Expr)* value;
    }

    /// Whether `e` is what `local` holds at `path`, which is laid out as `type` from scalar `offset`
    /// of the local on, with one field replaced: by a value that assigns nothing, or by what the
    /// local holds at that field with one of its own replaced, and so on. `leaf` is then the field
    /// at the end. A boxed field is made anew, so the path stops at one.
    private bool replacesPath(const Expr e, const Local local, Type type, const size_t[] path, size_t offset,
        ref Replaced leaf, Span span)
    {
        return e.kind.match!(
            (const Update update) {
                if (!isPathOf(*update.object, local, path)) return false;
                auto at = offset + storedAt(type, update.index, span).offset;
                if (!isBoxedField(type, update.index)
                    && replacesPath(*update.value, local, fieldTypes(type)[update.index], path ~ update.index, at, leaf, span))
                {
                    return true;
                }
                if (!assignsNothing(*update.value)) return false;
                leaf = Replaced(type, update.index, at, update.value);
                return true;
            },
            _ => false,
        );
    }

    /// Adds to `targets` every function `e` calls or makes a function value of, which is what
    /// LLVM can inline or call, and to `made` those it makes a function value of. `opaque` is set
    /// when it calls what the call graph can't see: a function value, a native or an intrinsic,
    /// or a comparison or hash of function values, which reaches their captures' functions.
    private void collectCalls(const Expr e, ref bool[size_t] targets, ref bool[size_t] made, ref bool opaque)
    {
        void all(const Expr[] exprs)
        {
            foreach (ref expr; exprs) collectCalls(expr, targets, made, opaque);
        }

        void inStmt(const Stmt s)
        {
            s.kind.match!(
                (const Let let) => collectCalls(let.value, targets, made, opaque),
                (const Assign assign) => collectCalls(assign.value, targets, made, opaque),
                (const AssignElement assign) {
                    collectCalls(assign.index, targets, made, opaque);
                    collectCalls(assign.value, targets, made, opaque);
                },
                (const Eval eval) => collectCalls(eval.expr, targets, made, opaque),
                (const Drop drop) => collectCalls(drop.value, targets, made, opaque),
            );
        }

        e.kind.match!(
            (const Call call) {
                targets[call.target] = true;
                all(call.args);
            },
            (const CallClosure call) {
                opaque = true;
                collectCalls(*call.callee, targets, made, opaque);
                all(call.args);
            },
            (const MakeClosure closure) {
                targets[closure.target] = true;
                made[closure.target] = true;
                all(closure.captures);
            },
            (const ForeignCall call) {
                opaque = true;
                all(call.args);
            },
            (const IntrinsicCall call) {
                opaque = true;
                all(call.args);
            },
            (const Prim prim) {
                if (prim.args.any!(arg => _program.types.isFunction(arg.type))) opaque = true;
                all(prim.args);
            },
            (const Convert convert) => collectCalls(*convert.value, targets, made, opaque),
            (const If if_) {
                collectCalls(*if_.condition, targets, made, opaque);
                collectCalls(*if_.trueBody, targets, made, opaque);
                collectCalls(*if_.falseBody, targets, made, opaque);
            },
            (const Block block) {
                foreach (ref statement; block.statements) inStmt(statement);
                if (block.result !is null) collectCalls(*block.result, targets, made, opaque);
            },
            (const Loop loop) => collectCalls(*loop.body, targets, made, opaque),
            (const Return return_) => collectCalls(*return_.value, targets, made, opaque),
            (const TailCall tail) => collectCalls(*tail.call, targets, made, opaque),
            (const Construct construct) => all(construct.fields),
            (const Field field) => collectCalls(*field.object, targets, made, opaque),
            (const Update update) {
                collectCalls(*update.object, targets, made, opaque);
                collectCalls(*update.value, targets, made, opaque);
            },
            (const Inject inject) {
                if (inject.payload !is null) collectCalls(*inject.payload, targets, made, opaque);
            },
            (const IsMember test) => collectCalls(*test.subject, targets, made, opaque),
            (const Payload payload) => collectCalls(*payload.subject, targets, made, opaque),
            (const ArrayLit literal) => all(literal.elements),
            (const Index index) {
                collectCalls(*index.array, targets, made, opaque);
                collectCalls(*index.index, targets, made, opaque);
            },
            (const Slice slice) {
                collectCalls(*slice.array, targets, made, opaque);
                collectCalls(*slice.start, targets, made, opaque);
                collectCalls(*slice.end, targets, made, opaque);
            },
            (const Length length) => collectCalls(*length.array, targets, made, opaque),
            (const Cell cell) => all(cell.args),
            (const Capture capture) => collectCalls(*capture.closure, targets, made, opaque),
            (const TestFailure failure) => collectCalls(*failure.message, targets, made, opaque),
            (const Dup dup) => collectCalls(*dup.value, targets, made, opaque),
            (const Move move) => collectCalls(*move.place, targets, made, opaque),
            (_) {},
        );
    }

    /// The call graph `checkedFunctions` decides from, with each function's frame bound from the IR
    /// emitted for it. Reached through a function value are every target of a closure, and what
    /// compares and hashes closures' captures, which the runtime calls through a closure's
    /// descriptor and which recur as deep as closures capture closures.
    private CallGraph callGraph(const size_t[] frames)
    {
        auto count = _program.functions.length;
        auto graph = CallGraph(frames.dup, new size_t[][](count), new bool[](count), new bool[](count), new bool[](count));
        bool[size_t] reached;
        foreach (i, ref func; _program.functions)
        {
            bool[size_t] targets;
            collectCalls(func.body, targets, reached, graph.opaque[i]);
            graph.callees[i] = targets.keys;
            if (func.captureEquality != noFunction) reached[func.captureEquality] = true;
            if (func.captureHash != noFunction) reached[func.captureHash] = true;
        }
        foreach (i; reached.byKey) graph.reached[i] = true;
        foreach (i; _recursive.byKey) graph.recursive[i] = true;
        foreach (definition; _thunkDefinitions)
        {
            auto frame = definitionBound(definition, _structFields);
            if (frame > graph.thunkFrame) graph.thunkFrame = frame;
        }
        return graph;
    }

    /// The functions on a cycle of calls, function values included. LLVM can
    /// make a loop of any of them, by inlining around the cycle until a call in tail position is
    /// one of the function itself and making that a jump.
    private bool[size_t] recursiveFunctions()
    {
        auto count = _program.functions.length;
        auto callees = new size_t[][](count);
        foreach (i, ref func; _program.functions)
        {
            bool[size_t] targets, made;
            bool opaque;
            collectCalls(func.body, targets, made, opaque);
            callees[i] = targets.keys;
        }

        bool[size_t] recursive;
        foreach (i, cycle; cyclesOf(callees)) if (cycle != size_t.max) recursive[i] = true;
        return recursive;
    }

    /// Which cycle each of what calls `callees` is on, by a number those on it share, or `size_t.max` for one
    /// on none (Tarjan's algorithm).
    private static size_t[] cyclesOf(const size_t[][] callees)
    {
        auto count = callees.length;
        auto cycles = new size_t[](count);
        cycles[] = size_t.max;
        auto order = new size_t[](count);
        auto low = new size_t[](count);
        auto onStack = new bool[](count);
        auto seen = new bool[](count);
        size_t[] stack;
        size_t next = 0;

        void visit(size_t v)
        {
            seen[v] = true;
            order[v] = low[v] = next++;
            stack ~= v;
            onStack[v] = true;
            foreach (w; callees[v])
            {
                if (!seen[w])
                {
                    visit(w);
                    if (low[w] < low[v]) low[v] = low[w];
                }
                else if (onStack[w] && order[w] < low[v]) low[v] = order[w];
            }
            if (low[v] != order[v]) return;
            size_t[] component;
            while (true)
            {
                auto w = stack[$ - 1];
                stack.length--;
                onStack[w] = false;
                component ~= w;
                if (w == v) break;
            }
            if (component.length > 1 || callees[v].canFind(v))
            {
                foreach (w; component) cycles[w] = v;
            }
        }

        foreach (v; 0 .. count) if (!seen[v]) visit(v);
        return cycles;
    }

    /// Whether evaluating `e` can't assign a local: it's made only of reads and of building values.
    /// Anything that could hold a statement or call a function with a mutable parameter isn't.
    private static bool assignsNothing(const Expr e)
    {
        bool every(const Expr[] exprs) => exprs.all!(expr => assignsNothing(expr));

        return e.kind.match!(
            (const UnitLit _) => true,
            (const BoolLit _) => true,
            (const IntLit _) => true,
            (const FloatLit _) => true,
            (const StringLit _) => true,
            (const LocalRef _) => true,
            (const Prim prim) => every(prim.args),
            (const Convert convert) => assignsNothing(*convert.value),
            (const Construct construct) => every(construct.fields),
            (const Field field) => assignsNothing(*field.object),
            (const Update update) => assignsNothing(*update.object) && assignsNothing(*update.value),
            (const Inject inject) => inject.payload is null || assignsNothing(*inject.payload),
            (const IsMember test) => assignsNothing(*test.subject),
            (const Payload payload) => assignsNothing(*payload.subject),
            (const ArrayLit literal) => every(literal.elements),
            (const Index index) => assignsNothing(*index.array) && assignsNothing(*index.index),
            (const Length length) => assignsNothing(*length.array),
            (const Capture capture) => assignsNothing(*capture.closure),
            (const Dup dup) => assignsNothing(*dup.value),
            (const Move move) => assignsNothing(*move.place),
            _ => false,
        );
    }

    /// The element is written in the local's buffer when its count is one, and otherwise in a copy
    /// the runtime makes, whose other elements then have a holder more.
    private Fragment emit(const Stmt s, const AssignElement assign)
    {
        auto at = position(assign.index);
        auto type = elementOf(assign.local.type);
        auto element = layoutOf(type, s.span);
        auto value = sourceOf(assign.value, element);
        auto slot = _function.slots[assign.local];
        auto arrays = flatLayout(sliceScalars);
        auto array = loadScalars(arrays, slot, 0, 3);
        auto outside = _function.result("icmp uge i64 %s, %s".format(at.value, array.operands[1]));
        auto code = at.then(value.code).then(array).then(outside)
            .then(emitPanicIf(outside.value, s.span, "Index is out of range")).withValue(null);
        if (element.width == 0) return code;

        auto layout = element.type;
        auto testLabel = _function.newLabel("assign.test");
        auto copyLabel = _function.newLabel("assign.copy");
        auto readyLabel = _function.newLabel("assign.ready");
        auto count = loadCount(array.operands[2]);
        auto alone = _function.result("icmp eq i64 %s, 1".format(count.value));
        _function.usesOutSlots = true;
        auto copy = callRuntime("silver_array_copy", [array.operands[0], array.operands[1], elementSizeOf(layout),
            array.operands[2], FunctionState.outHeader]);
        auto header = _function.load("ptr", FunctionState.outHeader);
        auto copied = Fragment.label(copyLabel).then(copy).then(header)
            .then(dupElements(type, copy.value, "0", array.operands[1], at.value, s.span));
        auto writable = merge(["ptr", "ptr"], [array.operands[0], array.operands[2]], testLabel,
            [copy.value, header.value], copied.endBlock);
        auto pointer = _function.result("getelementptr %s, ptr %s, i64 %s".format(layout, writable.operands[0], at.value));
        return code.then(Fragment.jump(testLabel)).then(Fragment.label(testLabel))
            .then(count).then(alone)
            .then(Fragment.branch(alone.value, readyLabel, copyLabel))
            .then(copied).then(Fragment.jump(readyLabel))
            .then(Fragment.label(readyLabel)).then(writable).then(pointer)
            .then(write(value, element, pointer.value))
            .then(storeScalars(arrays, slot, 0, [writable.operands[0]]))
            .then(storeScalars(arrays, slot, 2, [writable.operands[1]]));
    }

    private Fragment emit(const Stmt s, const Let let)
    {
        auto slot = _function.slots[let.local];
        if (slot is null) return emitExpr(let.value);
        return emitInto(let.value, layoutOf(let.local.type, s.span), slot);
    }

    // Counts. A buffer counts the places holding a pointer into it (`runtime/buffer.d`), and Core's
    // `Dup`, `Drop` and `Move` say when one starts or stops. The third scalar of a String or an array
    // is its buffer's header, so a count is raised or lowered with a load, a test, an add and a store.
    // LLVM sees through them to take out a count raised and lowered again, but for the test not one
    // lowered in the loop's next turn.

    /// Where the count is in the buffer header `header` points to.
    private Fragment countOf(string header)
    {
        return _function.result("getelementptr i8, ptr %s, i64 16".format(header));
    }

    private Fragment loadCount(string header)
    {
        auto place = countOf(header);
        return place.then(_function.load("i64", place.value));
    }

    /// Adds `change` to the count in the header `header` points to when it's above zero, and otherwise
    /// doesn't write to it (`runtime/buffer.d` says what the others mean). The add can't overflow,
    /// which LLVM is told, so that it knows a count just raised is above zero.
    private Fragment changeCount(string header, int change)
    {
        auto countedLabel = _function.newLabel("counted");
        auto doneLabel = _function.newLabel("count.done");
        auto place = countOf(header);
        auto count = _function.load("i64", place.value);
        auto held = _function.result("icmp sgt i64 %s, 0".format(count.value));
        auto changed = _function.result("add nsw i64 %s, %s".format(count.value, change));
        return place.then(count).then(held).then(Fragment.branch(held.value, countedLabel, doneLabel))
            .then(Fragment.label(countedLabel)).then(changed).then(Fragment.store("i64", changed.value, place.value))
            .then(Fragment.jump(doneLabel)).then(Fragment.label(doneLabel)).withValue(null);
    }

    /// The header of a String or counted array among a value's scalars, and the tags that say it's there: each
    /// an `i1` scalar and what it has to be.
    private struct CountedAt
    {
        size_t header;
        Guard[] guards;
    }

    private struct Guard
    {
        size_t tag;
        bool set;
    }

    /// Where a value of `type` holds Strings and counted arrays by value: none through a box, a sum's payload,
    /// a closure or a `Ref`, which aren't part of it.
    private const(CountedAt)[] countedAt(Type type, Span span)
    {
        if (auto known = type in _countedAt) return *known;
        CountedAt[] found;
        void walk(Type at, size_t offset, Guard[] guards)
        {
            auto types = _program.types;
            if (!_layout.holdsCounted(at)) return;
            if (_layout.isCounted(at))
            {
                found ~= CountedAt(offset + 2, guards);
            }
            else if (types.isOption(at))
            {
                walk(types.optionInner(at), offset + 1, guards ~ Guard(offset, true));
            }
            else if (types.isErrorUnion(at))
            {
                walk(types.successOf(at), offset + heldAt(at, 1, span), guards ~ Guard(offset, true));
                walk(types.errorOf(at), offset + heldAt(at, 0, span), guards ~ Guard(offset, false));
            }
            else
            {
                foreach (i, field; fieldTypes(at))
                {
                    if (!isBoxedField(at, i)) walk(field, offset + storedAt(at, i, span).offset, guards);
                }
            }
        }

        walk(type, 0, null);
        _countedAt[type] = found;
        return found;
    }

    /// Adds `change` to the count of each String and counted array in a value of `type`, whose scalars
    /// `scalar` gives the operand of. One that isn't there, as in a `None`, counts on `uncounted`.
    private Fragment countEach(int change, Type type, Span span, Fragment delegate(size_t) scalar)
    {
        Fragment code;
        foreach (at; countedAt(type, span))
        {
            auto header = scalar(at.header);
            code = code.then(header);
            auto held = header.value;
            foreach (guard; at.guards)
            {
                auto tag = scalar(guard.tag);
                auto chosen = _function.result(guard.set
                    ? "select i1 %s, ptr %s, ptr %s".format(tag.value, held, uncountedHeader())
                    : "select i1 %s, ptr %s, ptr %s".format(tag.value, uncountedHeader(), held));
                code = code.then(tag).then(chosen);
                held = chosen.value;
            }
            code = code.then(changeCount(held, change));
        }
        return code.withValue(null);
    }

    private Fragment countOperands(int change, Type type, const string[] operands, Span span)
    {
        return countEach(change, type, span, at => Fragment.constant(operands[at]));
    }

    /// As `countOperands`, for a value in memory at `pointer`, which is laid out as `layout` and
    /// starts at scalar `offset` of it. Only the scalars asked about are loaded.
    private Fragment countStored(int change, Type type, Layout layout, string pointer, size_t offset, Span span)
    {
        return countEach(change, type, span, at => loadScalars(layout, pointer, offset + at, 1));
    }

    private Fragment emit(const Expr e, const Dup dup)
    {
        auto value = emitExpr(*dup.value);
        if (e.type == _program.types.never) return value;
        auto operands = operandsOf(*dup.value, value.operands, scalarsOf(e.type, e.span).length);
        return value.then(countOperands(1, e.type, operands, e.span)).withOperands(operands);
    }

    private Fragment emit(const Stmt s, const Drop drop)
    {
        auto type = drop.value.type;
        auto place = placeOf(drop.value);
        if (place.pointer !is null)
        {
            return place.code.then(countStored(-1, type, place.layout, place.pointer, place.offset, s.span));
        }
        auto value = emitExpr(drop.value);
        auto operands = operandsOf(drop.value, value.operands, scalarsOf(type, s.span).length);
        return value.then(countOperands(-1, type, operands, s.span));
    }

    /// What's at a place, which no longer holds it. A local's value or a field of it is just read.
    /// An element is taken out of a buffer only this array holds, and otherwise stays in it too,
    /// with its counts raised.
    private Fragment emit(const Expr e, const Move move)
    {
        return move.place.kind.match!(
            (const Index index) {
                auto element = layoutOf(e.type, e.span);
                if (element.width == 0 || !_layout.holdsCounted(e.type)) return emitExpr(*move.place);
                auto checked = emitIndexChecked(*move.place, index);
                auto pointer = _function.result("getelementptr %s, ptr %s, i64 %s".format(element.type,
                    checked.operands[0], checked.operands[1]));
                auto value = loadScalars(element, pointer.value, 0, element.width);
                auto count = loadCount(checked.operands[2]);
                auto alone = _function.result("icmp eq i64 %s, 1".format(count.value));
                auto sharedLabel = _function.newLabel("move.shared");
                auto doneLabel = _function.newLabel("move.done");
                return checked.then(pointer).then(value).then(count).then(alone)
                    .then(Fragment.branch(alone.value, doneLabel, sharedLabel))
                    .then(Fragment.label(sharedLabel))
                    .then(countOperands(1, e.type, value.operands, e.span))
                    .then(Fragment.jump(doneLabel))
                    .then(Fragment.label(doneLabel))
                    .withOperands(value.operands);
            },
            _ => emitExpr(*move.place),
        );
    }

    /// The function that raises the counts of what's in elements `from` up to `to` of a buffer
    /// of `element`s, leaving out the one at `skip`: what a buffer's copy holds along with the
    /// buffer it was copied from.
    private string elementDups(Type element, Span span)
    {
        if (auto known = element in _elementDups) return *known;
        auto name = "@silver.dup.elements.%s".format(_elementDups.length);
        _elementDups[element] = name;

        auto outer = _function;
        _function = new FunctionState(Slots.init, null);
        scope (exit) _function = outer;
        auto layout = layoutOf(element, span);
        auto body = countStored(1, element, layout, "%at", 0, span);
        _thunkDefinitions ~= "define private void %s(ptr %%data, i64 %%from, i64 %%to, i64 %%skip) #0 {\n.entry:\n".format(name)
            ~ "  br label %head\nhead:\n"
            ~ "  %i = phi i64 [ %from, %.entry ], [ %next, %step ]\n"
            ~ "  %more = icmp ult i64 %i, %to\n"
            ~ "  br i1 %more, label %body, label %done\nbody:\n"
            ~ "  %skipped = icmp eq i64 %i, %skip\n"
            ~ "  br i1 %skipped, label %step, label %count\ncount:\n"
            ~ "  %%at = getelementptr %s, ptr %%data, i64 %%i\n".format(layout.type)
            ~ "%-(%s\n%)\n".format(body.code)
            ~ "  br label %step\nstep:\n"
            ~ "  %next = add i64 %i, 1\n"
            ~ "  br label %head\ndone:\n  ret void\n}\n";
        return name;
    }

    /// Raises the counts of elements `from` up to `to` of the buffer at `data`, which holds
    /// `element`s, leaving out the one at `skip`. Nothing when an element holds nothing counted.
    private Fragment dupElements(Type element, string data, string from, string to, string skip, Span span)
    {
        if (!_layout.holdsCounted(element)) return Fragment.init;
        return Fragment.instruction("call void %s(ptr %s, i64 %s, i64 %s, i64 %s)".format(elementDups(element, span),
            data, from, to, skip));
    }

    // Records. A tuple or a declared type's value is its fields' scalars, one after another. A field
    // whose type can hold a value of the declared type itself, with nothing but records, options
    // and error unions in between, would make those scalars never end, so it is held as a pointer
    // to its value on the heap, which never changes once written; a boxed option points to its
    // payload, and is null for `None`. A type's value then stays the same whatever holds it.

    /// Whether field `index` of the record `type` is held through a pointer.
    private bool isBoxedField(Type type, size_t index)
    {
        return _layout.isBoxedField(type, index);
    }

    /// The types of a tuple's elements or a declared type's fields.
    private const(Type)[] fieldTypes(Type type)
    {
        if (_program.types.isTuple(type)) return _program.types.tupleElements(type);
        auto fields = type in _program.recordFields;
        assert(fields !is null, "lowering describes every declared type it uses");
        return *fields;
    }

    /// The scalars of a record's fields as they're held, in order.
    private const(string)[] recordScalars(Type type, Span span)
    {
        const(string)[] scalars;
        foreach (i, field; fieldTypes(type)) scalars ~= isBoxedField(type, i) ? ["ptr"] : scalarsOf(field, span);
        return scalars;
    }

    /// Which of `recordScalars` hold field `index`.
    private Stored storedAt(Type type, size_t index, Span span)
    {
        size_t offset = 0;
        foreach (i; 0 .. index) offset += heldCount(type, i, span);
        return Stored(offset, heldCount(type, index, span));
    }

    private size_t heldCount(Type type, size_t index, Span span)
    {
        return isBoxedField(type, index) ? 1 : scalarsOf(fieldTypes(type)[index], span).length;
    }

    private struct Stored
    {
        size_t offset;
        size_t count;
    }

    /// What a boxed field of type `field` points to: its value, or an option's payload.
    private Layout boxLayout(Type field, Span span)
    {
        return layoutOf(isOption(field) ? _program.types.optionInner(field) : field, span);
    }

    /// `e` evaluated, as field `index` of the record `type` holds it. A boxed field read from
    /// another of its type shares that one's box, which nothing writes to.
    private Fragment emitHeld(Type type, size_t index, const Expr e, Span span)
    {
        if (isBoxedField(type, index) && e.type == fieldTypes(type)[index] && isBoxedFieldRead(e)) return boxOf(e);
        auto value = emitExpr(e);
        return value.then(toHeld(type, index, e, value.operands, span));
    }

    /// `operands`, the value of `e`, as field `index` of the record `type` holds it: the same, or
    /// a pointer to a copy on the heap.
    private Fragment toHeld(Type type, size_t index, const Expr e, const string[] operands, Span span)
    {
        auto field = fieldTypes(type)[index];
        auto value = operandsOf(e, operands, scalarsOf(field, span).length);
        if (!isBoxedField(type, index)) return Fragment(null, value);
        if (e.type == _program.types.never) return Fragment.constant("undef");

        auto layout = boxLayout(field, span);
        Fragment copied(const string[] contents)
        {
            auto box = alloc(layout.type);
            return box.then(storeScalars(layout, box.value, 0, contents)).withValue(box.value);
        }

        if (!isOption(field)) return copied(value);
        if (value[0] == "false") return Fragment.constant("null");
        if (value[0] == "true") return copied(value[1 .. $]);
        auto testLabel = _function.newLabel("box.test");
        auto someLabel = _function.newLabel("box.some");
        auto doneLabel = _function.newLabel("box.done");
        auto some = Fragment.label(someLabel).then(copied(value[1 .. $]));
        return Fragment.jump(testLabel).then(Fragment.label(testLabel))
            .then(Fragment.branch(value[0], someLabel, doneLabel))
            .then(some).then(Fragment.jump(doneLabel))
            .then(Fragment.label(doneLabel))
            .then(merge(["ptr"], ["null"], testLabel, [some.value], some.endBlock));
    }

    /// The value of field `index` of the record `type`, from `held`, the operands it's held as.
    private Fragment fromHeld(Type type, size_t index, const string[] held, Span span)
    {
        if (!isBoxedField(type, index)) return Fragment(null, held);
        auto field = fieldTypes(type)[index];
        auto layout = boxLayout(field, span);
        if (!isOption(field)) return loadScalars(layout, held[0], 0, layout.width);
        auto box = boxedOption(field, held[0], span);
        auto payload = loadScalars(layout, box.operands[1], 0, layout.width);
        return box.then(payload).withOperands(box.operands[0] ~ payload.operands);
    }

    /// The tag of the boxed option `pointer` holds, and where its payload is: for `None`, zeros
    /// that nothing writes to, so a payload can always be read.
    private Fragment boxedOption(Type field, string pointer, Span span)
    {
        auto layout = boxLayout(field, span);
        auto tag = _function.result("icmp ne ptr %s, null".format(pointer));
        auto payload = _function.result("select i1 %s, ptr %s, ptr %s".format(tag.value, pointer, noneOf(layout)));
        return tag.then(payload).withOperands([tag.value, payload.value]);
    }

    /// A constant of zeros laid out as `layout`, one for each layout.
    private string noneOf(Layout layout)
    {
        auto type = layout.type;
        if (auto known = type in _nones) return *known;
        auto name = "@.none.%s".format(_nones.length);
        _nones[type] = name;
        _globals ~= "%s = private unnamed_addr constant %s zeroinitializer".format(name, type);
        return name;
    }

    /// The operands that field `field.index` of `field.object` is held as.
    private Fragment heldOperands(const Expr e, const Field field)
    {
        auto type = field.object.type;
        auto at = storedAt(type, field.index, e.span);
        auto outer = placeOf(*field.object);
        if (outer.pointer !is null)
        {
            return outer.code.then(loadScalars(outer.layout, outer.pointer, outer.offset + at.offset, at.count));
        }
        auto object = emitExpr(*field.object);
        auto whole = operandsOf(*field.object, object.operands, recordScalars(type, e.span).length);
        return object.withOperands(whole[at.offset .. at.offset + at.count]);
    }

    /// Whether a value of `type` is made of nothing. This doesn't ask for its scalars: a sum asks
    /// it of its members' fields, which can hold the sum.
    private bool isEmpty(Type type)
    {
        return _layout.isEmpty(type);
    }

    private Fragment emit(const Expr e, const Construct construct)
    {
        Fragment code;
        const(string)[] whole;
        foreach (i, ref field; construct.fields)
        {
            auto held = emitHeld(e.type, i, field, e.span);
            code = code.then(held);
            whole ~= held.operands;
        }
        return code.withOperands(whole);
    }

    /// Scalars `offset` to `offset + count` of the memory `pointer` points to, which is laid out as
    /// `layout`, once `code` has run. No pointer when there's no such place.
    private struct Place
    {
        Fragment code;
        string pointer;
        Layout layout;
        size_t offset;
        size_t count;
    }

    /// Where `e`'s value already is in memory: a local's slot, an array's element, a sum's payload,
    /// a boxed field's box, or a field of one of those. Reading one field of a wide record then
    /// loads only that field, and a whole value is copied without becoming operands. When there's
    /// no such place, no code has been generated. `whereabouts` says which there is.
    private Place placeOf(const Expr e)
    {
        if (!whereabouts(e).exists) return Place.init;
        return e.kind.match!(
            (const LocalRef use) {
                auto layout = layoutOf(use.local.type, e.span);
                return Place(Fragment.init, _function.slots[use.local], layout, 0, layout.width);
            },
            (const Field field) {
                auto type = field.object.type;
                if (isBoxedField(type, field.index))
                {
                    auto box = heldOperands(e, field);
                    auto layout = boxLayout(e.type, e.span);
                    return Place(box.withValue(null), box.value, layout, 0, layout.width);
                }
                auto at = storedAt(type, field.index, e.span);
                auto outer = placeOf(*field.object);
                return Place(outer.code, outer.pointer, outer.layout, outer.offset + at.offset, at.count);
            },
            (const Index index) {
                auto element = layoutOf(e.type, e.span);
                auto checked = emitIndexChecked(e, index);
                auto pointer = _function.result("getelementptr %s, ptr %s, i64 %s".format(element.type,
                    checked.operands[0], checked.operands[1]));
                return Place(checked.then(pointer).withValue(null), pointer.value, element, 0, element.width);
            },
            (const Payload payload) {
                auto type = payload.subject.type;
                auto member = layoutOf(e.type, e.span);
                if (isBoxedOption(*payload.subject))
                {
                    auto held = boxOf(*payload.subject);
                    auto box = boxedOption(type, held.value, e.span);
                    return Place(held.then(box).withValue(null), box.operands[1], member, 0, member.width);
                }
                if (isOption(type) || isErrorUnion(type))
                {
                    auto outer = placeOf(*payload.subject);
                    return Place(outer.code, outer.pointer, outer.layout, outer.offset + heldAt(type, payload.member, e.span),
                        member.width);
                }
                auto subject = emitExpr(*payload.subject);
                auto box = operandsOf(*payload.subject, subject.operands, 2)[1];
                return Place(subject.withValue(null), box, member, 0, member.width);
            },
            (const Move move) => placeOf(*move.place),
            _ => assert(0, "whereabouts finds no place here"),
        );
    }

    /// The value at `place`, loaded.
    private Fragment read(Place place)
    {
        return place.code.then(loadScalars(place.layout, place.pointer, place.offset, place.count));
    }

    private Fragment emit(const Expr e, const Field field)
    {
        auto place = placeOf(e);
        if (place.pointer !is null) return read(place);
        auto held = heldOperands(e, field);
        return held.then(fromHeld(field.object.type, field.index, held.operands, e.span));
    }

    /// Whether `e` reads a field that is a boxed option.
    private bool isBoxedOption(const Expr e)
    {
        return isOption(e.type) && isBoxedFieldRead(e);
    }

    /// Whether `e` reads a field that is boxed.
    private bool isBoxedFieldRead(const Expr e)
    {
        return e.kind.match!(
            (const Field field) => isBoxedField(field.object.type, field.index),
            _ => false,
        );
    }

    /// The pointer that `e`, which reads a boxed field, is held as.
    private Fragment boxOf(const Expr e)
    {
        return e.kind.match!(
            (const Field field) => heldOperands(e, field),
            _ => assert(0, "only a field is boxed"),
        );
    }

    /// A record's scalars with the field's replaced.
    private Fragment emit(const Expr e, const Update update)
    {
        auto object = emitExpr(*update.object);
        auto type = e.type;
        auto at = storedAt(type, update.index, e.span);
        auto replacement = emitHeld(type, update.index, *update.value, e.span);
        if (at.count == 0) return object.then(replacement).withOperands(object.operands);
        auto whole = operandsOf(*update.object, object.operands, recordScalars(type, e.span).length);
        return object.then(replacement)
            .withOperands(whole[0 .. at.offset] ~ replacement.operands ~ whole[at.offset + at.count .. $]);
    }

    // Sums and options. An option is an `i1` saying whether there's a payload, then the payload's
    // scalars. A sum is an `i32` and a `ptr`: the member's index, and its value, which is copied to
    // the heap unless it's already one pointer. A sum whose members are all markers is just the `i32`.

    private bool isOption(Type type)
    {
        return _program.types.isOption(type);
    }

    private const(Type)[] membersOf(Type type)
    {
        auto members = type in _program.sumMembers;
        assert(members !is null, "lowering describes every sum it uses");
        return *members;
    }

    private bool isAllMarkers(Type sum)
    {
        return membersOf(sum).all!(m => (m in _program.recordFields) !is null && isEmpty(m));
    }

    // An error union is an `i1` saying whether it's the value, then the scalars of the value, then the
    // error's, the side it isn't being zero. Nothing is boxed.

    private bool isErrorUnion(Type type)
    {
        return _program.types.isErrorUnion(type);
    }

    private Fragment emit(const Expr e, const Inject inject)
    {
        auto types = _program.types;
        auto type = e.type;
        auto tag = "%s".format(inject.member);
        auto isSum = !isErrorUnion(type) && !isOption(type);
        auto member = isSum && !isAllMarkers(type) ? scalarsOf(membersOf(type)[inject.member], e.span) : null;
        if (inject.payload !is null && member.length > 0 && member != ["ptr"])
        {
            auto layout = layoutOf(membersOf(type)[inject.member], e.span);
            auto box = alloc(layout.type);
            return box.then(emitInto(*inject.payload, layout, box.value)).withOperands([tag, box.value]);
        }

        auto payload = inject.payload is null ? Fragment.init : emitExpr(*inject.payload);
        /// The payload as `scalars`, which its member is made of.
        const(string)[] held(const string[] scalars)
        {
            return inject.payload is null ? null : operandsOf(*inject.payload, payload.operands, scalars.length);
        }

        if (isErrorUnion(type))
        {
            auto success = scalarsOf(types.successOf(type), e.span);
            auto error = scalarsOf(types.errorOf(type), e.span);
            return payload.withOperands(inject.member == 1
                ? "true" ~ held(success) ~ zeros(error)
                : "false" ~ zeros(success) ~ held(error));
        }
        if (isOption(type))
        {
            auto scalars = scalarsOf(type, e.span);
            return payload.withOperands(inject.member == 0 ? zeros(scalars) : "true" ~ held(scalars[1 .. $]));
        }
        if (isAllMarkers(type)) return payload.withValue(tag);
        return payload.withOperands([tag, member.length == 0 ? "null" : held(member)[0]]);
    }

    private Fragment emit(const Expr e, const IsMember test)
    {
        auto type = test.subject.type;
        if (isBoxedOption(*test.subject))
        {
            auto box = boxOf(*test.subject);
            auto comparison = test.member == 1 ? "ne" : "eq";
            return box.then(_function.result("icmp %s ptr %s, null".format(comparison, box.value)));
        }
        auto place = placeOf(*test.subject);
        auto subject = place.pointer is null
            ? emitExpr(*test.subject)
            : place.code.then(loadScalars(place.layout, place.pointer, place.offset, 1));
        auto tag = place.pointer is null
            ? operandsOf(*test.subject, subject.operands, scalarsOf(type, e.span).length)[0]
            : subject.value;
        if (isOption(type) || isErrorUnion(type))
        {
            if (test.member == 1) return subject.withValue(tag);
            return subject.then(_function.result("xor i1 %s, true".format(tag)));
        }
        return subject.then(_function.result("icmp eq i32 %s, %s".format(tag, test.member)));
    }

    private Fragment emit(const Expr e, const Payload payload)
    {
        auto place = placeOf(e);
        if (place.pointer !is null) return read(place);
        auto subject = emitExpr(*payload.subject);
        auto type = payload.subject.type;
        auto member = scalarsOf(e.type, e.span);
        if (member.length == 0) return subject.withValue(null);
        auto whole = operandsOf(*payload.subject, subject.operands, scalarsOf(type, e.span).length);
        if (isOption(type) || isErrorUnion(type))
        {
            auto start = heldAt(type, payload.member, e.span);
            return subject.withOperands(whole[start .. start + member.length]);
        }
        return subject.withValue(whole[1]);
    }

    /// Where member `member`'s scalars start among those of the option or error union `type`.
    private size_t heldAt(Type type, size_t member, Span span)
    {
        if (isOption(type) || member == 1) return 1;
        return 1 + scalarsOf(_program.types.successOf(type), span).length;
    }

    // Arrays and Strings: a `ptr`, an `i64` and a `ptr`, element zero, the length and the header of the
    // buffer they're in, which the runtime's `silver_array_append` makes and extends. An element made
    // of nothing is never stored, so such an array's pointer is null.

    /// The element type of an array or String type.
    private Type elementOf(Type type)
    {
        auto types = _program.types;
        if (type == types.string_) return types.uint8;
        if (types.isArray(type)) return types.arrayElement(type);
        return types.never;
    }

    /// The size of an element stored as `layout`, as an `i64` operand, or zero when nothing is.
    private string elementSizeOf(string layout)
    {
        if (layout == "void") return "0";
        return "ptrtoint (ptr getelementptr (%s, ptr null, i32 1) to i64)".format(layout);
    }

    /// A new buffer, held once, with room for `count` elements of `size` bytes, which the caller
    /// writes. Room for none is no buffer.
    private Fragment reserve(string count, string size)
    {
        return callRuntimeForSlice("silver_array_append", ["null", "0", uncountedHeader(), "null", count, size, "false"]);
    }

    private Fragment emit(const Expr e, const ArrayLit literal)
    {
        auto count = literal.elements.length;
        if (count == 0) return Fragment.init.withOperands(["null", "0", uncountedHeader()]);
        auto element = scalarsOf(elementOf(e.type), e.span);
        if (element.length == 0)
        {
            const(string)[][] operands;
            return emitAll(literal.elements, operands).withOperands(["null", "%s".format(count), uncountedHeader()]);
        }

        auto layout = layoutOf(elementOf(e.type), e.span);
        auto buffer = reserve("%s".format(count), elementSizeOf(layout.type));
        return buffer.then(emitElements(literal, layout, buffer.operands[0], "0")).withOperands(buffer.operands);
    }

    /// Evaluates each element of `literal`, which is made of `element`, and writes it where it
    /// goes: into `data`, from position `start` on, which has just been made room for them.
    private Fragment emitElements(const ArrayLit literal, Layout element, string data, string start)
    {
        Fragment code;
        foreach (i, ref value; literal.elements)
        {
            auto at = start == "0" ? Fragment.constant("%s".format(i)) : _function.result("add i64 %s, %s".format(start, i));
            auto pointer = _function.result("getelementptr %s, ptr %s, i64 %s".format(element.type, data, at.value));
            code = code.then(at).then(pointer).then(emitInto(value, element, pointer.value));
        }
        return code.withValue(null);
    }

    /// `lhs ~= [a, b]`: room is made at `lhs`'s frontier and the elements written there, with no
    /// array made of them first. Room that is claimed and never filled is lost to `lhs`, whose next
    /// append then copies it whole, so when an element can leave, all are evaluated before any room
    /// is asked for.
    private Fragment emitAppendElements(const Expr lhs, const ArrayLit literal, Type type, Span span)
    {
        auto element = layoutOf(type, span);
        auto array = emitExpr(lhs);
        auto parts = operandsOf(lhs, array.operands, 3);
        immutable inPlace = literal.elements.all!(value => staysInside(value));
        const(string)[][] values;
        auto evaluated = inPlace ? Fragment.init : emitAll(literal.elements, values);

        auto moved = callRuntime("silver_array_append", [parts[0], parts[1], parts[2], "null", "%s".format(literal.elements.length),
            elementSizeOf(element.type), "true"] ~ outSlots());
        auto grown = loadOutSlice();
        auto code = array.then(evaluated).then(moved).then(grown).then(dupCopied(type, moved.value, grown.operands[0], parts[1], span));
        if (inPlace) return code.then(emitElements(literal, element, grown.operands[0], parts[1])).withOperands(grown.operands);

        foreach (i, value; values)
        {
            auto at = _function.result("add i64 %s, %s".format(parts[1], i));
            auto pointer = _function.result("getelementptr %s, ptr %s, i64 %s".format(element.type, grown.operands[0], at.value));
            code = code.then(at).then(pointer).then(storeScalars(element, pointer.value, 0, values[i]));
        }
        return code.withOperands(grown.operands);
    }

    /// After an append, raises the counts of the `length` elements that were there before, when
    /// `copied`, the runtime's answer, says they now have another holder: the buffer at `data`.
    private Fragment dupCopied(Type element, string copied, string data, string length, Span span)
    {
        if (!_layout.holdsCounted(element)) return Fragment.init;
        auto count = _function.result("select i1 %s, i64 %s, i64 0".format(copied, length));
        return count.then(dupElements(element, data, "0", count.value, "-1", span));
    }

    /// Whether control can only leave `e` by finishing it or by a panic: nothing in it jumps to a
    /// loop or returns, which is what `?` does. A jump to a loop inside `e` counts, which costs
    /// only the faster way to do the same thing. Every node is listed, as in `planSlots`.
    private static bool staysInside(const Expr e)
    {
        bool every(const Expr[] exprs) => exprs.all!(expr => staysInside(expr));

        return e.kind.match!(
            (const UnitLit _) => true,
            (const BoolLit _) => true,
            (const IntLit _) => true,
            (const FloatLit _) => true,
            (const StringLit _) => true,
            (const LocalRef _) => true,
            (const Break _) => false,
            (const Continue _) => false,
            (const Return _) => false,
            (const TailCall _) => false,
            (const Call call) => every(call.args),
            (const CallClosure call) => staysInside(*call.callee) && every(call.args),
            (const MakeClosure closure) => every(closure.captures),
            (const ForeignCall call) => every(call.args),
            (const IntrinsicCall call) => every(call.args),
            (const Prim prim) => every(prim.args),
            (const Convert convert) => staysInside(*convert.value),
            (const If if_) => staysInside(*if_.condition) && staysInside(*if_.trueBody) && staysInside(*if_.falseBody),
            (const Block block) => block.statements.all!(statement => statement.kind.match!(
                    (const Let let) => staysInside(let.value),
                    (const Assign assign) => staysInside(assign.value),
                    (const AssignElement assign) => staysInside(assign.index) && staysInside(assign.value),
                    (const Eval eval) => staysInside(eval.expr),
                    (const Drop drop) => staysInside(drop.value),
                )) && (block.result is null || staysInside(*block.result)),
            (const Loop loop) => staysInside(*loop.body),
            (const Construct construct) => every(construct.fields),
            (const Field field) => staysInside(*field.object),
            (const Update update) => staysInside(*update.object) && staysInside(*update.value),
            (const Inject inject) => inject.payload is null || staysInside(*inject.payload),
            (const IsMember test) => staysInside(*test.subject),
            (const Payload payload) => staysInside(*payload.subject),
            (const ArrayLit literal) => every(literal.elements),
            (const Index index) => staysInside(*index.array) && staysInside(*index.index),
            (const Slice slice) => staysInside(*slice.array) && staysInside(*slice.start) && staysInside(*slice.end),
            (const Length length) => staysInside(*length.array),
            (const Cell cell) => every(cell.args),
            (const Capture capture) => staysInside(*capture.closure),
            (const TestFailure failure) => !failure.ends && staysInside(*failure.message),
            (const Dup dup) => staysInside(*dup.value),
            (const Move move) => staysInside(*move.place),
        );
    }

    /// `operands`, Strings or arrays of `element`s, joined into one buffer of exactly their total
    /// length, which holds each element along with whatever held it before.
    private Fragment emitConcat(const string[][] operands, Type element, Span span)
    {
        auto layout = llvmType(element, span);
        auto size = elementSizeOf(layout);
        Fragment code;
        string total = "0";
        foreach (part; operands)
        {
            auto sum = _function.result("add i64 %s, %s".format(total, part[1]));
            code = code.then(sum);
            total = sum.value;
        }
        if (layout == "void") return code.withOperands(["null", total, uncountedHeader()]);

        auto buffer = reserve(total, size);
        code = code.then(buffer);
        useIntrinsic(memcpyDeclaration);
        string offset = "0";
        foreach (part; operands)
        {
            auto target = _function.result("getelementptr %s, ptr %s, i64 %s".format(layout, buffer.operands[0], offset));
            auto bytes = _function.result("mul i64 %s, %s".format(part[1], size));
            auto copy = Fragment.instruction("call void @llvm.memcpy.p0.p0.i64(ptr %s, ptr %s, i64 %s, i1 false)".format(
                target.value, part[0], bytes.value));
            auto next = _function.result("add i64 %s, %s".format(offset, part[1]));
            code = code.then(target).then(bytes).then(copy).then(next);
            offset = next.value;
        }
        return code.then(dupElements(element, buffer.operands[0], "0", total, "-1", span)).withOperands(buffer.operands);
    }

    /// `lhs ~= rhs`'s value: in place at `lhs`'s frontier when there's room, leaving room to grow.
    /// The result takes over what held `lhs`, and holds `rhs`'s elements along with `rhs`.
    private Fragment emitAppend(const string[] lhs, const string[] rhs, Type element, Span span)
    {
        auto layout = llvmType(element, span);
        if (layout == "void")
        {
            auto total = _function.result("add i64 %s, %s".format(lhs[1], rhs[1]));
            return total.withOperands(["null", total.value, uncountedHeader()]);
        }
        auto moved = callRuntime("silver_array_append", lhs[0 .. 3] ~ rhs[0 .. 2] ~ [elementSizeOf(layout), "true"]
            ~ outSlots());
        auto grown = loadOutSlice();
        auto code = moved.then(grown);
        if (_layout.holdsCounted(element))
        {
            code = code.then(dupCopied(element, moved.value, grown.operands[0], lhs[1], span))
                .then(dupElements(element, grown.operands[0], lhs[1], grown.operands[1], "-1", span));
        }
        return code.withOperands(grown.operands);
    }

    /// An index of any integer type as an unsigned 64-bit one, so a negative one is too large.
    private Fragment position(const Expr index)
    {
        auto value = emitExpr(index);
        return value.then(widened(index.type, value.value, index.span));
    }

    private Fragment emit(const Expr e, const Index index)
    {
        auto place = placeOf(e);
        return place.pointer is null ? emitIndexChecked(e, index).withValue(null) : read(place);
    }

    /// The array and the position `index` reads, checked to be inside it. The operands are the
    /// array's data and the position.
    private Fragment emitIndexChecked(const Expr e, const Index index)
    {
        auto array = emitExpr(*index.array);
        auto parts = operandsOf(*index.array, array.operands, sliceScalars.length);
        auto at = position(*index.index);
        auto outside = _function.result("icmp uge i64 %s, %s".format(at.value, parts[1]));
        return array.then(at).then(outside).then(emitPanicIf(outside.value, e.span, "Index is out of range"))
            .withOperands([parts[0], at.value, parts[2]]);
    }

    private Fragment emit(const Expr e, const Slice slice)
    {
        auto array = emitExpr(*slice.array);
        auto parts = operandsOf(*slice.array, array.operands, sliceScalars.length);
        auto start = position(*slice.start);
        auto end = position(*slice.end);
        auto reversed = _function.result("icmp ugt i64 %s, %s".format(start.value, end.value));
        auto tooLong = _function.result("icmp ugt i64 %s, %s".format(end.value, parts[1]));
        auto outside = _function.result("or i1 %s, %s".format(reversed.value, tooLong.value));
        auto length = _function.result("sub i64 %s, %s".format(end.value, start.value));
        auto code = array.then(start).then(end).then(reversed).then(tooLong).then(outside)
            .then(emitPanicIf(outside.value, e.span, "Slice is out of range")).then(length);
        auto layout = llvmType(elementOf(e.type), e.span);
        // A slice is in its array's buffer.
        if (layout == "void") return code.withOperands(["null", length.value, parts[2]]);
        auto data = _function.result("getelementptr %s, ptr %s, i64 %s".format(layout, parts[0], start.value));
        return code.then(data).withOperands([data.value, length.value, parts[2]]);
    }

    private Fragment emit(const Expr e, const Length length)
    {
        auto array = emitExpr(*length.array);
        return array.withValue(operandsOf(*length.array, array.operands, sliceScalars.length)[1]);
    }

    // Cells. A `Ref` points to an `i1` and its value's scalars on the heap, laid out as an option
    // is: the `i1` says whether the cell holds its value, which it doesn't while `update` runs.

    private Fragment emit(const Expr e, const Cell cell)
    {
        const(string)[][] operands;
        auto args = emitAll(cell.args, operands);
        auto contentsType = _program.cellContents[cell.op == CellOp.New ? e.type : cell.args[0].type];
        auto contents = scalarsOf(contentsType, e.span);
        auto layout = layoutOfParts(LayoutPart("i1") ~ partsOf(contentsType, e.span));
        /// Argument `index`, which is what a cell holds.
        const(string)[] held(size_t index) => operandsOf(cell.args[index], operands[index], contents.length);

        Fragment fill(string target, const string[] value)
        {
            return storeScalars(layout, target, 0, ["true"]).then(storeScalars(layout, target, 1, value));
        }

        if (cell.op == CellOp.New)
        {
            auto object = alloc(layout.type);
            return args.then(object).then(fill(object.value, held(0))).withValue(object.value);
        }
        auto target = operandsOf(cell.args[0], operands[0], 1)[0];
        if (cell.op == CellOp.Fill) return args.then(fill(target, held(1))).withValue(null);

        auto full = loadScalars(layout, target, 0, 1);
        auto empty = _function.result("xor i1 %s, true".format(full.value));
        auto code = args.then(full).then(empty).then(emitPanicIf(empty.value, e.span, "Ref is being updated"));
        if (cell.op == CellOp.Set) return code.then(storeScalars(layout, target, 1, held(1))).withValue(null);
        if (cell.op == CellOp.Take) code = code.then(storeScalars(layout, target, 0, ["false"]));
        return code.then(loadScalars(layout, target, 1, contents.length));
    }


    // Helpers

    /// Room on the heap for one `layout`; the operand is its address.
    private Fragment alloc(string layout)
    {
        return callRuntime("silver_alloc", [elementSizeOf(layout)]);
    }

    /// The address of the field at `index` of the struct `object` points to.
    private Fragment fieldPointer(string layout, string object, size_t index)
    {
        return _function.result("getelementptr %s, ptr %s, i32 0, i32 %s".format(layout, object, index));
    }

    /// Every function checks on entry that it has room on the stack, and panics if not. Its
    /// names are fixed, since each function has one, so it uses none of the numbered temps.
    private Fragment emitStackCheck(Span span)
    {
        useIntrinsic("declare ptr @llvm.frameaddress.p0(i32 immarg)");
        useIntrinsic("@silver_stack_limit = external global ptr");
        auto frame = _function.result("call ptr @llvm.frameaddress.p0(i32 0)", "%.frame");
        auto limit = _function.result("load ptr, ptr @silver_stack_limit", "%.limit");
        auto tooDeep = _function.result("icmp ult ptr %s, %s".format(frame.value, limit.value), "%.too.deep");
        return frame.then(limit).then(tooDeep)
            .then(Fragment.branch(tooDeep.value, ".stack.overflow", ".entry"))
            .then(Fragment.label(".stack.overflow"))
            .then(emitPanic(span, "Stack overflow"));
    }

    /// Declares an LLVM intrinsic, or another module-level line, once at the top of the module.
    private void useIntrinsic(string declaration)
    {
        _usedIntrinsics[declaration] = true;
    }

    /// Calls the runtime function `name` with `operands`, typed from its binding. The value is
    /// the result's temp, or null for a void function.
    private Fragment callRuntime(string name, const string[] operands)
    {
        import std.range : zip;

        auto binding = runtime[name];
        assert(operands.length == binding.params.length, "the wrong number of operands for " ~ name);
        _usedRuntime[name] = true;
        auto args = zip(binding.params, operands).map!(p => p[0] ~ " " ~ p[1]).array;
        return _function.call(binding.returnType, "@" ~ name, args);
    }

    /// A NUL-terminated global holding `text`, for the runtime's C-string parameters.
    private string cString(string text)
    {
        auto name = "@.cstr.%s".format(_globals.length);
        _globals ~= "%s = private unnamed_addr constant [%s x i8] c\"%s\\00\"".format(name, text.length + 1, escaped(text));
        return name;
    }

    /// `file(line,column)`, as panic messages start.
    private string located(Span span)
    {
        auto location = _sources.locate(span);
        return "%s(%s,%s)".format(span.file, location.line, location.column);
    }

    /// How a value of `type` is laid out in memory, and returned.
    private string llvmType(Type type, Span span)
    {
        return layoutOf(type, span).type;
    }

    /// The LLVM type a function returning a value of `type` returns: its scalars, one after another.
    private string resultTypeOf(Type type, Span span)
    {
        return structOf(scalarsOf(type, span));
    }

    /// The LLVM types of the scalars a value of `type` is made of, in order: none for `()`, and
    /// for a record, option or error union, those of everything it holds.
    private const(string)[] scalarsOf(Type type, Span span)
    {
        if (auto known = type in _scalars) return *known;
        // Boxing ends every cycle, so this is only reached if a new kind of type holds itself.
        if (type in _scalarsPending)
        {
            return notImplemented!(const(string)[])("a type that holds itself by value: " ~ _program.types.describe(type), span);
        }
        _scalarsPending[type] = true;
        auto scalars = scalarsOfNew(type, span);
        _scalarsPending.remove(type);
        _scalars[type] = scalars;
        return scalars;
    }

    private const(string)[] scalarsOfNew(Type type, Span span)
    {
        auto types = _program.types;
        if (type == types.unit || type == types.never || type == types.none || type == types.emptyDictionary) return null;
        if (type == types.bool_) return ["i1"];
        if (type == types.float_) return ["double"];
        if (type == types.float32) return ["float"];
        if (types.isInteger(type) || type == types.char_) return ["i%s".format(types.integerOf(type).bits)];
        if (type == types.string_ || type == types.emptyArray || types.isArray(type)) return sliceScalars;
        if (types.isFunction(type)) return closureScalars;
        if (types.isOption(type)) return "i1" ~ scalarsOf(types.optionInner(type), span);
        if (types.isErrorUnion(type))
        {
            return "i1" ~ scalarsOf(types.successOf(type), span) ~ scalarsOf(types.errorOf(type), span);
        }
        if (types.isTuple(type)) return recordScalars(type, span);
        if (type in _program.recordFields) return recordScalars(type, span);
        if (type in _program.cellContents || type in _program.nativeTypes) return ["ptr"];
        if (type in _program.sumMembers) return isAllMarkers(type) ? ["i32"] : ["i32", "ptr"];
        return notImplemented!(const(string)[])("the type " ~ types.describe(type), span);
    }

    private FunctionData functionData(Type type)
    {
        return _program.types[type].match!(
            (const FunctionData data) => data,
            (_) => assert(0, "only a function value can be called"),
        );
    }

    /// A declared function is named for its module and name. Anything else can share a name, and
    /// so can two instances or overloads whose types name types of different modules alike, so
    /// its index is added.
    private string mangled(size_t index)
    {
        import std.string : replace;

        auto func = _program.functions[index];
        auto plain = !func.name.canFind!(c => c == '<' || c == '(' || c == '"' || c == '\\');
        if (func.origin == FunctionOrigin.declared && plain) return "@\"%s.%s\"".format(func.moduleName, func.name);
        return "@\"%s.%s.%s\"".format(func.moduleName, func.name.replace("\"", "'").replace("\\", "/"), index);
    }

    private T notImplemented(T = Fragment)(string what, Span span)
    {
        throw new DiagnosticException(Diagnostic(DiagnosticCode.CompilerFailure, span,
            "The compiler doesn't handle this yet: " ~ what ~ ", in code generation"));
    }
}
