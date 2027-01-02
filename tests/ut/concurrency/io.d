module ut.concurrency.io;

import unit_threaded;
import concurrency.io;
import concurrency.scheduler;
import concurrency;
import concurrency.operations;
import std.typecons : tuple;
import core.time : msecs, seconds;

static if (is(IOContext)) {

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

    auto socket = listenTcp("127.0.0.1", 0);
    auto io = IOContext.construct(16);

    auto result = io.run(
        recvAsync(socket, 1024).then((ref ManagedBuffer buffer) {})
    ).syncWait();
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

@safe
@("schedule.crossThread")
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
@("timer.cancel")
unittest {
    auto io = IOContext.construct(4);
    io.run(ScheduleAfter(5_000.msecs).stopWhen(Schedule()))
        .syncWait().isCancelled.should == true;
}

@safe
@("recv.cancel.pending")
unittest {
    import concurrency.io.socket;

    auto sockets = socketPair();
    auto io = IOContext.construct(4);
    ubyte[8] buffer;
    auto receive = recvAsync(sockets.a, buffer[]);
    io.run(receive.stopWhen(ScheduleAfter(25.msecs)))
        .syncWait().isCancelled.should == true;
}
}
