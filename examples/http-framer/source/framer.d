module framer;

import std.sumtype;

struct MoreData { size_t minimumLength = 1; }

struct FrameError(T) {
    T payload;
    bool recoverable;
}

struct FramerResult(Framer) {
    SumType!(Framer.Frame, Framer.Error, MoreData) data;
    size_t processed; // keeps track of bytes already consumed

    static auto more(size_t minimum, size_t processed) {
        return FramerResult!(Framer)(
            typeof(data)(MoreData(minimum)),
            processed
        );
    }
    static auto result(Framer.Frame frame, size_t processed) {
        return FramerResult!(Framer)(
            typeof(data)(frame),
            processed
        );
    }
    static auto error(Framer.Error error) {
        return FramerResult!(Framer)(
            typeof(data)(error)
        );
    }
}

auto pump(Source, Framer)(ref Source source, ref Framer framer) {
    return PumpSender!(Source, Framer)(&source, &framer);
}

struct PumpSender(Source, Framer) {
    alias Value = Framer.Frame;
    Source* source;
    Framer* framer;
    auto connect(Receiver)(return Receiver receiver) @safe return scope {
        // ensure NRVO
        auto op = PumpOp!(Source, Framer, Receiver)(source, framer, receiver);
        return op;
    }
}

struct PumpOp(Source, Framer, Receiver) {

    import std.traits : ReturnType;
    import concurrency.sender : OpType;

    Source* source;
    Framer* framer;
    Receiver receiver;

    alias Sender = ReturnType!(source.receive);
    alias SourceOp = OpType!(Sender, PumpOpReceiver!(Source, Framer, Receiver));
    SourceOp op;

    @disable
    this(ref return scope typeof(this) rhs);
    @disable
    this(this);

    void start() nothrow @trusted scope {
        import concurrency.sender : emplaceOperationalState;

        op.emplaceOperationalState(source.receive(), PumpOpReceiver!(Source, Framer, Receiver)(&this));
        op.start();
    }

    private void setValue(ref Sender.Value value) nothrow @safe {
        import std.algorithm : move;

        auto result = framer.push(value);
        source.advance(result.processed);
        result.data.match!(
            (MoreData m) {
                // source.request(m.minimumLength);
                // TODO: can we put minimunLength via receiveSome?
                start();
            },
            (Framer.Frame frame) { receiver.setValue(frame.move()); },
            (Framer.Error error) { receiver.setError(new Exception(error.payload)); },
        );
    }

    private void setDone() nothrow @safe {
        // we don't know why this operation got cancelled
        // the question is whether we can recover
        // and if we can't whether we should switch to setting
        // an error instead
        // Or, let all this stuff be done by the upper layer
        // and potentially invalidate the framer, which will
        // lead to errors in the future since the framer can't recover
        receiver.setDone();
    }

    private void setError(Throwable t) nothrow @safe {
        // error means the source (socket or TLS or other middleware)
        // had an error, we might be able to recover from this
        receiver.setError(t);
    }
}

struct PumpOpReceiver(Source, Framer, Receiver) {
    PumpOp!(Source, Framer, Receiver)* op;

    void setValue(ref PumpOp!(Source, Framer, Receiver).Sender.Value value) nothrow @safe {
        op.setValue(value);
    }
    void setDone() nothrow @safe {
        op.setDone();
    }
    void setError(Throwable t) nothrow @safe {
        op.setError(t);
    }

    auto getStopToken() nothrow @safe {
        return op.receiver.getStopToken();
    }
    auto getScheduler() nothrow @safe {
        return op.receiver.getScheduler();
    }
}
