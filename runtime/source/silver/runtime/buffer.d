/// The buffers behind Strings and arrays, and the frontier rule that makes `~=` amortized O(1)
/// with values that never change.
///
/// A buffer is a GC block starting with a Header. A value is a slice of it and only ever covers
/// bytes below `used`. Appending to a value that ends exactly at `used`, the frontier, writes past
/// it and bumps `used`: no existing value reaches those bytes, so none can see the write, and when
/// two values share the frontier the first append moves it and the second copies.
///
/// A block has one byte more than its elements can use, so a pointer to the end of the last
/// element is still inside it: optimized code can walk an array holding nothing else, and the
/// collector takes a pointer to a block's very end for the block after it.
///
/// Every value's pointer is null, into a private global, or into a buffer. That's what lets
/// `headerOf` trust whatever GC block a pointer is in, so memory from anywhere else (`to!string`,
/// `readln`) has to be copied in first. `newString` does that.
///
/// A buffer also counts the places that hold a pointer into it, for an array: a local, an element
/// of another buffer, a field of something on the heap. An array value carries its buffer's
/// header, and generated code raises and lowers the count itself, with no test, and writes an
/// element in place only when the count is one. The count is never less than the number of
/// holders, and may be more, which only costs a copy. Nothing is freed by it: the collector does
/// that. A String isn't counted and carries no header, so a buffer a String and a `[UInt8]` share
/// has `permanent` added to its count, which nothing brings back down to one.
module silver.runtime.buffer;

import core.stdc.string : memcpy;

import silver.runtime.memory : BlkAttr, blockOf, collectable;

private struct Header
{
    /// Bytes of elements written so far.
    size_t used;
    /// Bytes of elements the block has room for.
    size_t capacity;
    /// How many places hold a pointer into the buffer, which generated code keeps (`count` is 16
    /// bytes in, as it knows). A negative count is kept for a buffer that threads share, which
    /// nothing makes yet.
    long count;
}

/// Added to the count of a buffer that is never written in place again, as generated code adds it
/// to one a String is made to see. A String's own buffer starts with it.
private enum long permanent = 1L << 61;

// Elements are at most 8-aligned, and the block 16-aligned.
static assert(Header.sizeof == 24 && Header.count.offsetof == 16);

/// How many times an element assignment has copied its array.
private __gshared long elementCopies;

/// The bytes at a block's end that no element uses.
private enum slack = 1;

/// The last block looked up or allocated, since an append in a loop keeps asking about the same
/// one and the collector's lookup costs several times this check. Thread-local, and as a GC root
/// it keeps the block alive, so its memory can't be reused for a block with other bounds while
/// it's cached.
private Header* lastBlock;

private char* elementsOf(Header* header) nothrow @nogc
{
    return cast(char*)(header + 1);
}

/// The header of the buffer `data` points into, or null if it isn't on the heap.
private Header* headerOf(const(void)* data) nothrow
{
    auto cached = lastBlock;
    if (cached !is null && data >= elementsOf(cached) && data < elementsOf(cached) + cached.capacity)
    {
        return cached;
    }
    auto block = blockOf(data);
    if (block is null) return null;
    lastBlock = cast(Header*) block;
    return lastBlock;
}

/// `silver_array_append`'s flags.
enum uint growing = 1;
enum uint counted = 2;

/// A new buffer holding `used` bytes of elements with room for `room`, with `count` as its count.
private Header* newBuffer(size_t used, size_t room, size_t elementSize, long count) nothrow
{
    // A block of single bytes can't hold a pointer, so the GC needn't look through a String's text.
    auto attributes = elementSize == 1 ? BlkAttr.NO_SCAN : BlkAttr.NONE;
    auto block = collectable(Header.sizeof + room + slack, attributes);
    auto made = cast(Header*) block.base;
    made.used = used;
    made.capacity = block.size - Header.sizeof - slack;
    made.count = count;
    lastBlock = made;
    return made;
}

extern (C) nothrow:

/// The String `(data, length)` followed by `sourceLength` bytes from `source`, in place if `data`
/// ends at its buffer's frontier with room, and otherwise in a new buffer whose frontier the
/// result owns. A null `source` leaves the new bytes for the caller to write. `grow` leaves slack
/// for further appends. A String carries no header, so its buffer is found from `data`, and it
/// isn't counted: a new buffer's count says it's never written in place.
void silver_string_append(const(char)* data, size_t length, const(char)* source, size_t sourceLength, bool grow,
    const(char)** resultData, size_t* resultLength)
{
    if (sourceLength == 0)
    {
        *resultData = data;
        *resultLength = length;
        return;
    }
    *resultLength = length + sourceLength;

    // A value without elements starts a buffer of its own, wherever its pointer is.
    if (length > 0)
    {
        auto old = headerOf(data);
        if (old !is null && data + length == elementsOf(old) + old.used && old.capacity - old.used >= sourceLength)
        {
            if (source !is null) memcpy(elementsOf(old) + old.used, source, sourceLength);
            old.used += sourceLength;
            *resultData = data;
            return;
        }
    }

    auto total = length + sourceLength;
    auto elements = elementsOf(newBuffer(total, grow ? total * 2 : total, 1, permanent));
    if (length > 0) memcpy(elements, data, length);
    if (source !is null) memcpy(elements + length, source, sourceLength);
    *resultData = elements;
}

/// The array `(data, length)`, whose buffer's header is `header`, followed by `sourceLength`
/// elements from `source`, in place or in a new buffer as `silver_string_append` has it, with the
/// result's header going to `resultHeader`. Lengths count elements of `elementSize` bytes, which
/// isn't 0: arrays with nothing to store have no buffer. `flags` has `growing` to leave slack for
/// further appends, and `counted` for a buffer generated code counts. `header` is null for making
/// a new array, and a header that is no buffer's has no room, so nothing is appended to it in place.
///
/// The result takes over what held `data`: in place the count stays as it is, and a new buffer
/// starts at one while the old one loses a holder. True when the elements of `data` were copied
/// out of a buffer something else still holds: each then has one holder more, which the caller
/// counts, since only it knows what an element is made of. When the old buffer had no other holder
/// the elements have only moved.
bool silver_array_append(const(void)* data, size_t length, void* header, const(void)* source, size_t sourceLength,
    size_t elementSize, uint flags, const(void)** resultData, size_t* resultLength, void** resultHeader)
{
    auto old = cast(Header*) header;
    if (sourceLength == 0)
    {
        *resultData = data;
        *resultLength = length;
        *resultHeader = old;
        return false;
    }

    auto existing = length * elementSize;
    auto added = sourceLength * elementSize;
    *resultLength = length + sourceLength;

    // A value without elements starts a buffer of its own, wherever its pointer is.
    auto copied = false;
    if (length > 0)
    {
        if (cast(const(char)*) data + existing == elementsOf(old) + old.used && old.capacity - old.used >= added)
        {
            if (source !is null) memcpy(elementsOf(old) + old.used, source, added);
            old.used += added;
            *resultData = data;
            *resultHeader = old;
            return false;
        }
        copied = old.count != 1;
        old.count--;
    }

    auto total = existing + added;
    auto made = newBuffer(total, flags & growing ? total * 2 : total, elementSize, flags & counted ? 1 : permanent);
    auto elements = elementsOf(made);
    if (existing > 0) memcpy(elements, data, existing);
    if (source !is null) memcpy(elements + existing, source, added);
    *resultData = elements;
    *resultHeader = made;
    return copied;
}

/// A copy of the array `(data, length)`, which something besides the local being assigned holds,
/// for the local to hold alone: its header goes to `resultHeader`, the buffer at `header` loses a
/// holder, and it's counted as an element assignment that copied. The caller raises the counts of
/// the copy's elements.
void* silver_array_copy(const(void)* data, size_t length, size_t elementSize, void* header, void** resultHeader)
{
    auto bytes = length * elementSize;
    auto made = newBuffer(bytes, bytes, elementSize, 1);
    memcpy(elementsOf(made), data, bytes);
    (cast(Header*) header).count--;
    elementCopies++;
    *resultHeader = made;
    return elementsOf(made);
}

/// How many times an element assignment has copied its array, for `lang.internal`'s `elementCopies`.
long silver_element_copies()
{
    return elementCopies;
}

extern (D):

/// `text` as a String in a buffer of its own.
void newString(const(char)[] text, const(char)** data, size_t* length) nothrow
{
    silver_string_append(null, 0, text.ptr, text.length, false, data, length);
}
