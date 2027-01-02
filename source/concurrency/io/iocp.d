module concurrency.io.iocp;

version (Windows):

import concurrency.io.buffer : ManagedBuffer;
import concurrency.io.socket : Socket;
import concurrency.ioscheduler : Client;
import concurrency.receiver : setValueOrError;
import concurrency.stoptoken : StopCallback;
import concurrency.timingwheels : ListElement, TimingWheels;
import core.atomic : atomicFetchAdd, atomicFetchSub, atomicLoad;
import core.stdc.stdlib : malloc, free;
import core.sys.windows.mswsock : WSAID_ACCEPTEX, WSAID_CONNECTEX;
import core.sys.windows.windows;
import core.sys.windows.winsock2 : WSAIoctl;
import core.thread : ThreadID;
import core.time : Duration, MonoTime, msecs;
import std.process : thisThreadID;
import std.socket : socket_t;
import std.windows.syserror : WindowsException;

pragma(lib, "ws2_32");

private struct WSABuffer(Byte) {
    ULONG len;
    Byte* buf;
}

private struct SRWLock {
    void* storage;
}

// These bindings are missing or version-gated in druntime.
private extern (Windows) {
    alias AcceptEx = BOOL function(SOCKET, SOCKET, void*, DWORD, DWORD, DWORD,
        DWORD*, OVERLAPPED*) nothrow @nogc;
    alias ConnectEx = BOOL function(SOCKET, sockaddr*, int, void*, DWORD,
        DWORD*, OVERLAPPED*) nothrow @nogc;
    BOOL CancelIoEx(HANDLE handle, OVERLAPPED* overlapped) nothrow @nogc;
    int WSARecv(SOCKET socket, WSABuffer!ubyte* buffers, DWORD bufferCount,
        DWORD* bytesReceived, DWORD* flags, OVERLAPPED* overlapped,
        void* completionRoutine) nothrow @nogc;
    int WSASend(SOCKET socket, WSABuffer!(const(ubyte))* buffers, DWORD bufferCount,
        DWORD* bytesSent, DWORD flags, OVERLAPPED* overlapped,
        void* completionRoutine) nothrow @nogc;
    SOCKET WSASocketW(int family, int type, int protocol, void* protocolInfo,
        DWORD group, DWORD flags) nothrow @nogc;
    void AcquireSRWLockExclusive(SRWLock* lock) nothrow @nogc;
    void ReleaseSRWLockExclusive(SRWLock* lock) nothrow @nogc;
}

private enum Packet : ULONG_PTR {
    wakeup,
    stop,
    start,
    socketCompletion
}

// Only the kernel port and outstanding count are shared with producers.
// The handle value is fixed from construction until all requests have drained.
private struct CompletionPort {
    private immutable size_t handleValue;
    private size_t outstanding;

    static shared(CompletionPort) create() @trusted {
        HANDLE handle = CreateIoCompletionPort(INVALID_HANDLE_VALUE, null, 0, 1);
        if (handle is null)
            throw new WindowsException(GetLastError(), "CreateIoCompletionPort");
        return shared CompletionPort(cast(size_t) handle);
    }

    void close() shared @trusted nothrow {
        if (handle !is null)
            CloseHandle(handle);
    }

    HANDLE handle() shared const nothrow @nogc {
        return cast(HANDLE) handleValue;
    }

    DWORD post(ref Request request) shared @system nothrow {
        outstanding.atomicFetchAdd(1);
        if (PostQueuedCompletionStatus(handle, 0, Packet.start, &request.overlapped))
            return 0;
        auto error = GetLastError();
        outstanding.atomicFetchSub(1);
        return error;
    }

    void wake() shared @safe nothrow {
        signal(Packet.wakeup);
    }

    void stop() shared @safe nothrow {
        signal(Packet.stop);
    }

    private void signal(Packet packet) shared @trusted nothrow {
        if (!PostQueuedCompletionStatus(handle, 0, packet, null))
            assert(0, "IOCP signal failed");
    }
}

private enum SO_UPDATE_ACCEPT_CONTEXT = 0x700B;
private enum SO_UPDATE_CONNECT_CONTEXT = 0x7010;

package socket_t createOverlappedTCPSocket() nothrow @nogc {
    enum WSA_FLAG_OVERLAPPED = 1;
    return cast(socket_t) WSASocketW(AF_INET, SOCK_STREAM, IPPROTO_TCP, null, 0, WSA_FLAG_OVERLAPPED);
}

// Winsock can reuse a closed numeric handle. Serialize close and association,
// and track a unique context ID so a reused completion port handle is distinct.
private struct Association {
    socket_t fd;
    ulong contextId;
    Association* next;
}

private shared ulong lastContextId;
private __gshared SRWLock associationLock;
private __gshared Association*[256] associations;

// Windows socket handles are aligned. Use the higher bits for bucketing.
private Association** findAssociation(socket_t fd) nothrow @nogc {
    auto link = &associations[(fd >> 2) % associations.length];
    while (*link !is null && (*link).fd != fd)
        link = &(*link).next;
    return link;
}

private DWORD associate(socket_t fd, HANDLE port, ulong contextId) nothrow @nogc {
    AcquireSRWLockExclusive(&associationLock);
    scope (exit) ReleaseSRWLockExclusive(&associationLock);
    auto link = findAssociation(fd);
    if (*link !is null)
        return (*link).contextId == contextId ? 0 : ERROR_INVALID_PARAMETER;
    auto association = cast(Association*) malloc(Association.sizeof);
    if (association is null)
        return ERROR_OUTOFMEMORY;
    if (CreateIoCompletionPort(cast(HANDLE) fd, port, Packet.socketCompletion, 0) is null) {
        auto error = GetLastError();
        free(association);
        return error;
    }
    *association = Association(fd, contextId);
    *link = association;
    return 0;
}

package DWORD closeOverlappedSocket(socket_t fd) nothrow @nogc {
    AcquireSRWLockExclusive(&associationLock);
    scope (exit) ReleaseSRWLockExclusive(&associationLock);
    if (closesocket(fd) == SOCKET_ERROR)
        return WSAGetLastError();
    auto link = findAssociation(fd);
    if (auto association = *link) {
        *link = association.next;
        free(association);
    }
    return 0;
}

private struct Request {
    // IOCP returns the address of this first member as the request identity.
    OVERLAPPED overlapped;
    Request* prev;
    Request* next;
    socket_t fd;
    WheelTimer* timer;
    bool cancellationRequested;
    void delegate(scope ref IOCPContext) nothrow begin;
    bool delegate() nothrow stopped;
    void delegate(DWORD, DWORD) nothrow complete;
}
static assert(Request.overlapped.offsetof == 0);

private struct TimerData {
    Request* request;
    MonoTime deadline;
}

private alias WheelTimer = ListElement!TimerData;
private enum timerTick = 1.msecs;
private enum unitsPerTick = timerTick.total!"hnsecs";

/// Windows TCP and timer context. Drive it on the thread that constructed it,
/// with one run at a time.
/// Sockets used for overlapped I/O stay associated with this context until closed.
/// Use the library's socket ownership or close APIs to release associated sockets.
/// The context must exclusively receive overlapped completions for those sockets.
struct IOCPContext {
    private shared CompletionPort port;
    private ulong contextId;
    private ThreadID driverThread;
    private Request* io;
    private Request* timers;
    private TimingWheels!TimerData timerWheel;
    private MonoTime timerEpoch;
    private ulong timerEpochTime;
    private ulong nextTimerCheck;
    private bool running;

    @disable this(this);
    @disable this(ref return scope typeof(this) rhs);

    // The size parameter is accepted for compatibility with IOContext on Linux.
    // Windows uses an OS-managed completion queue.
    static IOCPContext construct(uint size) @safe {
        auto context = IOCPContext(CompletionPort.create(), lastContextId.atomicFetchAdd(1) + 1, thisThreadID);
        // The wheel requires a positive clock origin. Its clock is relative to MonoTime.
        context.timerWheel.initialize(1);
        return context;
    }

    ~this() @safe nothrow {
        assert(!running && port.outstanding.atomicLoad == 0);
        port.close();
    }

    auto run(Sender)(Sender sender) @safe nothrow {
        return RunSender!Sender(&this, sender);
    }

    private void driveFromSender() @trusted {
        drive();
    }

    private void drive() @system {
        running = true;
        scope (exit) running = false;

        bool stopping;
        while (!stopping || port.outstanding.atomicLoad != 0) {
            expireTimers();

            DWORD bytes;
            ULONG_PTR key;
            OVERLAPPED* overlapped;
            BOOL ok = GetQueuedCompletionStatus(port.handle, &bytes, &key, &overlapped, waitTimeout());
            DWORD error = ok ? 0 : GetLastError();
            if (overlapped !is null) {
                auto request = cast(Request*) overlapped;
                if (key == Packet.start) {
                    if (stopping)
                        finish(request, 0, ERROR_OPERATION_ABORTED);
                    else
                        request.begin(this);
                } else {
                    assert(key == Packet.socketCompletion);
                    unlink(io, request);
                    finish(request, bytes, error);
                }
            } else if (ok) {
                assert(key == Packet.wakeup || key == Packet.stop);
                stopping = stopping || key == Packet.stop;
                cancelStopped(stopping);
            } else if (error != WAIT_TIMEOUT) {
                if (port.outstanding.atomicLoad != 0)
                    assert(0, "IOCP failed with outstanding operations");
                throw new WindowsException(error, "GetQueuedCompletionStatus");
            }
        }
    }

    private void cancelStopped(bool all) nothrow {
        for (auto request = io; request !is null; request = request.next) {
            if (!request.cancellationRequested && (all || request.stopped())) {
                request.cancellationRequested = true;
                // The packet can already be queued. It still owns the request.
                CancelIoEx(cast(HANDLE) request.fd, &request.overlapped);
            }
        }

        for (auto request = timers; request !is null;) {
            auto next = request.next;
            if (all || request.stopped()) {
                auto removed = timerWheel.cancel(request.timer);
                assert(removed);
                nextTimerCheck = 0;
                unlink(timers, request);
                finish(request, 0, ERROR_OPERATION_ABORTED);
            }
            request = next;
        }
    }

    private void expireTimers() nothrow {
        if (timers is null)
            return;

        auto now = MonoTime.currTime;
        auto wheelNow = nowOnWheel(now);
        while (timers !is null) {
            auto checkTime = timerCheckTime();
            if (wheelNow < checkTime)
                return;

            // Advance one due slot or cascade at a time to keep overdue timers
            // from different slots in tick order.
            auto ticks = (checkTime - timerWheel.currStdTime(timerTick)) / unitsPerTick;
            WheelTimer* expired;
            timerWheel.advance(ticks, expired);
            nextTimerCheck = 0;
            while (expired !is null) {
                auto next = expired.next;
                auto request = expired.userdata.request;
                if (expired.userdata.deadline <= now) {
                    unlink(timers, request);
                    finish(request, 0, 0);
                } else {
                    // MonoTime can be finer than Duration's 100 ns units.
                    scheduleTimer(expired);
                }
                expired = next;
            }
        }
    }

    private DWORD waitTimeout() nothrow {
        if (timers is null)
            return INFINITE;

        auto now = nowOnWheel(MonoTime.currTime);
        auto checkTime = timerCheckTime();
        if (now >= checkTime)
            return 0;
        return cast(DWORD) ((checkTime - now - 1) / unitsPerTick + 1);
    }

    private ulong nowOnWheel(MonoTime time) nothrow {
        return timerEpochTime + cast(ulong) (time - timerEpoch).total!"hnsecs";
    }

    private ulong timerCheckTime() nothrow {
        if (nextTimerCheck == 0) {
            auto wheelTime = timerWheel.currStdTime(timerTick);
            auto untilCheck = timerWheel.timeUntilNextEvent(timerTick, wheelTime).get;
            nextTimerCheck = wheelTime + untilCheck.total!"hnsecs";
        }
        return nextTimerCheck;
    }

    // Start packets run on the driver thread, which owns the timer wheel and lists.
    private void addTimer(Request* request, WheelTimer* timer) nothrow {
        auto now = MonoTime.currTime;
        if (timer.userdata.deadline <= now) {
            finish(request, 0, 0);
            return;
        }

        if (timers is null) {
            // Idle time does not advance an empty wheel.
            timerEpoch = now;
            timerEpochTime = timerWheel.currStdTime(timerTick);
        }
        request.timer = timer;
        link(timers, request);
        scheduleTimer(timer);
    }

    private void scheduleTimer(WheelTimer* timer) nothrow {
        auto remaining = nowOnWheel(timer.userdata.deadline) - timerWheel.currStdTime(timerTick);
        auto ticks = remaining == 0 ? 1 : (remaining - 1) / unitsPerTick + 1;
        auto scheduled = timerWheel.schedule(timer, ticks);
        assert(scheduled);
        nextTimerCheck = 0;
    }

    private static void link(ref Request* head, Request* request) nothrow {
        request.prev = null;
        request.next = head;
        if (head !is null)
            head.prev = request;
        head = request;
    }

    private static void unlink(ref Request* head, Request* request) nothrow {
        if (request.prev is null)
            head = request.next;
        else
            request.prev.next = request.next;
        if (request.next !is null)
            request.next.prev = request.prev;
        request.next = request.prev = null;
    }

    private void submitSocket(Operation)(ref Request request, ref Operation operation) nothrow {
        auto error = associate(operation.fd, port.handle, contextId);
        if (error == 0) {
            error = operation.submit(request.overlapped);
            if (error == 0 || error == ERROR_IO_PENDING) {
                request.fd = operation.fd;
                link(io, &request);
                return;
            }
        }
        finish(&request, 0, error);
    }

    private void finish(Request* request, DWORD bytes, DWORD error) nothrow {
        port.outstanding.atomicFetchSub(1);
        request.complete(bytes, error);
    }
}

private struct RunSender(Sender) {
    alias Value = Sender.Value;
    IOCPContext* context;
    Sender sender;

    auto connect(Receiver)(return Receiver receiver) @safe return scope {
        auto op = RunOp!(Sender, Receiver)(context, sender, receiver);
        return op;
    }
}

private struct RunOp(Sender, Receiver) {
    import concurrency : JustFromSender;
    import concurrency.operations.dofinally : DoFinallySender, doFinally;
    import concurrency.operations.whenall : WhenAllSender, whenAll;
    import concurrency.operations.withioscheduler : WithIOSchedulerSender, withIOScheduler;
    import concurrency.operations.withscheduler : WithSchedulerSender, withScheduler;
    import concurrency.sender : OpType;

    alias Scheduled = WithIOSchedulerSender!(WithSchedulerSender!(Sender, IOCPScheduler), IOCPScheduler);
    alias Work = DoFinallySender!(Scheduled, void delegate() @safe nothrow shared);
    alias Drive = JustFromSender!(void delegate() @trusted);
    alias Op = OpType!(WhenAllSender!(Work, Drive), Receiver);

    IOCPContext* context;
    Op op;

    @disable this(this);
    @disable this(ref return scope typeof(this) rhs);

    this(IOCPContext* context, Sender sender, return Receiver receiver) @safe return scope {
        this.context = context;
        auto port = &context.port;
        IOCPScheduler scheduler;
        scheduler.port = port;
        op = whenAll(
            sender.withScheduler(scheduler).withIOScheduler(scheduler).doFinally(&port.stop),
            // WhenAll starts Drive inline on the context's driver thread.
            Drive(&context.driveFromSender),
        ).connect(receiver);
    }

    void start() @safe nothrow {
        assert(context.driverThread == thisThreadID, "IOCPContext must run on its constructing thread");
        assert(!context.running, "IOCPContext already has a driver");
        op.start();
    }
}

struct IOCPScheduler {
    private shared CompletionPort* port;

    this(shared IOCPContext* context) @safe nothrow @nogc {
        if (context !is null)
            port = &context.port;
    }

    auto schedule() @safe nothrow @nogc {
        return scheduleAfter(Duration.zero);
    }

    auto scheduleAfter(Duration duration) @safe nothrow @nogc {
        return TimerSender(port, duration);
    }

    auto recv(socket_t fd, uint len = 0) @safe nothrow @nogc {
        return ManagedReceiveSender(port, fd, len);
    }

    auto recv(socket_t fd, ubyte[] buffer, long offset = 0) @safe nothrow @nogc {
        return read(fd, buffer, offset);
    }

    auto read(socket_t fd, ubyte[] buffer, long offset = 0) @safe nothrow @nogc {
        return ReceiveSender(port, fd, buffer, offset);
    }

    auto send(socket_t fd, const(ubyte)[] buffer) @safe nothrow @nogc {
        return write(fd, buffer, 0);
    }

    auto write(socket_t fd, const(ubyte)[] buffer, long offset = 0) @safe nothrow @nogc {
        return SendSender(port, fd, buffer, offset);
    }

    auto accept(socket_t fd) @safe nothrow @nogc {
        return AcceptSender(port, fd);
    }

    auto connect(socket_t fd, string address, ushort port) @safe nothrow @nogc {
        return ConnectSender(this.port, fd, address, port);
    }

    auto close(socket_t fd) @safe nothrow @nogc {
        return CloseSender(port, fd);
    }

    auto nop() @safe nothrow @nogc {
        return NopSender(port);
    }
}

private struct RequestResult {
    DWORD bytes;
    DWORD error;
    bool cancelled;

    bool reportFailure(Receiver)(ref Receiver receiver, string message) const nothrow {
        if (cancelled) {
            receiver.setDone();
            return true;
        }
        if (error != 0) {
            receiver.setError(new WindowsException(error, message));
            return true;
        }
        return false;
    }
}

private struct CancellableRequest(Operation, Receiver) {
    shared CompletionPort* port;
    Operation operation;
    Receiver receiver;
    Request request;
    shared StopCallback callback;

    @disable this(this);
    @disable this(ref return scope typeof(this) rhs);

    void start() @trusted nothrow scope {
        // The driver borrows this operation until its terminal completion.
        request.begin = &begin;
        request.stopped = &stopped;
        request.complete = &complete;
        static if (__traits(hasMember, Operation, "prepare"))
            operation.prepare(request);

        auto error = port.post(request);
        if (error != 0)
            receiver.setError(new WindowsException(error, "PostQueuedCompletionStatus"));
    }

    private bool stopped() nothrow {
        return receiver.getStopToken().isStopRequested;
    }

    private void begin(scope ref IOCPContext context) nothrow {
        auto token = receiver.getStopToken();
        callback.register(token, &port.wake);
        if (stopped())
            context.finish(&request, 0, ERROR_OPERATION_ABORTED);
        else
            operation.begin(context, request);
    }

    private void complete(DWORD bytes, DWORD error) nothrow {
        callback.dispose();
        const cancelled = error == ERROR_OPERATION_ABORTED || stopped() || request.cancellationRequested;
        operation.complete(receiver, RequestResult(bytes, error, cancelled));
    }
}

private struct TimerSender {
    alias Value = void;
    shared CompletionPort* completionPort;
    Duration duration;

    auto connect(Receiver)(return Receiver receiver) @safe return scope {
        auto op = CancellableRequest!(TimerOperation, Receiver)(completionPort, TimerOperation(duration), receiver);
        return op;
    }
}

private struct TimerOperation {
    Duration duration;
    WheelTimer timer;

    // Capture the deadline before the start packet waits in the port queue.
    void prepare(ref Request request) nothrow {
        auto deadline = MonoTime.currTime + (duration > Duration.zero ? duration : Duration.zero);
        timer.userdata = TimerData(&request, deadline);
    }

    void begin(scope ref IOCPContext context, ref Request request) nothrow {
        context.addTimer(&request, &timer);
    }

    void complete(Receiver)(ref Receiver receiver, RequestResult result) nothrow {
        if (!result.reportFailure(receiver, "IOCP Kind.timer"))
            receiver.setValueOrError();
    }
}

private struct NopSender {
    alias Value = int;
    shared CompletionPort* completionPort;

    auto connect(Receiver)(return Receiver receiver) @safe return scope {
        auto op = CancellableRequest!(NopOperation, Receiver)(completionPort, NopOperation(), receiver);
        return op;
    }
}

private struct NopOperation {
    void begin(scope ref IOCPContext context, ref Request request) nothrow {
        context.finish(&request, 0, 0);
    }

    void complete(Receiver)(ref Receiver receiver, RequestResult result) nothrow {
        if (!result.reportFailure(receiver, "IOCP Kind.nop"))
            receiver.setValueOrError(0);
    }
}

private struct CloseSender {
    alias Value = void;
    shared CompletionPort* completionPort;
    socket_t fd;

    auto connect(Receiver)(return Receiver receiver) @safe return scope {
        auto op = CancellableRequest!(CloseOperation, Receiver)(completionPort, CloseOperation(fd), receiver);
        return op;
    }
}

private struct CloseOperation {
    socket_t fd;

    void begin(scope ref IOCPContext context, ref Request request) nothrow {
        context.finish(&request, 0, closeOverlappedSocket(fd));
    }

    void complete(Receiver)(ref Receiver receiver, RequestResult result) nothrow {
        if (!result.reportFailure(receiver, "IOCP Kind.close"))
            receiver.setValueOrError();
    }
}

private struct ReceiveSender {
    alias Value = ubyte[];
    shared CompletionPort* completionPort;
    socket_t fd;
    ubyte[] buffer;
    long offset;

    auto connect(Receiver)(return Receiver receiver) @safe return scope {
        auto op = CancellableRequest!(ReceiveOperation, Receiver)(
            completionPort, ReceiveOperation(fd, buffer, offset), receiver);
        return op;
    }
}

private struct ReceiveOperation {
    socket_t fd;
    ubyte[] buffer;
    long offset;
    OverlappedReceive receive;

    void begin(scope ref IOCPContext context, ref Request request) nothrow {
        if (offset != 0)
            context.finish(&request, 0, ERROR_INVALID_PARAMETER);
        else if (buffer.length == 0)
            context.finish(&request, 0, ERROR_OPERATION_ABORTED);
        else
            context.submitSocket(request, this);
    }

    DWORD submit(ref OVERLAPPED overlapped) nothrow {
        return receive.submit(fd, buffer, overlapped);
    }

    void complete(Receiver)(ref Receiver receiver, RequestResult result) nothrow {
        if (result.reportFailure(receiver, "IOCP Kind.recv"))
            return;
        if (result.bytes == 0)
            receiver.setDone();
        else
            receiver.setValueOrError(buffer[0 .. result.bytes]);
    }
}

private struct ManagedReceiveSender {
    alias Value = ManagedBuffer;
    shared CompletionPort* completionPort;
    socket_t fd;
    uint length;

    auto connect(Receiver)(return Receiver receiver) @safe return scope {
        auto op = CancellableRequest!(ManagedReceiveOperation, Receiver)(
            completionPort, ManagedReceiveOperation(fd, length), receiver);
        return op;
    }
}

private enum ManagedBuffer.Release emptyRelease = delegate (scope ubyte[]) shared @safe nothrow @nogc {};

private struct ManagedReceiveOperation {
    socket_t fd;
    uint length;
    OverlappedReceive receive;
    ubyte[] buffer;

    void begin(scope ref IOCPContext context, ref Request request) nothrow {
        context.submitSocket(request, this);
    }

    DWORD submit(ref OVERLAPPED overlapped) nothrow {
        enum uint bufferSize = 4096;
        buffer = new ubyte[length == 0 || length > bufferSize ? bufferSize : length];
        return receive.submit(fd, buffer, overlapped);
    }

    void complete(Receiver)(ref Receiver receiver, RequestResult result) nothrow {
        if (result.reportFailure(receiver, "IOCP Kind.managedRecv"))
            return;
        if (result.bytes == 0) {
            receiver.setDone();
            return;
        }

        // Each receive owns its GC-backed slice, which can outlive the context.
        auto managed = ManagedBuffer.adopt(emptyRelease, buffer, result.bytes);
        receiver.setValueOrError(managed);
    }
}

private struct OverlappedReceive {
    WSABuffer!ubyte wsabuf;
    DWORD flags;

    DWORD submit(socket_t fd, ubyte[] buffer, ref OVERLAPPED overlapped) nothrow {
        wsabuf = describeBuffer(buffer);
        return WSARecv(fd, &wsabuf, 1, null, &flags, &overlapped, null) == SOCKET_ERROR
            ? WSAGetLastError() : 0;
    }
}

private WSABuffer!Byte describeBuffer(Byte)(return scope Byte[] buffer) @safe nothrow {
    auto length = buffer.length > int.max ? int.max : buffer.length;
    return WSABuffer!Byte(cast(ULONG) length, &buffer[0]);
}

private struct SendSender {
    alias Value = int;
    shared CompletionPort* completionPort;
    socket_t fd;
    const(ubyte)[] buffer;
    long offset;

    auto connect(Receiver)(return Receiver receiver) @safe return scope {
        auto op = CancellableRequest!(SendOperation, Receiver)(
            completionPort, SendOperation(fd, buffer, offset), receiver);
        return op;
    }
}

private struct SendOperation {
    socket_t fd;
    const(ubyte)[] buffer;
    long offset;
    WSABuffer!(const(ubyte)) wsabuf;

    void begin(scope ref IOCPContext context, ref Request request) nothrow {
        if (offset != 0)
            context.finish(&request, 0, ERROR_INVALID_PARAMETER);
        else if (buffer.length == 0)
            context.finish(&request, 0, ERROR_OPERATION_ABORTED);
        else
            context.submitSocket(request, this);
    }

    DWORD submit(ref OVERLAPPED overlapped) nothrow {
        wsabuf = describeBuffer(buffer);
        return WSASend(fd, &wsabuf, 1, null, 0, &overlapped, null) == SOCKET_ERROR
            ? WSAGetLastError() : 0;
    }

    void complete(Receiver)(ref Receiver receiver, RequestResult result) nothrow {
        if (!result.reportFailure(receiver, "IOCP Kind.send"))
            receiver.setValueOrError(cast(int) result.bytes);
    }
}

private struct AcceptSender {
    alias Value = Client;
    shared CompletionPort* completionPort;
    socket_t fd;

    auto connect(Receiver)(return Receiver receiver) @safe return scope {
        auto op = CancellableRequest!(AcceptOperation, Receiver)(completionPort, AcceptOperation(fd), receiver);
        return op;
    }
}

private struct AcceptOperation {
    enum addressLength = sockaddr_in.sizeof + 16;
    socket_t fd;
    ubyte[2 * addressLength] addresses;
    socket_t accepted;

    void begin(scope ref IOCPContext context, ref Request request) nothrow {
        context.submitSocket(request, this);
    }

    DWORD submit(ref OVERLAPPED overlapped) nothrow {
        AcceptEx acceptEx;
        auto error = getExtension(fd, WSAID_ACCEPTEX, acceptEx);
        if (error != 0)
            return error;
        accepted = createOverlappedTCPSocket();
        if (accepted == INVALID_SOCKET)
            return WSAGetLastError();

        DWORD bytes;
        return acceptEx(fd, accepted, addresses.ptr, 0, addressLength, addressLength,
            &bytes, &overlapped) ? 0 : WSAGetLastError();
    }

    void complete(Receiver)(ref Receiver receiver, RequestResult result) nothrow {
        Client client;
        if (result.error == 0 && !result.cancelled) {
            if (setsockopt(accepted, SOL_SOCKET, SO_UPDATE_ACCEPT_CONTEXT, &fd, fd.sizeof) == SOCKET_ERROR)
                result.error = WSAGetLastError();

            client.addrlen = client.addr.sizeof;
            if (result.error == 0 && getpeername(accepted, &client.addr, &client.addrlen) == SOCKET_ERROR)
                result.error = WSAGetLastError();

            if (result.error == 0) {
                client.socket = Socket(accepted);
                accepted = socket_t.init;
            }
        }
        if (accepted != INVALID_SOCKET)
            closesocket(accepted);

        if (!result.reportFailure(receiver, "IOCP Kind.accept"))
            receiver.setValueOrError(client);
    }
}

private struct ConnectSender {
    alias Value = void;
    shared CompletionPort* completionPort;
    socket_t fd;
    string address;
    ushort port;

    auto connect(Receiver)(return Receiver receiver) @safe return scope {
        auto op = CancellableRequest!(ConnectOperation, Receiver)(
            completionPort, ConnectOperation(fd, address, port), receiver);
        return op;
    }
}

private struct ConnectOperation {
    socket_t fd;
    string address;
    ushort port;
    sockaddr_in target;

    void begin(scope ref IOCPContext context, ref Request request) nothrow {
        context.submitSocket(request, this);
    }

    DWORD submit(ref OVERLAPPED overlapped) nothrow {
        import std.string : toStringz;

        ConnectEx connectEx;
        auto error = getExtension(fd, WSAID_CONNECTEX, connectEx);
        if (error != 0)
            return error;
        target.sin_family = AF_INET;
        target.sin_port = htons(port);
        target.sin_addr.s_addr = inet_addr(address.toStringz);
        if (target.sin_addr.s_addr == INADDR_NONE)
            return WSAEINVAL;

        sockaddr_in local;
        int localLength = local.sizeof;
        if (getsockname(fd, cast(sockaddr*) &local, &localLength) == SOCKET_ERROR) {
            local.sin_family = AF_INET;
            local.sin_addr.s_addr = INADDR_ANY;
            if (bind(fd, cast(sockaddr*) &local, local.sizeof) == SOCKET_ERROR)
                return WSAGetLastError();
        }
        return connectEx(fd, cast(sockaddr*) &target, target.sizeof, null, 0, null,
            &overlapped) ? 0 : WSAGetLastError();
    }

    void complete(Receiver)(ref Receiver receiver, RequestResult result) nothrow {
        if (result.error == 0 && setsockopt(fd, SOL_SOCKET, SO_UPDATE_CONNECT_CONTEXT, null, 0) == SOCKET_ERROR)
            result.error = WSAGetLastError();

        if (!result.reportFailure(receiver, "IOCP Kind.connect"))
            receiver.setValueOrError();
    }
}

private DWORD getExtension(F)(socket_t fd, GUID guid, out F functionPointer) nothrow {
    enum SIO_GET_EXTENSION_FUNCTION_POINTER = 0xC8000006;
    DWORD bytes;
    if (WSAIoctl(fd, SIO_GET_EXTENSION_FUNCTION_POINTER, &guid, GUID.sizeof,
            &functionPointer, F.sizeof, &bytes, null, null) == SOCKET_ERROR)
        return WSAGetLastError();
    return 0;
}
