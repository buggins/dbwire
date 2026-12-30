/++
Thread-mode I/O backend: blocking Phobos (`std.socket`) sockets.

The transport and the backend are stable; `ThreadLock` and `ThreadPoolSync` are
internal and may change in any release: get them from the `IoBackend`.

Copyright: Copyright © 2026, Vadim Lopatin
License:   $(LINK2 https://www.boost.org/LICENSE_1_0.txt, Boost License 1.0).
+/
module dbwire.io.phobos;

import core.sync.mutex : Mutex;
import core.time : Duration;
import std.socket;

import dbwire.exception : ClientException, ConnectionException;
import dbwire.io.backend : clampWait, IoBackend, IoLock, longestWait, PoolSync, SleepingBackend;
import dbwire.io.transport : Transport, UrgentDataTransport, WaitableTransport;
import dbwire.io.unixsocket : displayPath, PeerCredentials, socketPeerUserId, UnixSocketBackend;

// MSG_DONTWAIT: druntime defines it for some BSDs and Solaris only
version (Posix)
{
    static if (__traits(compiles, { import core.sys.posix.sys.socket : MSG_DONTWAIT; }))
        private import core.sys.posix.sys.socket : msgDontWait = MSG_DONTWAIT;
    else
        private enum int msgDontWait = systemMsgDontWait();
}

// The value of MSG_DONTWAIT on systems where druntime lacks it (a template: checked only where it's used)
private int systemMsgDontWait()()
{
    version (linux)
        return 0x40;
    else version (OSX)
        return 0x80;
    else version (iOS)
        return 0x80;
    else version (TVOS)
        return 0x80;
    else version (WatchOS)
        return 0x80;
    else
        static assert(false, "MSG_DONTWAIT is unknown for this system");
}

/// `Transport` over a connected, blocking `std.socket.Socket` (TCP or Unix-domain).
final class PhobosTransport : Transport, WaitableTransport, PeerCredentials, UrgentDataTransport
{
    private Socket socket;
    private SocketSet readable; // for select() on the reading side; created on first use
    private bool closed; // set by close(); read and written under `closeLock`
    private Mutex closeLock; // keeps sendUrgent from another thread apart from close (#107)

    /// Wraps an already connected socket. The transport takes ownership of it.
    this(Socket socket) @safe
    {
        assert(socket !is null);
        this.socket = socket;
        closeLock = new Mutex;
    }

    override size_t read(scope ubyte[] buffer) @safe
    {
        for (;;)
        {
            const n = socket.receive(buffer);
            if (n != Socket.ERROR)
                return n;
            checkError("receive");
        }
    }

    override void write(scope const(ubyte)[] data) @safe
    {
        while (data.length)
        {
            const n = socket.send(data);
            if (n == Socket.ERROR)
            {
                checkError("send");
                continue;
            }
            data = data[n .. $];
        }
    }

    override bool dataAvailable() @safe
    {
        resetReadable();
        try
            return Socket.select(readable, null, null, Duration.zero) > 0;
        catch (SocketException e)
            throw new ConnectionException("Socket select failed: " ~ e.msg);
    }

    // `readable` holding just the socket
    private void resetReadable() @safe
    {
        if (readable is null)
            readable = new SocketSet;
        else
            readable.reset();
        readable.add(socket);
    }

    /// Phobos sockets can wait (`select`).
    @property bool canWaitForData() @safe
    {
        return true;
    }

    /// Waits with `select` until the socket is readable (data or the end of the stream).
    bool waitForData(Duration timeout) @safe
    {
        for (;;)
        {
            resetReadable();
            try
            {
                int n;
                if (timeout == Duration.max)
                    n = Socket.select(readable, null, null);
                else
                    n = Socket.select(readable, null, null, clampWait(timeout));
                if (n >= 0)
                    return n > 0;
                // -1: interrupted by a signal; wait again (with the whole timeout: rare)
            }
            catch (SocketException e)
                throw new ConnectionException("Socket select failed: " ~ e.msg);
        }
    }

    /// TCP sockets on POSIX systems can send urgent data (#107).
    @property bool canSendUrgent() @safe nothrow
    {
        version (Windows)
            return false;
        else
        {
            import std.exception : assumeWontThrow;

            const family = assumeWontThrow(socket.addressFamily); // returns a stored field
            return family == AddressFamily.INET || family == AddressFamily.INET6;
        }
    }

    /++
    Sends `b` as TCP urgent data (`MSG_OOB`), with `MSG_DONTWAIT`: the socket
    blocks for the owner's reads and writes, but a cancel from another thread
    must not wait for room in a full send buffer.
    +/
    bool sendUrgent(ubyte b) @safe
    {
        if (!canSendUrgent)
            throw new ClientException("This transport can't send urgent data");
        version (Posix)
        {
            import std.socket : lastSocketError, wouldHaveBlocked;

            enum flags = cast(SocketFlags)(SocketFlags.OOB | msgDontWait);
            ubyte[1] data = [b];
            // under closeLock, as close(): the socket can't be closed (and its descriptor reused) meanwhile
            closeLock.lock_nothrow();
            scope (exit)
                closeLock.unlock_nothrow();
            {
                if (closed)
                    throw new ConnectionException("The connection is closed");
                for (;;)
                {
                    const n = socket.send(data[], flags);
                    if (n == 1)
                        return true;
                    if (n != Socket.ERROR)
                        throw new ConnectionException("Socket send (urgent data) sent nothing");
                    import core.stdc.errno : EINTR, ENOBUFS, errno;

                    const e = (() @trusted => errno)();
                    if (e == EINTR)
                        continue;
                    if (wouldHaveBlocked() || e == ENOBUFS)
                        return false; // the send buffer is full (macOS reports ENOBUFS for that)
                    throw new ConnectionException("Socket send (urgent data) failed: " ~ lastSocketError());
                }
            }
        }
        else
            return false; // not reached: canSendUrgent is false here
    }

    override void close() @safe nothrow
    {
        // under closeLock, as sendUrgent from another thread (#107)
        closeLock.lock_nothrow();
        scope (exit)
            closeLock.unlock_nothrow();
        {
            closed = true;
            try
            {
                if (socket.isAlive)
                {
                    socket.shutdown(SocketShutdown.BOTH);
                    socket.close();
                }
            }
            catch (Exception)
            {
                // closing is best effort
            }
        }
    }

    override bool connected() const @safe nothrow
    {
        try
            return socket.isAlive;
        catch (Exception)
            return false;
    }

    override void setTimeouts(Duration receive, Duration send) @safe
    {
        socket.setOption(SocketOptionLevel.SOCKET, SocketOption.RCVTIMEO, receive);
        socket.setOption(SocketOptionLevel.SOCKET, SocketOption.SNDTIMEO, send);
    }

    /// The user id of the peer process; only for Unix-domain sockets.
    uint peerUserId() @safe
    {
        if (socket.addressFamily != AddressFamily.UNIX)
            throw new ClientException("Peer credentials need a Unix-domain socket");
        return socketPeerUserId(socket.handle);
    }

    /// Returns normally if the failed call should be retried (interrupted by a signal).
    private void checkError(string operation) @safe
    {
        version (Posix)
        {
            import core.stdc.errno : EINTR, errno;

            if ((()@trusted => errno)() == EINTR)
                return;
        }
        if (wouldHaveBlocked())
            throw new ConnectionException("Socket " ~ operation ~ " timed out");
        throw new ConnectionException("Socket " ~ operation ~ " failed: " ~ lastSocketError());
    }
}

/// Thread-mode backend: connects with Phobos sockets.
final class PhobosBackend : IoBackend, UnixSocketBackend, SleepingBackend
{
    override @property string name() const @safe pure nothrow
    {
        return "phobos";
    }

    /// Does nothing: threads are scheduled by the operating system.
    override void yieldNow() @safe
    {
    }

    /// Blocks the thread for `duration` (`Thread.sleep`).
    override void sleep(Duration duration) @safe
    {
        import core.thread : Thread;

        if (duration <= Duration.zero)
            return; // Thread.sleep requires a duration that isn't negative
        // Thread.sleep only blocks the calling thread
        () @trusted { Thread.sleep(clampWait(duration)); }();
    }

    /// A mutex with a condition variable.
    override PoolSync newPoolSync() @safe
    {
        return new ThreadPoolSync;
    }

    /// A `core.sync` mutex.
    override IoLock newLock() @safe
    {
        return new ThreadLock;
    }

    /++
    Resolves `host` and connects to the first address that accepts the connection.

    Throws: `ConnectionException` if name resolution fails, every address
    refuses the connection, or `timeout` expires.
    +/
    override Transport connect(string host, ushort port, Duration timeout) @safe
    {
        Address[] addresses;
        try
            addresses = getAddress(host, port);
        catch (SocketException e)
            throw new ConnectionException("Cannot resolve host '" ~ host ~ "': " ~ e.msg);

        string lastError = "no addresses";
        foreach (address; addresses)
        {
            try
                return new PhobosTransport(connectSocket(address, timeout));
            catch (ConnectionException e)
                lastError = e.msg;
        }
        throw new ConnectionException("Cannot connect to " ~ host ~ ":" ~ portString(port) ~ ": " ~ lastError);
    }

    /++
    Connects to the Unix-domain socket at `path` (a Linux abstract socket when
    it starts with a zero byte).

    Throws: `ConnectionException` if the connection fails or times out,
    `ClientException` on platforms without Unix-domain sockets.
    +/
    Transport connectUnix(string path, Duration timeout) @safe
    {
        static if (is(UnixAddress))
        {
            Address address;
            try
                address = new UnixAddress(path);
            catch (SocketException e)
                throw new ConnectionException("Invalid Unix-domain socket path " ~ displayPath(path) ~ ": " ~ e.msg);
            try
                return new PhobosTransport(connectSocket(address, timeout, false));
            catch (ConnectionException e)
                throw new ConnectionException("Cannot connect to " ~ displayPath(path) ~ ": " ~ e.msg);
        }
        else
            throw new ClientException("Unix-domain sockets are not supported on this platform");
    }
}

/// `PoolSync` for threads: `core.sync` mutex and condition variable.
final class ThreadPoolSync : PoolSync
{
    import core.sync.condition : Condition;
    import core.sync.mutex : Mutex;

    private Mutex mutex;
    private Condition condition;

    /// Creates an unlocked lock.
    this() @safe
    {
        mutex = new Mutex;
        condition = new Condition(mutex);
    }

    override void lock() @safe
    {
        mutex.lock();
    }

    override void unlock() @safe
    {
        mutex.unlock();
    }

    override bool wait(Duration timeout) @trusted
    {
        // core.sync doesn't mark wait @safe; it only blocks on the condition and its own
        // mutex, which this object owns
        return condition.wait(timeout);
    }

    override void notifyAll() @trusted
    {
        condition.notifyAll(); // not marked @safe either; it only wakes the waiting threads
    }
}

/// `IoLock` for threads: a `core.sync` mutex.
final class ThreadLock : IoLock
{
    import core.sync.mutex : Mutex;

    private Mutex mutex;

    /// Creates an unlocked lock.
    this() @safe
    {
        mutex = new Mutex;
    }

    override void lock() @safe
    {
        mutex.lock();
    }

    override void unlock() @safe
    {
        mutex.unlock();
    }
}

private Socket connectSocket(Address address, Duration timeout, bool tcp = true) @safe
{
    try
    {
        // Inside the try: a socket that can't be created (an address family the host
        // doesn't support, no file descriptors left) must let the caller try the next address
        auto socket = tcp ? new Socket(address.addressFamily, SocketType.STREAM, ProtocolType.TCP) : new Socket(
                address.addressFamily, SocketType.STREAM);
        scope (failure)
            socket.close();
        // Non-blocking connect, then wait for the result with select() to enforce the timeout.
        socket.blocking = false;
        socket.connect(address);
        auto writable = new SocketSet;
        auto failed = new SocketSet; // Windows reports a failed connect here
        writable.add(socket);
        failed.add(socket);
        const ready = Socket.select(null, writable, failed,
                timeout == Duration.zero ? longestWait : clampWait(timeout));
        const where = tcp ? address.toString() ~ ": " : "";
        if (ready == 0)
            throw new ConnectionException(where ~ "connect timed out");
        int[1] error;
        socket.getOption(SocketOptionLevel.SOCKET, SocketOption.ERROR, error[]);
        if (error[0] != 0 || failed.isSet(socket))
            throw new ConnectionException(where ~ formatSocketError(error[0]));
        socket.blocking = true;
        if (tcp)
            socket.setOption(SocketOptionLevel.TCP, SocketOption.TCP_NODELAY, true);
        return socket;
    }
    catch (SocketException e)
        throw new ConnectionException(tcp ? address.toString() ~ ": " ~ e.msg : e.msg);
}

private string portString(ushort port) @safe pure
{
    import std.conv : to;

    return port.to!string;
}

@safe unittest
{
    import std.exception : assertThrown;

    // Connection refused: nothing listens on the port of a socket we bound but never listened on
    auto probe = new TcpSocket;
    probe.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
    const port = (cast(InternetAddress) probe.localAddress).port;
    scope (exit)
        probe.close();
    assertThrown!ConnectionException(new PhobosBackend().connect("127.0.0.1", port, Duration.max));
}

@safe unittest
{
    import core.time : seconds;

    // Round trip through a local listening socket
    auto listener = new TcpSocket;
    listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
    scope (exit)
        listener.close();
    listener.listen(1);
    const port = (cast(InternetAddress) listener.localAddress).port;

    auto client = new PhobosBackend().connect("127.0.0.1", port, 5.seconds);
    scope (exit)
        client.close();
    auto server = listener.accept();
    scope (exit)
        server.close();

    client.write([1, 2, 3]);
    ubyte[3] received;
    size_t got;
    while (got < 3)
        got += server.receive(received[got .. $]);
    assert(received == [1, 2, 3]);

    assert(!client.dataAvailable);
    // waiting: a timeout without data, then data sent from another thread
    {
        import core.thread : Thread;
        import core.time : MonoTime, msecs;

        auto waitable = cast(WaitableTransport) client;
        const start = MonoTime.currTime;
        assert(!waitable.waitForData(50.msecs) && MonoTime.currTime - start >= 40.msecs);
        static immutable ubyte[1] nineByte = [9];
        auto sender = new Thread(() @trusted { Thread.sleep(50.msecs); server.send(nineByte[]); }); // a helper thread
        (() @trusted => sender.start())();
        assert(waitable.waitForData(Duration.max));
        (() @trusted => sender.join())();
        auto nine = new ubyte[1];
        assert(client.read(nine) == 1 && nine[0] == 9);
    }
    server.send([7]);
    auto reply = new ubyte[1];
    while (!client.dataAvailable)
    {
    }
    assert(client.read(reply) == 1 && reply[0] == 7);
    assert(client.connected);
}

// Urgent data (#107): the peer gets the byte out of band, and the normal stream around it stays intact; not on
// Windows
@safe unittest
{
    import core.time : MonoTime, seconds;
    import std.exception : collectException;

    auto listener = new TcpSocket;
    listener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
    scope (exit)
        listener.close();
    listener.listen(1);
    const port = (cast(InternetAddress) listener.localAddress).port;
    auto client = new PhobosBackend().connect("127.0.0.1", port, 5.seconds);
    scope (exit)
        client.close();
    auto server = listener.accept();
    scope (exit)
        server.close();

    auto urgent = cast(UrgentDataTransport) client;
    assert(urgent !is null);
    version (Windows)
    {
        import std.exception : assertThrown;

        assert(!urgent.canSendUrgent);
        assertThrown!ClientException(urgent.sendUrgent('!'));
    }
    else
    {
        import core.time : msecs;
        import std.exception : assertThrown;

        assert(urgent.canSendUrgent);
        client.write(['a']);
        assert(urgent.sendUrgent('!'));
        client.write(['b']);
        // the urgent pointer may arrive before the byte: wait for the exceptional condition, retry until it's there
        const deadline = MonoTime.currTime + 5.seconds;
        auto exceptional = new SocketSet;
        ubyte[1] oob;
        ptrdiff_t n;
        while ((n = server.receive(oob[], SocketFlags.OOB)) != 1 && MonoTime.currTime < deadline)
        {
            exceptional.reset();
            exceptional.add(server);
            Socket.select(null, null, exceptional, 10.msecs);
        }
        assert(n == 1 && oob[0] == '!', "no urgent byte");
        ubyte[2] normal;
        size_t got;
        while (got < normal.length)
        {
            const r = server.receive(normal[got .. $]);
            assert(r > 0);
            got += r;
        }
        assert(normal == ['a', 'b']);

        // a full send buffer (the server doesn't read): false at once, nothing sent, instead of blocking. The
        // receiver's buffer takes more data after a write timed out, so fill again until both are full.
        auto chunk = new ubyte[64 * 1024];
        bool refused;
        foreach (round; 0 .. 50)
        {
            client.setTimeouts(Duration.zero, 100.msecs); // the filling writes give up
            foreach (i; 0 .. 10_000)
            {
                if (collectException!ConnectionException(client.write(chunk)) !is null)
                    break;
            }
            client.setTimeouts(Duration.zero, 3.seconds); // a blocking send would wait this long
            const start = MonoTime.currTime;
            refused = !urgent.sendUrgent('!');
            assert(MonoTime.currTime - start < 1.seconds, "sendUrgent blocked");
            if (refused)
                break;
        }
        assert(refused, "the send buffer never filled up");

        // closed: refused, the socket is never written to
        client.close();
        assertThrown!ConnectionException(urgent.sendUrgent('!'));
    }
}

// Unix-domain sockets: round trip, the peer's user id, a missing socket, an abstract socket (Linux)
static if (is(UnixAddress))
    @safe unittest
    {
        import core.time : seconds;
        import std.algorithm.searching : canFind;
        import std.conv : to;
        import std.exception : assertThrown, collectException;
        import std.file : exists, remove, tempDir;
        import std.path : buildPath;
        import std.process : thisProcessID;
        import dbwire.io.unixsocket : connectUnixSocket, peerUserId;

        void roundTrip(string path)
        {
            auto listener = new Socket(AddressFamily.UNIX, SocketType.STREAM);
            scope (exit)
                listener.close();
            listener.bind(new UnixAddress(path));
            listener.listen(1);

            auto client = connectUnixSocket(new PhobosBackend, path, 5.seconds);
            scope (exit)
                client.close();
            assert(!(cast(UrgentDataTransport) client).canSendUrgent); // TCP only (#107)
            auto server = listener.accept();
            scope (exit)
                server.close();
            client.write([1, 2, 3]);
            ubyte[3] received;
            size_t got;
            while (got < 3)
                got += server.receive(received[got .. $]);
            assert(received == [1, 2, 3]);
            server.send([7]);
            auto reply = new ubyte[1];
            assert(client.read(reply) == 1 && reply[0] == 7);

            version (Posix)
                {
                import core.sys.posix.unistd : getuid;

                assert(peerUserId(client) == (() @trusted => getuid())());
            }
        }

        const path = buildPath(tempDir, "dbwire-test-" ~ thisProcessID.to!string ~ ".sock");
        if (exists(path))
            remove(path);
        roundTrip(path);
        remove(path);

        // nothing listens there now
        auto e = collectException!ConnectionException(new PhobosBackend().connectUnix(path, 5.seconds));
        assert(e !is null && e.msg.canFind(path), e is null ? "no exception" : e.msg);

        version (linux)
            roundTrip("\0dbwire-test-" ~ thisProcessID.to!string);

        // a TCP connection has no peer credentials
        auto tcpListener = new TcpSocket;
        scope (exit)
            tcpListener.close();
        tcpListener.bind(new InternetAddress("127.0.0.1", InternetAddress.PORT_ANY));
        tcpListener.listen(1);
        auto tcp = new PhobosBackend().connect("127.0.0.1", (cast(InternetAddress) tcpListener.localAddress).port, 5
                .seconds);
        scope (exit)
            tcp.close();
        assertThrown!ClientException(peerUserId(tcp));
    }
