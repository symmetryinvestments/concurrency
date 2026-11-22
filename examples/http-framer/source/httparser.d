/**
 *  taken from https://raw.githubusercontent.com/tchaloupka/httparsed/master/source/httparsed.d
 */
module httparsed;

nothrow @safe:

/// Parser error codes
enum ParserError : int
{
    partial = 1,    /// not enough data to parse message
    newLine,        /// invalid character in new line
    headerName,     /// invalid character in header name
    headerValue,    /// invalid header value
    status,         /// invalid character in response status
    token,          /// invalid character in token
    noHeaderName,   /// empty header name
    noMethod,       /// no method in request line
    noVersion,      /// no version in request line / response status line
    noUri,          /// no URI in request line
    noStatus,       /// no status code or text in status line
    invalidMethod,  /// invalid method in request line
    invalidVersion, /// invalid version for the protocol message
}

/** A subrange of a backing buffer. offset and length are byte positions within buffer. */
private struct BufferSegment
{
    const(ubyte)[] buffer;
    size_t offset;
    size_t length;

    this(const(ubyte)[] buffer, size_t offset, size_t length) pure nothrow @safe @nogc
    {
        assert(offset <= buffer.length && length <= buffer.length - offset);
        this.buffer = buffer;
        this.offset = offset;
        this.length = length;
    }
}

/** A borrowed view of byte segments. The descriptor array and its backing buffers must
 *  remain valid and unchanged while parsing and while callback-retained views are used.
 *  Empty segments are allowed. Construct a new view after appending to a queue.
 *  Sequential indexing is amortized O(1); arbitrary jumps can take O(segment count).
 */
private struct BufferList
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

    size_t length() const pure nothrow @safe @nogc { return count; }
    size_t opDollar() const pure nothrow @safe @nogc { return count; }


    ubyte opIndex(size_t index) pure nothrow @safe @nogc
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

    BufferList opSlice(size_t from, size_t to) pure nothrow @safe @nogc
    {
        assert(from <= to && to <= count);
        BufferList result = this;
        result.offset = offset + from;
        result.count = to - from;
        return result;
    }

    bool bySegments(Visitor)(size_t from, size_t to, scope ref Visitor visitor) pure nothrow @safe @nogc
    {
        pragma(inline, true);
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
}

private auto tokenValue(B)(B value) pure nothrow @safe @nogc
{
    static if (is(B == const(ubyte)[]))
        return cast(const(char)[])value;
    else
        return value;
}

/// Helper function to initialize message parser
auto initParser(MSG, Args...)(Args args) { return MsgParser!MSG(args); }

/**
 *  HTTP/RTSP message parser.
 */
struct MsgParser(MSG)
{
    import std.traits : ForeachType, isArray, Unqual;

    this(Args...)(Args args)
    {
        this.msg = MSG(args);
    }

    /**
     *  Parses message request (request line + headers).
     *
     *  Params:
     *    - buffer = buffer to parse message from
     *    - lastPos = optional argument to store / pass previous position to which message was
     *                already parsed (speeds up parsing when message comes in parts)
     *
     *  Returns:
     *    * parsed message header length when parsed sucessfully
     *    * `-ParserError` on error (ie. -1 when message header is not complete yet)
     */
    int parseRequest(T)(T buffer, ref uint lastPos)
        // if (isArray!T && (is(Unqual!(ForeachType!T) == char) || is(Unqual!(ForeachType!T) == ubyte)))
    {
        static if (is(Unqual!(ForeachType!T) == char)) return parse!parseRequestLine(cast(const(ubyte)[])buffer, lastPos);
        else return parse!parseRequestLine(buffer, lastPos);
    }

    /// ditto
    int parseRequest(T)(T buffer)
        // if (isArray!T && (is(Unqual!(ForeachType!T) == char) || is(Unqual!(ForeachType!T) == ubyte)))
    {
        uint lastPos;
        static if (is(Unqual!(ForeachType!T) == char)) return parse!parseRequestLine(cast(const(ubyte)[])buffer, lastPos);
        else return parse!parseRequestLine(buffer, lastPos);
    }

    // /** Parses segmented input without copying; callbacks receiving text must accept
    //  *  buffer views rather than contiguous character slices. lastPos is an absolute
    //  *  byte offset from the start of the view; keep earlier segments until parsing ends.
    //  */
    // int parseRequest(B)(B buffer, ref uint lastPos)
    // {
    //     return parse!parseRequestLine(buffer, lastPos);
    // }

    // /// ditto
    // int parseRequest(B)(B buffer)
    // {
    //     uint lastPos;
    //     return parse!parseRequestLine(buffer, lastPos);
    // }

    /**
     *  Parses message response (status line + headers).
     *
     *  Params:
     *    - buffer = buffer to parse message from
     *    - lastPos = optional argument to store / pass previous position to which message was
     *                already parsed (speeds up parsing when message comes in parts)
     *
     *  Returns:
     *    * parsed message header length when parsed sucessfully
     *    * `-ParserError.partial` on error (ie. -1 when message header is not comlete yet)
     */
    int parseResponse(T)(T buffer, ref uint lastPos)
        // if (isArray!T && (is(Unqual!(ForeachType!T) == char) || is(Unqual!(ForeachType!T) == ubyte)))
    {
        static if (is(Unqual!(ForeachType!T) == char)) return parse!parseStatusLine(cast(const(ubyte)[])buffer, lastPos);
        else return parse!parseStatusLine(buffer, lastPos);
    }

    /// ditto
    int parseResponse(T)(T buffer)
        // if (isArray!T && (is(Unqual!(ForeachType!T) == char) || is(Unqual!(ForeachType!T) == ubyte)))
    {
        uint lastPos;
        static if (is(Unqual!(ForeachType!T) == char)) return parse!parseStatusLine(cast(const(ubyte)[])buffer, lastPos);
        else return parse!parseStatusLine(buffer, lastPos);
    }

    // /** Parses segmented input without copying; callbacks receiving text must accept
    //  *  buffer views rather than contiguous character slices.
    //  */
    // int parseResponse(B)(B buffer, ref uint lastPos)
    // {
    //     return parse!parseStatusLine(buffer, lastPos);
    // }

    // /// ditto
    // int parseResponse(B)(B buffer)
    // {
    //     uint lastPos;
    //     return parse!parseStatusLine(buffer, lastPos);
    // }

    /// Gets provided structure used during parsing
    ref MSG msg() return { return m_msg; }

    /// ditto
    ref const(MSG) msg() const return { return cast(const(MSG))m_msg; }

    alias msg this;

private:

    // character map of valid characters for token, forbidden:
    //   0-SP, DEL, HT
    //   ()<>@,;:\"/[]?={}
    enum tokenRanges = "\0 \"\"(),,//:@[]{}\x7f\xff";
    enum tokenSSERanges = "\0 \"\"(),,//:@[]{\xff"; // merge of last range due to the SSE register size limit

    enum versionRanges = "\0-:@[`{\xff"; // allow only [A-Za-z./] characters

    MSG m_msg;

    int parse(alias pred, B)(B buffer, ref uint lastPos)
    {
        assert(buffer.length >= lastPos);
        immutable l = buffer.length;

        if (_expect(!lastPos, true))
        {
            if (_expect(!buffer.length, false)) return err(ParserError.partial);

            // skip first empty line (some clients add CRLF after POST content)
            if (_expect(buffer[0] == '\r', false))
            {
                if (_expect(buffer.length == 1, false)) return err(ParserError.partial);
                if (_expect(buffer[1] != '\n', false)) return err(ParserError.newLine);
                lastPos += 2;
                buffer = buffer[lastPos..$];
            }
            else if (_expect(buffer[0] == '\n', false))
                buffer = buffer[++lastPos..$];

            immutable res = pred(buffer);
            if (_expect(res < 0, false)) return res;

            lastPos = cast(int)(l - buffer.length); // store index of last parsed line
        }
        else buffer = buffer[lastPos..$]; // skip already parsed lines

        immutable hdrRes = parseHeaders(buffer);
        lastPos = cast(int)(l - buffer.length); // store index of last parsed line

        if (_expect(hdrRes < 0, false)) return hdrRes;
        return lastPos; // finished
    }

    int parseHeaders(B)(ref B buffer)
    {
        bool hasHeader;
        size_t start, i;
        B name, value;
        while (true)
        {
            // check for msg headers end
            if (_expect(buffer.length == 0, false)) return err(ParserError.partial);
            if (buffer[0] == '\r')
            {
                if (_expect(buffer.length == 1, false)) return err(ParserError.partial);
                if (_expect(buffer[1] != '\n', false)) return err(ParserError.newLine);

                buffer = buffer[2..$];
                return 0;
            }
            if (_expect(buffer[0] == '\n', false))
            {
                buffer = buffer[1..$];
                return 0;
            }

            if (!hasHeader || (buffer[i] != ' ' && buffer[i] != '\t'))
            {
                auto ret = parseToken!(tokenRanges, ':', tokenSSERanges)(buffer, i);
                if (_expect(ret < 0, false)) return ret;
                if (_expect(start == i, false)) return err(ParserError.noHeaderName);
                name = buffer[start..i]; // store header name
                i++; // move index after colon

                // skip over SP and HT
                for (;; ++i)
                {
                    if (_expect(i == buffer.length, false)) return err(ParserError.partial);
                    if (buffer[i] != ' ' && buffer[i] != '\t') break;
                }
                start = i;
            }
            else name = B.init; // multiline header

            // parse value
            auto ret = parseToken!("\0\010\012\037\177\177", "\r\n")(buffer, i);
            if (_expect(ret < 0, false)) return ret;
            value = buffer[start..i];
            mixin(advanceNewline);
            hasHeader = true; // flag to define that we can now accept multiline header values
            static if (__traits(hasMember, m_msg, "onHeader"))
            {
                // remove trailing SPs and HTABs
                if (_expect(value.length && (value[$-1] == ' ' || value[$-1] == '\t'), false))
                {
                    int j = cast(int)value.length - 2;
                    for (; j >= 0; --j)
                        if (!(value[j] == ' ' || value[j] == '\t'))
                            break;
                    value = value[0..j+1];
                }

                static if (is(typeof(m_msg.onHeader(tokenValue(name), tokenValue(value))) == void))
                    m_msg.onHeader(tokenValue(name), tokenValue(value));
                else {
                    auto r = m_msg.onHeader(tokenValue(name), tokenValue(value));
                    if (_expect(r < 0, false)) return r;
                }
            }

            // header line completed -> advance buffer
            buffer = buffer[i..$];
            start = i = 0;
        }
        assert(0);
    }

    auto parseRequestLine(B)(ref B buffer)
    {
        size_t start, i;

        // METHOD
        auto ret = parseToken!(tokenRanges, ' ', tokenSSERanges)(buffer, i);
        if (_expect(ret < 0, false)) return ret;
        if (_expect(start == i, false)) return err(ParserError.noMethod);

        static if (__traits(hasMember, m_msg, "onMethod"))
        {
            static if (is(typeof(m_msg.onMethod(tokenValue(buffer[start..i]))) == void))
                m_msg.onMethod(tokenValue(buffer[start..i]));
            else {
                auto r = m_msg.onMethod(tokenValue(buffer[start..i]));
                if (_expect(r < 0, false)) return r;
            }
        }
        mixin(skipSpaces!(ParserError.noUri));
        start = i;

        // PATH
        ret = parseToken!("\000\040\177\177", ' ')(buffer, i);
        if (_expect(ret < 0, false)) return ret;
        static if (__traits(hasMember, m_msg, "onUri"))
        {
            static if (is(typeof(m_msg.onUri(tokenValue(buffer[start..i]))) == void))
                m_msg.onUri(tokenValue(buffer[start..i]));
            else {
                auto ur = m_msg.onUri(tokenValue(buffer[start..i]));
                if (_expect(ur < 0, false)) return ur;
            }
        }
        mixin(skipSpaces!(ParserError.noVersion));
        start = i;

        // VERSION
        ret = parseToken!(versionRanges, "\r\n")(buffer, i);
        if (_expect(ret < 0, false)) return ret;
        static if (__traits(hasMember, m_msg, "onVersion"))
        {
            static if (is(typeof(m_msg.onVersion(tokenValue(buffer[start..i]))) == void))
                m_msg.onVersion(tokenValue(buffer[start..i]));
            else {
                auto vr = m_msg.onVersion(tokenValue(buffer[start..i]));
                if (_expect(vr < 0, false)) return vr;
            }
        }
        mixin(advanceNewline);

        // advance buffer after the request line
        buffer = buffer[i..$];
        return 0;
    }

    auto parseStatusLine(B)(ref B buffer)
    {
        size_t start, i;

        // VERSION
        auto ret = parseToken!(versionRanges, ' ')(buffer, i);
        if (_expect(ret < 0, false)) return ret;
        if (_expect(start == i, false)) return err(ParserError.noVersion);
        static if (__traits(hasMember, m_msg, "onVersion"))
        {
            static if (is(typeof(m_msg.onVersion(tokenValue(buffer[start..i]))) == void))
                m_msg.onVersion(tokenValue(buffer[start..i]));
            else {
                auto r = m_msg.onVersion(tokenValue(buffer[start..i]));
                if (_expect(r < 0, false)) return r;
            }
        }
        mixin(skipSpaces!(ParserError.noStatus));
        start = i;

        // STATUS CODE
        if (_expect(i+3 >= buffer.length, false))
            return err(ParserError.partial); // not enough data - we want at least [:digit:][:digit:][:digit:]<other char> to try to parse

        int code;
        foreach (j, m; [100, 10, 1])
        {
            if (buffer[i+j] < '0' || buffer[i+j] > '9') return err(ParserError.status);
            code += (buffer[start+j] - '0') * m;
        }
        i += 3;
        static if (__traits(hasMember, m_msg, "onStatus"))
        {
            static if (is(typeof(m_msg.onStatus(code)) == void))
                m_msg.onStatus(code);
            else {
                auto sr = m_msg.onStatus(code);
                if (_expect(sr < 0, false)) return sr;
            }
        }
        if (_expect(i == buffer.length, false))
            return err(ParserError.partial);
        if (_expect(buffer[i] != ' ' && buffer[i] != '\r' && buffer[i] != '\n', false))
            return err(ParserError.status); // Garbage after status

        start = i;

        // MESSAGE
        ret = parseToken!("\0\010\012\037\177\177", "\r\n")(buffer, i);
        if (_expect(ret < 0, false)) return ret;
        static if (__traits(hasMember, m_msg, "onStatusMsg"))
        {
            // remove preceding space (we did't advance over spaces because possibly missing status message)
            if (i > start)
            {
                while (buffer[start] == ' ' && start < i) start++;
                if (i > start)
                {
                    static if (is(typeof(m_msg.onStatusMsg(tokenValue(buffer[start..i]))) == void))
                        m_msg.onStatusMsg(tokenValue(buffer[start..i]));
                    else {
                        auto smr = m_msg.onStatusMsg(tokenValue(buffer[start..i]));
                        if (_expect(smr < 0, false)) return smr;
                    }
                }
            }
        }
        mixin(advanceNewline);

        // advance buffer after the status line
        buffer = buffer[i..$];
        return 0;
    }

    /*
     * Advances buffer over the token to the next character while checking for valid characters.
     * On success, buffer index is left on the next character.
     *
     * Params:
     *      - ranges = ranges of characters to stop on
     *      - sseRanges = if null, same ranges is used, but they are limited to 8 ranges
     *      - next  = next character/s to stop on (must be present in the provided ranges too)
     * Returns: 0 on success error code otherwise
     */
    int parseToken(string ranges, alias next, string sseRanges = null, B)(ref B buffer, ref size_t i) pure @nogc
    {
        version (DigitalMars) {
            static if (__VERSION__ >= 2094) pragma(inline, true); // older compilers can't inline this
        } else pragma(inline, true);

        immutable charMap = parseTokenCharMap!(ranges)();

        static if (LDC_with_SSE42)
        {
            // CT function to prepare input for SIMD vector enum
            static byte[16] padRanges()(string ranges)
            {
                byte[16] res;
                // res[0..ranges.length] = cast(byte[])ranges[]; - broken on macOS betterC tests
                foreach (i, c; ranges) res[i] = cast(byte)c;
                return res;
            }

            static if (sseRanges) alias usedRng = sseRanges;
            else alias usedRng = ranges;
            static assert(usedRng.length <= 16, "Ranges must be at most 16 characters long");
            static assert(usedRng.length % 2 == 0, "Ranges must have even number of characters");
            enum rangesSize = usedRng.length;
            enum byte16 rngE = padRanges(usedRng);
        }

        static if (LDC_with_SSE42 && is(B == const(ubyte)[]))
        {
            if (_expect(buffer.length - i >= 16, true))
            {
                size_t left = (buffer.length - i) & ~15; // round down to multiple of 16
                byte16 ranges16 = rngE;

                do
                {
                    byte16 b16 = () @trusted { return cast(byte16)_mm_loadu_si128(cast(__m128i*)&buffer[i]); }();
                    immutable r = _mm_cmpestri(
                        ranges16, rangesSize,
                        b16, 16,
                        _SIDD_LEAST_SIGNIFICANT | _SIDD_CMP_RANGES | _SIDD_UBYTE_OPS
                    );

                    if (r != 16)
                    {
                        i += r;
                        goto FOUND;
                    }
                    i += 16;
                    left -= 16;
                }
                while (_expect(left != 0, true));
            }
        }
        else
        {
            struct SegmentScanner
            {
                size_t position;

                bool opCall(const(ubyte)[] segment, size_t segmentFrom) pure nothrow @safe @nogc
                {
                    pragma(inline, true);
                    static immutable scannerCharMap = parseTokenCharMap!(ranges)();
                    size_t segmentPosition;
                    static if (LDC_with_SSE42)
                    {
                        byte16 ranges16 = rngE;
                        size_t left = segment.length & ~cast(size_t)15;
                        while (left != 0)
                        {
                            byte16 b16 = () @trusted {
                                return cast(byte16)_mm_loadu_si128(cast(__m128i*)&segment[segmentPosition]);
                            }();
                            immutable stop = _mm_cmpestri(
                                ranges16, rangesSize,
                                b16, 16,
                                _SIDD_LEAST_SIGNIFICANT | _SIDD_CMP_RANGES | _SIDD_UBYTE_OPS
                            );
                            if (stop != 16)
                            {
                                position = segmentFrom + segmentPosition + stop;
                                return false;
                            }
                            segmentPosition += 16;
                            left -= 16;
                        }
                    }
                    for (; segmentPosition < segment.length; ++segmentPosition)
                        if (_expect(!scannerCharMap[segment[segmentPosition]], false))
                        {
                            position = segmentFrom + segmentPosition;
                            return false;
                        }
                    return true;
                }
            }
            SegmentScanner scanner;
            scanner.position = i;
            static if (is(Unqual!(ForeachType!B) == ubyte)) {
                immutable completed = scanner(buffer, 0);
            } else {
                immutable completed = buffer.bySegments(i, buffer.length, scanner);
            }
            i = completed ? buffer.length : scanner.position;
            if (!completed) goto FOUND;
        }

        // handle the rest
        if (_expect(i >= buffer.length, false)) return err(ParserError.partial);

        FOUND:
        while (true)
        {
            static if (is(typeof(next) == char)) {
                static assert(!charMap[next], "Next character is not in ranges");
                if (buffer[i] == next) return 0;
            } else {
                static assert(next.length > 0, "Next character not provided");
                static foreach (c; next) {
                    static assert(!charMap[c], "Next character is not in ranges");
                    if (buffer[i] == c) return 0;
                }
            }
            if (_expect(!charMap[buffer[i]], false)) return err(ParserError.token);
            if (_expect(++i == buffer.length, false)) return err(ParserError.partial);
        }
    }

    // advances over new line
    enum advanceNewline = q{
            assert(i < buffer.length);
            if (_expect(buffer[i] == '\r', true))
            {
                if (_expect(i+1 == buffer.length, false)) return err(ParserError.partial);
                if (_expect(buffer[i+1] != '\n', false)) return err(ParserError.newLine);
                i += 2;
            }
            else if (buffer[i] == '\n') ++i;
            else assert(0);
        };

    // skips over spaces in the buffer
    template skipSpaces(ParserError err)
    {
        enum skipSpaces = `
            do {
                ++i;
                if (_expect(buffer.length == i, false)) return err(ParserError.partial);
                if (_expect(buffer[i] == '\r' || buffer[i] == '\n', false)) return err(` ~ err.stringof ~ `);
            } while (buffer[i] == ' ');
        `;
    }
}

///
@("example")
unittest
{
    // init parser
    auto reqParser = initParser!Msg(); // or `MsgParser!MSG reqParser;`
    auto resParser = initParser!Msg(); // or `MsgParser!MSG resParser;`

    // parse request
    string data = "GET /foo HTTP/1.1\r\nHost: 127.0.0.1:8090\r\n\r\n";
    // returns parsed message header length when parsed sucessfully, -ParserError on error
    int res = reqParser.parseRequest(data);
    assert(res == data.length);
    assert(reqParser.method == "GET");
    assert(reqParser.uri == "/foo");
    assert(reqParser.minorVer == 1); // HTTP/1.1
    assert(reqParser.headers.length == 1);
    assert(reqParser.headers[0].name == "Host");
    assert(reqParser.headers[0].value == "127.0.0.1:8090");

    // parse response
    data = "HTTP/1.0 200 OK\r\n";
    uint lastPos; // store last parsed position for next run
    res = resParser.parseResponse(data, lastPos);
    assert(res == -ParserError.partial); // no complete message header yet
    data = "HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 3\r\n\r\nfoo";
    res = resParser.parseResponse(data, lastPos); // starts parsing from previous position
    assert(res == data.length - 3); // whole message header parsed, body left to be handled based on actual header values
    assert(resParser.minorVer == 0); // HTTP/1.0
    assert(resParser.status == 200);
    assert(resParser.statusMsg == "OK");
    assert(resParser.headers.length == 2);
    assert(resParser.headers[0].name == "Content-Type");
    assert(resParser.headers[0].value == "text/plain");
    assert(resParser.headers[1].name == "Content-Length");
    assert(resParser.headers[1].value == "3");
}

/**
 * Parses HTTP version from a slice returned in `onVersion` callback.
 *
 * Returns: minor version (0 for HTTP/1.0 or 1 for HTTP/1.1) on success or
 *          `-ParserError.invalidVersion` on error
 */
int parseHttpVersion(const(char)[] ver) pure @nogc
{
    if (_expect(ver.length != 8, false)) return err(ParserError.invalidVersion);

    static foreach (i, c; "HTTP/1.")
        if (_expect(ver[i] != c, false)) return err(ParserError.invalidVersion);

    if (_expect(ver[7] < '0' || ver[7] > '9', false)) return err(ParserError.invalidVersion);
    return ver[7] - '0';
}

/// ditto
int parseHttpVersion(B)(ref B ver) pure @nogc
{
    if (_expect(ver.length != 8, false)) return err(ParserError.invalidVersion);

    static foreach (index, character; "HTTP/1.")
        if (_expect(ver[index] != character, false)) return err(ParserError.invalidVersion);

    if (_expect(ver[7] < '0' || ver[7] > '9', false)) return err(ParserError.invalidVersion);
    return ver[7] - '0';
}

@("parseHttpVersion")
unittest
{
    assert(parseHttpVersion("FOO") < 0);
    assert(parseHttpVersion("HTTP/1.") < 0);
    assert(parseHttpVersion("HTTP/1.12") < 0);
    assert(parseHttpVersion("HTTP/1.a") < 0);
    assert(parseHttpVersion("HTTP/2.0") < 0);
    assert(parseHttpVersion("HTTP/1.00") < 0);
    assert(parseHttpVersion("HTTP/1.0") == 0);
    assert(parseHttpVersion("HTTP/1.1") == 1);
}

version (CI_MAIN)
{
    // workaround for dub not supporting unittests with betterC
    version (D_BetterC)
    {
        extern(C) void main() @trusted {
            import core.stdc.stdio;
            static foreach(u; __traits(getUnitTests, httparsed))
            {
                static if (__traits(getAttributes, u).length)
                    printf("unittest %s:%d | '" ~ __traits(getAttributes, u)[0] ~ "'\n", __traits(getLocation, u)[0].ptr, __traits(getLocation, u)[1]);
                else
                    printf("unittest %s:%d\n", __traits(getLocation, u)[0].ptr, __traits(getLocation, u)[1]);
                u();
            }
            debug printf("All unit tests have been run successfully.\n");
        }
    }
    else
    {
        void main()
        {
            version (unittest) {} // run automagically
            else
            {
                import core.stdc.stdio;

                // just a compilation test
                auto reqParser = initParser!Msg();
                auto resParser = initParser!Msg();

                string data = "GET /foo HTTP/1.1\r\nHost: 127.0.0.1:8090\r\n\r\n";
                int res = reqParser.parseRequest(data);
                assert(res == data.length);

                data = "HTTP/1.0 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 3\r\n\r\nfoo";
                res = resParser.parseResponse(data);
                assert(res == data.length - 3);
                () @trusted { printf("Test app works\n"); }();
            }
        }
    }
}

private:

int err(ParserError e) pure @nogc { pragma(inline, true); return -(cast(int)e); }

/// Builds valid char map from the provided ranges of invalid ones
bool[256] buildValidCharMap()(string invalidRanges)
{
    assert(invalidRanges.length % 2 == 0, "Uneven ranges");
    bool[256] res = true;

    for (int i=0; i < invalidRanges.length; i+=2)
        for (int j=invalidRanges[i]; j <= invalidRanges[i+1]; ++j)
            res[j] = false;
    return res;
}

@("buildValidCharMap")
unittest
{
    string ranges = "\0 \"\"(),,//:@[]{{}}\x7f\xff";
    assert(buildValidCharMap(ranges) ==
        cast(bool[])[
            0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
            0,1,0,1,1,1,1,1,0,0,1,1,0,1,1,0,1,1,1,1,1,1,1,1,1,1,0,0,0,0,0,0,
            0,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,0,0,0,1,1,
            1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,0,1,0,1,0,
            0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
            0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
            0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
            0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
        ]);
}

immutable(bool[256]) parseTokenCharMap(string invalidRanges)() {
    static immutable charMap = buildValidCharMap(invalidRanges);
    return charMap;
}

version (unittest) version = WITH_MSG;
else version (CI_MAIN) version = WITH_MSG;

version (WITH_MSG)
{
    // define our message content handler
    struct Header
    {
        const(char)[] name;
        const(char)[] value;
    }

    // Just store slices of parsed message header
    struct Msg
    {
        @safe pure nothrow @nogc:
        void onMethod(const(char)[] method) { this.method = method; }
        void onUri(const(char)[] uri) { this.uri = uri; }
        int onVersion(const(char)[] ver)
        {
            minorVer = parseHttpVersion(ver);
            return minorVer >= 0 ? 0 : minorVer;
        }
        void onHeader(const(char)[] name, const(char)[] value) {
            this.m_headers[m_headersLength].name = name;
            this.m_headers[m_headersLength++].value = value;
        }
        void onStatus(int status) { this.status = status; }
        void onStatusMsg(const(char)[] statusMsg) { this.statusMsg = statusMsg; }

        const(char)[] method;
        const(char)[] uri;
        int minorVer;
        int status;
        const(char)[] statusMsg;

        private {
            Header[32] m_headers;
            size_t m_headersLength;
        }

        Header[] headers() return { return m_headers[0..m_headersLength]; }
    }

    enum Test { err, complete, partial }
}

// Tests from https://github.com/h2o/picohttpparser/blob/master/test.c

@("Request")
unittest
{
    auto parse(string data, Test test = Test.complete, int additional = 0) @safe nothrow @nogc
    {
        auto parser = initParser!Msg();
        auto res = parser.parseRequest(data);
        // if (res < 0) writeln("Err: ", cast(ParserError)(-res));
        final switch (test)
        {
            case Test.err: assert(res < -ParserError.partial); break;
            case Test.partial: assert(res == -ParserError.partial); break;
            case Test.complete: assert(res == data.length - additional); break;
        }

        return parser.msg;
    }

    // simple
    {
        auto req = parse("GET / HTTP/1.0\r\n\r\n");
        assert(req.headers.length == 0);
        assert(req.method == "GET");
        assert(req.uri == "/");
        assert(req.minorVer == 0);
    }

    // parse headers
    {
        auto req = parse("GET /hoge HTTP/1.1\r\nHost: example.com\r\nCookie: \r\n\r\n");
        assert(req.method == "GET");
        assert(req.uri == "/hoge");
        assert(req.minorVer == 1);
        assert(req.headers.length == 2);
        assert(req.headers[0] == Header("Host", "example.com"));
        assert(req.headers[1] == Header("Cookie", ""));
    }

    // multibyte included
    {
        auto req = parse("GET /hoge HTTP/1.1\r\nHost: example.com\r\nUser-Agent: \343\201\262\343/1.0\r\n\r\n");
        assert(req.method == "GET");
        assert(req.uri == "/hoge");
        assert(req.minorVer == 1);
        assert(req.headers.length == 2);
        assert(req.headers[0] == Header("Host", "example.com"));
        assert(req.headers[1] == Header("User-Agent", "\343\201\262\343/1.0"));
    }

    //multiline
    {
        auto req = parse("GET / HTTP/1.0\r\nfoo: \r\nfoo: b\r\n  \tc\r\n\r\n");
        assert(req.method == "GET");
        assert(req.uri == "/");
        assert(req.minorVer == 0);
        assert(req.headers.length == 3);
        assert(req.headers[0] == Header("foo", ""));
        assert(req.headers[1] == Header("foo", "b"));
        assert(req.headers[2] == Header(null, "  \tc"));
    }

    // header name with trailing space
    parse("GET / HTTP/1.0\r\nfoo : ab\r\n\r\n", Test.err);

    // incomplete
    assert(parse("\r", Test.partial).method == null);
    assert(parse("\r\n", Test.partial).method == null);
    assert(parse("\r\nGET", Test.partial).method == null);
    assert(parse("GET", Test.partial).method == null);
    assert(parse("GET ", Test.partial).method == "GET");
    assert(parse("GET /", Test.partial).uri == null);
    assert(parse("GET / ", Test.partial).uri == "/");
    assert(parse("GET / HTTP/1.1", Test.partial).minorVer == 0);
    assert(parse("GET / HTTP/1.1\r", Test.partial).minorVer == 1);
    assert(parse("GET / HTTP/1.1\r\n", Test.partial).minorVer == 1);
    parse("GET / HTTP/1.0\r\n\r", Test.partial);
    parse("GET / HTTP/1.0\r\n\r\n", Test.complete);
    parse(" / HTTP/1.0\r\n\r\n", Test.err); // empty method
    parse("GET  HTTP/1.0\r\n\r\n", Test.err); // empty request target
    parse("GET / \r\n\r\n", Test.err); // empty version
    parse("GET / HTTP/1.0\r\n:a\r\n\r\n", Test.err); // empty header name
    parse("GET / HTTP/1.0\r\n :a\r\n\r\n", Test.err); // empty header name (space only)
    parse("G\0T / HTTP/1.0\r\n\r\n", Test.err); // NUL in method
    parse("G\tT / HTTP/1.0\r\n\r\n", Test.err); // tab in method
    parse("GET /\x7f HTTP/1.0\r\n\r\n", Test.err); // DEL in uri
    parse("GET / HTTP/1.0\r\na\0b: c\r\n\r\n", Test.err); // NUL in header name
    parse("GET / HTTP/1.0\r\nab: c\0d\r\n\r\n", Test.err); // NUL in header value
    parse("GET / HTTP/1.0\r\na\033b: c\r\n\r\n", Test.err); // CTL in header name
    parse("GET / HTTP/1.0\r\nab: c\033\r\n\r\n", Test.err); // CTL in header value
    parse("GET / HTTP/1.0\r\n/: 1\r\n\r\n", Test.err); // invalid char in header value
    parse("GET   /   HTTP/1.0\r\n\r\n", Test.complete); // multiple spaces between tokens

    // accept MSB chars
    {
        auto res = parse("GET /\xa0 HTTP/1.0\r\nh: c\xa2y\r\n\r\n");
        assert(res.method == "GET");
        assert(res.uri == "/\xa0");
        assert(res.minorVer == 0);
        assert(res.headers.length == 1);
        assert(res.headers[0] == Header("h", "c\xa2y"));
    }

    parse("GET / HTTP/1.0\r\n\x7b: 1\r\n\r\n", Test.err); // disallow '{'

    // exclude leading and trailing spaces in header value
    {
        auto req = parse("GET / HTTP/1.0\r\nfoo:  a \t \r\n\r\n");
        assert(req.headers[0].value == "a");
    }

    // leave the body intact
    parse("GET / HTTP/1.0\r\n\r\nfoo bar baz", Test.complete, "foo bar baz".length);

    // realworld
    {
        auto req = parse("GET /cookies HTTP/1.1\r\nHost: 127.0.0.1:8090\r\nConnection: keep-alive\r\nCache-Control: max-age=0\r\nAccept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8\r\nUser-Agent: Mozilla/5.0 (Windows NT 6.1; WOW64) AppleWebKit/537.17 (KHTML, like Gecko) Chrome/24.0.1312.56 Safari/537.17\r\nAccept-Encoding: gzip,deflate,sdch\r\nAccept-Language: en-US,en;q=0.8\r\nAccept-Charset: ISO-8859-1,utf-8;q=0.7,*;q=0.3\r\nCookie: name=wookie\r\n\r\n");
        assert(req.method == "GET");
        assert(req.uri == "/cookies");
        assert(req.minorVer == 1);
        assert(req.headers[0] == Header("Host", "127.0.0.1:8090"));
        assert(req.headers[1] == Header("Connection", "keep-alive"));
        assert(req.headers[2] == Header("Cache-Control", "max-age=0"));
        assert(req.headers[3] == Header("Accept", "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"));
        assert(req.headers[4] == Header("User-Agent", "Mozilla/5.0 (Windows NT 6.1; WOW64) AppleWebKit/537.17 (KHTML, like Gecko) Chrome/24.0.1312.56 Safari/537.17"));
        assert(req.headers[5] == Header("Accept-Encoding", "gzip,deflate,sdch"));
        assert(req.headers[6] == Header("Accept-Language", "en-US,en;q=0.8"));
        assert(req.headers[7] == Header("Accept-Charset", "ISO-8859-1,utf-8;q=0.7,*;q=0.3"));
        assert(req.headers[8] == Header("Cookie", "name=wookie"));
    }

    // newline
    {
        auto req = parse("GET / HTTP/1.0\nfoo: a\n\n");
    }
}

@("Response")
// Tests from https://github.com/h2o/picohttpparser/blob/master/test.c
unittest
{
    auto parse(string data, Test test = Test.complete, int additional = 0) @safe nothrow
    {
        auto parser = initParser!Msg();

        auto res = parser.parseResponse(data);
        // if (res < 0) writeln("Err: ", cast(ParserError)(-res));
        final switch (test)
        {
            case Test.err: assert(res < -ParserError.partial); break;
            case Test.partial: assert(res == -ParserError.partial); break;
            case Test.complete: assert(res == data.length - additional); break;
        }

        return parser.msg;
    }

    // simple
    {
        auto res = parse("HTTP/1.0 200 OK\r\n\r\n");
        assert(res.headers.length == 0);
        assert(res.status == 200);
        assert(res.minorVer == 0);
        assert(res.statusMsg == "OK");
    }

    parse("HTTP/1.0 200 OK\r\n\r", Test.partial); // partial

    // parse headers
    {
        auto res = parse("HTTP/1.1 200 OK\r\nHost: example.com\r\nCookie: \r\n\r\n");
        assert(res.headers.length == 2);
        assert(res.minorVer == 1);
        assert(res.status == 200);
        assert(res.statusMsg == "OK");
        assert(res.headers[0] == Header("Host", "example.com"));
        assert(res.headers[1] == Header("Cookie", ""));
    }

    // parse multiline
    {
        auto res = parse("HTTP/1.0 200 OK\r\nfoo: \r\nfoo: b\r\n  \tc\r\n\r\n");
        assert(res.headers.length == 3);
        assert(res.minorVer == 0);
        assert(res.status == 200);
        assert(res.statusMsg == "OK");
        assert(res.headers[0] == Header("foo", ""));
        assert(res.headers[1] == Header("foo", "b"));
        assert(res.headers[2] == Header(null, "  \tc"));
    }

    // internal server error
    {
        auto res = parse("HTTP/1.0 500 Internal Server Error\r\n\r\n");
        assert(res.headers.length == 0);
        assert(res.minorVer == 0);
        assert(res.status == 500);
        assert(res.statusMsg == "Internal Server Error");
    }

    parse("H", Test.partial); // incomplete 1
    parse("HTTP/1.", Test.partial); // incomplete 2
    assert(parse("HTTP/1.1", Test.partial).minorVer == 0); // incomplete 3 - differs from picohttpparser as we don't parse exact version
    assert(parse("HTTP/1.1 ", Test.partial).minorVer == 1); // incomplete 4
    parse("HTTP/1.1 2", Test.partial); // incomplete 5
    assert(parse("HTTP/1.1 200", Test.partial).status == 0); // incomplete 6
    assert(parse("HTTP/1.1 200 ", Test.partial).status == 200); // incomplete 7
    assert(parse("HTTP/1.1 200\r", Test.partial).status == 200); // incomplete 7.1
    parse("HTTP/1.1 200 O", Test.partial); // incomplete 8
    assert(parse("HTTP/1.1 200 OK\r", Test.partial).statusMsg == "OK"); // incomplete 9 - differs from picohttpparser
    assert(parse("HTTP/1.1 200 OK\r\n", Test.partial).statusMsg == "OK"); // incomplete 10
    assert(parse("HTTP/1.1 200 OK\n", Test.partial).statusMsg == "OK"); // incomplete 11
    assert(parse("HTTP/1.1 200 OK\r\nA: 1\r", Test.partial).headers.length == 0); // incomplete 11
    parse("HTTP/1.1   200   OK\r\n\r\n", Test.complete); // multiple spaces between tokens

    // incomplete 12
    {
        auto res = parse("HTTP/1.1 200 OK\r\nA: 1\r\n", Test.partial);
        assert(res.headers.length == 1);
        assert(res.headers[0] == Header("A", "1"));
    }

    // slowloris (incomplete)
    {
        auto parser = initParser!Msg();
        assert(parser.parseResponse("HTTP/1.0 200 OK\r\n") == -ParserError.partial);
        assert(parser.parseResponse("HTTP/1.0 200 OK\r\n\r") == -ParserError.partial);
        assert(parser.parseResponse("HTTP/1.0 200 OK\r\n\r\nblabla") == "HTTP/1.0 200 OK\r\n\r\n".length);
    }

    parse("HTTP/1. 200 OK\r\n\r\n", Test.err); // invalid http version
    parse("HTTP/1.2z 200 OK\r\n\r\n", Test.err); // invalid http version 2
    parse("HTTP/1.1  OK\r\n\r\n", Test.err); // no status code

    assert(parse("HTTP/1.1 200\r\n\r\n").statusMsg == ""); // accept missing trailing whitespace in status-line
    parse("HTTP/1.1 200X\r\n\r\n", Test.err); // garbage after status 1
    parse("HTTP/1.1 200X \r\n\r\n", Test.err); // garbage after status 2
    parse("HTTP/1.1 200X OK\r\n\r\n", Test.err); // garbage after status 3

    assert(parse("HTTP/1.1 200 OK\r\nbar: \t b\t \t\r\n\r\n").headers[0].value == "b"); // exclude leading and trailing spaces in header value
}

@("Incremental")
unittest
{
    string req = "GET /cookies HTTP/1.1\r\nHost: 127.0.0.1:8090\r\nConnection: keep-alive\r\nCache-Control: max-age=0\r\nAccept: text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8\r\nUser-Agent: Mozilla/5.0 (Windows NT 6.1; WOW64) AppleWebKit/537.17 (KHTML, like Gecko) Chrome/24.0.1312.56 Safari/537.17\r\nAccept-Encoding: gzip,deflate,sdch\r\nAccept-Language: en-US,en;q=0.8\r\nAccept-Charset: ISO-8859-1,utf-8;q=0.7,*;q=0.3\r\nCookie: name=wookie\r\n\r\n";
    auto parser = initParser!Msg();
    uint parsed;
    auto res = parser.parseRequest(req[0.."GET /cookies HTTP/1.1\r\nHost: 127.0.0.1:8090\r\nConn".length], parsed);
    assert(res == -ParserError.partial);
    assert(parser.msg.method == "GET");
    assert(parser.msg.uri == "/cookies");
    assert(parser.msg.minorVer == 1);
    assert(parser.msg.headers.length == 1);
    assert(parser.msg.headers[0] == Header("Host", "127.0.0.1:8090"));

    res = parser.parseRequest(req, parsed);
    assert(res == req.length);
    assert(parser.msg.method == "GET");
    assert(parser.msg.uri == "/cookies");
    assert(parser.msg.minorVer == 1);
    assert(parser.msg.headers[0] == Header("Host", "127.0.0.1:8090"));
    assert(parser.msg.headers[1] == Header("Connection", "keep-alive"));
    assert(parser.msg.headers[2] == Header("Cache-Control", "max-age=0"));
    assert(parser.msg.headers[3] == Header("Accept", "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8"));
    assert(parser.msg.headers[4] == Header("User-Agent", "Mozilla/5.0 (Windows NT 6.1; WOW64) AppleWebKit/537.17 (KHTML, like Gecko) Chrome/24.0.1312.56 Safari/537.17"));
    assert(parser.msg.headers[5] == Header("Accept-Encoding", "gzip,deflate,sdch"));
    assert(parser.msg.headers[6] == Header("Accept-Language", "en-US,en;q=0.8"));
    assert(parser.msg.headers[7] == Header("Accept-Charset", "ISO-8859-1,utf-8;q=0.7,*;q=0.3"));
    assert(parser.msg.headers[8] == Header("Cookie", "name=wookie"));
}

version (unittest) private struct SegmentedMessage
{
    @safe pure nothrow @nogc:
    BufferList method, uri, protocolVersion, statusMessage, headerName, headerValue;
    int status;
    size_t headerCount;

    void onMethod(BufferList value) { method = value; }
    void onUri(BufferList value) { uri = value; }
    int onVersion(BufferList value)
    {
        protocolVersion = value;
        return parseHttpVersion(value) < 0 ? err(ParserError.invalidVersion) : 0;
    }
    void onStatus(int value) { status = value; }
    void onStatusMsg(BufferList value) { statusMessage = value; }
    void onHeader(BufferList name, BufferList value)
    {
        headerName = name;
        headerValue = value;
        ++headerCount;
    }
}

@("Segmented input")
unittest
{
    BufferSegment segment(string text)
    {
        return BufferSegment(cast(const(ubyte)[])text, 0, text.length);
    }

    bool matches(BufferList view, string text)
    {
        if (view.length != text.length) return false;
        foreach (index, character; text)
            if (view[index] != character) return false;
        return true;
    }

    BufferSegment[] requestParts = [
        segment("\r"), segment("\nGE"), segment("T /pa"), segment("th HT"),
        segment("TP/1.1\r\nX-Te"), segment("st: hel"), segment("lo \t\r"),
        segment("\n\r\nbody")
    ];
    auto request = BufferList(requestParts);
    auto parser = initParser!SegmentedMessage();
    uint lastPos;
    auto result = parser.parseRequest(request[0..request.length - 7], lastPos);
    assert(result == -ParserError.partial);
    assert(lastPos == "\r\nGET /path HTTP/1.1\r\n".length);
    assert(parser.headerCount == 0);
    result = parser.parseRequest(request, lastPos);
    assert(result == request.length - 4);
    assert(parser.headerCount == 1);
    assert(matches(parser.method, "GET"));
    assert(matches(parser.uri, "/path"));
    assert(matches(parser.protocolVersion, "HTTP/1.1"));
    assert(matches(parser.headerName, "X-Test"));
    assert(matches(parser.headerValue, "hello"));
    assert(matches(request[result..$], "body"));

    BufferSegment[] responseParts = [
        segment("HT"), segment("TP/1.0 20"), segment("0 O"), segment("K\r"),
        segment("\n\r\nX")
    ];
    auto response = BufferList(responseParts);
    auto responseParser = initParser!SegmentedMessage();
    result = responseParser.parseResponse(response);
    assert(result == response.length - 1);
    assert(responseParser.status == 200);
    assert(matches(responseParser.protocolVersion, "HTTP/1.0"));
    assert(matches(responseParser.statusMessage, "OK"));
    assert(responseParser.headerCount == 0);

    BufferSegment[] invalidParts = [
        segment("GET / HTTP/1.1\r\nFoo"), segment("\0"), segment("bar: val\r\n\r\n")
    ];
    assert(initParser!SegmentedMessage().parseRequest(BufferList(invalidParts)) == -ParserError.token);

    string paddedMethod = "!GET /pa?";
    string paddedHeaders = "!th HTTP/1.1\r\nX: va?";
    string paddedEnding = "!lue\r\n\r\nbody?";
    BufferSegment[] rangedParts = [
        BufferSegment(cast(const(ubyte)[])paddedMethod, 1, paddedMethod.length - 2),
        BufferSegment(cast(const(ubyte)[])paddedHeaders, 1, paddedHeaders.length - 2),
        BufferSegment(cast(const(ubyte)[])paddedEnding, 1, paddedEnding.length - 2)
    ];
    auto ranged = BufferList(rangedParts);
    assert(ranged[0] == 'G');
    assert(ranged[ranged.length - 1] == 'y');
    assert(ranged[0] == 'G');
    assert(matches(ranged[4..10], "/path "));
    auto rangedParser = initParser!SegmentedMessage();
    result = rangedParser.parseRequest(BufferList(rangedParts[0..2]), lastPos = 0);
    assert(result == -ParserError.partial);
    assert(lastPos == "GET /path HTTP/1.1\r\n".length);
    result = rangedParser.parseRequest(ranged, lastPos);
    assert(result == ranged.length - 4);
    assert(matches(rangedParser.uri, "/path"));
    assert(matches(rangedParser.headerValue, "value"));
    assert(matches(ranged[result..$], "body"));

    string simpleRequest = "GET / HTTP/1.1\r\nX: value\r\n\r\n";
    foreach (split; 0..simpleRequest.length + 1)
    {
        BufferSegment[] parts = [
            segment(simpleRequest[0..split]), segment(""),
            segment(simpleRequest[split..$])
        ];
        auto splitParser = initParser!SegmentedMessage();
        assert(splitParser.parseRequest(BufferList(parts)) == simpleRequest.length);
        assert(matches(splitParser.headerName, "X"));
        assert(matches(splitParser.headerValue, "value"));
    }

    string simpleResponse = "HTTP/1.1 204 No Content\r\n\r\n";
    foreach (split; 0..simpleResponse.length + 1)
    {
        BufferSegment[] parts = [
            segment(simpleResponse[0..split]), segment(simpleResponse[split..$])
        ];
        auto splitParser = initParser!SegmentedMessage();
        assert(splitParser.parseResponse(BufferList(parts)) == simpleResponse.length);
        assert(splitParser.status == 204);
        assert(matches(splitParser.statusMessage, "No Content"));
    }

    string longRequest = "GET /abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ " ~
                         "HTTP/1.1\r\nX: abcdefghijklmnopqrstuvwxyz0123456789\r\n\r\n";
    foreach (split; 0..longRequest.length + 1)
    {
        BufferSegment[] parts = [
            segment(longRequest[0..split]), segment(longRequest[split..$])
        ];
        auto splitParser = initParser!SegmentedMessage();
        assert(splitParser.parseRequest(BufferList(parts)) == longRequest.length);
        assert(matches(splitParser.uri, "/abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"));
        assert(matches(splitParser.headerValue, "abcdefghijklmnopqrstuvwxyz0123456789"));
    }

    enum guardedFirst = "!GET /abcdefghijklmnopqrstuvwxyz0123?";
    enum guardedSecond = "!456789ABCDEFGHIJKLMNOPQRSTUVWXYZ HTTP/1.1\r\n\r\n?";
    BufferSegment[] guardedParts = [
        BufferSegment(cast(const(ubyte)[])guardedFirst, 1, guardedFirst.length - 2),
        BufferSegment(cast(const(ubyte)[])guardedSecond, 1, guardedSecond.length - 2)
    ];
    auto guarded = BufferList(guardedParts);
    auto guardedParser = initParser!SegmentedMessage();
    assert(guardedParser.parseRequest(guarded) == guarded.length);
    assert(matches(guardedParser.uri, "/abcdefghijklmnopqrstuvwxyz0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ"));
}

@("BufferList indexing")
unittest
{
    ubyte[] bytes = new ubyte[64];
    BufferSegment[] segments = new BufferSegment[64];
    foreach (index; 0..bytes.length)
    {
        bytes[index] = cast(ubyte)index;
        segments[index] = BufferSegment(bytes[index..index + 1], 0, 1);
    }
    auto view = BufferList(segments);
    foreach (index; 0..bytes.length) assert(view[index] == index);
    for (size_t index = bytes.length; index > 0;) assert(view[--index] == index);
    assert(view[63] == 63);
    assert(view[0] == 0);
    auto middle = view[10..60];
    assert(middle[49] == 59);
    assert(middle[0] == 10);
    assert(middle[25..30][2] == 37);
}

@("BufferList segment traversal")
unittest
{
    immutable(ubyte)[] first = cast(immutable(ubyte)[])"!abc?";
    immutable(ubyte)[] second = cast(immutable(ubyte)[])"!defg?";
    BufferSegment[] segments = [
        BufferSegment(cast(const(ubyte)[])"", 0, 0),
        BufferSegment(first, 1, 3),
        BufferSegment(cast(const(ubyte)[])"", 0, 0),
        BufferSegment(second, 1, 4),
        BufferSegment(cast(const(ubyte)[])"", 0, 0)
    ];
    auto view = BufferList(segments)[1..6]; // "bcdef"

    struct Collector
    {
        ubyte[8] visited;
        size_t[4] offsets;
        size_t calls;
        size_t length;

        bool opCall(const(ubyte)[] slice, size_t viewOffset) pure nothrow @safe @nogc
        {
            static assert(is(typeof(slice) == const(ubyte)[]));
            foreach (index; 0 .. slice.length) visited[length + index] = slice[index];
            offsets[calls++] = viewOffset;
            length += slice.length;
            return true;
        }
    }

    Collector collector;
    struct OneArgumentVisitor
    {
        bool opCall(const(ubyte)[]) pure nothrow @safe @nogc { return true; }
    }
    static assert(!__traits(compiles, {
        OneArgumentVisitor visitor;
        view.bySegments(0, view.length, visitor);
    }));
    assert(view.bySegments(1, 4, collector));
    assert(collector.visited[0..collector.length] == cast(const(ubyte)[])"cde");
    assert(collector.calls == 2);
    assert(collector.offsets[0..collector.calls] == [1, 2]);

    collector = Collector.init;
    assert(view.bySegments(0, 2, collector)); // end aligned with a segment boundary
    assert(collector.visited[0..collector.length] == cast(const(ubyte)[])"bc");
    assert(collector.offsets[0..collector.calls] == [0]);

    collector = Collector.init;
    assert(view.bySegments(2, view.length, collector)); // start aligned with a segment boundary
    assert(collector.visited[0..collector.length] == cast(const(ubyte)[])"def");
    assert(collector.offsets[0..collector.calls] == [2]);

    collector = Collector.init;
    assert(view.bySegments(3, 3, collector));
    assert(collector.calls == 0); // empty range does not invoke the visitor

    BufferSegment[] emptySegments = [
        BufferSegment(cast(const(ubyte)[])"", 0, 0),
        BufferSegment(cast(const(ubyte)[])"", 0, 0)
    ];
    auto empty = BufferList(emptySegments);
    assert(empty.bySegments(0, 0, collector));
    assert(collector.calls == 0); // empty list and empty segments do not invoke the visitor

    assert(view[view.length - 1] == 'f'); // move the cache forward to the second data segment
    collector = Collector.init;
    assert(view.bySegments(0, 3, collector)); // traversal starts before the cached segment
    assert(collector.visited[0..collector.length] == cast(const(ubyte)[])"bcd");
    assert(collector.offsets[0..collector.calls] == [0, 2]);

    struct Stopper
    {
        size_t calls;
        bool opCall(const(ubyte)[] slice, size_t viewOffset) pure nothrow @safe @nogc
        {
            static assert(is(typeof(slice) == const(ubyte)[]));
            assert(viewOffset == 0);
            assert(slice == cast(const(ubyte)[])"bc");
            ++calls;
            return false;
        }
    }
    Stopper stopper;
    assert(!view.bySegments(0, view.length, stopper));
    assert(stopper.calls == 1);
}

//** used intrinsics **//

version(LDC)
{
    public import core.simd;
    public import ldc.intrinsics;
    import ldc.gccbuiltins_x86;

    enum LDC_with_SSE42 = __traits(targetHasFeature, "sse4.2");

    // These specify the type of data that we're comparing.
    enum _SIDD_UBYTE_OPS            = 0x00;
    enum _SIDD_UWORD_OPS            = 0x01;
    enum _SIDD_SBYTE_OPS            = 0x02;
    enum _SIDD_SWORD_OPS            = 0x03;

    // These specify the type of comparison operation.
    enum _SIDD_CMP_EQUAL_ANY        = 0x00;
    enum _SIDD_CMP_RANGES           = 0x04;
    enum _SIDD_CMP_EQUAL_EACH       = 0x08;
    enum _SIDD_CMP_EQUAL_ORDERED    = 0x0c;

    // These are used in _mm_cmpXstri() to specify the return.
    enum _SIDD_LEAST_SIGNIFICANT    = 0x00;
    enum _SIDD_MOST_SIGNIFICANT     = 0x40;

    // These macros are used in _mm_cmpXstri() to specify the return.
    enum _SIDD_BIT_MASK             = 0x00;
    enum _SIDD_UNIT_MASK            = 0x40;

    // some definition aliases to commonly used names
    alias __m128i = int4;

    // some used methods aliases
    alias _expect = llvm_expect;
    alias _mm_loadu_si128 = loadUnaligned!__m128i;
    alias _mm_cmpestri = __builtin_ia32_pcmpestri128;
}
else
{
    enum LDC_with_SSE42 = false;

    T _expect(T)(T val, T expected_val) if (__traits(isIntegral, T))
    {
        pragma(inline, true);
        return val;
    }
}

pragma(msg, "SSE: ", LDC_with_SSE42);
