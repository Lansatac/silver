module silver.interpreter.evaluator;

import core.exception : OutOfMemoryError;
import std.conv : to;
import std.format : format;
import std.meta : AliasSeq, staticIndexOf;
import std.traits : isSigned;

import silver.ast : Diagnostic, DiagnosticCode, DiagnosticException, Span;
import silver.sema;
import silver.core;
import silver.core.layout : ValueLayout;
import silver.interpreter.errors;
import silver.interpreter.frames : FrameStack;
import silver.interpreter.stack : runOnLargeStack, stackNearlyFull, stackOverflow;
import silver.interpreter.foreign : addressText, callC, findNative, flushNativeOutput, fromCString, openNativeOutput, toCString;
import silver.interpreter.values;
import silver.runtime.environment : environmentValue;
import silver.runtime.files : FileStatus, pathExists, readWhole, writeWhole;
import silver.runtime.outputerror : describeOutputError;
import silver.runtime.streams : carryBytes, Failure, InputStream, LineStatus, OutputStream;
import silver.runtime.floattext : float32Text, floatText;

private alias IntegerTypes = AliasSeq!(byte, short, int, long, ubyte, ushort, uint, ulong);

/// Which of `Sum`'s kinds `T` is, as its `typeIndex` gives it.
private enum tagOf(Sum, T) = staticIndexOf!(T, Sum.Types);

/// The `T` that `kind`, a Core `SumType`, holds, which its `typeIndex` has already said. The
/// evaluator switches on the index and reads the member straight from the storage: `match` is three
/// calls a node that dmd doesn't inline, which was most of what a loop step cost.
private ref const(T) member(T, Sum)(ref const Sum kind) @trusted
{
    enum index = tagOf!(Sum, T);
    static assert(index >= 0, T.stringof ~ " isn't one of " ~ Sum.stringof ~ "'s kinds");
    // The storage is a union with a field for each kind, in order.
    static assert(is(typeof(kind.tupleof[0].tupleof[index]) == const T));
    assert(kind.typeIndex == index);
    return kind.tupleof[0].tupleof[index];
}

/// Runs a Core program by walking its tree.
final class Evaluator
{
    private Program _program;
    private bool _useStdOut;
    private string _output;
    private string _errorOutput;
    private InputStream _standardInput;
    private OutputStream _standardOutput;
    private OutputStream _standardError;
    /// Whether tests are running, so `read` finds no input; and the failures of the current one.
    private bool _testing;
    private string[] _failures;
    /// The program's arguments, each already known to be UTF-8.
    private string[] _arguments;
    /// What a relative path is relative to, or null for the process's working directory.
    private string _directory;
    /// How to call each of the program's `natives`, found and described before anything runs.
    private Callable[] _natives;
    /// The shared library to load for a `native library` name, where one is given.
    private const(string[string]) _libraryFiles;
    /// Every running call's locals.
    private FrameStack _frames;
    private Type _int;
    /// What each type holds by value, which is what `Dup` and `Drop` count.
    private ValueLayout _layout;
    private Counted[Type] _counted;
    /// How many times an element assignment has copied its array.
    private long _elementCopies;
    /// Each integer type and `Char`, with how a Value holds it, so that asking needs no call.
    private IntegerLayout[9] _integerLayouts;

    private static struct IntegerLayout
    {
        Type type;
        IntegerInfo info;
    }

    private static struct Callable
    {
        const(void)* address;
        CallDescription description;
        /// How many words its arguments' parts take.
        size_t words;
        /// Where each structure argument's C image is in a call's one buffer of `imageBytes`, by
        /// argument, and the result's when it's a structure; each a multiple of 8 bytes.
        uint[] imageAt;
        uint resultImageAt;
        uint imageBytes;
        /// Why calling it is refused, or null.
        string refusal;
    }

    /// With `useStdOut`, output goes straight to standard output; otherwise it's kept for `output`.
    /// `directory` stands in for the directory the program was started in, so programs in one process
    /// can each have their own. `libraryFiles` gives the file to load for a `native library` name, which
    /// is otherwise found by the system's search.
    this(Program program, bool useStdOut = false, string[] arguments = null, string directory = null,
        const string[string] libraryFiles = null)
    {
        _program = program;
        _useStdOut = useStdOut;
        _arguments = arguments;
        _directory = directory;
        _libraryFiles = libraryFiles;
        _layout = new ValueLayout(program);
        auto types = program.types;
        _int = types.int_;
        foreach (i, type; [types.int8, types.int16, types.int32, types.int_, types.uint8, types.uint16, types.uint32,
            types.uint_, types.char_])
        {
            _integerLayouts[i] = IntegerLayout(type, types.integerOf(type));
        }
    }

    /// Whether `type` is an integer type or `Char`, and so held as an integer of `info`'s width and
    /// signedness.
    private bool integerLayout(Type type, out IntegerInfo info) const
    {
        foreach (ref layout; _integerLayouts)
        {
            if (same(layout.type, type))
            {
                info = layout.info;
                return true;
            }
        }
        return false;
    }

    /// Everything the program has printed so far.
    string output() const
    {
        return _output;
    }

    /// Everything the program has written to standard error so far, when it's kept (see `openStreams`).
    string errorOutput() const
    {
        return _errorOutput;
    }

    /// Throws: RuntimeError when the program panics, ProgramFailed when `main` returns an error, OutputFailed when
    /// standard output can't be written, and
    /// DiagnosticException, before it starts, when a native it calls can't be found.
    void run()
    {
        if (auto mistake = argumentsMistake(_arguments)) throw new ProgramFailed(mistake);
        findNatives();
        openStreams();
        scope (exit) _standardInput.release();
        try runOnLargeStack(&runProgram);
        catch (ProgramExited exited)
        {
            flushOutput();
            throw exited;
        }
        catch (Exception failure)
        {
            // Its own report is what matters, so a failure to write out what came before it is ignored.
            if (_useStdOut) _standardOutput.flush();
            throw failure;
        }
        flushOutput();
    }

    /// Runs each of the program's tests on its own, so a panic ends only that one.
    /// Throws: DiagnosticException, before any test runs, when a native can't be found.
    TestRun[] runTests()
    {
        findNatives();
        TestRun[] runs;
        _testing = true;
        openStreams();
        runOnLargeStack(() {
            foreach (test; _program.tests) runs ~= runTest(test);
        });
        return runs;
    }

    private void flushOutput()
    {
        if (_useStdOut) check(_standardOutput.flush());
    }

    private TestRun runTest(const TestCase test)
    {
        _output = null;
        _failures = null;
        TestRun run;
        auto mark = _frames.mark;
        // A test that ends early leaves the frames of the calls it was in.
        scope (exit) _frames.release(mark);
        try
        {
            invoke(test.function_, [], null);
        }
        catch (RuntimeError error)
        {
            run.panic = new Diagnostic(error.diagnostic.code, error.diagnostic.span, error.diagnostic.message);
        }
        catch (TestStop stop)
        {
            _failures ~= stop.msg;
        }
        catch (OutOfMemoryError)
        {
            run.panic = new Diagnostic(DiagnosticCode.OutOfMemory, _program.functions[test.function_].body.span, "Out of memory");
        }
        // Anything else is a fault in the interpreter, which can still be reported against the test.
        catch (Throwable fault)
        {
            run.crash = fault.msg;
        }
        run.failures = _failures;
        run.output = _output;
        return run;
    }

    /// Finds every C function the program calls, as linking a compiled one does.
    /// Throws: DiagnosticException (`MissingNativeBinding`) at the first call of one that can't be found.
    private void findNatives()
    {
        auto types = _program.types;
        _natives = new Callable[_program.natives.length];
        foreach (i, ref native; _program.natives)
        {
            string problem;
            auto callable = &_natives[i];
            auto file = native.library is null ? null : native.library in _libraryFiles;
            callable.address = findNative(native.symbol, native.library, problem, file is null ? null : *file);
            if (callable.address is null)
            {
                throw new DiagnosticException(Diagnostic(DiagnosticCode.MissingNativeBinding, native.span,
                    "`%s` can't be called when interpreting: %s".format(native.symbol, problem)));
            }
            callable.description = describeCall(_program, native, hostConvention);
            foreach (ref argument; callable.description.arguments)
            {
                callable.words += argument.parts.length;
                callable.imageAt ~= callable.imageBytes;
                if (argument.type.kind == CKind.structure) callable.imageBytes += wordBytes(argument.type);
            }
            callable.resultImageAt = callable.imageBytes;
            if (callable.description.result.type.kind == CKind.structure)
            {
                callable.imageBytes += wordBytes(callable.description.result.type);
            }
            foreach (param; native.params)
            {
                if (types.isInteger(param) && types.integerOf(param).bits < 32)
                {
                    callable.refusal = "`%s` can't be called when interpreting as it's declared: a parameter narrower than C's `int` is passed with its upper bits undefined on Windows, so the interpreter refuses `%s`"
                        .format(native.symbol, types.describe(param));
                    break;
                }
            }
        }
    }

    private void runProgram()
    {
        try
        {
            invoke(_program.entryPoint, [], null);
        }
        catch (OutOfMemoryError)
        {
            throw new RuntimeError(Diagnostic(DiagnosticCode.OutOfMemory, _program.functions[_program.entryPoint].body.span, "Out of memory"));
        }
    }

    /// Runs function `target` with `args` and, for a lambda, `captures`.
    private Value invoke(size_t target, Value[] args, Value[] captures)
    {
        auto func = &_program.functions[target];
        auto mark = _frames.mark;
        auto frame = newFrame(*func);
        frame[0 .. args.length] = args[];
        auto result = enter(*func, frame, captures);
        if (result.has!Jump) result = followTails(func, frame, mark);
        _frames.release(mark);
        return result;
    }

    /// Makes the call that function `func`, running in `frame`, left with, in `frame`'s place, and then any
    /// that one leaves with in turn, so that however many there are, one is running at a time. Gives what the
    /// last returns. `mark` is from before `frame` was taken. `places` is where each of `func`'s mutable
    /// params is in `caller`, by param, which has the value a function leaves it with before the next starts.
    private Value followTails(const(Function)* func, Value[] frame, FrameStack.Mark mark, size_t[] places = null, Value[] caller = null)
    {
        void writeBack()
        {
            foreach (i, place; places)
            {
                if (func.params[i].mutable) caller[place] = frame[func.params[i].slot];
            }
        }

        while (true)
        {
            auto next = _tail;
            _tail = PendingCall.init;
            writeBack();
            auto callee = &_program.functions[next.target];
            size_t[] onward;
            foreach (i, param; callee.params)
            {
                if (!param.mutable) continue;
                // Another name for a param of the function that's ending, and so for its caller's local.
                auto passed = mutableLocal(argumentsOf(*next.call)[i]);
                foreach (j, own; func.params)
                {
                    if (own !is passed) continue;
                    if (onward is null) onward = new size_t[callee.params.length];
                    onward[i] = places[j];
                }
            }
            _frames.release(mark);
            func = callee;
            places = onward;
            frame = newFrame(*func);
            foreach (i, param; func.params) frame[param.slot] = param.mutable ? caller[places[i]] : next.values[i];
            auto result = enter(*func, frame, next.captures);
            if (result.has!Jump) continue;
            writeBack();
            return result;
        }
    }

    /// The call a `TailCall` leaves its function with, its arguments worked out but those for mutable
    /// params, until whatever called the function makes it.
    private static struct PendingCall
    {
        size_t target;
        Value[] captures;
        /// The `Call` or `CallClosure`.
        const(Expr)* call;
        Value[] values;
    }

    private static const(Expr)[] argumentsOf(ref const Expr call)
    {
        return call.kind.typeIndex == tagOf!(ExprKind, Call) ? call.kind.member!Call.args : call.kind.member!CallClosure.args;
    }

    private PendingCall _tail;

    /// A call's locals, each at its `Local.slot`, and after them the value a `Return` leaves with,
    /// taken from `_frames`, which the caller gives back when the call ends.
    private Value[] newFrame(ref const Function func)
    {
        return _frames.take(func.localCount + 1);
    }

    /// Runs `func` in `frame`, which already holds its arguments. Gives what it returns, or the `Jump` of a
    /// `TailCall` it ends with, which whatever entered it makes (`followTails`).
    private Value enter(ref const Function func, Value[] frame, Value[] captures)
    {
        // At the function being entered, as compiled code checks on entry.
        if (stackNearlyFull()) throw new RuntimeError(Diagnostic(DiagnosticCode.StackOverflow, func.body.span, stackOverflow));
        foreach (i, capture; func.captures) frame[capture.slot] = captures[i];
        auto result = evaluate(func.body, frame);
        if (!result.has!Jump || result.as!Jump.kind == Jump.Kind.tail) return result;
        return frame[$ - 1];
    }

    /// The value of `e`, or the `Jump` that leaves it, which whatever evaluated `e` gives in turn
    /// until the loop or call it's for takes it.
    /// Throws: RuntimeError, located at the innermost node being evaluated, when a primitive fails.
    ///
    /// The handlers it calls are `pragma(inline, false)`: inlined here, each kept stack slots of its
    /// own, which made this function's frame 2.4 KB, paid at every level of nesting and recursion.
    private Value evaluate(ref const Expr e, Value[] frame)
    {
        alias K = ExprKind;
        switch (e.kind.typeIndex)
        {
            case tagOf!(K, LocalRef): return frame[e.kind.member!LocalRef.local.slot];
            case tagOf!(K, IntLit): return Value(cast(long) e.kind.member!IntLit.value);
            case tagOf!(K, UnitLit): return Value(Unit());
            case tagOf!(K, BoolLit): return Value(e.kind.member!BoolLit.value);
            case tagOf!(K, FloatLit): return Value(e.kind.member!FloatLit.value);
            case tagOf!(K, StringLit): return Value(e.kind.member!StringLit.value);
            case tagOf!(K, Block): return evaluate(e.kind.member!Block, frame);
            case tagOf!(K, Call):
                auto call = &e.kind.member!Call();
                return callWith(call.target, null, call.args, frame);
            case tagOf!(K, CallClosure): return evaluate(e.kind.member!CallClosure, frame);
            case tagOf!(K, MakeClosure): return evaluate(e.kind.member!MakeClosure, frame);
            case tagOf!(K, If): return evaluate(e.kind.member!If, frame);
            case tagOf!(K, Loop): return evaluate(e.kind.member!Loop, frame);
            case tagOf!(K, Break): return Value(Jump(Jump.Kind.break_, e.kind.member!Break.label));
            case tagOf!(K, Continue): return Value(Jump(Jump.Kind.continue_, e.kind.member!Continue.label));
            case tagOf!(K, Return): return evaluate(e.kind.member!Return, frame);
            case tagOf!(K, TailCall): return evaluate(e.kind.member!TailCall, frame);
            case tagOf!(K, Construct): return evaluate(e.kind.member!Construct, frame);
            case tagOf!(K, Field): return evaluate(e.kind.member!Field, frame);
            case tagOf!(K, Update): return evaluate(e.kind.member!Update, frame);
            case tagOf!(K, Inject): return evaluate(e.kind.member!Inject, frame);
            case tagOf!(K, IsMember): return evaluate(e.kind.member!IsMember, frame);
            case tagOf!(K, Payload): return evaluate(e.kind.member!Payload, frame);
            case tagOf!(K, ArrayLit): return evaluate(e, e.kind.member!ArrayLit, frame);
            case tagOf!(K, Length): return evaluate(e.kind.member!Length, frame);
            case tagOf!(K, Capture): return evaluate(e.kind.member!Capture, frame);
            case tagOf!(K, TestFailure): return evaluate(e.kind.member!TestFailure, frame);
            case tagOf!(K, Prim): return evaluate(e, e.kind.member!Prim, frame);
            case tagOf!(K, Convert): return evaluate(e, e.kind.member!Convert, frame);
            case tagOf!(K, Index): return evaluate(e, e.kind.member!Index, frame);
            case tagOf!(K, Slice): return evaluate(e, e.kind.member!Slice, frame);
            case tagOf!(K, Cell): return evaluate(e, e.kind.member!Cell, frame);
            case tagOf!(K, ForeignCall): return evaluate(e, e.kind.member!ForeignCall, frame);
            case tagOf!(K, IntrinsicCall): return evaluate(e, e.kind.member!IntrinsicCall, frame);
            case tagOf!(K, Dup): return evaluate(e, e.kind.member!Dup, frame);
            case tagOf!(K, Move): return evaluate(e, e.kind.member!Move, frame);
            default: assert(0, "an Expr is one of these");
        }
    }

    /// The panic `code` with `message`, located at `at`, the node that failed. Each node that can
    /// fail itself throws one, rather than a `try` around every node adding the place, which cost
    /// about a sixth of a loop step.
    pragma(inline, false)
    private static RuntimeError panicAt(Span at, DiagnosticCode code, string message)
    {
        return new RuntimeError(Diagnostic(code, at, message));
    }

    /// Each of `exprs`, in order, as `values`. Gives the `Jump` one of them left with, which ends
    /// it, and Unit otherwise.
    private Value all(const Expr[] exprs, Value[] frame, out Value[] values)
    {
        values = new Value[exprs.length];
        foreach (i, ref expr; exprs)
        {
            values[i] = evaluate(expr, frame);
            if (values[i].has!Jump) return values[i];
        }
        return Value(Unit());
    }

    private Value fail(string message, bool ends)
    {
        if (ends) throw new TestStop(message);
        _failures ~= message;
        return Value(Unit());
    }

    pragma(inline, false)
    private Value evaluate(ref const TestFailure failure, Value[] frame)
    {
        auto message = evaluate(*failure.message, frame);
        if (message.has!Jump) return message;
        return fail(byteString(message).idup, failure.ends);
    }

    pragma(inline, false)
    private Value evaluate(ref const Return return_, Value[] frame)
    {
        auto value = evaluate(*return_.value, frame);
        if (value.has!Jump) return value;
        frame[$ - 1] = value;
        return Value(Jump(Jump.Kind.return_));
    }

    /// The callee and then the arguments are evaluated here, and the call is made once this function's frame
    /// is gone.
    pragma(inline, false)
    private Value evaluate(ref const TailCall tail, Value[] frame)
    {
        PendingCall next;
        auto call = tail.call;
        next.call = call;
        if (call.kind.typeIndex == tagOf!(ExprKind, Call))
        {
            next.target = call.kind.member!Call.target;
        }
        else
        {
            auto callee = evaluate(*call.kind.member!CallClosure.callee, frame);
            if (callee.has!Jump) return callee;
            auto closure = callee.as!Closure;
            next.target = closure.target;
            next.captures = closure.captures;
        }
        auto params = _program.functions[next.target].params;
        auto args = argumentsOf(*call);
        next.values = new Value[args.length];
        foreach (i, ref arg; args)
        {
            if (params[i].mutable) continue;
            next.values[i] = evaluate(arg, frame);
            if (next.values[i].has!Jump) return next.values[i];
        }
        _tail = next;
        return Value(Jump(Jump.Kind.tail));
    }

    pragma(inline, false)
    private Value evaluate(ref const MakeClosure closure, Value[] frame)
    {
        Value[] captures;
        auto jump = all(closure.captures, frame, captures);
        if (jump.has!Jump) return jump;
        return Value(Closure(closure.target, captures));
    }

    /// The callee is evaluated before the arguments.
    pragma(inline, false)
    private Value evaluate(ref const CallClosure call, Value[] frame)
    {
        auto callee = evaluate(*call.callee, frame);
        if (callee.has!Jump) return callee;
        auto closure = callee.as!Closure;
        return callWith(closure.target, closure.captures, call.args, frame);
    }

    /// Calls `target` with `args`, each evaluated into the callee's frame. An argument for a
    /// mutable param is read once the others have been evaluated, and gets the param's final
    /// value when the call ends.
    private Value callWith(size_t target, Value[] captures, const Expr[] args, Value[] frame)
    {
        auto func = &_program.functions[target];
        auto params = func.params;
        auto mark = _frames.mark;
        auto callee = newFrame(*func);
        auto anyMutable = false;
        foreach (i, ref arg; args)
        {
            if (params[i].mutable)
            {
                anyMutable = true;
                continue;
            }
            auto value = evaluate(arg, frame);
            if (value.has!Jump)
            {
                _frames.release(mark);
                return value;
            }
            callee[params[i].slot] = value;
        }
        if (anyMutable)
        {
            foreach (i, ref arg; args)
            {
                if (params[i].mutable) callee[params[i].slot] = frame[mutableLocal(arg).slot];
            }
        }
        auto result = enter(*func, callee, captures);
        if (result.has!Jump)
        {
            size_t[] places;
            if (anyMutable)
            {
                places = new size_t[args.length];
                foreach (i, ref arg; args) if (params[i].mutable) places[i] = mutableLocal(arg).slot;
            }
            result = followTails(func, callee, mark, places, frame);
        }
        else if (anyMutable)
        {
            foreach (i, ref arg; args)
            {
                if (params[i].mutable) frame[mutableLocal(arg).slot] = callee[params[i].slot];
            }
        }
        _frames.release(mark);
        return result;
    }

    /// Lowering passes a mutable param a `LocalRef`.
    private static const(Local) mutableLocal(ref const Expr arg)
    {
        return arg.kind.member!LocalRef.local;
    }

    pragma(inline, false)
    private Value evaluate(ref const If if_, Value[] frame)
    {
        auto condition = evaluate(*if_.condition, frame);
        if (condition.has!Jump) return condition;
        return evaluate(condition.as!bool ? *if_.trueBody : *if_.falseBody, frame);
    }

    pragma(inline, false)
    private Value evaluate(ref const Loop loop, Value[] frame)
    {
        while (true)
        {
            auto left = evaluate(*loop.body, frame);
            if (!left.has!Jump) continue;
            auto jump = left.as!Jump;
            if (jump.kind == Jump.Kind.return_ || jump.kind == Jump.Kind.tail || jump.label != loop.label) return left;
            if (jump.kind == Jump.Kind.break_) return Value(Unit());
        }
    }

    pragma(inline, false)
    private Value evaluate(ref const Construct construct, Value[] frame)
    {
        Value[] fields;
        auto jump = all(construct.fields, frame, fields);
        if (jump.has!Jump) return jump;
        return Value(Record(0, fields));
    }

    pragma(inline, false)
    private Value evaluate(ref const Field field, Value[] frame)
    {
        auto object = evaluate(*field.object, frame);
        if (object.has!Jump) return object;
        return object.as!Record.fields[field.index];
    }

    pragma(inline, false)
    private Value evaluate(ref const Update update, Value[] frame)
    {
        auto object = evaluate(*update.object, frame);
        if (object.has!Jump) return object;
        auto value = evaluate(*update.value, frame);
        if (value.has!Jump) return value;
        auto record = object.as!Record;
        auto fields = record.fields.dup;
        fields[update.index] = value;
        return Value(Record(record.tag, fields));
    }

    pragma(inline, false)
    private Value evaluate(ref const Inject inject, Value[] frame)
    {
        if (inject.payload is null) return Value(Record(inject.member, null));
        auto payload = evaluate(*inject.payload, frame);
        if (payload.has!Jump) return payload;
        return Value(Record(inject.member, [payload]));
    }

    pragma(inline, false)
    private Value evaluate(ref const IsMember test, Value[] frame)
    {
        auto subject = evaluate(*test.subject, frame);
        if (subject.has!Jump) return subject;
        return Value(subject.as!Record.tag == test.member);
    }

    pragma(inline, false)
    private Value evaluate(ref const Payload payload, Value[] frame)
    {
        auto subject = evaluate(*payload.subject, frame);
        if (subject.has!Jump) return subject;
        return subject.as!Record.fields[0];
    }

    pragma(inline, false)
    private Value evaluate(ref const Capture capture, Value[] frame)
    {
        auto closure = evaluate(*capture.closure, frame);
        if (closure.has!Jump) return closure;
        return closure.as!Closure.captures[capture.index];
    }

    pragma(inline, false)
    private Value evaluate(ref const Expr e, ref const Convert convert, Value[] frame)
    {
        auto value = evaluate(*convert.value, frame);
        if (value.has!Jump) return value;
        return this.convert(value, convert.value.type, e.type, e.span);
    }

    pragma(inline, false)
    private Value evaluate(ref const Expr e, ref const ArrayLit literal, Value[] frame)
    {
        Value[] elements;
        auto jump = all(literal.elements, frame, elements);
        if (jump.has!Jump) return jump;
        return arrayOf(elements, e.type);
    }

    pragma(inline, false)
    private Value evaluate(ref const Length length, Value[] frame)
    {
        auto array = evaluate(*length.array, frame);
        if (array.has!Jump) return array;
        if (array.has!string) return Value(cast(long) array.as!string.length);
        if (array.has!BytesValue) return Value(cast(long) array.as!BytesValue.length);
        return Value(cast(long) array.as!ArrayValue.length);
    }

    // Counts. The buffer of a String or an array counts the places holding it, as the runtime's does,
    // and `Dup`, `Drop` and `Move` are run as compiled code runs them, so both copy at the same
    // assignments.

    /// Where a value of some type holds Strings and counted arrays by value.
    private static final class Counted
    {
        enum Kind
        {
            buffer,
            record,
            option,
            errorUnion,
        }

        Kind kind;
        /// For a record, the fields that hold some, and for each what it holds. For an option, what
        /// its payload holds, and for an error union what each side holds, by tag, either null.
        size_t[] fields;
        Counted[] parts;
    }

    /// What a value of `type` holds that's counted, or null when nothing is.
    private Counted countedIn(Type type)
    {
        if (auto known = type in _counted) return *known;
        Counted counted;
        auto types = _program.types;
        if (_layout.holdsCounted(type))
        {
            counted = new Counted;
            if (_layout.isCounted(type)) counted.kind = Counted.Kind.buffer;
            else if (types.isOption(type))
            {
                counted.kind = Counted.Kind.option;
                counted.parts = [countedIn(types.optionInner(type))];
            }
            else if (types.isErrorUnion(type))
            {
                counted.kind = Counted.Kind.errorUnion;
                counted.parts = [countedIn(types.errorOf(type)), countedIn(types.successOf(type))];
            }
            else
            {
                counted.kind = Counted.Kind.record;
                foreach (i, field; _layout.fieldTypes(type))
                {
                    if (_layout.isBoxedField(type, i) || !_layout.holdsCounted(field)) continue;
                    counted.fields ~= i;
                    counted.parts ~= countedIn(field);
                }
            }
        }
        _counted[type] = counted;
        return counted;
    }

    /// Raises by one, or lowers with `lower`, the count of every String and counted array `value` holds by value.
    private static void count(Value value, Counted counted, bool lower = false)
    {
        if (counted is null) return;
        final switch (counted.kind)
        {
            case Counted.Kind.buffer:
                CountedBuffer buffer;
                if (value.has!BytesValue) buffer = value.as!BytesValue.buffer;
                else if (value.has!ArrayValue) buffer = value.as!ArrayValue.buffer;
                // A literal's text and what's empty have none.
                if (buffer is null) return;
                // A buffer is held once when it's made, so lowering the count of one that nothing holds
                // is a fault in how the counts were put in, which this stops at. Compiled, it's left.
                if (lower && buffer.count <= 0) throw countBelowZero();
                if (lower) buffer.letGo();
                else buffer.hold();
                return;
            case Counted.Kind.record:
                auto fields = value.as!Record.fields;
                foreach (i, field; counted.fields) count(fields[field], counted.parts[i], lower);
                return;
            case Counted.Kind.option:
                auto option = value.as!Record;
                if (option.tag == 1) count(option.fields[0], counted.parts[0], lower);
                return;
            case Counted.Kind.errorUnion:
                auto either = value.as!Record;
                count(either.fields[0], counted.parts[either.tag], lower);
                return;
        }
    }

    pragma(inline, false)
    private Value evaluate(ref const Expr e, ref const Dup dup, Value[] frame)
    {
        auto value = evaluate(*dup.value, frame);
        if (value.has!Jump) return value;
        count(value, countedIn(e.type));
        return value;
    }

    /// A count that nothing held was lowered, which the counts put in the Core got wrong.
    private static CompilerFault countBelowZero()
    {
        return new CompilerFault("a buffer's count was lowered below zero, so the counts in the Core are wrong");
    }

    /// What's at a place, which then no longer holds it. An element is only taken out of a buffer
    /// that nothing else holds, and stays in it with its counts raised otherwise.
    pragma(inline, false)
    private Value evaluate(ref const Expr e, ref const Move move, Value[] frame)
    {
        if (move.place.kind.typeIndex != tagOf!(ExprKind, Index)) return evaluate(*move.place, frame);
        auto index = &move.place.kind.member!Index();
        auto array = evaluate(*index.array, frame);
        if (array.has!Jump) return array;
        auto element = evaluate(*move.place, frame);
        if (element.has!Jump) return element;
        auto counted = countedIn(e.type);
        if (counted !is null && array.has!ArrayValue && array.as!ArrayValue.buffer.count != 1) count(element, counted);
        return element;
    }

    /// An index of any integer type, as unsigned, so a negative one is too large.
    private static ulong position(Value index)
    {
        return cast(ulong) index.as!long;
    }

    pragma(inline, false)
    private Value evaluate(ref const Expr e, ref const Index index, Value[] frame)
    {
        auto array = evaluate(*index.array, frame);
        if (array.has!Jump) return array;
        auto place = evaluate(*index.index, frame);
        if (place.has!Jump) return place;
        auto at = position(place);
        if (array.has!string)
        {
            auto bytes = array.as!string;
            if (at >= bytes.length) throw panicAt(e.span, DiagnosticCode.IndexOutOfRange, "Index is out of range");
            return Value(long(cast(ubyte) bytes[cast(size_t) at]));
        }
        if (array.has!BytesValue)
        {
            auto bytes = array.as!BytesValue;
            if (at >= bytes.length) throw panicAt(e.span, DiagnosticCode.IndexOutOfRange, "Index is out of range");
            return Value(long(cast(ubyte) bytes.buffer.bytes[bytes.start + cast(size_t) at]));
        }
        auto elements = array.as!ArrayValue;
        if (at >= elements.length) throw panicAt(e.span, DiagnosticCode.IndexOutOfRange, "Index is out of range");
        return elements.buffer.items[elements.start + cast(size_t) at];
    }

    /// A new array of `type` holding `elements`. A `[UInt8]`'s buffer holds bytes, the way a String
    /// does, so `bytes` and the conversion back share them instead of copying.
    private Value arrayOf(Value[] elements, Type type)
    {
        import std.algorithm : map;
        import std.array : array;

        if (!isBytes(type)) return Value(ArrayValue.of(elements));
        return Value(BytesValue.of(elements.map!(e => cast(char) e.as!long).array));
    }

    private bool isBytes(Type type)
    {
        auto types = _program.types;
        return types.isArray(type) && same(types.arrayElement(type), types.uint8);
    }

    /// The bytes of a String or a `[UInt8]`, which is an ArrayValue only when it was written `[]`. They're
    /// only as they are now: what's kept past the node being run is copied, since once nothing holds
    /// their buffer it can be written in place.
    private static const(char)[] byteString(Value array)
    {
        return array.has!string ? array.as!string : array.has!BytesValue ? array.as!BytesValue.bytes : null;
    }

    pragma(inline, false)
    private Value evaluate(ref const Expr e, ref const Slice slice, Value[] frame)
    {
        auto array = evaluate(*slice.array, frame);
        if (array.has!Jump) return array;
        auto from = evaluate(*slice.start, frame);
        if (from.has!Jump) return from;
        auto to = evaluate(*slice.end, frame);
        if (to.has!Jump) return to;
        auto start = position(from);
        auto end = position(to);
        auto length = array.has!string ? array.as!string.length
            : array.has!BytesValue ? array.as!BytesValue.length : array.as!ArrayValue.length;
        if (start > end || end > length)
        {
            throw panicAt(e.span, DiagnosticCode.IndexOutOfRange, "Slice is out of range");
        }
        auto count = cast(size_t)(end - start);
        if (array.has!string) return Value(array.as!string[cast(size_t) start .. cast(size_t) end]);
        if (array.has!BytesValue)
        {
            auto bytes = array.as!BytesValue;
            return Value(BytesValue(bytes.buffer, bytes.start + cast(size_t) start, count));
        }
        auto elements = array.as!ArrayValue;
        return Value(ArrayValue(elements.buffer, elements.start + cast(size_t) start, count));
    }

    pragma(inline, false)
    private Value evaluate(ref const Expr e, ref const Cell cell, Value[] frame)
    {
        auto first = evaluate(cell.args[0], frame);
        if (first.has!Jump) return first;
        if (cell.op == CellOp.New) return Value(new CellValue(first));
        Value second;
        if (cell.args.length > 1)
        {
            second = evaluate(cell.args[1], frame);
            if (second.has!Jump) return second;
        }
        auto target = first.as!CellValue;
        if (cell.op == CellOp.Fill)
        {
            target.contents = second;
            target.full = true;
            return Value(Unit());
        }
        if (!target.full) throw panicAt(e.span, DiagnosticCode.RefInUpdate, "Ref is being updated");
        final switch (cell.op)
        {
            case CellOp.Get:
                return target.contents;
            case CellOp.Set:
                target.contents = second;
                return Value(Unit());
            case CellOp.Take:
                target.full = false;
                auto contents = target.contents;
                target.contents = Value.init;
                return contents;
            case CellOp.New, CellOp.Fill:
                assert(0, "handled above");
        }
    }

    /// A Prim's operands share one type, except a shift's amount, so the first one's type says
    /// how to read them all.
    pragma(inline, false)
    private Value evaluate(ref const Expr e, ref const Prim prim, Value[] frame)
    {
        if (prim.op == PrimOp.Concat) return concat(e, prim, frame);
        if (prim.op == PrimOp.Append && prim.args[1].kind.typeIndex == tagOf!(ExprKind, ArrayLit))
        {
            return appendLiteral(e, prim, prim.args[1].kind.member!ArrayLit, frame);
        }
        auto lhs = evaluate(prim.args[0], frame);
        if (lhs.has!Jump) return lhs;
        Value rhs;
        if (prim.args.length > 1)
        {
            rhs = evaluate(prim.args[1], frame);
            if (rhs.has!Jump) return rhs;
        }
        // Most arithmetic is on `Int`, and asking the table about a type costs a lookup.
        if (onNumbers[prim.op] && same(prim.args[0].type, _int)) return integerPrim!long(prim.op, lhs, rhs, e.span);
        return apply(e, prim, lhs, rhs);
    }

    /// `lhs ~= [a, b]`: the elements are appended to `lhs` with no array made of them first. As
    /// compiled code does, `lhs` is evaluated first and then every element, so one that leaves
    /// (`?`, `break`, `return`) appends nothing, and `xs ~= [xs[0]]` reads `xs` before it grows.
    pragma(inline, false)
    private Value appendLiteral(ref const Expr e, ref const Prim prim, ref const ArrayLit literal, Value[] frame)
    {
        auto lhs = evaluate(prim.args[0], frame);
        if (lhs.has!Jump) return lhs;
        Value only;
        Value[] elements;
        if (literal.elements.length == 1)
        {
            only = evaluate(literal.elements[0], frame);
            if (only.has!Jump) return only;
            elements = (&only)[0 .. 1];
        }
        else
        {
            auto jump = all(literal.elements, frame, elements);
            if (jump.has!Jump) return jump;
        }
        // The literal's elements are the buffer's from the start, so nothing more holds them.
        return appended(e.type, lhs, elements, null, false);
    }

    /// `lhs` followed by `elements`, or for bytes by `bytes`, of the array or String type `type`. A
    /// value that ends where its buffer does is extended in place, as the frontier rule has it, and
    /// anything else gets a buffer of its own. The result takes over what held `lhs`. `counts` is
    /// for elements that something else still holds, which the result's buffer then holds too.
    private Value appended(Type type, Value lhs, Value[] elements, const(char)[] bytes, bool counts)
    {
        // An array that has a buffer isn't one of bytes, which saves asking about the type.
        if (lhs.has!ArrayValue && (lhs.as!ArrayValue.buffer !is null || !isBytes(type)))
        {
            auto held = lhs.as!ArrayValue;
            if (elements.length == 0) return Value(held);
            auto buffer = held.buffer;
            auto fits = held.length > 0 && held.start + held.length == buffer.items.length;
            if (counts || !fits)
            {
                auto element = countedIn(_program.types.arrayElement(type));
                if (counts && element !is null)
                {
                    foreach (added; elements) count(added, element);
                }
                // With no other holder its elements only move; otherwise the old buffer keeps them too.
                if (!fits && held.length > 0 && buffer.count != 1 && element !is null)
                {
                    foreach (kept; held.elements) count(kept, element);
                }
            }
            if (fits)
            {
                buffer.items ~= elements;
                return Value(ArrayValue(buffer, held.start, held.length + elements.length));
            }
            if (held.length > 0) buffer.letGo();
            return Value(ArrayValue.of(held.elements ~ elements));
        }

        const(char)[] added = bytes;
        if (elements.length > 0)
        {
            auto each = new char[elements.length];
            foreach (i, element; elements) each[i] = cast(char) element.as!long;
            added = each;
        }
        if (added.length == 0) return lhs;
        // Text in no buffer goes into a new one with what's added.
        if (lhs.has!string) return Value(BytesValue.of(cast(char[])(lhs.as!string ~ added)));
        auto held = lhs.has!BytesValue ? lhs.as!BytesValue : BytesValue.init;
        auto buffer = held.buffer;
        if (held.length > 0 && held.start + held.length == buffer.bytes.length)
        {
            buffer.bytes ~= added;
            return Value(BytesValue(buffer, held.start, held.length + added.length));
        }
        if (held.length > 0) buffer.letGo();
        return Value(BytesValue.of(held.bytes ~ added));
    }

    /// Whether `op` is arithmetic or a comparison, which `integerPrim` computes for an integer.
    private static immutable bool[PrimOp.max + 1] onNumbers = () {
        bool[PrimOp.max + 1] table = true;
        foreach (op; [PrimOp.Not, PrimOp.Concat, PrimOp.Append, PrimOp.Format, PrimOp.Hash, PrimOp.CountOnes])
        {
            table[op] = false;
        }
        return table;
    }();

    /// Whether `a` and `b` are one type. dmd compares a struct with `==` by calling `memcmp`.
    private static bool same(Type a, Type b)
    {
        return a.tupleof == b.tupleof;
    }

    /// Two or more Strings or arrays joined into a buffer of their own, which holds each element
    /// along with whatever held it before.
    pragma(inline, false)
    private Value concat(ref const Expr e, ref const Prim prim, Value[] frame)
    {
        import std.algorithm : map;
        import std.array : join;

        Value[] parts;
        auto jump = all(prim.args, frame, parts);
        if (jump.has!Jump) return jump;
        if (same(e.type, _program.types.string_) || isBytes(e.type)) return Value(BytesValue.of(cast(char[]) parts.map!(p => byteString(p)).join));
        auto joined = parts.map!(p => p.as!ArrayValue.elements).join;
        if (auto element = _program.types.isArray(e.type) ? countedIn(_program.types.arrayElement(e.type)) : null)
        {
            foreach (held; joined) count(held, element);
        }
        return Value(ArrayValue.of(joined));
    }

    /// `prim` of `lhs` and, if it has a second operand, `rhs`.
    pragma(inline, false)
    private Value apply(ref const Expr e, ref const Prim prim, Value lhs, Value rhs)
    {
        switch (prim.op)
        {
            case PrimOp.Append:
                if (rhs.has!ArrayValue) return appended(e.type, lhs, rhs.as!ArrayValue.elements, null, true);
                return appended(e.type, lhs, null, byteString(rhs), true);
            case PrimOp.Not:
                return Value(!lhs.as!bool);
            case PrimOp.Format:
                // A function's name is in no buffer, as a literal's text is in none.
                if (lhs.has!Closure) return Value(_program.functions[lhs.as!Closure.target].printedName);
                return newText(formatted(lhs, prim.args[0].type));
            case PrimOp.Hash:
                return Value(cast(long) hashed(lhs));
            case PrimOp.CountOnes:
                import core.bitop : popcnt;

                return Value(cast(long) popcnt(cast(ulong) lhs.as!long));
            default:
                break;
        }

        auto types = _program.types;
        auto operandType = prim.args[0].type;
        if (operandType == types.char_) return compare(prim.op, lhs.as!long, rhs.as!long);
        IntegerInfo info;
        if (integerLayout(operandType, info))
        {
            switch (info.bits)
            {
                case 8: return info.signed ? integerPrim!byte(prim.op, lhs, rhs, e.span) : integerPrim!ubyte(prim.op, lhs, rhs, e.span);
                case 16: return info.signed ? integerPrim!short(prim.op, lhs, rhs, e.span) : integerPrim!ushort(prim.op, lhs, rhs, e.span);
                case 32: return info.signed ? integerPrim!int(prim.op, lhs, rhs, e.span) : integerPrim!uint(prim.op, lhs, rhs, e.span);
                case 64: return info.signed ? integerPrim!long(prim.op, lhs, rhs, e.span) : integerPrim!ulong(prim.op, lhs, rhs, e.span);
                default: assert(0, "an integer type with no D type of its width");
            }
        }
        if (lhs.has!Closure || lhs.has!CellValue || lhs.has!Handle)
        {
            assert(prim.op == PrimOp.Equal || prim.op == PrimOp.NotEqual,
                "function values, Refs and native types are only compared for equality");
            auto same = lhs.has!Closure ? sameFunction(lhs.as!Closure, rhs.as!Closure)
                : lhs.has!Handle ? lhs.as!Handle.address is rhs.as!Handle.address
                : lhs.as!CellValue is rhs.as!CellValue;
            return Value(prim.op == PrimOp.Equal ? same : !same);
        }
        if (lhs.has!double)
        {
            return operandType == types.float32 ? float32Prim(prim.op, cast(float) lhs.as!double, rhs)
                : floatPrim(prim.op, lhs.as!double, rhs);
        }
        if (lhs.has!bool) return compare(prim.op, lhs.as!bool, rhs.as!bool);
        if (isText(lhs)) return compare(prim.op, byteString(lhs), byteString(rhs));
        if (lhs.has!Unit) return compare(prim.op, 0, 0);
        assert(0, "lowering only makes a Prim of primitives, arrays aside");
    }

    /// Whether `a` and `b` are closures of one function holding equal captures.
    private bool sameFunction(Closure a, Closure b)
    {
        if (a.target != b.target) return false;
        auto compare = _program.functions[a.target].captureEquality;
        if (compare == noFunction) return true;
        return invoke(compare, [Value(a), Value(b)], null).as!bool;
    }

    /// `PrimOp.Hash`, computed as the runtime does for everything but a `Ref` and a function
    /// value, whose identities differ between the backends.
    private ulong hashed(Value value)
    {
        if (value.has!bool) return mixHash(value.as!bool);
        if (value.has!long) return mixHash(value.as!long);
        if (value.has!double)
        {
            // `0.0 == -0.0`, so both hash as `0.0`.
            auto x = value.as!double;
            return mixHash(x == 0.0 ? 0 : *cast(ulong*) &x);
        }
        if (isText(value)) return hashBytes(cast(const(ubyte)[]) byteString(value));
        if (value.has!CellValue) return mixHash(cast(size_t) cast(void*) value.as!CellValue);
        if (value.has!Handle) return mixHash(cast(size_t) value.as!Handle.address);
        assert(value.has!Closure, "lowering hashes only primitives, Refs, native types and function values with `Hash`");
        auto closure = value.as!Closure;
        auto captures = _program.functions[closure.target].captureHash;
        auto hash = captures == noFunction ? 0 : cast(ulong) invoke(captures, [value], null).as!long;
        return mixHash(closure.target ^ hash);
    }

    private static Value floatPrim(PrimOp op, double lhs, Value second)
    {
        if (op == PrimOp.Negate) return Value(-lhs);
        auto rhs = second.as!double;
        switch (op)
        {
            case PrimOp.Add: return Value(lhs + rhs);
            case PrimOp.Subtract: return Value(lhs - rhs);
            case PrimOp.Multiply: return Value(lhs * rhs);
            case PrimOp.Divide: return Value(lhs / rhs);
            case PrimOp.Modulo: return Value(lhs % rhs);
            default: return compare(op, lhs, rhs);
        }
    }

    /// One of the float intrinsics on `args` in `T`, a `float` for a `Float32`, by C's own functions,
    /// whose results are exact as LLVM's are. Not D's `fma`, which computes in `real` and so rounds twice.
    private static T floatOperation(T)(Intrinsic intrinsic, Value[] args)
    {
        import core.stdc.math : ceil, ceilf, copysign, copysignf, fabs, fabsf, floor, floorf, fma, fmaf, round, roundf,
            sqrt, sqrtf, trunc, truncf;

        static if (is(T == float)) alias sqrtOf = sqrtf, fmaOf = fmaf, absOf = fabsf, copySignOf = copysignf,
            floorOf = floorf, ceilOf = ceilf, truncOf = truncf, roundOf = roundf;
        else alias sqrtOf = sqrt, fmaOf = fma, absOf = fabs, copySignOf = copysign,
            floorOf = floor, ceilOf = ceil, truncOf = trunc, roundOf = round;
        T operand(size_t i) => cast(T) args[i].as!double;
        switch (intrinsic)
        {
            case Intrinsic.min: return ieeeMinimum(operand(0), operand(1));
            case Intrinsic.max: return ieeeMaximum(operand(0), operand(1));
            case Intrinsic.abs: return absOf(operand(0));
            case Intrinsic.copySign: return copySignOf(operand(0), operand(1));
            case Intrinsic.sqrt: return sqrtOf(operand(0));
            case Intrinsic.fma: return fmaOf(operand(0), operand(1), operand(2));
            case Intrinsic.floor: return floorOf(operand(0));
            case Intrinsic.ceil: return ceilOf(operand(0));
            case Intrinsic.trunc: return truncOf(operand(0));
            case Intrinsic.round: return roundOf(operand(0));
            default: assert(0, "not a float intrinsic");
        }
    }

    /// IEEE 754's `minimum`: NaN if either is NaN, and `-0.0` before `0.0`, as `llvm.minimum` is.
    private static T ieeeMinimum(T)(T a, T b)
    {
        import std.math : copysign;

        if (a != a) return a;
        if (b != b) return b;
        if (a == b) return copysign(T(1), a) < 0 ? a : b;
        return a < b ? a : b;
    }

    /// IEEE 754's `maximum`, the mirror of `ieeeMinimum`.
    private static T ieeeMaximum(T)(T a, T b)
    {
        import std.math : copysign;

        if (a != a) return a;
        if (b != b) return b;
        if (a == b) return copysign(T(1), a) < 0 ? b : a;
        return a > b ? a : b;
    }

    /// A `Float32` is held as the `double` it widens to, which is exact. Each result is stored in a
    /// `float`, so it's rounded to single precision as the compiled code rounds it, and not later.
    private static Value float32Prim(PrimOp op, float lhs, Value second)
    {
        static Value single(float value) => Value(cast(double) value);

        if (op == PrimOp.Negate) return single(-lhs);
        float rhs = cast(float) second.as!double;
        float result;
        switch (op)
        {
            case PrimOp.Add:
                result = lhs + rhs;
                break;
            case PrimOp.Subtract:
                result = lhs - rhs;
                break;
            case PrimOp.Multiply:
                result = lhs * rhs;
                break;
            case PrimOp.Divide:
                result = lhs / rhs;
                break;
            case PrimOp.Modulo:
                result = lhs % rhs;
                break;
            default:
                return compare(op, lhs, rhs);
        }
        return single(result);
    }

    /// `T` is the D type of the operands' width and signedness. A `Value` holds every integer as
    /// a `long`, so each is cast to `T`, computed there, and cast back, which sign- or
    /// zero-extends it as the type requires.
    private static Value integerPrim(T)(PrimOp op, Value first, Value second, Span at)
    {
        static Value integer(T value)
        {
            return Value(cast(long) value);
        }

        auto lhs = cast(T) first.as!long;
        // Read only by an operator with a second operand. One switch for every operator, as each
        // case is a jump the processor has to guess.
        T rhs() => cast(T) second.as!long;
        switch (op)
        {
            case PrimOp.Add: return integer(checked!"+"(lhs, rhs, at));
            case PrimOp.Subtract: return integer(checked!"-"(lhs, rhs, at));
            case PrimOp.Multiply: return integer(checked!"*"(lhs, rhs, at));
            case PrimOp.Equal: return Value(lhs == rhs);
            case PrimOp.NotEqual: return Value(lhs != rhs);
            case PrimOp.Less: return Value(lhs < rhs);
            case PrimOp.LessEqual: return Value(lhs <= rhs);
            case PrimOp.Greater: return Value(lhs > rhs);
            case PrimOp.GreaterEqual: return Value(lhs >= rhs);
            case PrimOp.WrappingAdd: return integer(cast(T)(lhs + rhs));
            case PrimOp.WrappingSubtract: return integer(cast(T)(lhs - rhs));
            case PrimOp.WrappingMultiply: return integer(cast(T)(lhs * rhs));
            case PrimOp.Divide, PrimOp.Modulo:
                auto divisor = rhs;
                if (divisor == 0) throw panicAt(at, DiagnosticCode.DivisionByZero, "Division by zero");
                static if (isSigned!T)
                {
                    if (lhs == T.min && divisor == -1) throw overflow(at);
                }
                return integer(cast(T)(op == PrimOp.Divide ? lhs / divisor : lhs % divisor));
            case PrimOp.BitAnd: return integer(cast(T)(lhs & rhs));
            case PrimOp.BitOr: return integer(cast(T)(lhs | rhs));
            case PrimOp.BitXor: return integer(cast(T)(lhs ^ rhs));
            case PrimOp.Negate:
                static if (isSigned!T)
                {
                    if (lhs == T.min) throw overflow(at);
                    return integer(cast(T) -lhs);
                }
                else assert(0, "sema only negates signed integers");
            case PrimOp.BitNot:
                return integer(cast(T) ~lhs);
            // The amount can be of any integer type. Read as a `ulong`, a negative one is huge, so
            // one range check rejects it along with every amount too large.
            case PrimOp.ShiftLeft, PrimOp.ShiftRight:
                auto amount = cast(ulong) second.as!long;
                if (amount >= T.sizeof * 8)
                {
                    throw panicAt(at, DiagnosticCode.InvalidShift, "Shift amount is out of range");
                }
                auto count = cast(int) amount;
                return integer(cast(T)(op == PrimOp.ShiftLeft ? lhs << count : lhs >> count));
            default:
                assert(0, "sema checked the operator against the operands' type");
        }
    }

    private static Value compare(T)(PrimOp op, T lhs, T rhs)
    {
        switch (op)
        {
            case PrimOp.Equal: return Value(lhs == rhs);
            case PrimOp.NotEqual: return Value(lhs != rhs);
            case PrimOp.Less: return Value(lhs < rhs);
            case PrimOp.LessEqual: return Value(lhs <= rhs);
            case PrimOp.Greater: return Value(lhs > rhs);
            case PrimOp.GreaterEqual: return Value(lhs >= rhs);
            default: assert(0, "sema checked the operator against the operands' type");
        }
    }

    private static T checked(string op, T)(T lhs, T rhs, Span at)
    {
        static if (T.sizeof < 4)
        {
            // These fit an int, whatever the operator.
            int wide = mixin("int(lhs) " ~ op ~ " int(rhs)");
            if (wide < T.min || wide > T.max) throw overflow(at);
            return cast(T) wide;
        }
        else
        {
            import core.checkedint : adds, addu, muls, mulu, subs, subu;

            bool overflowed;
            static if (isSigned!T)
            {
                static if (op == "+") T result = adds(lhs, rhs, overflowed);
                else static if (op == "-") T result = subs(lhs, rhs, overflowed);
                else T result = muls(lhs, rhs, overflowed);
            }
            else
            {
                static if (op == "+") T result = addu(lhs, rhs, overflowed);
                else static if (op == "-") T result = subu(lhs, rhs, overflowed);
                else T result = mulu(lhs, rhs, overflowed);
            }
            if (overflowed) throw overflow(at);
            return result;
        }
    }

    pragma(inline, false)
    private static RuntimeError overflow(Span at)
    {
        return panicAt(at, DiagnosticCode.IntegerOverflow, "Integer overflow");
    }

    /// `value`, of the number type `from`, as `to`. A Float is truncated toward zero first, and
    /// a value that doesn't fit `to`, NaN among them, panics.
    private Value convert(Value value, Type from, Type to, Span at)
    {
        // Every number that isn't an integer is a float.
        IntegerInfo source;
        auto fromFloat = !integerLayout(from, source);
        if (same(to, _program.types.float32))
        {
            if (fromFloat) return Value(cast(double) cast(float) value.as!double);
            auto bits = value.as!long;
            return Value(cast(double) (source.signed ? cast(float) bits : cast(float) cast(ulong) bits));
        }
        if (same(to, _program.types.float_))
        {
            if (fromFloat) return value;
            auto bits = value.as!long;
            return Value(source.signed ? cast(double) bits : cast(double) cast(ulong) bits);
        }

        IntegerInfo target;
        auto toInteger = integerLayout(to, target);
        assert(toInteger, "sema only converts numbers");
        foreach (T; IntegerTypes)
        {
            if (target.bits != T.sizeof * 8 || target.signed != isSigned!T) continue;
            if (fromFloat)
            {
                auto number = value.as!double;
                if (!floatFits!T(number)) throw conversionFailure!T(at);
                return Value(cast(long) cast(T) number);
            }
            auto bits = value.as!long;
            if (source.signed)
            {
                if (!integerFits!T(bits)) throw conversionFailure!T(at);
            }
            else
            {
                if (!integerFits!T(cast(ulong) bits)) throw conversionFailure!T(at);
            }
            return Value(cast(long) cast(T) bits);
        }
        assert(0, "sema only converts numbers");
    }

    pragma(inline, false)
    private static RuntimeError conversionFailure(T)(Span at)
    {
        auto name = "%sInt%s".format(isSigned!T ? "" : "U", T.sizeof * 8);
        return panicAt(at, DiagnosticCode.InvalidConversion, "Value is out of range for " ~ name);
    }

    /// Whether `value`, truncated toward zero, is a `T`. False for NaN.
    private static bool floatFits(T)(double value)
    {
        enum bits = T.sizeof * 8;
        static if (isSigned!T)
        {
            enum double limit = 2.0 ^^ (bits - 1);
            static if (bits == 64)
            {
                return value >= -limit && value < limit;
            }
            else
            {
                return value > -limit - 1 && value < limit;
            }
        }
        else
        {
            enum double limit = 2.0 ^^ bits;
            return value > -1 && value < limit;
        }
    }

    private static bool integerFits(T, S)(S value)
    {
        static if (isSigned!S)
        {
            if (value < 0)
            {
                static if (isSigned!T)
                {
                    return long(value) >= long(T.min);
                }
                else
                {
                    return false;
                }
            }
        }
        return cast(ulong) value <= cast(ulong) T.max;
    }

    /// `readLine` in `lang.io`, as the runtime's `silver_readLine` does it: 0 and the line, 1 at the end of input,
    /// 2 for a line that isn't UTF-8 when `text` asks for it, or 3 and the system's message.
    private Value readLine(bool text)
    {
        import std.utf : UTFException, validate;

        if (_testing) return withStatus(1, "");
        if (_useStdOut) _standardOutput.settleIfTerminal();
        const(ubyte)[] line;
        Failure failure;
        final switch (_standardInput.readLine(line, failure))
        {
            case LineStatus.end: return withStatus(1, "");
            case LineStatus.outOfMemory: throw new OutOfMemoryError();
            case LineStatus.failed: return withFailure(failure);
            case LineStatus.line: break;
        }
        if (text)
        {
            try validate(cast(const(char)[]) line);
            catch (UTFException) return withStatus(2, "");
        }
        return withStatus(0, cast(const(char)[]) line);
    }

    /// `readCount` in `lang.io`: 0 and the bytes, or 3 and the system's message.
    private Value readCount(long count)
    {
        import silver.runtime.streams : readCount;

        if (_testing || count <= 0) return withStatus(0, "");
        if (_useStdOut) _standardOutput.settleIfTerminal();
        Failure failure;
        auto data = readCount(_standardInput, cast(size_t) count, size => new ubyte[size], failure);
        return failure ? withFailure(failure) : withStatus(0, Value(BytesValue.of(cast(char[]) data)));
    }

    /// `writeStandard` in `lang.io`: 0, or 3 and the system's message.
    private Value writeStandard(bool error, const(char)[] data)
    {
        Failure failure;
        if (error)
        {
            // Standard output goes first, so what the two hold comes out in the order it was written.
            if (_useStdOut) _standardOutput.settle();
            if (_useStdOut || _testing) failure = _standardError.write(data);
            else _errorOutput ~= data;
        }
        else if (_useStdOut) failure = _standardOutput.write(data);
        else _output ~= data;
        return failure ? withFailure(failure) : withStatus(0, "");
    }

    /// `flushStandard` in `lang.io`: 0, or 3 and the system's message.
    private Value flushStandard(bool error)
    {
        Failure failure;
        if (error && (_useStdOut || _testing)) failure = _standardError.flush();
        else if (!error && _useStdOut) failure = _standardOutput.flush();
        return failure ? withFailure(failure) : withStatus(0, "");
    }

    /// A failure as the status and message `lang.io`'s intrinsics give one.
    private static Value withFailure(Failure failure)
    {
        return withStatus(3, describeOutputError(failure.error, failure.system).message);
    }

    /// `path` as the program means it, relative to the directory it was started in.
    private const(char)[] located(const(char)[] path)
    {
        import std.path : buildPath, isRooted;

        return _directory is null || path.length == 0 || isRooted(path) ? path : buildPath(_directory, path);
    }

    private static Value withStatus(int status, const(char)[] text)
    {
        return withStatus(status, newText(text));
    }

    private static Value withStatus(int status, Value text)
    {
        return Value(Record(0, [Value(long(status)), text]));
    }

    /// `text` as a String in a buffer of its own, held once, as the runtime makes every String it gives back.
    private static Value newText(const(char)[] text)
    {
        return Value(BytesValue.of(text.dup));
    }

    /// Whether `value` is a String, which a value of a type that isn't an array's is when it holds bytes.
    private static bool isText(Value value)
    {
        return value.has!string || value.has!BytesValue;
    }

    pragma(inline, false)
    private Value evaluate(ref const Expr e, ref const IntrinsicCall call, Value[] frame)
    {
        Value[] args;
        auto jump = all(call.args, frame, args);
        if (jump.has!Jump) return jump;
        final switch (call.intrinsic)
        {
            case Intrinsic.write:
                write(byteString(args[0]));
                return Value(Unit());
            case Intrinsic.print:
                write(byteString(args[0]), true);
                return Value(Unit());
            case Intrinsic.readLine:
                return readLine(args[0].as!bool);
            case Intrinsic.readCount:
                return readCount(args[0].as!long);
            case Intrinsic.writeStandard:
                return writeStandard(args[0].as!bool, byteString(args[1]));
            case Intrinsic.flushStandard:
                return flushStandard(args[0].as!bool);
            case Intrinsic.readWhole:
                auto read = readWhole(located(byteString(args[0])), args[1].as!bool);
                // A file's bytes were read into memory of their own.
                return read.status == FileStatus.done ? withStatus(read.status, Value(BytesValue.of(cast(char[]) read.text)))
                    : withStatus(read.status, read.text);
            case Intrinsic.writeWhole:
                auto written = writeWhole(located(byteString(args[0])), cast(const(ubyte)[]) byteString(args[1]),
                    args[2].as!bool);
                return withStatus(written.status, written.text);
            case Intrinsic.exists:
                return Value(pathExists(located(byteString(args[0]))));
            case Intrinsic.readEnvironment:
                auto value = environmentValue(byteString(args[0]));
                return value is null ? withStatus(1, "") : withStatus(0, value);
            case Intrinsic.exit:
                auto status = cast(ubyte) args[0].as!long;
                // A test is failed; the run it's in goes on.
                if (_testing) throw new TestStop("%s: exit(%s) called in a test".format(byteString(args[1]), status));
                throw new ProgramExited(status);
            case Intrinsic.panic:
                throw panicAt(e.span, DiagnosticCode.ExplicitPanic, byteString(args[0]).idup);
            case Intrinsic.exitWithError:
                throw new ProgramFailed(byteString(args[0]).idup);
            case Intrinsic.programArguments:
                Value[] each;
                foreach (argument; _arguments) each ~= newText(argument);
                auto given = ArrayValue.of(each);
                // Compiled, the runtime goes on holding this array.
                if (given.buffer !is null) given.buffer.hold();
                return Value(given);
            case Intrinsic.bytes:
                return args[0];
            case Intrinsic.uncheckedString:
                return args[0].has!ArrayValue ? Value("") : args[0];
            case Intrinsic.elementCopies:
                return Value(_elementCopies);
            case Intrinsic.toCString:
                return Value(Handle(toCString(byteString(args[0]))));
            case Intrinsic.fromCString:
                auto text = fromCString(args[0].as!Handle.address);
                return text is null ? Value(Record(0, null)) : Value(Record(1, [newText(text)]));
            case Intrinsic.length, Intrinsic.get, Intrinsic.set, Intrinsic.update, Intrinsic.assert_, Intrinsic.expect, Intrinsic.uncheckedChar:
            case Intrinsic.hash, Intrinsic.countOnes:
                assert(0, "lowering makes `length` a Length, `assert` and `expect` a test, `uncheckedChar` a Convert, `hash` a derived function, `countOnes` a CountOnes, and the others operations on a Cell");
            case Intrinsic.min, Intrinsic.max, Intrinsic.abs, Intrinsic.copySign, Intrinsic.sqrt, Intrinsic.fma:
            case Intrinsic.floor, Intrinsic.ceil, Intrinsic.trunc, Intrinsic.round:
                return same(e.type, _program.types.float32) ? Value(cast(double) floatOperation!float(call.intrinsic, args))
                    : Value(floatOperation!double(call.intrinsic, args));
            case Intrinsic.derivedCompare:
                assert(0, "lowering expands `derivedCompare` into calls of `compare`");
            case Intrinsic.panics:
                auto work = args[0].as!Closure;
                auto mark = _frames.mark;
                try invoke(work.target, [], work.captures);
                catch (RuntimeError error)
                {
                    // The panic left the calls it ended without giving back their frames.
                    _frames.release(mark);
                    return Value(Record(1, [newText(error.diagnostic.message)]));
                }
                return Value(Record(0, null));
        }
    }

    /// A call to a C function, through the platform's convention as `describeCall` describes it. A
    /// structure is put into C's layout in a buffer, which its parts are taken from or whose address is
    /// passed, and one that comes back is read out of one.
    pragma(inline, false)
    private Value evaluate(ref const Expr e, ref const ForeignCall call, Value[] frame)
    {
        auto native = &_natives[call.native];
        if (native.refusal !is null) throw new RuntimeError(Diagnostic(DiagnosticCode.MissingNativeBinding, e.span, native.refusal));

        Value[] values;
        auto jump = all(call.args, frame, values);
        if (jump.has!Jump) return jump;
        ulong[16] few;
        auto words = native.words <= few.length ? few[0 .. native.words] : new ulong[native.words];
        // Every structure's C image, in one buffer that lives until the call returns: on this stack
        // when it's small, or else held by `held`, since `words`, which may hold an address into it,
        // isn't scanned by the collector.
        ulong[32] fewImages;
        auto held = native.imageBytes <= fewImages.sizeof ? fewImages[0 .. (native.imageBytes + 7) / 8]
            : new ulong[](native.imageBytes / 8);
        auto images = cast(ubyte[]) held;
        size_t next;
        foreach (i, value; values)
        {
            auto crossing = &native.description.arguments[i];
            if (crossing.type.kind != CKind.structure)
            {
                words[next++] = bitsOf(value, crossing.parts[0].type);
                continue;
            }
            auto image = images[native.imageAt[i] .. native.imageAt[i] + wordBytes(crossing.type)];
            pack(value, _program.natives[call.native].params[i], crossing.type, image, 0);
            if (crossing.passing == Passing.copy)
            {
                words[next++] = cast(ulong) image.ptr;
                continue;
            }
            foreach (part; crossing.parts) words[next++] = wordAt(image, part.offset, part.size);
        }

        auto result = &native.description.result;
        ubyte[] resultImage;
        if (result.type.kind == CKind.structure)
        {
            resultImage = images[native.resultImageAt .. native.resultImageAt + wordBytes(result.type)];
        }
        // Natives write to a stream of their own on Windows (`openNativeOutput`).
        version (Windows) if (_useStdOut) _standardOutput.settle();
        auto returned = callC(native.address, native.description, words,
            result.passing == Passing.hidden ? resultImage.ptr : null);
        version (Windows) if (_useStdOut) flushNativeOutput();
        keepAlive(held.ptr);
        if (result.passing == Passing.nothing) return Value(Unit());
        if (result.type.kind == CKind.structure)
        {
            if (result.passing == Passing.value)
            {
                foreach (part; result.parts)
                {
                    auto bits = part.place.where == Where.floatRegister ? returned.floats[part.place.index]
                        : returned.integers[part.place.index];
                    resultImage[part.offset .. part.offset + part.size] = (cast(ubyte*) &bits)[0 .. part.size];
                }
            }
            return unpack(e.type, result.type, resultImage, 0);
        }
        auto part = result.parts[0];
        auto bits = part.place.where == Where.floatRegister ? returned.floats[part.place.index]
            : returned.integers[part.place.index];
        // A `Bool` result is its low bit, as compiled code reads a `zeroext i1`.
        if (part.type == CKind.bool_) return Value((bits & 1) != 0);
        return valueOf(bits, part.type, e.type);
    }

    /// The room a C structure of `type` takes in a call's buffer, rounded up to whole 8-byte words so
    /// a part is read whole.
    private static uint wordBytes(const CType type)
    {
        return (type.size + 7) / 8 * 8;
    }

    /// Keeps what `pointer` points to from being collected before this is reached.
    pragma(inline, false)
    private static void keepAlive(const(void)* pointer) nothrow @nogc
    {
        asm nothrow @nogc { nop; }
    }

    /// The `size` bytes at `offset` in `image`, as the low bytes of a word.
    private static ulong wordAt(const(ubyte)[] image, uint offset, uint size)
    {
        ulong word;
        (cast(ubyte*) &word)[0 .. size] = image[offset .. offset + size];
        return word;
    }

    /// Writes `value`, of the native structure `type`, into C's layout `layout` at `at` bytes into
    /// `image`: a `Bool` as a byte, and an option of a handle as a pointer that's null for `None`.
    private void pack(Value value, Type type, const CType layout, ubyte[] image, uint at)
    {
        auto fields = value.as!Record.fields;
        foreach (i, field; _program.recordFields[type])
        {
            auto c = layout.fields[i];
            if (c.type.kind == CKind.structure)
            {
                pack(fields[i], field, c.type, image, at + c.offset);
                continue;
            }
            auto bits = bitsOf(fields[i], c.type.kind);
            auto offset = at + c.offset;
            image[offset .. offset + c.type.size] = (cast(ubyte*) &bits)[0 .. c.type.size];
        }
    }

    /// A value of the native structure `type`, read out of C's layout `layout` at `at` bytes into
    /// `image`: a `Bool` is a byte that isn't 0, and an option of a handle is `None` for null.
    private Value unpack(Type type, const CType layout, const(ubyte)[] image, uint at)
    {
        Value[] fields;
        foreach (i, field; _program.recordFields[type])
        {
            auto c = layout.fields[i];
            if (c.type.kind == CKind.structure)
            {
                fields ~= unpack(field, c.type, image, at + c.offset);
                continue;
            }
            auto bits = wordAt(image, at + c.offset, c.type.size);
            fields ~= c.type.kind == CKind.bool_ ? Value(bits != 0) : valueOf(bits, c.type.kind, field);
        }
        return Value(Record(0, fields));
    }

    /// The value of `type` that C gave as `bits` of the scalar `kind`: an integer cut to the declared
    /// width, a `float` from the low 32 bits, and an option of a handle `None` for null.
    private Value valueOf(ulong bits, CKind kind, Type type)
    {
        switch (kind)
        {
            case CKind.int8, CKind.uint8, CKind.int16, CKind.uint16, CKind.int32, CKind.uint32, CKind.int64, CKind.uint64:
                return Value(fitted(bits, _program.types.integerOf(type)));
            case CKind.double_:
                return Value(*cast(double*) &bits);
            case CKind.float_:
                auto single = cast(uint) bits;
                return Value(cast(double) *cast(float*) &single);
            case CKind.pointer:
                auto address = cast(void*) bits;
                if (!isNullableHandle(type)) return Value(Handle(address));
                return address is null ? Value(Record(0, null)) : Value(Record(1, [Value(Handle(address))]));
            default:
                assert(0, "a scalar C gives back is an integer, a floating-point number or a pointer");
        }
    }

    /// The bits of `value` that C is given as the scalar `kind`: an integer as its two's complement,
    /// which a `Value` already holds extended, a `float` in the low 32 bits, an option of a handle as
    /// null for `None`.
    private static ulong bitsOf(Value value, CKind kind)
    {
        switch (kind)
        {
            case CKind.bool_:
                return value.as!bool ? 1 : 0;
            case CKind.int8, CKind.uint8, CKind.int16, CKind.uint16, CKind.int32, CKind.uint32, CKind.int64, CKind.uint64:
                return value.as!long;
            case CKind.double_:
                auto double_ = value.as!double;
                return *cast(ulong*) &double_;
            case CKind.float_:
                float single = value.as!double;
                return *cast(uint*) &single;
            case CKind.pointer:
                if (value.has!Handle) return cast(ulong) value.as!Handle.address;
                auto option = value.as!Record;
                return option.tag == 0 ? 0 : cast(ulong) option.fields[0].as!Handle.address;
            default:
                assert(0, "C is given a scalar as an integer, a floating-point number or a pointer");
        }
    }

    /// `bits` cut to the integer type `info` and extended back, as a `Value` holds that type.
    private static long fitted(long bits, IntegerInfo info)
    {
        if (info.bits == 64) return bits;
        auto mask = (1L << info.bits) - 1;
        auto low = bits & mask;
        if (info.signed && (low >> (info.bits - 1)) != 0) return low | ~mask;
        return low;
    }

    /// Whether `type` is an option of a native type, which crosses into C as a pointer that may be null.
    private bool isNullableHandle(Type type)
    {
        auto types = _program.types;
        return types.isOption(type) && (types.optionInner(type) in _program.nativeTypes) !is null;
    }

    /// A primitive or native `value` of `type`, as `print` shows it.
    private string formatted(Value value, Type type)
    {
        import std.conv : to;

        auto types = _program.types;
        if (type == types.char_) return [cast(dchar) value.as!long].to!string;
        if (types.isInteger(type))
        {
            auto bits = value.as!long;
            return types.integerOf(type).signed ? bits.to!string : (cast(ulong) bits).to!string;
        }
        if (value.has!Unit) return "()";
        if (value.has!bool) return value.as!bool.to!string;
        if (value.has!double)
        {
            return type == types.float32 ? float32Text(cast(float) value.as!double) : floatText(value.as!double);
        }
        assert(value.has!Handle, "lowering formats anything else itself");
        return addressText(value.as!Handle.address);
    }

    pragma(inline, false)
    private Value evaluate(ref const Block block, Value[] frame)
    {
        foreach (ref statement; block.statements)
        {
            auto jump = execute(statement, frame);
            if (jump.has!Jump) return jump;
        }
        if (block.result is null) return Value(Unit());
        return evaluate(*block.result, frame);
    }

    /// Unit, or the `Jump` that leaves the statement.
    private Value execute(ref const Stmt s, Value[] frame)
    {
        alias K = StmtKind;
        switch (s.kind.typeIndex)
        {
            case tagOf!(K, Let):
                auto let = &s.kind.member!Let();
                return store(let.local, let.value, frame);
            case tagOf!(K, Assign):
                auto assign = &s.kind.member!Assign();
                return store(assign.local, assign.value, frame);
            case tagOf!(K, AssignElement):
                return execute(s, s.kind.member!AssignElement, frame);
            case tagOf!(K, Eval):
                auto value = evaluate(s.kind.member!Eval.expr, frame);
                return value.has!Jump ? value : Value(Unit());
            case tagOf!(K, Drop):
                auto dropped = &s.kind.member!Drop().value;
                auto held = evaluate(*dropped, frame);
                if (held.has!Jump) return held;
                count(held, countedIn(dropped.type), true);
                return Value(Unit());
            default:
                assert(0, "a Stmt is one of these");
        }
    }

    private Value store(const Local local, ref const Expr value, Value[] frame)
    {
        auto stored = evaluate(value, frame);
        if (stored.has!Jump) return stored;
        frame[local.slot] = stored;
        return Value(Unit());
    }

    pragma(inline, false)
    private Value execute(ref const Stmt s, ref const AssignElement assign, Value[] frame)
    {
        auto place = evaluate(assign.index, frame);
        if (place.has!Jump) return place;
        auto at = position(place);
        auto value = evaluate(assign.value, frame);
        if (value.has!Jump) return value;
        auto slot = assign.local.slot;
        // A statement has no expression around it of its own to give the panic its place.
        RuntimeError outOfRange() => new RuntimeError(Diagnostic(DiagnosticCode.IndexOutOfRange, s.span, "Index is out of range"));
        if (isText(frame[slot]))
        {
            // A literal's text is in no buffer, so it's copied into one.
            auto bytes = frame[slot].has!BytesValue ? frame[slot].as!BytesValue : BytesValue(null, 0, frame[slot].as!string.length);
            if (at >= bytes.length) throw outOfRange();
            if (bytes.buffer is null || bytes.buffer.count != 1)
            {
                if (bytes.buffer !is null) bytes.buffer.letGo();
                bytes = BytesValue.of(byteString(frame[slot]).dup);
                _elementCopies++;
                frame[slot] = Value(bytes);
            }
            bytes.buffer.bytes[bytes.start + cast(size_t) at] = cast(char) value.as!long;
            return Value(Unit());
        }
        auto elements = frame[slot].as!ArrayValue;
        if (at >= elements.length) throw outOfRange();
        auto type = _program.types.arrayElement(assign.local.type);
        // Elements made of nothing aren't stored when compiled, so there nothing is ever copied.
        if (elements.buffer.count != 1 && !_layout.isEmpty(type))
        {
            if (auto element = countedIn(type))
            {
                foreach (i, kept; elements.elements)
                {
                    if (i != at) count(kept, element);
                }
            }
            elements.buffer.letGo();
            elements = ArrayValue.of(elements.elements.dup);
            _elementCopies++;
            frame[slot] = Value(elements);
        }
        elements.buffer.items[elements.start + cast(size_t) at] = value;
        return Value(Unit());
    }

    /// The program's streams, over C's own as the runtime's are. Without `useStdOut` what's printed is kept, and
    /// a test's always is, but it writes to the real standard error.
    private void openStreams()
    {
        import std.stdio : stderr, stdin, stdout;

        _standardInput = InputStream(stdin.getFP);
        _standardError = OutputStream(stderr.getFP);
        if (_useStdOut || _testing) carryBytes(_standardError.file);
        if (!_useStdOut) return;
        _standardOutput = OutputStream(stdout.getFP);
        carryBytes(_standardInput.file);
        carryBytes(_standardOutput.file);
        openNativeOutput();
    }

    /// What the program prints, for the intrinsics that print.
    private void write(const(char)[] text, bool newLine = false)
    {
        if (_useStdOut) check(_standardOutput.writeText(text, newLine));
        else _output ~= newLine ? text ~ "\n" : text;
    }

    private void check(Failure failure)
    {
        if (failure) throw OutputFailed.of(failure.error, failure.system);
    }
}

/// What happened when a test ran.
struct TestRun
{
    /// Each recorded failure, in order, each starting with where it happened. A test that stopped
    /// has its reason last.
    string[] failures;
    /// The panic that ended the test, if one did.
    const(Diagnostic)* panic;
    /// Why the interpreter itself failed while running the test, if it did.
    string crash;
    /// What the test printed.
    string output;
}

/// Thrown when a test stops, as `?` on `None` stops it, and caught by the test runner.
private class TestStop : Throwable
{
    this(string message)
    {
        super(message);
        info = noTrace;
    }
}

/// A `TestStop` with `info` already set isn't given a stack trace when it's thrown. Capturing one
/// costs milliseconds on Windows.
private class NoTrace : Throwable.TraceInfo
{
    int opApply(scope int delegate(ref const(char[])) _) const => 0;
    int opApply(scope int delegate(ref size_t, ref const(char[])) _) const => 0;
    override string toString() const => "";
}

private NoTrace noTrace;

static this()
{
    noTrace = new NoTrace;
}

/// `x` with its bits mixed, by MurmurHash3's finalizer, as codegen's `@silver.hash.mix` does.
private ulong mixHash(ulong x)
{
    x ^= x >> 33;
    x *= 0xff51afd7ed558ccd;
    x ^= x >> 33;
    x *= 0xc4ceb9fe1a85ec53;
    return x ^ (x >> 33);
}

/// A String's hash: FNV-1a over its bytes, then mixed, as `silver_hash_string` does.
private ulong hashBytes(const(ubyte)[] bytes)
{
    ulong hash = 0xcbf29ce484222325;
    foreach (b; bytes) hash = (hash ^ b) * 0x100000001b3;
    return mixHash(hash);
}
