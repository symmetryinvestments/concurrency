module ut.concurrency.iocp;

version (Windows):

import unit_threaded;
import concurrency;
import concurrency.io;
import concurrency.operations;
import concurrency.scheduler;
import core.time : msecs;

@safe
@("timer.wheel.deadlines")
unittest {
    import core.time : MonoTime;

    auto io = IOContext.construct(4);
    immutable start = MonoTime.currTime;
    auto elapsed = io.run(whenAll(
        ScheduleAfter(4.msecs).then(() @safe shared => MonoTime.currTime - start),
        ScheduleAfter(300.msecs).then(() @safe shared => MonoTime.currTime - start),
    )).syncWait().value;
    assert(elapsed[0] >= 4.msecs);
    assert(elapsed[1] >= 300.msecs);
    assert(elapsed[0] <= elapsed[1]);

    io.run(ScheduleAfter(1.msecs)).syncWait().assumeOk;
}

@safe
@("buffer.outlives.context")
unittest {
    import concurrency.io.socket;
    import std.algorithm : move;

    ManagedBuffer[] retained;
    {
        auto sockets = socketPair();
        auto io = IOContext.construct(4);
        auto result = io.run(whenAll(
            recvAsync(sockets.a, 1).then((scope ref ManagedBuffer buffer) @trusted => [buffer.move]),
            sendAsync(sockets.b, [42]),
        )).syncWait().value;
        retained = result[0];
    }
    retained[0].view.data.should == [42];
    retained[0].releaseNow();
}

@safe
@("socket.reused.on.same.context")
unittest {
    import concurrency.io.socket;

    auto sockets = socketPair();
    auto io = IOContext.construct(4);
    ubyte[1] buffer;
    foreach (ubyte value; 1 .. 3) {
        auto result = io.run(whenAll(
            recvAsync(sockets.a, buffer[]),
            sendAsync(sockets.b, [value]),
        )).syncWait().value;
        result[0].should == [value];
        result[1].should == 1;
    }
}
