module http;

import httparsed;
import buffer;
import header;
import framer;

import std.conv;
import std.algorithm;
import std.range;
import std.sumtype;

struct InMemorySource {
    private BufferList memory;
    BufferList queue;
    // pulls a new segments from the source and places
    // it at the end of the queue.
    auto receive() nothrow {
        import concurrency.syncwait : Result;

        if (memory.length) {
            queue.push(memory.front);
            memory.popFront();

            return ResultSender!BufferList(Result!BufferList(queue));
        }

        return ResultSender!BufferList(Result!BufferList(new Exception("EOF")));
    }

    void advance(size_t length) nothrow @nogc @safe pure {
        queue.advance(length);
    }
}

/// A Sender that sends a forwards either value of the Result
struct ResultSender(T) {
    import concurrency.syncwait;
    alias Value = Result!(T).Value;
    static struct Op(Receiver) {
        Receiver receiver;
        Result!T value;
        @disable
        this(ref return scope typeof(this) rhs);
        @disable
        this(this);

        @disable void opAssign(typeof(this) rhs) nothrow @safe @nogc;
        @disable void opAssign(ref typeof(this) rhs) nothrow @safe @nogc;

        void start() nothrow @trusted scope {
            import concurrency.receiver : setValueOrError;

            static if (is(T == void)) {
                value.match!(
                    (Exception e) => receiver.setError(e),
                    (Cancelled c) => receiver.setDone(),
                    (Completed c) => receiver.setValue(),
                );
            } else {
                value.match!(
                    (Exception e) => receiver.setError(e),
                    (Cancelled c) => receiver.setDone(),
                    (ref Value v) => receiver.setValueOrError(v),
                );
            }
        }
    }

    Result!T value;
    Op!Receiver connect(Receiver)(return Receiver receiver) @safe {
        import std.algorithm : move;
        // ensure NRVO
        auto op = Op!(Receiver)(receiver, value.move);
        return op;
    }
}

struct HttpBodyReader {
    // Transfer-Encoding: chunked
    // Content-Encoding: gzip, br, zstd, deflate
}

struct HttpHeadFrame {
    string method;
    string path;
    int ver;
    HttpHeaders headers;
    HttpBodyReader reader;
}

struct ParserHandler {
    HeaderSection headerSection;
    StringRef method, uri, statusMsg;
    int ver;
    int status;
    AppendResult result;

    @safe pure nothrow @nogc:

    void onMethod(BufferList value) {
        headerSection.append(value.byByte, method).accumulate(result);
    }
    void onUri(BufferList value) {
        headerSection.append(value.byByte, uri).accumulate(result);
    }
    void onVersion(BufferList value) {
        auto raw = value.byByte;
        ver = raw.parseHttpVersion;
    }
    void onStatus(int value) {
        this.status = value;
    }
    void onStatusMsg(BufferList value) {
        headerSection.append(value.byByte, statusMsg).accumulate(result);
    }
    void onHeader(BufferList name, BufferList value) {
        headerSection.append(name.byByte, value.byByte).accumulate(result);
    }

    HttpHeadFrame frame() return {
        return HttpHeadFrame(
            headerSection.valueText(method),
            headerSection.valueText(uri),
            ver,
            HttpHeaders(&headerSection),
        );
    }
}

@("ParserHandler.result.byteCapacity")
unittest {
    import unit_threaded;
    auto handler = ParserHandler();
    handler.onMethod(["GET"].toBufferList);
    handler.result.should == AppendResult.byteCapacity;
}

@("ParserHandler.result.nameLimit")
unittest {
    import unit_threaded;
    ubyte[12] bytes;
    HeaderField[12] fields;
    auto handler = ParserHandler(HeaderSection(bytes[], fields[], 0, 0, 0, 12));
    handler.onHeader(["GET"].toBufferList, ["value"].toBufferList);
    handler.result.should == AppendResult.nameLimit;
}

@("ParserHandler.result.valueLimit")
unittest {
    import unit_threaded;
    ubyte[12] bytes;
    HeaderField[12] fields;
    auto handler = ParserHandler(HeaderSection(bytes[], fields[], 0, 0, 12, 0));
    handler.onHeader(["GET"].toBufferList, ["value"].toBufferList);
    handler.result.should == AppendResult.valueLimit;
}

@("ParserHandler.result.fieldCapacity")
unittest {
    import unit_threaded;
    ubyte[12] bytes;
    HeaderField[0] fields;
    auto handler = ParserHandler(HeaderSection(bytes[], fields[], 0, 0, 12, 12));
    handler.onHeader(["GET"].toBufferList, ["value"].toBufferList);
    handler.result.should == AppendResult.fieldCapacity;
}

@("ParserHandler.result.success")
unittest {
    import unit_threaded;
    ubyte[12] bytes;
    HeaderField[12] fields;
    auto handler = ParserHandler(HeaderSection(bytes[], fields[], 0, 0, 12, 12));
    handler.onHeader(["GET"].toBufferList, ["value"].toBufferList);
    handler.result.should == AppendResult.success;
}

struct Http1Framer {
    alias Frame = HttpHeadFrame;
    alias Error = FrameError!string;
    private {
        MsgParser!(ParserHandler) parser;
        uint lastPos;
    }

    auto push(ref BufferList segments) nothrow {
        import std.conv : to;
        alias Result = FramerResult!Http1Framer;
        auto result = parser.parseRequest(segments, lastPos);

        if (result > 0) {
            if (parser.msg.result != AppendResult.success) {
                return Result.error(Error(parser.msg.result.toString, true));
            }
            return Result.result(parser.msg.frame(), result);
        }
        if (-result == ParserError.partial) {
            return Result.more(1, 0); // request at least 1 more byte
        }
        try {
            auto err = (cast(ParserError)(-result)).to!string;
            return Result.error(Error(err, false));
        } catch(Exception e) {
            return Result.error(Error(e.msg, false));
        }
    }
}

@("http1framer.byteCapacity")
unittest {
    import unit_threaded;

    Http1Framer framer;
    auto bf = ["GET /foo HTTP/1.1\r\nHost: 127.0.0.1:8090\r\n\r\n"].toBufferList;
    auto result = framer.push(bf);

    result.should == FramerResult!(Http1Framer).error(FrameError!string("byteCapacity", true));
}

@("http1framer.success")
unittest {
    import unit_threaded;

    Http1Framer framer;

    auto capacity = HeaderSectionCapacity(2, 32, 32, 1024);
    auto storageSpec = requiredHeaderStorage(capacity);
    auto backing = new ubyte[storageSpec.bytes];
    auto carveResult = carveHeaderSection(backing, capacity);
    assert(carveResult.ok, "Invalid header section");
    framer.parser.msg.headerSection = carveResult.section;

    auto bf = ["GET /foo HTTP/1.1\r\nHost: 127.0.0.1:8090\r\n\r\n"].toBufferList;
    auto result = framer.push(bf);

    result.data.has!HttpHeadFrame.shouldBeTrue;
    auto frame = result.data.get!HttpHeadFrame;
    frame.method.should == "GET";
    frame.headers[KnownHeader.host].should == "127.0.0.1:8090";
}

enum defaultCapacity = HeaderSectionCapacity(32, 4096, 4096, 1024*16);

struct HttpRequestReader(Source) {
    private {
        Source source;
        Http1Framer framer;
    }
    this(Source source, HeaderSectionCapacity capacity = defaultCapacity) {
        this.source = source;
        auto result = requiredHeaderStorage(capacity);
        assert(result.ok, "Invalid storage capacity");
        auto backing = new ubyte[result.bytes];
        auto carveResult = carveHeaderSection(backing, capacity);
        assert(carveResult.ok, "Invalid header section");
        framer.parser.msg.headerSection = carveResult.section;
    }
    auto receive() {
        return source.pump(framer);
    }
}

@safe unittest {
    import unit_threaded;
    import concurrency;

    InMemorySource source;
    source.memory.push(BufferSegment("GET /foo HTTP/1.1\r\nHost: 127.0.0.1:8090\r\nX-Custom-Header: foobar\r\n\r\n"));

    auto reader = HttpRequestReader!InMemorySource(source);
    auto frame = reader.receive().syncWait().value;

    frame.path.should == "/foo";
    frame.method.should == "GET";
    frame.ver.should == 1;
    frame.headers[KnownHeader.host].should == "127.0.0.1:8090";
    frame.headers["host"].should == "127.0.0.1:8090";
    frame.headers["X-Custom-Header"].should == "foobar";
}

struct ChunkedBodyFramer {
    alias Frame = BufferList;
    alias Error = FrameError!string;
    private {
        size_t remainingLength;
        bool parsingBody;
    }
    auto push(ref BufferList segments) nothrow {
        import std.algorithm : find;
        size_t offset = 0;
        alias Result = FramerResult!ChunkedBodyFramer;

        if (!parsingBody) {
            auto candidate = segments.byByte.find(cast(ubyte[])"\r\n");
            if (candidate.empty) {
                return Result.more(1, 0); // request at least 1 more byte
            }
            auto len = segments.length - candidate.length;
            try {
                remainingLength = segments.byByte.take(len)
                    .map!(b => cast(char)b)
                    .to!size_t;
            } catch (Exception e) {
                return Result.error(FrameError!string(cast(string)e.message));
            }
            offset += len+2;
            parsingBody = true;
        }

        size_t len = segments.length - offset;
        if (len < remainingLength) {
            remainingLength -= len;
            return Result.result(segments[offset .. $], offset + len);
        }

        size_t advance = remainingLength;
        auto result = segments[offset .. offset + remainingLength];
        if (len >= remainingLength+2) {
            // ensure there is "\r\n"
            advance += 2;
            parsingBody = false;
        }
        return Result.result(result, offset + advance);
    }
}

@("ChunkedBodyFramer")
unittest {
    import unit_threaded;
    ChunkedBodyFramer framer;
    auto segments = ["5\r", "\nhell","o\r\n","0\r\n\r\n"].toBufferList;

    auto first = segments[0..2];
    auto result = framer.push(first);
    result.should == FramerResult!ChunkedBodyFramer.more(1,0);
    segments.advance(result.processed);

    auto second = segments[0..4];
    result = framer.push(second);
    result.data.get!BufferList.byByte.should == cast(ubyte[])"h";
    segments.advance(result.processed);

    auto third = segments;
    result = framer.push(third);
    result.data.get!BufferList.byByte.should == cast(ubyte[])"ello";
    segments.advance(result.processed);

    auto forth = segments;
    result = framer.push(forth);
    result.data.get!BufferList.byByte.length.should == 0;
    segments.advance(result.processed);
}
