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
/// of another buffer, a field of something on the heap. Generated code raises and lowers the count
/// (`silver_array_dup`, `silver_array_drop`), and an element is assigned in place only when it is
/// one (`silver_array_writable`). The count is never less than the number of holders, and may be
/// more, which only costs a copy. Nothing is freed by it: the collector does that. A String isn't
/// counted, so a buffer a String and a `[UInt8]` share is marked as shared for good.
module silver.runtime.buffer;

import core.stdc.string : memcpy;

import silver.runtime.memory : BlkAttr, blockOf, collectable;

private struct Header
{
    /// Bytes of elements written so far.
    size_t used;
    /// Bytes of elements the block has room for.
    size_t capacity;
    /// How many places hold a pointer into the buffer, or `shared_`. A negative count is kept for
    /// a buffer that threads share, which nothing makes yet.
    long count;
}

/// The count of a buffer that is never written in place again: one a String can see, or one whose
/// last counted holder has gone. Raising and lowering leave it alone.
private enum long shared_ = 0;

// Elements are at most 8-aligned, and the block 16-aligned.
static assert(Header.sizeof == 24);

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

extern (C) nothrow:

/// `(data, length)` followed by `sourceLength` elements from `source`, in place if `data` ends at
/// its buffer's frontier with room, and otherwise in a new buffer whose frontier the result owns.
/// A null `source` leaves the new elements for the caller to write. Lengths count elements of
/// `elementSize` bytes, which isn't 0: arrays with nothing to store have no buffer. `flags` has
/// `growing` to leave slack for further appends, and `counted` for an array.
///
/// The result takes over what held `data`, so in place the count stays as it is, and a new buffer
/// starts at one while the old one loses a holder. Without `counted` a new buffer is shared from
/// the start: it's a String's, or an array's that the runtime made and nothing writes. True when the elements of `data` were copied
/// out of a buffer something else may still hold: each then has one holder more, which the caller
/// counts, since only it knows what an element is made of. When the old buffer had no other holder
/// the elements have only moved.
bool silver_array_append(const(void)* data, size_t length, const(void)* source, size_t sourceLength,
    size_t elementSize, uint flags, const(void)** resultData, size_t* resultLength)
{
    if (sourceLength == 0)
    {
        *resultData = data;
        *resultLength = length;
        return false;
    }

    auto existing = length * elementSize;
    auto added = sourceLength * elementSize;
    *resultLength = length + sourceLength;

    // A value without elements starts a buffer of its own, wherever its pointer is.
    auto copied = false;
    if (length > 0)
    {
        auto header = headerOf(data);
        if (header !is null && cast(const(char)*) data + existing == elementsOf(header) + header.used
            && header.capacity - header.used >= added)
        {
            if (source !is null) memcpy(elementsOf(header) + header.used, source, added);
            header.used += added;
            *resultData = data;
            return false;
        }
        copied = header is null || header.count != 1;
        if (header !is null && header.count > 0) header.count--;
    }

    auto total = existing + added;
    // A block of single bytes can't hold a pointer, so the GC needn't look through a String's text.
    auto attributes = elementSize == 1 ? BlkAttr.NO_SCAN : BlkAttr.NONE;
    auto block = collectable(Header.sizeof + (flags & growing ? total * 2 : total) + slack, attributes);
    auto header = cast(Header*) block.base;
    header.used = total;
    header.capacity = block.size - Header.sizeof - slack;
    header.count = flags & counted ? 1 : shared_;
    lastBlock = header;

    auto elements = elementsOf(header);
    if (existing > 0) memcpy(elements, data, existing);
    if (source !is null) memcpy(elements + existing, source, added);
    *resultData = elements;
    return copied;
}

/// One more place holds the array at `data`.
void silver_array_dup(const(void)* data)
{
    if (data is null) return;
    auto header = headerOf(data);
    if (header !is null && header.count > 0) header.count++;
}

/// One place fewer holds the array at `data`.
void silver_array_drop(const(void)* data)
{
    if (data is null) return;
    auto header = headerOf(data);
    if (header !is null && header.count > 0) header.count--;
}

/// Whether one place alone holds the array at `data`, so it can be written, or have an element
/// taken out of it, without anything else seeing.
bool silver_array_unique(const(void)* data)
{
    if (data is null) return false;
    auto header = headerOf(data);
    return header !is null && header.count == 1;
}

/// Marks the buffer `data` points into as shared for good, as one a String and a `[UInt8]` both
/// see is: Strings aren't counted, so nothing could say when the String had gone.
void silver_array_share(const(void)* data)
{
    if (data is null) return;
    auto header = headerOf(data);
    if (header !is null) header.count = shared_;
}

/// Where an element of the array `(data, length)`, held by one local, can be assigned: `data`
/// itself when nothing else holds its buffer, and otherwise a copy the local now holds alone,
/// which is counted as an element assignment that copied. The caller raises the counts of the
/// copy's elements, which it can tell happened by the pointer being another.
void* silver_array_writable(const(void)* data, size_t length, size_t elementSize)
{
    auto old = headerOf(data);
    if (old !is null && old.count == 1) return cast(void*) data;

    auto bytes = length * elementSize;
    auto attributes = elementSize == 1 ? BlkAttr.NO_SCAN : BlkAttr.NONE;
    auto block = collectable(Header.sizeof + bytes + slack, attributes);
    auto header = cast(Header*) block.base;
    header.used = bytes;
    header.capacity = block.size - Header.sizeof - slack;
    header.count = 1;
    lastBlock = header;
    memcpy(elementsOf(header), data, bytes);
    if (old !is null && old.count > 0) old.count--;
    elementCopies++;
    return elementsOf(header);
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
    silver_array_append(null, 0, text.ptr, text.length, 1, 0, cast(const(void)**) data, length);
}
