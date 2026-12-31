/// `String(x)` and string holes for the primitive types; generated code composes these for the
/// rest. Values are formatted with `to!string`, and Floats with `floatText`, as `print` and the interpreter do, and the text is
/// copied into a buffer of its own (see `silver.runtime.buffer`).
module silver.runtime.format;

import core.exception : OutOfMemoryError;
import std.conv : to;

import silver.runtime.buffer : newString;
import silver.runtime.registers : SavedRegisters, silver_save_registers;
import silver.runtime.panic : outOfMemory, panic;

public import silver.runtime.floattext : float32Text, floatText;

extern (C) nothrow:

void silver_format_int(long value, const(char)** data, size_t* length, void** header) { format(value, data, length, header); }
void silver_format_uint(ulong value, const(char)** data, size_t* length, void** header) { format(value, data, length, header); }
void silver_format_float(double value, const(char)** data, size_t* length, void** header) { format(value, data, length, header); }
void silver_format_float32(float value, const(char)** data, size_t* length, void** header) { format(value, data, length, header); }
void silver_format_bool(bool value, const(char)** data, size_t* length, void** header) { format(value, data, length, header); }
void silver_format_char(uint value, const(char)** data, size_t* length, void** header) { format(cast(dchar) value, data, length, header); }

private void format(T)(T value, const(char)** data, size_t* length, void** header)
{
    SavedRegisters saved = void;
    silver_save_registers(&saved);
    try
    {
        static if (is(T == double)) newString(floatText(value), data, length, header);
        else static if (is(T == float)) newString(float32Text(value), data, length, header);
        else newString(value.to!string, data, length, header);
    }
    catch (OutOfMemoryError)
    {
        outOfMemory();
    }
    catch (Exception e)
    {
        panic("couldn't format a value: " ~ e.msg);
    }
}
