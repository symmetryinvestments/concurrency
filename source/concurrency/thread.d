module concurrency.thread;

import concurrency.executor;
import concurrency.scheduler;
import concurrency.sender;
import core.sync.semaphore : Semaphore;
import concurrency.scheduler : Timer;
import core.time : Duration;
import concurrency.data.queue.waitable;
import concurrency.data.queue.mpsc;
import core.thread : Thread;

// a mixin for OS-specific visibility
private mixin template getLocalThreadExecutorImpl() {
	// should not be called directly by usercode, call `getLocalThreadExecutor` instead
	pragma(inline, false)
	extern(C) LocalThreadExecutor concurrency_getLocalThreadExecutor() @safe {
		static LocalThreadExecutor localThreadExecutor;
		if (localThreadExecutor is null) {
			localThreadExecutor = new LocalThreadExecutor();
		}

		return localThreadExecutor;
	}
}

// We need to make sure all binaries (executable and shared libraries) in the
// process share a single (thread-local) LocalThreadExecutor instance.
version(Windows) {
	// On Windows, the executable can export `concurrency_getLocalThreadExecutor`
	// explicitly via linker flag `/EXPORT:concurrency_getLocalThreadExecutor`.
	// DLLs containing `concurrency` use the executable's then, falling back to
	// their own definition.
	mixin getLocalThreadExecutorImpl;

	LocalThreadExecutor getLocalThreadExecutor() @trusted {
		import concurrency.utils : dynamicLoad;
		static LocalThreadExecutor localThreadExecutor;
		if (localThreadExecutor is null) {
			localThreadExecutor =
				dynamicLoad!concurrency_getLocalThreadExecutor()();
		}

		return localThreadExecutor;
	}
} else {
	// Make sure the `concurrency_getLocalThreadExecutor` function gets public
	// visibility; coupled with the `--export-dynamic-symbol=…` linker flag in
	// dub.sdl, the symbol is then exported as dynamic symbol from every binary
	// containing this `concurrency` library, and the dynamic loader uniques the
	// symbol across the whole process for us.
	export mixin getLocalThreadExecutorImpl;
	alias getLocalThreadExecutor = concurrency_getLocalThreadExecutor;
}

private struct AddTimer {
	Timer* timer;
	Duration dur;
}

private struct RemoveTimer {
	Timer* timer;
}

private struct Noop {}

private struct StopSignal {}

import std.sumtype;

private alias WorkItem =
	SumType!(StopSignal, VoidDelegate, VoidFunction, AddTimer, RemoveTimer,
	         Noop);

private struct WorkNode {
	WorkItem payload;
	shared WorkNode* next;
}

private alias WorkQueue = WaitableQueue!(MPSCQueue!WorkNode);

class LocalThreadExecutor : Executor {
	import core.atomic : atomicOp, atomicStore, atomicLoad, cas;
	import core.thread : ThreadID;
	import std.process : thisThreadID;
	import concurrency.scheduler : Timer;

	static struct Node {
		VoidDelegate dg;
		Node* next;
	}

	private {
		ThreadID threadId;
		WorkQueue queue;
		TimingWheels wheels;
		shared ulong nextTimerId;
	}

	this() @safe {
		threadId = thisThreadID;
		queue = new WorkQueue;
	}

	void execute(VoidDelegate dg) @trusted {
		if (isInContext)
			dg();
		else
			queue.push(new WorkNode(WorkItem(dg)));
	}

	void execute(VoidFunction fn) @trusted {
		if (isInContext)
			fn();
		else
			queue.push(new WorkNode(WorkItem(fn)));
	}

	bool isInContext() @trusted {
		return thisThreadID == threadId;
	}
}

package struct LocalThreadWorker {
	import core.time : Duration, msecs, hnsecs;
	import concurrency.scheduler : Timer, TimerTrigger, TimerDelegate;

	private {
		LocalThreadExecutor executor;
	}

	this(LocalThreadExecutor e) @safe {
		executor = e;
	}

	private bool removeTimer(RemoveTimer cmd) {
		auto removed = executor.wheels.cancel(cmd.timer);
		cmd.timer.userdata.callback(TimerTrigger.cancel);
		return removed;
	}

	void start() @trusted scope {
		assert(isInContext); // start can only be called on the thread
		import std.datetime.systime : Clock;
		import std.array : Appender;
		Appender!(Timer[]) expiredTimers;
		auto ticks = 1.msecs; // represents the granularity
		executor.wheels.reset();
		executor.wheels.initialize();
		bool running = true;
		while (running) {
			import std.meta : AliasSeq;
			alias handlers = AliasSeq!((StopSignal s) {
				running = false;
			}, (RemoveTimer cmd) { removeTimer(cmd); }, (AddTimer cmd) {
				auto real_now = Clock.currStdTime;
				auto tw_now = executor.wheels.currStdTime(ticks);
				auto delay = (real_now - tw_now).hnsecs;
				auto at = (cmd.dur + delay) / ticks;
				executor.wheels.schedule(cmd.timer, at);
			}, (VoidFunction fn) => fn(),
			(VoidDelegate dg) => dg(),
			(Noop) {});
			auto nextTrigger =
				executor.wheels.timeUntilNextEvent(ticks, Clock.currStdTime);
			bool handleIt = false;
			if (nextTrigger.isNull()) {
				auto work = executor.queue.pop();
				if (work is null)
					continue;
				work.payload.match!(handlers);
			} else {
				if (nextTrigger.get > 0.msecs) {
					auto work = executor.queue.pop(nextTrigger.get);
					if (work !is null) {
						work.payload.match!(handlers);
						continue;
					}
				}

				int advance =
					executor.wheels.ticksToCatchUp(ticks, Clock.currStdTime);
				if (advance > 0) {
					Timer* t;
					executor.wheels.advance(advance, t);
					while (t !is null) {
						auto next = t.next;
						t.userdata.callback(TimerTrigger.trigger);
						t = next;
					}
				}
			}
		}

		version(unittest) {
			if (!executor.queue.empty) {
				auto work = executor.queue.pop();
				import std.stdio;
				writeln("Got unwanted message ", work);
				assert(0);
			}

			assert(executor.wheels.totalTimers == 0, "Still timers left");
		}
	}

	void schedule(VoidDelegate dg) {
		executor.queue.push(new WorkNode(WorkItem(dg)));
	}

	void addTimer(ref Timer timer) @trusted {
		import core.time : hnsecs;
		addTimer(timer, timer.scheduled_at.hnsecs);
	}

	void addTimer(ref Timer timer, Duration dur) @trusted {
		// import core.atomic : atomicOp;
		// ulong id = executor.nextTimerId.atomicOp!("+=")(1);
		// Timer timer = Timer(dg, id);
		executor.queue.push(new WorkNode(WorkItem(AddTimer(&timer, dur))));
		// return timer;
	}

	void cancelTimer(ref Timer timer) @trusted {
		import std.algorithm : find;

		auto cmd = RemoveTimer(&timer);
		if (isInContext) {
			if (executor.wheels.cancel(cmd.timer)) {
				cmd.timer.userdata.callback(TimerTrigger.cancel);
				return;
			}
			// if the timer is still in the queue, rewrite the queue node to a Noop
			auto nodes = executor.queue[].find!((node) {
				return node.payload.match!((AddTimer t) {
					return t.timer == &timer;
				}, (x) => false);
			});

			if (!nodes.empty) {
				nodes.front.payload = WorkItem(Noop());
			}
			cmd.timer.userdata.callback(TimerTrigger.cancel);
		} else
			executor.queue.push(new WorkNode(WorkItem(cmd)));
	}

	void stop() nothrow @trusted {
		try {
			executor.queue.push(new WorkNode(WorkItem(StopSignal())));
		} catch (Throwable t) {
			assert(false, t.msg);
		}
	}

	bool isInContext() @trusted {
		return executor.isInContext;
	}
}

private Semaphore localSemaphore() {
	static Semaphore semaphore;
	if (semaphore is null)
		semaphore = new Semaphore();
	return semaphore;
}

private enum spawnedThreadReapInterval = 64;

private final class SpawnedThread : Thread {
	private {
		VoidDelegate work;
		shared SpawnedThread nextCompleted;
	}

	this(VoidDelegate work) @trusted nothrow {
		this.work = work;
		super(&run);
	}

	private void run() {
		scope(exit)
			spawnedThreadReaper.complete(this);
		work();
	}
}

private struct SpawnedThreadReaper {
	private {
		shared SpawnedThread completed;
		shared size_t spawns;
	}

	void complete(SpawnedThread thread) nothrow @nogc @trusted {
		import concurrency.utils : casWeak;
		import core.atomic : atomicLoad;

		auto sharedThread = cast(shared) thread;
		shared SpawnedThread head;
		do {
			head = atomicLoad(completed);
			sharedThread.nextCompleted = head;
		} while (!casWeak(&completed, head, sharedThread));
	}

	private SpawnedThread takeCompleted() nothrow @nogc @trusted {
		import core.atomic : atomicExchange;

		return cast(SpawnedThread) atomicExchange(
			&completed, cast(shared SpawnedThread) null);
	}

	bool reapIsDue() nothrow @nogc {
		import core.atomic : atomicOp;

		return atomicOp!"+="(spawns, 1) % spawnedThreadReapInterval == 0;
	}

	void reap() nothrow {
		auto thread = takeCompleted();
		while (thread !is null) {
			auto next = cast(SpawnedThread) thread.nextCompleted;
			thread.nextCompleted = null;
			try {
				thread.join(false);
			} catch (Throwable) {
				// The list contains only threads which reached scope(exit), so join
				// should not fail. Keep this nothrow primitive best-effort if it does.
			}
			thread = next;
		}
	}
}

// The reaper is process-wide. A regular module variable would be thread-local,
// giving each worker a separate completion stack.
private __gshared SpawnedThreadReaper spawnedThreadReaper;

package void reapCompletedThreads() nothrow {
	spawnedThreadReaper.reap();
}

private void startNewThread(VoidDelegate fn) @system nothrow {
	if (spawnedThreadReaper.reapIsDue())
		spawnedThreadReaper.reap();
	new SpawnedThread(fn).start();
}

package void executeInNewThread(VoidFunction fn) @system nothrow {
	import concurrency.utils : closure;
	startNewThread(cast(VoidDelegate) closure((VoidFunction fn) @trusted {
		fn();
	}, fn));
}

package void executeInNewThread(VoidDelegate fn) @system nothrow {
	startNewThread(fn);
}

class ThreadExecutor : Executor {
	void execute(VoidFunction fn) @trusted {
		executeInNewThread(fn);
	}

	void execute(VoidDelegate fn) @trusted {
		executeInNewThread(fn);
	}

	bool isInContext() @safe {
		return false;
	}
}

auto executeAndWait(Executor, Work, Args...)(Executor executor, Work work,
                                             Args args) {
	import core.sync.semaphore;
	import std.traits;

	if (executor.isInContext)
		return work(args);

	Semaphore semaphore = localSemaphore();

	alias RT = ReturnType!Work;
	struct Context {
		Work work;
		Args args;
		Semaphore semaphore;
		static if (is(RT == void)) {
			void run() {
				work(args);
				semaphore.notify();
			}
		} else {
			RT result;
			void run() {
				result = work(args);
				semaphore.notify();
			}
		}
	}

	Context c = Context(work, args, semaphore);
	executor.execute(cast(VoidDelegate) &c.run);
	semaphore.wait();
	static if (!is(RT == void)) {
		return c.result;
	}
}

shared static this() {
	import concurrency.utils : resetScheduler;

	resetScheduler();
}

struct ThreadSender {
	alias Value = void;
	static struct Op(Receiver) {
		private Receiver receiver;
		@disable
		this(ref return scope typeof(this) rhs);
		@disable
		this(this);

		@disable void opAssign(typeof(this) rhs) nothrow @safe @nogc;
		@disable void opAssign(ref typeof(this) rhs) nothrow @safe @nogc;

		this(Receiver receiver) {
			this.receiver = receiver;
		}

		void start() @trusted nothrow scope {
			executeInNewThread(cast(VoidDelegate) &run);
		}

		void run() @trusted {
			import concurrency.receiver : setValueOrError;
			import concurrency.error : clone;
			try {
				receiver.setValue();
			} catch (Exception e) {
				receiver.setError(e);
			} catch (Throwable t) {
				receiver.setError(t.clone());
			}
		}
	}

	auto connect(Receiver)(return Receiver receiver) @safe return scope {
		// ensure NRVO
		auto op = Op!(Receiver)(receiver);
		return op;
	}
}

struct StdTaskPool {
	import std.parallelism : Task, TaskPool;
	TaskPool pool;
	@disable
	this(ref return scope typeof(this) rhs);
	@disable
	this(this);

	@disable void opAssign(typeof(this) rhs) nothrow @safe @nogc;
	@disable void opAssign(ref typeof(this) rhs) nothrow @safe @nogc;

	this(TaskPool pool) @trusted scope shared {
		this.pool = cast(shared) pool;
	}

	~this() nothrow @trusted scope {
		try {
			pool.finish(true);
		} catch (Exception e) {
			// can't really happen
			assert(0);
		}
	}

	auto getScheduler() return @safe {
		return StdTaskPoolProtoScheduler(pool);
	}

	auto getScheduler() return @trusted shared {
		return StdTaskPoolProtoScheduler(cast() pool);
	}
}

shared(StdTaskPool) stdTaskPool(size_t nWorkers = 0) @safe {
	import std.parallelism : TaskPool;
	return shared StdTaskPool(new TaskPool(nWorkers));
}

struct StdTaskPoolProtoScheduler {
	import std.parallelism : TaskPool;
	TaskPool pool;
	auto schedule() {
		return TaskPoolSender(pool);
	}

	auto withBaseScheduler(Scheduler)(Scheduler scheduler) {
		return StdTaskPoolScheduler!(Scheduler)(pool, scheduler);
	}
}

private struct StdTaskPoolScheduler(Scheduler) {
	import std.parallelism : TaskPool;
	import core.time : Duration;
	TaskPool pool;
	Scheduler scheduler;
	auto schedule() {
		return TaskPoolSender(pool);
	}

	auto scheduleAfter(Duration run) {
		import concurrency.operations : via;
		return schedule().via(scheduler.scheduleAfter(run));
	}
}

private struct TaskPoolSender {
	import std.parallelism : Task, TaskPool, scopedTask, task;
	import std.traits : ReturnType;
	import concurrency.error : clone;
	alias Value = void;
	TaskPool pool;
	static struct Op(Receiver) {
		static void setValue(Receiver receiver) @trusted nothrow {
			try {
				receiver.setValue();
			} catch (Exception e) {
				receiver.setError(e);
			} catch (Throwable t) {
				receiver.setError(t.clone);
			}
		}

		TaskPool pool;
		alias TaskType = typeof(task!setValue(Receiver.init));
		TaskType myTask;
		@disable
		this(ref return scope typeof(this) rhs);
		@disable
		this(this);

		@disable void opAssign(typeof(this) rhs) nothrow @safe @nogc;
		@disable void opAssign(ref typeof(this) rhs) nothrow @safe @nogc;

		this(Receiver receiver, TaskPool pool) @safe return scope {
			myTask = task!(setValue)(receiver);
			this.pool = pool;
		}

		void start() @trusted nothrow scope {
			try {
				pool.put(myTask);
			} catch (Exception e) {
				myTask.args[0].setError(e);
			}
		}
	}

	auto connect(Receiver)(return Receiver receiver) @safe return scope {
		// ensure NRVO
		auto op = Op!(Receiver)(receiver, pool);
		return op;
	}
}
