module buffer;

/** A subrange of a backing buffer. offset and length are byte positions within buffer. */
struct BufferSegment
{
    const(ubyte)[] buffer;
    size_t offset;
    size_t length;

    this(const(ubyte)[] buffer, size_t offset = 0, size_t length = 0) pure nothrow @safe @nogc
    {
        import std.algorithm : min;
        this.buffer = buffer;
        this.offset = offset;
        this.length = length == 0 ? buffer.length : min(buffer.length, length);
    }

    this(string buffer, size_t offset = 0, size_t length = 0) pure nothrow @trusted @nogc {
        this(cast(const(ubyte)[])buffer, offset, length);
    }
}

/** A borrowed view of byte segments. The descriptor array and its backing buffers must
 *  remain valid and unchanged while parsing and while callback-retained views are used.
 *  Empty segments are allowed. Construct a new view after appending to a queue.
 *  Sequential indexing is amortized O(1); arbitrary jumps can take O(segment count).
 */
struct BufferList
{
    private BufferSegment[] segments;
    private size_t offset;
    private size_t count;
    private size_t cachedSegment;
    private size_t cachedStart;
    private size_t cachedEnd;

    this(BufferSegment[] segments) pure nothrow @safe @nogc
    {
        this.segments = segments;
        foreach (segment; segments)
        {
            assert(segment.offset <= segment.buffer.length &&
                   segment.length <= segment.buffer.length - segment.offset);
            count += segment.length;
        }
    }

    size_t length() const pure nothrow @safe @nogc scope { return count; }
    size_t opDollar() const pure nothrow @safe @nogc scope { return count; }

    void advance(size_t bytes) nothrow @safe @nogc pure {
        offset += bytes;
        count -= bytes;
        if (cachedSegment) {
            cachedStart -= bytes;
            cachedEnd -= bytes;
        }
    }

    void push(BufferSegment s) nothrow @safe {
        segments ~= s;
        count += s.length;
    }

    void popFront() nothrow @safe {
        auto len = segments[0].length;
        count -= len;
        segments = segments[1..$];
        // simply reset cached state, can be optimized
        cachedStart = 0;
        cachedEnd = 0;
        // reset offset
        if (offset > len)
            offset -= len;
        else
            offset = 0;
    }

    BufferSegment front() nothrow @safe {
        return segments[0];
    }

    ubyte opIndex(size_t index) pure nothrow @safe @nogc scope
    {
        assert(index < count);
        index += offset;
        if (index >= cachedStart && index < cachedEnd)
        {
            auto segment = segments[cachedSegment];
            return segment.buffer[segment.offset + index - cachedStart];
        }

        if (index < cachedStart)
        {
            size_t segmentEnd = cachedStart;
            for (size_t segmentIndex = cachedSegment; segmentIndex > 0;)
            {
                auto segment = segments[--segmentIndex];
                size_t segmentStart = segmentEnd - segment.length;
                if (index >= segmentStart)
                {
                    cachedSegment = segmentIndex;
                    cachedStart = segmentStart;
                    cachedEnd = segmentEnd;
                    return segment.buffer[segment.offset + index - segmentStart];
                }
                segmentEnd = segmentStart;
            }
            assert(0);
        }

        size_t segmentIndex, segmentStart;
        if (index >= cachedEnd && cachedEnd != 0)
        {
            segmentIndex = cachedSegment + 1;
            segmentStart = cachedEnd;
        }
        for (; segmentIndex < segments.length; ++segmentIndex)
        {
            auto segment = segments[segmentIndex];
            if (index < segmentStart + segment.length)
            {
                cachedSegment = segmentIndex;
                cachedStart = segmentStart;
                cachedEnd = segmentStart + segment.length;
                return segment.buffer[segment.offset + index - segmentStart];
            }
            segmentStart += segment.length;
        }
        assert(0);
    }

    BufferList opSlice(size_t from, size_t to) pure nothrow @safe @nogc return scope
    {
        assert(from <= to && to <= count);
        BufferList result = this;
        result.offset = offset + from;
        result.count = to - from;
        return result;
    }

    bool bySegments(Visitor)(size_t from, size_t to, scope ref Visitor visitor) pure nothrow @safe @nogc scope
    {
        pragma(inline, true);
        // TODO: no assert, better to clamp
        assert(from <= to && to <= count);
        if (from == to) return true;

        immutable absoluteFrom = offset + from;
        immutable absoluteTo = offset + to;
        size_t segmentIndex, segmentStart;
        if (absoluteFrom >= cachedStart && absoluteFrom < cachedEnd)
        {
            segmentIndex = cachedSegment;
            segmentStart = cachedStart;
        }
        else if (absoluteFrom >= cachedEnd && cachedEnd != 0)
        {
            segmentIndex = cachedSegment + 1;
            segmentStart = cachedEnd;
        }

        for (; segmentIndex < segments.length; ++segmentIndex)
        {
            auto segment = segments[segmentIndex];
            immutable segmentEnd = segmentStart + segment.length;
            if (absoluteFrom >= segmentEnd)
            {
                segmentStart = segmentEnd;
                continue;
            }
            if (absoluteTo <= segmentStart) break;

            cachedSegment = segmentIndex;
            cachedStart = segmentStart;
            cachedEnd = segmentEnd;
            immutable sliceStart = absoluteFrom > segmentStart ? absoluteFrom - segmentStart : 0;
            immutable sliceEnd = absoluteTo < segmentEnd ? absoluteTo - segmentStart : segment.length;
            if (sliceStart < sliceEnd)
            {
                auto slice = segment.buffer[segment.offset + sliceStart .. segment.offset + sliceEnd];
                immutable sliceFrom = segmentStart + sliceStart - offset;
                if (!visitor(slice, sliceFrom)) return false;
            }
            if (absoluteTo <= segmentEnd) break;
            segmentStart = segmentEnd;
        }
        return true;
    }

    auto byByte() pure nothrow @safe @nogc return {
        return BufferListByByte(this);
    }

    void copy(size_t from, ubyte[] target) @nogc @safe scope pure nothrow {
        import std.algorithm : copy, min;

        from += offset;
        size_t segmentIndex = 0;
        if (from >= cachedStart) {
            segmentIndex = cachedSegment;
            from -= cachedStart;
        }
        for(; segmentIndex < segments.length; ++segmentIndex) {
            auto segment = segments[segmentIndex];
            if (from < segment.length)
            {
                auto len = min(segment.length, target.length);
                auto start = segment.offset + from;
                segment.buffer[start .. start + len].copy(target);
                target = target[len .. $];
                from -= len;
            } else
                from -= segment.length;
        }
    }
}

struct BufferListByByte
{
    BufferList* list;
    private size_t index;

    this(return ref BufferList list) @nogc nothrow @safe pure return scope {
        this.list = &list;
    }

    ubyte front() @nogc @safe scope pure nothrow {
        return list.opIndex(index);
    }

    bool empty() @nogc @safe scope pure nothrow {
        return list is null || index >= list.count;
    }

    void popFront() @nogc @safe scope pure nothrow {
        index++;
    }

    size_t length() @nogc @safe scope pure nothrow {
        return list.count - index;
    }

    auto opIndex(ulong idx) @nogc @safe scope pure nothrow {
        return list.opIndex(index + idx);
    }

    void copy(ubyte[] target) @nogc @safe scope pure nothrow {
        list.copy(index, target);
    }

    auto save() @nogc @safe scope pure nothrow {
        return this;
    }
}

import std.range;
static assert(isInputRange!BufferListByByte);

BufferList toBufferList(string[] data) @trusted pure nothrow {
    import std.algorithm;
    import std.array;

    return BufferList(data.map!(d => BufferSegment(cast(ubyte[])d)).array());
}
