module silver.interpreter.values;

/// A Silver value while the program runs. Every Core `Expr` has a type, so the evaluator always
/// knows which of these to expect; the cases only have to keep values of different layouts apart.
///
/// - Every integer type is a `long` holding the value's 64-bit two's complement, as `IntLit`
///   stores it. The `Expr`'s type says which width and signedness the bits mean.
/// - Tuples, user types and sums, options among them, are all a `Record`.
/// - A String and a `[UInt8]` are each a `BytesValue`, so that one can be viewed as the other without
///   copying, or a D `string` when they're a literal's text, which is in no buffer and so is never
///   counted or written. A `[UInt8]` written `[]` can still arrive as an empty `ArrayValue`.
/// - A `Ref` is a `CellValue`, the one value that changes after it's built.
/// - A value of a native type is a `Handle`, the real pointer the C function gave.
/// - A `Jump` isn't a Silver value. It's what evaluating a `Break`, `Continue`, `Return` or `TailCall`
///   gives, in place of the value an expression of type `Never` hasn't got.
///
/// It's a union written by hand because `std.sumtype` gives a type that holds itself, as this
/// does through `ArrayValue`, a destructor that runs for every copy.
struct Value
{
    private enum Kind : ubyte
    {
        unit,
        boolean,
        integer,
        floating,
        text,
        array,
        bytes,
        record,
        closure,
        cell,
        handle,
        jump,
    }

    private Kind _kind;
    /// A record's tag, a closure's function, or a jump's label, beside the kind rather than in the
    /// union, so that a Value is 24 bytes rather than 32: every one the evaluator gives back is copied.
    private uint _small;
    private union
    {
        bool _boolean;
        long _integer;
        double _floating;
        string _text;
        /// A record's fields or a closure's captures.
        Value[] _values;
        /// An array: its buffer and how many elements, with where it starts in `_small`.
        Counted _counted;
        CellValue _cell;
        void* _address;
        Jump.Kind _jumpKind;
    }

    this(Unit _)
    {
    }

    this(bool value)
    {
        _kind = Kind.boolean;
        _boolean = value;
    }

    this(long value)
    {
        _kind = Kind.integer;
        _integer = value;
    }

    this(double value)
    {
        _kind = Kind.floating;
        _floating = value;
    }

    this(string value)
    {
        _kind = Kind.text;
        _text = value;
    }

    private static struct Counted
    {
        Object buffer;
        size_t length;
    }

    this(ArrayValue value)
    {
        _kind = Kind.array;
        _small = small(value.start);
        _counted = Counted(value.buffer, value.length);
    }

    this(BytesValue value)
    {
        _kind = Kind.bytes;
        _small = small(value.start);
        _counted = Counted(value.buffer, value.length);
    }

    this(Record value)
    {
        _kind = Kind.record;
        _small = small(value.tag);
        _values = value.fields;
    }

    this(Closure value)
    {
        _kind = Kind.closure;
        _small = small(value.target);
        _values = value.captures;
    }

    this(CellValue value)
    {
        _kind = Kind.cell;
        _cell = value;
    }

    this(Handle value)
    {
        _kind = Kind.handle;
        _address = value.address;
    }

    this(Jump value)
    {
        _kind = Kind.jump;
        _small = small(value.label);
        _jumpKind = value.kind;
    }

    /// Whether it holds a `T`.
    bool has(T)() const
    {
        return _kind == kindOf!T;
    }

    /// The `T` it holds, which the evaluator already knows it does from the `Expr`'s type.
    T as(T)()
    {
        assert(has!T, "Core's types say this value is a " ~ T.stringof);
        static if (is(T == Unit)) return Unit();
        else static if (is(T == bool)) return _boolean;
        else static if (is(T == long)) return _integer;
        else static if (is(T == double)) return _floating;
        else static if (is(T == string)) return _text;
        else static if (is(T == ArrayValue)) return ArrayValue(cast(Buffer) cast(void*) _counted.buffer, _small, _counted.length);
        else static if (is(T == BytesValue)) return BytesValue(cast(ByteBuffer) cast(void*) _counted.buffer, _small, _counted.length);
        else static if (is(T == Record)) return Record(_small, _values);
        else static if (is(T == Closure)) return Closure(_small, _values);
        else static if (is(T == CellValue)) return _cell;
        else static if (is(T == Handle)) return Handle(_address);
        else static if (is(T == Jump)) return Jump(_jumpKind, _small);
        else static assert(0, T.stringof ~ " is no layout of a Value");
    }

    private static uint small(size_t n)
    {
        assert(n <= uint.max, "a tag, function index, label or array's start fits 32 bits");
        return cast(uint) n;
    }

    private template kindOf(T)
    {
        static if (is(T == Unit)) enum kindOf = Kind.unit;
        else static if (is(T == bool)) enum kindOf = Kind.boolean;
        else static if (is(T == long)) enum kindOf = Kind.integer;
        else static if (is(T == double)) enum kindOf = Kind.floating;
        else static if (is(T == string)) enum kindOf = Kind.text;
        else static if (is(T == ArrayValue)) enum kindOf = Kind.array;
        else static if (is(T == BytesValue)) enum kindOf = Kind.bytes;
        else static if (is(T == Record)) enum kindOf = Kind.record;
        else static if (is(T == Closure)) enum kindOf = Kind.closure;
        else static if (is(T == CellValue)) enum kindOf = Kind.cell;
        else static if (is(T == Handle)) enum kindOf = Kind.handle;
        else static if (is(T == Jump)) enum kindOf = Kind.jump;
        else static assert(0, T.stringof ~ " is no layout of a Value");
    }
}

/// The value of `()`.
struct Unit
{
}

/// How many places hold a pointer into a buffer, counted as the runtime's buffers are: a count that
/// isn't above zero is left as it is.
abstract class CountedBuffer
{
    long count = 1;

    /// Another place holds it.
    final void hold()
    {
        if (count > 0) count++;
    }

    /// One of the places that held it no longer does.
    final void letGo()
    {
        if (count > 0) count--;
    }
}

/// What an array is a slice of: every element written so far.
final class Buffer : CountedBuffer
{
    Value[] items;

    this(Value[] items)
    {
        this.items = items;
    }
}

/// `[T]`: `length` elements of `buffer` from `start`, or no buffer for an empty one. Appending
/// to a value that ends where its buffer does extends the buffer, which is the frontier rule;
/// anything else copies.
struct ArrayValue
{
    Buffer buffer;
    size_t start;
    size_t length;

    /// A new array holding `elements`, which nothing else has.
    static ArrayValue of(Value[] elements)
    {
        return elements.length == 0 ? ArrayValue.init : ArrayValue(new Buffer(elements), 0, elements.length);
    }

    Value[] elements()
    {
        return buffer is null ? null : buffer.items[start .. start + length];
    }
}

/// What a String or a `[UInt8]` is a slice of.
final class ByteBuffer : CountedBuffer
{
    char[] bytes;

    this(char[] bytes)
    {
        this.bytes = bytes;
    }
}

/// A String or a `[UInt8]`, as an `ArrayValue` is an array of anything else.
struct BytesValue
{
    ByteBuffer buffer;
    size_t start;
    size_t length;

    /// A new one holding `bytes`, which nothing else has.
    static BytesValue of(char[] bytes)
    {
        return bytes.length == 0 ? BytesValue.init : BytesValue(new ByteBuffer(bytes), 0, bytes.length);
    }

    char[] bytes()
    {
        return buffer is null ? null : buffer.bytes[start .. start + length];
    }
}

/// A tuple, an instance of a user type, or a value of a sum. For a sum or option, `tag` is which
/// member the value is and `fields` holds its payload, if it has one; for anything else `tag`
/// is 0 and `fields` are in declaration order. Never changed once built, so sharing one can't be
/// observed.
struct Record
{
    size_t tag;
    Value[] fields;
}

/// A `Ref`, which every copy of the value shares. `full` is false while an `update` holds the contents.
final class CellValue
{
    Value contents;
    bool full = true;

    this(Value contents)
    {
        this.contents = contents;
    }
}

/// A value of a native type. Only while it crosses into or out of a C function can it be null,
/// standing for `None`. One that points into the collector's memory, as a `CString` does, keeps
/// that memory alive.
struct Handle
{
    void* address;
}

/// A function value: the Core function `target`, and the values its captures take.
struct Closure
{
    size_t target;
    Value[] captures;
}

/// Leaves the loop named `label`, starts its body again, or leaves the function, whose frame
/// holds the value returned, or which is to be replaced by a call the evaluator holds (`tail`).
struct Jump
{
    enum Kind
    {
        break_,
        continue_,
        return_,
        tail,
    }

    Kind kind;
    size_t label;
}

@("a Value holds each layout, including ones made of Values")
unittest
{
    static assert(Value.sizeof == 24);
    auto point = Value(Record(0, [Value(1L), Value(2L)]));
    auto numbers = Value(ArrayValue.of([Value(3L), point]));
    assert(numbers.as!ArrayValue.elements[1].as!Record.fields[1].as!long == 2);
    assert(Value(true).as!bool);
    assert(Value(Unit()).has!Unit);
    assert(Value.init.has!Unit);
    auto cell = new CellValue(Value(1L));
    auto copy = Value(cell);
    cell.contents = Value(2L);
    assert(copy.as!CellValue.contents.as!long == 2);
}
