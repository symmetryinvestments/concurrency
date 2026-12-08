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
import core.time : Duration, MonoTime, msecs;
import std.socket : socket_t;
import std.windows.syserror : WindowsException;

pragma(lib, "ws2_32");

private struct WSABuffer {
    ULONG len;
    char* buf;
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
    int WSARecv(SOCKET socket, WSABuffer* buffers, DWORD bufferCount,
        DWORD* bytesReceived, DWORD* flags, OVERLAPPED* overlapped,
        void* completionRoutine) nothrow @nogc;
    int WSASend(SOCKET socket, WSABuffer* buffers, DWORD bufferCount,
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
    auto link = &associations[(cast(size_t) fd >> 2) % associations.length];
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
    void delegate() nothrow begin;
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
    private HANDLE port;
    private ulong contextId;
    private DWORD driverThread;
    private Request* io;
    private Request* timers;
    private TimingWheels!TimerData timerWheel;
    private MonoTime timerEpoch;
    private ulong timerEpochTime;
    private ulong nextTimerCheck;
    private shared size_t outstanding;
    private bool running;

    @disable this(this);
    @disable this(ref return scope typeof(this) rhs);

    // The size parameter is accepted for compatibility with IOContext on Linux.
    // Windows uses an OS-managed completion queue.
    static IOCPContext construct(uint size) @trusted {
        auto port = CreateIoCompletionPort(INVALID_HANDLE_VALUE, null, 0, 1);
        if (port is null)
            throw new WindowsException(GetLastError(), "CreateIoCompletionPort");
        auto context = IOCPContext(port, lastContextId.atomicFetchAdd(1) + 1, GetCurrentThreadId());
        // The wheel requires a positive clock origin. Its clock is relative to MonoTime.
        context.timerWheel.initialize(1);
        return context;
    }

    ~this() @trusted nothrow {
        assert(!running && outstanding.atomicLoad == 0);
        if (port !is null)
            CloseHandle(port);
    }

    auto run(Sender)(Sender sender) @safe nothrow {
        return RunSender!Sender(&this, sender);
    }

    private DWORD post(ref Request request) shared @trusted nothrow {
        outstanding.atomicFetchAdd(1);
        if (PostQueuedCompletionStatus((cast() this).port, 0, Packet.start, &request.overlapped))
            return 0;
        auto error = GetLastError();
        outstanding.atomicFetchSub(1);
        return error;
    }

    private void signal(Packet packet) shared @trusted nothrow {
        if (!PostQueuedCompletionStatus((cast() this).port, 0, packet, null))
            assert(0, "IOCP signal failed");
    }

    private void drive() @system {
        running = true;
        scope (exit) running = false;

        bool stopping;
        while (!stopping || outstanding.atomicLoad != 0) {
            expireTimers();

            DWORD bytes;
            ULONG_PTR key;
            OVERLAPPED* overlapped;
            BOOL ok = GetQueuedCompletionStatus(port, &bytes, &key, &overlapped, waitTimeout());
            DWORD error = ok ? 0 : GetLastError();
            if (overlapped !is null) {
                auto request = cast(Request*) overlapped;
                if (key == Packet.start) {
                    if (stopping)
                        finish(request, 0, ERROR_OPERATION_ABORTED);
                    else
                        request.begin();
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
                if (outstanding.atomicLoad != 0)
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

    private void finish(Request* request, DWORD bytes, DWORD error) nothrow {
        outstanding.atomicFetchSub(1);
        request.complete(bytes, error);
    }
}

private struct RunSender(Sender) {
    alias Value = Sender.Value;
    IOCPContext* context;
    Sender sender;

    auto connect(Receiver)(return Receiver receiver) @trusted return scope {
        auto op = RunOp!(Sender, Receiver)(context, sender, receiver);
        return op;
    }
}

private struct RunOp(Sender, Receiver) {
    import concurrency : justFrom, JustFromSender;
    import concurrency.operations.dofinally : DoFinallySender, doFinally;
    import concurrency.operations.whenall : WhenAllSender, whenAll;
    import concurrency.operations.withioscheduler : WithIOSchedulerSender, withIOScheduler;
    import concurrency.operations.withscheduler : WithSchedulerSender, withScheduler;
    import concurrency.sender : OpType;

    alias Scheduled = WithIOSchedulerSender!(WithSchedulerSender!(Sender, IOCPScheduler), IOCPScheduler);
    alias Work = DoFinallySender!(Scheduled, void delegate() @safe nothrow shared);
    alias Drive = JustFromSender!(void delegate() @trusted shared);
    alias Op = OpType!(WhenAllSender!(Work, Drive), Receiver);

    IOCPContext* context;
    Op op;

    @disable this(this);
    @disable this(ref return scope typeof(this) rhs);

    this(IOCPContext* context, Sender sender, return Receiver receiver) @trusted return scope {
        this.context = context;
        auto sharedContext = cast(shared) context;
        auto scheduler = IOCPScheduler(sharedContext);
        op = whenAll(
            sender.withScheduler(scheduler).withIOScheduler(scheduler).doFinally(() @safe nothrow shared {
                sharedContext.signal(Packet.stop);
            }),
            justFrom(&(cast(shared) this).drive),
        ).connect(receiver);
    }

    private void drive() @trusted shared {
        auto self = cast(RunOp*) &this;
        self.context.drive();
    }

    void start() @trusted nothrow {
        assert(context.driverThread == GetCurrentThreadId(), "IOCPContext must run on its constructing thread");
        assert(!context.running, "IOCPContext already has a driver");
        op.start();
    }
}

struct IOCPScheduler {
    private shared IOCPContext* context;

    auto schedule() @safe nothrow @nogc {
        return scheduleAfter(Duration.zero);
    }

    auto scheduleAfter(Duration duration) @safe nothrow @nogc {
        return RequestSender!(Kind.timer)(context, socket_t.init, duration);
    }

    auto recv(socket_t fd, uint len = 0) @safe nothrow @nogc {
        return RequestSender!(Kind.managedRecv)(context, fd, len);
    }

    auto recv(socket_t fd, ubyte[] buffer, long offset = 0) @safe nothrow @nogc {
        return read(fd, buffer, offset);
    }

    auto read(socket_t fd, ubyte[] buffer, long offset = 0) @safe nothrow @nogc {
        return RequestSender!(Kind.recv)(context, fd, buffer, offset);
    }

    auto send(socket_t fd, const(ubyte)[] buffer) @safe nothrow @nogc {
        return write(fd, buffer, 0);
    }

    auto write(socket_t fd, const(ubyte)[] buffer, long offset = 0) @safe nothrow @nogc {
        return RequestSender!(Kind.send)(context, fd, buffer, offset);
    }

    auto accept(socket_t fd) @safe nothrow @nogc {
        return RequestSender!(Kind.accept)(context, fd);
    }

    auto connect(socket_t fd, string address, ushort port) @safe nothrow @nogc {
        return RequestSender!(Kind.connect)(context, fd, address, port);
    }

    auto close(socket_t fd) @safe nothrow @nogc {
        return RequestSender!(Kind.close)(context, fd);
    }

    auto nop() @safe nothrow @nogc {
        return RequestSender!(Kind.nop)(context);
    }
}

private enum Kind { timer, nop, recv, managedRecv, send, accept, connect, close }

private struct RequestSender(Kind kind) {
    static if (kind == Kind.recv) {
        alias Value = ubyte[];
    } else static if (kind == Kind.managedRecv) {
        alias Value = ManagedBuffer;
    } else static if (kind == Kind.send || kind == Kind.nop) {
        alias Value = int;
    } else static if (kind == Kind.accept) {
        alias Value = Client;
    } else {
        alias Value = void;
    }

    shared IOCPContext* context;
    socket_t fd;
    static if (kind == Kind.timer) {
        Duration duration;
    } else static if (kind == Kind.recv) {
        ubyte[] buffer;
        long offset;
    } else static if (kind == Kind.managedRecv) {
        uint length;
    } else static if (kind == Kind.send) {
        const(ubyte)[] buffer;
        long offset;
    } else static if (kind == Kind.connect) {
        string address;
        ushort port;
    }

    auto connect(Receiver)(return Receiver receiver) @trusted return scope {
        auto op = RequestOp!(kind, Receiver)(this, receiver);
        return op;
    }
}

private struct RequestOp(Kind kind, Receiver) {
    RequestSender!kind sender;
    Receiver receiver;
    Request request;
    shared StopCallback callback;

    static if (kind == Kind.timer) {
        WheelTimer timer;
    }
    static if (kind == Kind.recv || kind == Kind.managedRecv || kind == Kind.send) {
        WSABuffer wsabuf;
    }
    static if (kind == Kind.recv || kind == Kind.managedRecv) {
        DWORD flags;
    }
    static if (kind == Kind.managedRecv) {
        ubyte[] received;
    }
    static if (kind == Kind.accept) {
        enum addressLength = sockaddr_in.sizeof + 16;
        ubyte[2 * addressLength] addresses;
        socket_t accepted = cast(socket_t) INVALID_SOCKET;
    }
    static if (kind == Kind.connect) {
        sockaddr_in target;
    }

    @disable this(this);
    @disable this(ref return scope typeof(this) rhs);

    void start() @trusted nothrow scope {
        request.fd = sender.fd;
        request.begin = &begin;
        request.stopped = &stopped;
        request.complete = &complete;
        static if (kind == Kind.timer) {
            auto deadline = MonoTime.currTime + (sender.duration > Duration.zero ? sender.duration : Duration.zero);
            timer.userdata = TimerData(&request, deadline);
        }
        auto error = sender.context.post(request);
        if (error != 0)
            receiver.setError(new WindowsException(error, "PostQueuedCompletionStatus"));
    }

    private bool stopped() nothrow {
        return receiver.getStopToken().isStopRequested;
    }

    private void wakeup() @trusted shared nothrow {
        sender.context.signal(Packet.wakeup);
    }

    private void begin() nothrow {
        auto context = cast(IOCPContext*) sender.context;
        auto token = receiver.getStopToken();
        callback.register(token, &(cast(shared) this).wakeup);
        if (stopped()) {
            context.finish(&request, 0, ERROR_OPERATION_ABORTED);
            return;
        }

        static if (kind == Kind.timer) {
            context.addTimer(&request, &timer);
        } else static if (kind == Kind.nop) {
            context.finish(&request, 0, 0);
        } else static if (kind == Kind.close) {
            context.finish(&request, 0, closeOverlappedSocket(sender.fd));
        } else {
            static if (kind == Kind.recv || kind == Kind.send) {
                if (sender.offset != 0) {
                    context.finish(&request, 0, ERROR_INVALID_PARAMETER);
                    return;
                }
                if (sender.buffer.length == 0) {
                    context.finish(&request, 0, ERROR_OPERATION_ABORTED);
                    return;
                }
            }
            auto error = associate(sender.fd, context.port, context.contextId);
            if (error != 0) {
                context.finish(&request, 0, error);
                return;
            }
            error = submit();
            if (error == 0 || error == ERROR_IO_PENDING)
                context.link(context.io, &request);
            else
                context.finish(&request, 0, error);
        }
    }

    static if (kind == Kind.recv || kind == Kind.managedRecv || kind == Kind.send ||
               kind == Kind.accept || kind == Kind.connect)
    private DWORD submit() nothrow {
        static if (kind == Kind.recv || kind == Kind.managedRecv) {
            static if (kind == Kind.recv) {
                auto buffer = sender.buffer;
            } else {
                enum uint bufferSize = 4096;
                received = new ubyte[sender.length == 0 || sender.length > bufferSize ? bufferSize : sender.length];
                auto buffer = received;
            }
            wsabuf = WSABuffer(cast(ULONG) (buffer.length > int.max ? int.max : buffer.length), cast(char*) buffer.ptr);
            return WSARecv(sender.fd, &wsabuf, 1, null, &flags, &request.overlapped, null) == SOCKET_ERROR
                ? WSAGetLastError() : 0;
        } else static if (kind == Kind.send) {
            auto length = sender.buffer.length > int.max ? int.max : sender.buffer.length;
            wsabuf = WSABuffer(cast(ULONG) length, cast(char*) sender.buffer.ptr);
            return WSASend(sender.fd, &wsabuf, 1, null, 0, &request.overlapped, null) == SOCKET_ERROR
                ? WSAGetLastError() : 0;
        } else static if (kind == Kind.accept) {
            AcceptEx acceptEx;
            auto error = getExtension(sender.fd, WSAID_ACCEPTEX, acceptEx);
            if (error)
                return error;
            accepted = createOverlappedTCPSocket();
            if (accepted == INVALID_SOCKET)
                return WSAGetLastError();
            DWORD bytes;
            return acceptEx(sender.fd, accepted, addresses.ptr, 0, addressLength, addressLength,
                &bytes, &request.overlapped) ? 0 : WSAGetLastError();
        } else static if (kind == Kind.connect) {
            import std.string : toStringz;
            ConnectEx connectEx;
            auto error = getExtension(sender.fd, WSAID_CONNECTEX, connectEx);
            if (error)
                return error;
            target.sin_family = AF_INET;
            target.sin_port = htons(sender.port);
            target.sin_addr.s_addr = inet_addr(sender.address.toStringz);
            if (target.sin_addr.s_addr == INADDR_NONE)
                return WSAEINVAL;

            sockaddr_in local;
            int localLength = local.sizeof;
            if (getsockname(sender.fd, cast(sockaddr*) &local, &localLength) == SOCKET_ERROR) {
                local.sin_family = AF_INET;
                local.sin_addr.s_addr = INADDR_ANY;
                if (bind(sender.fd, cast(sockaddr*) &local, local.sizeof) == SOCKET_ERROR)
                    return WSAGetLastError();
            }
            return connectEx(sender.fd, cast(sockaddr*) &target, target.sizeof, null, 0, null,
                &request.overlapped) ? 0 : WSAGetLastError();
        }
    }

    private void complete(DWORD bytes, DWORD error) nothrow {
        callback.dispose();
        const cancelled = error == ERROR_OPERATION_ABORTED || stopped() || request.cancellationRequested;

        static if (kind == Kind.accept) {
            if (error == 0 && !cancelled) {
                auto listener = sender.fd;
                if (setsockopt(accepted, SOL_SOCKET, SO_UPDATE_ACCEPT_CONTEXT, &listener, listener.sizeof) == SOCKET_ERROR)
                    error = WSAGetLastError();

                Client client;
                client.addrlen = client.addr.sizeof;
                if (error == 0 && getpeername(accepted, &client.addr, &client.addrlen) == SOCKET_ERROR)
                    error = WSAGetLastError();
                if (error == 0) {
                    client.socket = Socket(accepted);
                    accepted = cast(socket_t) INVALID_SOCKET;
                    receiver.setValueOrError(client);
                    return;
                }
            }
            if (accepted != INVALID_SOCKET)
                closesocket(accepted);
        } else static if (kind == Kind.connect) {
            if (error == 0 && setsockopt(sender.fd, SOL_SOCKET, SO_UPDATE_CONNECT_CONTEXT, null, 0) == SOCKET_ERROR)
                error = WSAGetLastError();
        }

        if (cancelled) {
            receiver.setDone();
        } else if (error != 0) {
            receiver.setError(new WindowsException(error, "IOCP " ~ kind.stringof));
        } else {
            static if (kind == Kind.recv) {
                if (bytes == 0)
                    receiver.setDone();
                else
                    receiver.setValueOrError(sender.buffer[0 .. bytes]);
            } else static if (kind == Kind.managedRecv) {
                if (bytes == 0)
                    receiver.setDone();
                else {
                    // Each receive owns its GC-backed slice. The buffer can outlive
                    // the context, and releasing it drops that slice's reference.
                    auto buffer = ManagedBuffer.adopt(
                        delegate (scope ubyte[]) shared @safe nothrow @nogc {},
                        received, bytes);
                    receiver.setValueOrError(buffer);
                }
            } else static if (kind == Kind.send || kind == Kind.nop) {
                receiver.setValueOrError(cast(int) bytes);
            } else static if (kind != Kind.accept) {
                receiver.setValueOrError();
            }
        }
    }
}

private DWORD getExtension(F)(socket_t fd, const ref GUID guid, out F functionPointer) nothrow {
    enum SIO_GET_EXTENSION_FUNCTION_POINTER = 0xC8000006;
    DWORD bytes;
    if (WSAIoctl(fd, SIO_GET_EXTENSION_FUNCTION_POINTER, cast(void*) &guid, GUID.sizeof,
            &functionPointer, F.sizeof, &bytes, null, null) == SOCKET_ERROR)
        return WSAGetLastError();
    return 0;
}
