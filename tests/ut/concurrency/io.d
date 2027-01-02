module ut.concurrency.io;

import unit_threaded;
import concurrency.io;
import concurrency.scheduler;
import concurrency;
import concurrency.operations;
import std.typecons : tuple;
import core.time : msecs, seconds;

version (linux) version = HasIOContext;
else version (Windows) version = HasIOContext;

version (HasIOContext):

@safe
@("Schedule.single")
unittest {
	auto io = IOContext.construct(12);
    io.run(Schedule().then(() => 1))
        .syncWait().value.should == 1;
}

@safe
@("Schedule.double")
unittest {
	auto io = IOContext.construct(12);
    io.run(
        whenAll(
            Schedule().then(() => 1),
            Schedule().then(() => 2)
        )
    ).syncWait().value.should == tuple(1,2);
}

@safe
@("ScheduleAfter.single")
unittest {
    auto io = IOContext.construct(12);
    io.run(ScheduleAfter(1.msecs).then(() => 1))
        .syncWait().value.should == 1;
}

@safe
@("ScheduleAfter.double")
unittest {
    auto io = IOContext.construct(12);
    io.run(
        whenAll(
            ScheduleAfter(1.msecs).then(() => 1),
            ScheduleAfter(1.msecs).then(() => 2)
        )
    ).syncWait().value.should == tuple(1,2);
}

@safe
@("ScheduleAfter.cancel-before-drain")
unittest {
    import concurrency.sender : delay, justFrom;
    shared source = StopSource();
    auto io = IOContext.construct(12);

    io.run(whenAll(
        delay(1.seconds),
        justFrom(() shared => source.stop),
    )).syncWait(source).isCancelled.shouldBeTrue();
}

@safe
@("acceptAsync.connectAsync")
unittest {
    import concurrency.io.socket;
    auto serverSocket = listenTcp("127.0.0.1", 0);
    auto socket = tcpSocket();
    auto port = serverSocket.getPort();
    auto io = IOContext.construct(12);

    auto result = io.run(
        whenAll(
            acceptAsync(serverSocket),
            connectAsync(socket, "127.0.0.1", port),
        )
    ).syncWait().assumeOk;
}

@safe
@("acceptAsync.missing.ioscheduler")
unittest {
    import concurrency.io.socket;
    import concurrency.sender;

    auto socket = Socket();

    acceptAsync(socket)
        .toSenderObject
        .syncWait().value.shouldThrow;
}

@safe
@("buffer.recv.unconnected")
unittest {
    import concurrency.io.socket;
    import concurrency.sender;
    import std.socket;
    import std.exception : ErrnoException;

    auto socket = listenTcp("127.0.0.1", 0);
    auto io = IOContext.construct(16);

    auto result = io.run(
        recvAsync(socket, 1024).then((ref ManagedBuffer buffer) {})
    ).syncWait();
    version (linux)
        result.assumeOk.shouldThrowWithMessage!(ErrnoException)("Read failed (Transport endpoint is not connected)");
    else
        result.isError.should == true;
}

@safe
@("buffer.recv.pair")
unittest {
    import concurrency.io.socket;
    import concurrency.io : ManagedBuffer;

    auto sockets = socketPair();
    auto io = IOContext.construct(16);
    ubyte[] buffer = [1,2,3,4];

    auto result = io.run(
        whenAll(
            recvAsync(sockets.a, 4).then((ref ManagedBuffer b) => b.view.data.dup),
            sendAsync(sockets.b, buffer),
        )
    ).syncWait().value;

    result[0].should == buffer;
}

@safe
@("server.client")
unittest {
    import concurrency.io.socket;
    import concurrency.ioscheduler : Client;
    import concurrency.io : ManagedBuffer;
    import std.socket : socket_t;

    auto serverSocket = listenTcp("127.0.0.1", 0);
    auto socket = tcpSocket();
    auto port = serverSocket.getPort();
    auto io = IOContext.construct(12);

    auto result = io.run(
        whenAll(
            acceptAsync(serverSocket),
            connectAsync(socket, "127.0.0.1", port),
        )
    ).syncWait().assumeOk;
}

@safe
@("acceptAsync.missing.ioscheduler")
unittest {
    import concurrency.io.socket;
    import concurrency.sender;

    auto socket = Socket();

    acceptAsync(socket)
        .toSenderObject
        .syncWait().value.shouldThrow;
}

@safe
@("buffer.ring.recv.unconnected")
unittest {
    import concurrency.io.socket;
    import concurrency.sender;
    import std.socket;
    import std.exception : ErrnoException;

    auto socket = listenTcp("127.0.0.1", 0);
    auto io = IOContext.construct(16);

    io.run(
        recvAsync(socket, 1024).then((ref ManagedBuffer buffer) {})
    ).syncWait().assumeOk.shouldThrowWithMessage!(ErrnoException)("Read failed (Transport endpoint is not connected)");
}

@safe
@("buffer.ring.recv.pair")
unittest {
    import concurrency.io.socket;
    import concurrency.io : ManagedBuffer;

    auto sockets = socketPair();
    auto io = IOContext.construct(16);
    ubyte[] buffer = [1,2,3,4];

    auto result = io.run(
        whenAll(
            recvAsync(sockets.a, 4).then((ref ManagedBuffer b) => b.view.data.dup),
            sendAsync(sockets.b, buffer),
        )
    ).syncWait().value;

    result[0].should == buffer;
}

@safe
@("server.client")
unittest {
    import concurrency.io.socket;
    import concurrency.ioscheduler : Client;
    import concurrency.io : ManagedBuffer;
    import std.socket : socket_t;

    auto fd = listenTcp("127.0.0.1", 0);
    auto socket = tcpSocket();
    auto port = fd.getPort();
    auto io = IOContext.construct(12);

    auto result = io.run(
        whenAll(
            acceptAsync(fd)
                .letValue((ref Client client) {
                    return recvAsync(client.socket);
                })
                .then((ref ManagedBuffer b) {
                    b.view.data.should == [0,1,2,3];
                }),
            connectAsync(socket, "127.0.0.1", port)
                .letValue(() {
                    return sendAsync(socket, [0,1,2,3]);
                })
        )
    ).syncWait().assumeOk;
}

version (Windows) {
    @safe
    @("iocp.schedule.crossThread")
    unittest {
        import concurrency.thread : ThreadSender;
        import std.process : thisThreadID;

        immutable driverThread = thisThreadID;
        auto io = IOContext.construct(4);
        auto result = io.run(
            ThreadSender()
                .then(() @safe shared => thisThreadID != driverThread)
                .letValue((bool onWorker) {
                    immutable startedOnWorker = onWorker;
                    return Schedule().then(() @safe shared => startedOnWorker && thisThreadID == driverThread);
                })
        ).syncWait();
        result.value.should == true;
    }

    @safe
    @("iocp.timer.wheel.deadlines")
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
    @("iocp.timer.cancel")
    unittest {
        auto io = IOContext.construct(4);
        io.run(ScheduleAfter(5_000.msecs).stopWhen(Schedule()))
            .syncWait().isCancelled.should == true;
    }

    @safe
    @("iocp.recv.cancel.pending")
    unittest {
        import concurrency.io.socket;

        auto sockets = socketPair();
        auto io = IOContext.construct(4);
        ubyte[8] buffer;
        auto receive = recvAsync(sockets.a, buffer[]);
        io.run(receive.stopWhen(ScheduleAfter(25.msecs)))
            .syncWait().isCancelled.should == true;

        io.run(nopAsync()).syncWait().value.should == 0;
    }

    @safe
    @("iocp.buffer.outlives.context")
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
    @("iocp.socket.reused.on.same.context")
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
}
