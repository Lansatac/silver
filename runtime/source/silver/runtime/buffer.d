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
/// A String or array value carries its buffer's header, so memory from anywhere else (`to!string`,
/// `readln`) has to be copied into a buffer first, which `newString` does. A value in no buffer of
/// its own (an empty one, a literal's text, an array of elements made of nothing) has a header that
/// is no buffer's, with no room and a count of zero.
///
/// The count is of the places that hold a pointer into the buffer: a local, an element of another
/// buffer, a field of something on the heap. Generated code raises and lowers it itself, and writes
/// an element in place only when it's one. A String and a `[UInt8]` made from one another hold the
/// same buffer, each counted. The count is never less than the number of holders, and may be more,
/// which only costs a copy. Nothing is freed by it: the collector does that.
///
/// A count above zero is that number. Whatever raises or lowers one tests it first, and leaves any
/// other as it is: zero is for a header that nothing counts, which can be in read-only memory, and
/// less is kept for a buffer that threads share, which nothing makes yet.
module silver.runtime.buffer;

import core.stdc.string : memcpy;

import silver.runtime.memory : BlkAttr, collectable;

private struct Header
{
    /// Bytes of elements written so far.
    size_t used;
    /// Bytes of elements the block has room for.
    size_t capacity;
    /// How many places hold a pointer into the buffer, when it's above zero. `count` is 16 bytes in,
    /// as generated code knows.
    long count;
}

/// The header of what's in no buffer. Generated code has one of its own.
private immutable Header noBuffer;

// Elements are at most 8-aligned, and the block 16-aligned.
static assert(Header.sizeof == 24 && Header.count.offsetof == 16);

/// How many times an element assignment has copied its array.
private __gshared long elementCopies;

/// The bytes at a block's end that no element uses.
private enum slack = 1;

private char* elementsOf(Header* header) nothrow @nogc
{
    return cast(char*)(header + 1);
}

/// One of the places that hold the buffer at `header` no longer does.
private void letGo(Header* header) nothrow @nogc
{
    if (header.count > 0) header.count--;
}

/// A new buffer holding `used` bytes of elements with room for `room`, held once.
private Header* newBuffer(size_t used, size_t room, size_t elementSize) nothrow
{
    // A block of single bytes can't hold a pointer, so the GC needn't look through a String's text.
    auto attributes = elementSize == 1 ? BlkAttr.NO_SCAN : BlkAttr.NONE;
    auto block = collectable(Header.sizeof + room + slack, attributes);
    auto made = cast(Header*) block.base;
    made.used = used;
    made.capacity = block.size - Header.sizeof - slack;
    made.count = 1;
    return made;
}

extern (C) nothrow:

/// The String or array `(data, length)`, whose buffer's header is `header`, followed by
/// `sourceLength` elements from `source`: in place if it ends at its buffer's frontier with room,
/// and otherwise in a new buffer whose frontier the result owns. A null `source` leaves the new
/// elements for the caller to write. The result's header goes to `resultHeader`. Lengths count
/// elements of `elementSize` bytes, which isn't 0: arrays with nothing to store have no buffer.
/// `growing` leaves slack for further appends. A header that is no buffer's has no room, so nothing
/// is appended to it in place, and one is given for making something new.
///
/// The result takes over what held `data`: in place the count stays as it is, and a new buffer
/// starts at one while the old one loses a holder. True when the elements of `data` were copied
/// out of a buffer something else still holds: each then has one holder more, which the caller
/// counts, since only it knows what an element is made of. When the old buffer had no other holder
/// the elements have only moved.
bool silver_array_append(const(void)* data, size_t length, void* header, const(void)* source, size_t sourceLength,
    size_t elementSize, bool growing, const(void)** resultData, size_t* resultLength, void** resultHeader)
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
        letGo(old);
    }

    auto total = existing + added;
    auto made = newBuffer(total, growing ? total * 2 : total, elementSize);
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
    auto made = newBuffer(bytes, bytes, elementSize);
    memcpy(elementsOf(made), data, bytes);
    letGo(cast(Header*) header);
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

/// `text` as a String in a buffer of its own, held once.
void newString(const(char)[] text, const(char)** data, size_t* length, void** header) nothrow
{
    silver_array_append(null, 0, cast(void*) &noBuffer, text.ptr, text.length, 1, false, cast(const(void)**) data, length,
        header);
}

/// The empty String, which has no buffer.
void noString(const(char)** data, size_t* length, void** header) nothrow @nogc
{
    *data = null;
    *length = 0;
    *header = cast(void*) &noBuffer;
}

/// A new buffer of `size` bytes, held once, for the caller to fill.
char[] roomFor(size_t size, void** header) nothrow
{
    const(void)* data;
    size_t length;
    silver_array_append(null, 0, cast(void*) &noBuffer, null, size, 1, false, &data, &length, header);
    return (cast(char*) data)[0 .. length];
}

/// Another place holds the buffer at `header`.
void hold(void* header) nothrow @nogc
{
    auto held = cast(Header*) header;
    if (held.count > 0) held.count++;
}
