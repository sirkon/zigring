//! Integration suite for the registered-files layer.
//!
//! Every test drives a real SQPOLL ring, real loopback TCP and a real fixed-file
//! table: registration/update/unregister, the `push*Fixed` operations, the
//! caller-owned address primitives, the batch/stream mirrors, and the coarse
//! registration errors. The table belongs to the caller, so the tests also own
//! the slot bookkeeping, exactly like downstream code has to.
//!
//! Loopback ports `60013` and `60014` are used exclusively here; the other
//! suites own `60006` and `60011`. Nothing is written to `/tmp`.

const std = @import("std");
const posix = std.posix;
const linux = std.os.linux;
const Ring = @import("iouring.zig").Ring;
const CQE = @import("iouring.zig").CQE;
const TaskFlags = @import("iouring.zig").TaskFlags;
const StreamSQ = @import("iouring.zig").StreamSQ;
const sockets = @import("sockets.zig");

/// Port shared by the tests that only need one listener.
const port: u16 = 60013;
/// Port used by the address-lifetime test for its second listener.
const port_alt: u16 = 60014;

/// How many connections the soak test rotates through its four slots.
const soakConnections: u64 = 10_000;
/// How many dials the address-lifetime test drives through a stable record.
const dialIterations: usize = 200;
/// Slots the soak test rotates over. Registered once, never re-registered.
const soakSlots: usize = 4;

/// Blocks until the next completion arrives.
fn wait(ring: *Ring) !CQE {
    while (true) {
        if (ring.popCQE()) |cqe| return cqe;
        ring.park();
    }
}

/// Waits until every task id in `ids` completed, storing each result in `out`
/// at the same index. `out` may be longer than `ids`. Completions may arrive in
/// any order; an id that was never pushed fails the test instead of hanging.
fn collect(ring: *Ring, ids: []const u64, out: []i32) !void {
    std.debug.assert(ids.len <= out.len);
    std.debug.assert(ids.len <= 32);

    var pending: u32 = if (ids.len == 32)
        std.math.maxInt(u32)
    else
        (@as(u32, 1) << @intCast(ids.len)) - 1;

    while (pending != 0) {
        const cqe = try wait(ring);
        for (ids, 0..) |id, i| {
            if (id != cqe.taskIdx()) continue;
            out[i] = cqe.res;
            pending &= ~(@as(u32, 1) << @intCast(i));
            break;
        } else {
            std.debug.print("unexpected completion: {}\n", .{cqe});
            return error.UnexpectedCompletion;
        }
    }
}

/// Asserts that `res` is the negative errno `want`.
fn expectErrno(res: i32, want: linux.E) !void {
    try std.testing.expect(res < 0);
    try std.testing.expectEqual(want, linux.errno(res));
}

/// Creates a listening TCP socket on `bind_port` through the caller-owned
/// address path, so the address outlives the SQE it describes.
fn listenOn(ring: *Ring, bind_port: u16) !posix.fd_t {
    const fd = try sockets.createTCPServerSocket();
    errdefer _ = linux.close(fd);

    var addr = try Ring.sockaddrIn4("127.0.0.1", bind_port);
    const addr_len: u32 = @sizeOf(posix.sockaddr.in);

    try ring.pushBindAddr(fd, 1, @ptrCast(&addr), addr_len, .{});
    var res: [1]i32 = undefined;
    try collect(ring, &[_]u64{1}, &res);
    if (res[0] != 0) {
        std.debug.print("bind {d} failed: {}\n", .{ bind_port, linux.errno(res[0]) });
        return error.BindFailed;
    }

    try ring.pushListen(fd, 2, 8, .{});
    try collect(ring, &[_]u64{2}, &res);
    if (res[0] != 0) {
        std.debug.print("listen {d} failed: {}\n", .{ bind_port, linux.errno(res[0]) });
        return error.ListenFailed;
    }

    return fd;
}

/// A connected loopback pair created through `listen_fd`.
const Pair = struct {
    server: posix.fd_t,
    client: posix.fd_t,
};

/// Dials `listen_fd`'s port and accepts the peer, returning both endpoints.
///
/// The dial address lives in this function's frame, which is fine because the
/// connect completion is consumed before the frame goes away; `dialWithRecord`
/// covers the asynchronous shape.
fn connectPair(ring: *Ring, listen_fd: posix.fd_t) !Pair {
    const client_fd = try sockets.createTCPClientSocket(null);
    errdefer _ = linux.close(client_fd);

    const acceptIdx: u64 = 10;
    const connectIdx: u64 = 11;

    var addr = try Ring.sockaddrIn4("127.0.0.1", port);
    try ring.pushAccept(listen_fd, acceptIdx, .{});
    try ring.pushConnectAddr(client_fd, connectIdx, @ptrCast(&addr), @sizeOf(posix.sockaddr.in), .{});

    var res: [2]i32 = undefined;
    try collect(ring, &[_]u64{ acceptIdx, connectIdx }, &res);

    if (res[0] <= 0) return error.AcceptFailed;
    if (res[1] < 0) return error.ConnectFailed;

    return .{ .server = res[0], .client = client_fd };
}

/// A dial record that owns the address it connects to, as an asynchronous
/// caller has to: the kernel reads the address while the request is in flight.
const Dial = struct {
    addr: posix.sockaddr.in,

    fn init(p: u16) !Dial {
        return .{ .addr = try Ring.sockaddrIn4("127.0.0.1", p) };
    }

    fn ptr(self: *Dial) *const posix.sockaddr {
        return @ptrCast(&self.addr);
    }

    fn len(self: *Dial) u32 {
        _ = self;
        return @sizeOf(posix.sockaddr.in);
    }

    fn wipe(self: *Dial) void {
        @memset(std.mem.asBytes(&self.addr), 0xA5);
    }
};

test "registered files: sparse table" {
    var ring: Ring = undefined;
    try ring.init(64, null);
    defer ring.deinit();

    const listen_fd = try listenOn(&ring, port);
    defer _ = linux.close(listen_fd);

    const pair = try connectPair(&ring, listen_fd);

    // A table of four slots, all of them empty at first: holes are legal both
    // at registration time and later.
    try ring.registerFiles(&[_]posix.fd_t{ -1, -1, -1, -1 });

    var res: [2]i32 = undefined;
    const payload = "sparse table";

    try ring.pushSendFixed(0, 20, payload.ptr, payload.len, .{});
    try collect(&ring, &[_]u64{20}, &res);
    try expectErrno(res[0], .BADF);

    // Fill two of the four slots in one update: 0 is the accepted peer, 2 is
    // the dialing side, and 1 and 3 stay holes.
    try ring.updateFiles(0, &[_]posix.fd_t{ pair.server, -1, pair.client, -1 });

    // The kernel keeps its own reference to every registered file, so the raw
    // descriptors are redundant from here on.
    _ = linux.close(pair.server);
    _ = linux.close(pair.client);

    var recv_buf: [32]u8 = undefined;
    try ring.pushRecvFixed(0, 21, recv_buf[0..payload.len], .{});
    try ring.pushSendFixed(2, 22, payload.ptr, payload.len, .{});
    try collect(&ring, &[_]u64{ 21, 22 }, &res);

    try std.testing.expectEqual(@as(i32, @intCast(payload.len)), res[0]);
    try std.testing.expectEqual(@as(i32, @intCast(payload.len)), res[1]);
    try std.testing.expectEqualStrings(payload, recv_buf[0..payload.len]);

    // Slot 1 is still a hole after the partial update.
    try ring.pushRecvFixed(1, 23, recv_buf[0..payload.len], .{});
    try collect(&ring, &[_]u64{23}, &res);
    try expectErrno(res[0], .BADF);
}

test "registered files: single slot update" {
    var ring: Ring = undefined;
    try ring.init(64, null);
    defer ring.deinit();

    const listen_fd = try listenOn(&ring, port);
    defer _ = linux.close(listen_fd);

    const pair = try connectPair(&ring, listen_fd);
    defer {
        _ = linux.close(pair.server);
        _ = linux.close(pair.client);
    }

    // Start from a table of holes and drop the fresh connection into slot 0, so
    // the slot has to be updated rather than registered.
    try ring.registerFiles(&[_]posix.fd_t{ -1, -1 });
    try ring.updateFiles(0, &[_]posix.fd_t{pair.server});

    const payload = "single slot update";

    var recv_buf: [32]u8 = undefined;
    var echo_buf: [32]u8 = undefined;
    var res: [4]i32 = undefined;

    // Client to server, addressed by slot.
    try ring.pushRecvFixed(0, 30, recv_buf[0..payload.len], .{});
    try ring.pushSend(pair.client, 31, payload.ptr, payload.len, .{});
    // And back out of the very same slot.
    try ring.pushSendFixed(0, 32, payload.ptr, payload.len, .{});
    try ring.pushRecv(pair.client, 33, echo_buf[0..payload.len], .{});
    try collect(&ring, &[_]u64{ 30, 31, 32, 33 }, &res);

    try std.testing.expectEqual(@as(i32, @intCast(payload.len)), res[0]);
    try std.testing.expectEqual(@as(i32, @intCast(payload.len)), res[1]);
    try std.testing.expectEqual(@as(i32, @intCast(payload.len)), res[2]);
    try std.testing.expectEqual(@as(i32, @intCast(payload.len)), res[3]);
    try std.testing.expectEqualStrings(payload, recv_buf[0..payload.len]);
    try std.testing.expectEqualStrings(payload, echo_buf[0..payload.len]);
}

test "registered files: close direct frees slot" {
    var ring: Ring = undefined;
    try ring.init(64, null);
    defer ring.deinit();

    const listen_fd = try listenOn(&ring, port);
    defer _ = linux.close(listen_fd);

    const first = try connectPair(&ring, listen_fd);

    try ring.registerFiles(&[_]posix.fd_t{first.server});

    const payload = "close direct";

    var recv_buf: [32]u8 = undefined;
    var res: [2]i32 = undefined;

    // The slot serves traffic before the close.
    try ring.pushRecvFixed(0, 40, recv_buf[0..payload.len], .{});
    try ring.pushSend(first.client, 41, payload.ptr, payload.len, .{});
    try collect(&ring, &[_]u64{ 40, 41 }, &res);
    try std.testing.expectEqual(@as(i32, @intCast(payload.len)), res[0]);
    try std.testing.expectEqualStrings(payload, recv_buf[0..payload.len]);

    // Close direct: the kernel closes the file and frees the slot.
    try ring.pushCloseFixed(42, 0, .{});
    try collect(&ring, &[_]u64{42}, &res);
    try std.testing.expectEqual(@as(i32, 0), res[0]);
    _ = linux.close(first.server);
    _ = linux.close(first.client);

    // Updating the slot that was just freed is an idempotent no-op.
    try ring.updateFiles(0, &[_]posix.fd_t{-1});

    // An operation on the now-empty slot fails.
    try ring.pushRecvFixed(0, 43, recv_buf[0..payload.len], .{});
    try collect(&ring, &[_]u64{43}, &res);
    try expectErrno(res[0], .BADF);

    // The slot is reusable without unregistering the table.
    const second = try connectPair(&ring, listen_fd);
    defer {
        _ = linux.close(second.server);
        _ = linux.close(second.client);
    }

    try ring.updateFiles(0, &[_]posix.fd_t{second.server});

    try ring.pushRecvFixed(0, 44, recv_buf[0..payload.len], .{});
    try ring.pushSend(second.client, 45, payload.ptr, payload.len, .{});
    try collect(&ring, &[_]u64{ 44, 45 }, &res);
    try std.testing.expectEqual(@as(i32, @intCast(payload.len)), res[0]);
    try std.testing.expectEqualStrings(payload, recv_buf[0..payload.len]);
}

test "registered files: four-slot soak" {
    var ring: Ring = undefined;
    try ring.init(128, null);
    defer ring.deinit();

    const listen_fd = try listenOn(&ring, port);
    defer _ = linux.close(listen_fd);

    // Registered once for the whole soak; every connection comes and goes
    // through `updateFiles` and `pushCloseFixed` alone.
    try ring.registerFiles(&[_]posix.fd_t{ -1, -1, -1, -1 });

    var recv_buf: [8]u8 = undefined;
    var echo_buf: [8]u8 = undefined;
    var res: [2]i32 = undefined;

    var i: u64 = 0;
    while (i < soakConnections) : (i += 1) {
        const slot: u16 = @intCast(i % soakSlots);
        const base = i * 8;

        var dial = try Dial.init(port);
        const client_fd = try sockets.createTCPClientSocket(null);
        try ring.pushAccept(listen_fd, base + 0, .{});
        try ring.pushConnectAddr(client_fd, base + 1, dial.ptr(), dial.len(), .{});
        try collect(&ring, &[_]u64{ base + 0, base + 1 }, &res);
        if (res[0] <= 0) return error.AcceptFailed;
        if (res[1] < 0) return error.ConnectFailed;

        const server_fd: posix.fd_t = res[0];
        try ring.updateFiles(slot, &[_]posix.fd_t{server_fd});

        // The sequence number travels in the payload, so both directions can
        // assert ordering.
        var payload: [8]u8 = undefined;
        std.mem.writeInt(u64, &payload, i, .native);

        try ring.pushRecvFixed(slot, base + 2, recv_buf[0..], .{});
        try ring.pushSend(client_fd, base + 3, payload[0..].ptr, payload.len, .{});
        try collect(&ring, &[_]u64{ base + 2, base + 3 }, &res);
        try std.testing.expectEqual(@as(i32, 8), res[0]);
        try std.testing.expectEqual(@as(i32, 8), res[1]);
        try std.testing.expectEqualSlices(u8, payload[0..], recv_buf[0..]);

        try ring.pushSendFixed(slot, base + 4, payload[0..].ptr, payload.len, .{});
        try ring.pushRecv(client_fd, base + 5, echo_buf[0..], .{});
        try collect(&ring, &[_]u64{ base + 4, base + 5 }, &res);
        try std.testing.expectEqual(@as(i32, 8), res[0]);
        try std.testing.expectEqual(@as(i32, 8), res[1]);
        try std.testing.expectEqualSlices(u8, payload[0..], echo_buf[0..]);

        try ring.pushCloseFixed(base + 6, slot, .{});
        try collect(&ring, &[_]u64{base + 6}, &res);
        try std.testing.expectEqual(@as(i32, 0), res[0]);

        _ = linux.close(server_fd);
        _ = linux.close(client_fd);
        dial.wipe();
    }
}

test "registered files: boundaries and cancel" {
    var ring: Ring = undefined;
    try ring.init(64, null);
    defer ring.deinit();

    const listen_fd = try listenOn(&ring, port);
    defer _ = linux.close(listen_fd);

    const pair = try connectPair(&ring, listen_fd);
    defer {
        _ = linux.close(pair.server);
        _ = linux.close(pair.client);
    }

    try ring.registerFiles(&[_]posix.fd_t{ pair.server, pair.client, -1, -1 });

    var res: [2]i32 = undefined;
    var buf: [16]u8 = undefined;

    // An index past the end of the table is the kernel's problem, not ours.
    try ring.pushSendFixed(4000, 50, "boundary".ptr, 8, .{});
    try collect(&ring, &[_]u64{50}, &res);
    try expectErrno(res[0], .BADF);

    // Arm a receive that nothing will satisfy, then cancel it by user data.
    try ring.pushRecvFixed(0, 51, buf[0..], .{});
    try std.Io.sleep(std.testing.io, std.Io.Duration.fromMilliseconds(10), .real);
    try ring.pushCancel(52, 51, .{});
    try collect(&ring, &[_]u64{ 51, 52 }, &res);

    try expectErrno(res[0], .CANCELED);
    try std.testing.expectEqual(@as(i32, 0), res[1]);
}

test "addr primitives: caller-owned lifetime" {
    var ring: Ring = undefined;
    try ring.init(128, null);
    defer ring.deinit();

    const listen_fd = try listenOn(&ring, port_alt);
    defer _ = linux.close(listen_fd);

    // A one-slot table for the fixed dials; the listener uses a raw fd above.
    try ring.registerFiles(&[_]posix.fd_t{-1});

    var res: [2]i32 = undefined;
    var index: usize = 0;
    while (index < dialIterations) : (index += 1) {
        // The address lives in an owned record, not in a transient frame.
        var dial = try Dial.init(port_alt);
        const client_fd = try sockets.createTCPClientSocket(null);
        const base: u64 = 1000 + index * 8;

        try ring.pushAccept(listen_fd, base + 0, .{});
        if (index % 2 == 0) {
            try ring.pushConnectAddr(client_fd, base + 1, dial.ptr(), dial.len(), .{});
        } else {
            try ring.updateFiles(0, &[_]posix.fd_t{client_fd});
            try ring.pushConnectAddrFixed(0, base + 1, dial.ptr(), dial.len(), .{});
        }

        try collect(&ring, &[_]u64{ base + 0, base + 1 }, &res);
        if (res[0] <= 0) return error.AcceptFailed;
        if (res[1] < 0) return error.ConnectFailed;

        // The request is done, so the record may be wiped at last.
        dial.wipe();

        if (index % 2 == 1) {
            // Drop the table's extra reference before closing the raw fd.
            try ring.updateFiles(0, &[_]posix.fd_t{-1});
        }

        _ = linux.close(@as(posix.fd_t, res[0]));
        _ = linux.close(client_fd);
    }

    // Bind through a stable address too, then listen on the fixed slot itself.
    const fixed_listen_fd = try sockets.createTCPServerSocket();

    try ring.updateFiles(0, &[_]posix.fd_t{fixed_listen_fd});

    var bind_addr = try Ring.sockaddrIn4("127.0.0.1", port);
    try ring.pushBindAddrFixed(0, 3000, @ptrCast(&bind_addr), @sizeOf(posix.sockaddr.in), .{});
    try collect(&ring, &[_]u64{3000}, &res);
    try std.testing.expectEqual(@as(i32, 0), res[0]);

    try ring.pushListen(0, 3001, 8, .{ .fixed_file = true });
    try collect(&ring, &[_]u64{3001}, &res);
    try std.testing.expectEqual(@as(i32, 0), res[0]);

    // The listener registered in the table really accepts: dial it with the
    // caller-owned address path and accept on the raw descriptor of the same
    // socket.
    var dial = try Dial.init(port);
    const client_fd = try sockets.createTCPClientSocket(null);
    defer _ = linux.close(client_fd);

    try ring.pushAccept(fixed_listen_fd, 3002, .{});
    try ring.pushConnectAddr(client_fd, 3003, dial.ptr(), dial.len(), .{});
    try collect(&ring, &[_]u64{ 3002, 3003 }, &res);
    try std.testing.expect(res[0] > 0);
    try std.testing.expectEqual(@as(i32, 0), res[1]);
    _ = linux.close(@as(posix.fd_t, res[0]));
    dial.wipe();

    // Drop the table explicitly: releasing the listener through `deinit` alone
    // is asynchronous, and the next test wants this port back.
    try ring.unregisterFiles();
    _ = linux.close(fixed_listen_fd);
}

test "batch and stream: fixed ops" {
    var ring: Ring = undefined;
    try ring.init(64, null);
    defer ring.deinit();

    const listen_fd = try listenOn(&ring, port);
    defer _ = linux.close(listen_fd);

    const pair = try connectPair(&ring, listen_fd);
    defer {
        _ = linux.close(pair.server);
        _ = linux.close(pair.client);
    }

    try ring.registerFiles(&[_]posix.fd_t{ pair.server, pair.client });

    var res: [2]i32 = undefined;
    var recv_buf: [32]u8 = undefined;
    var echo_buf: [32]u8 = undefined;

    // Two fixed operations, one commit, two completions.
    const batch_payload = "batched fixed";
    var batch = ring.batchedSQ() orelse return error.RingFull;
    if (batch.pushRecvFixed(0, 60, recv_buf[0..batch_payload.len], .{}) == null) return error.RingFull;
    if (batch.pushSendFixed(1, 61, batch_payload.ptr, batch_payload.len, .{}) == null) return error.RingFull;
    try batch.commit();

    try collect(&ring, &[_]u64{ 60, 61 }, &res);
    try std.testing.expectEqual(@as(i32, @intCast(batch_payload.len)), res[0]);
    try std.testing.expectEqual(@as(i32, @intCast(batch_payload.len)), res[1]);
    try std.testing.expectEqualStrings(batch_payload, recv_buf[0..batch_payload.len]);

    // The same two operations over two rounds of one streaming window.
    var stream: StreamSQ = undefined;
    ring.streamedSQ(&stream);

    const rounds = [_][]const u8{ "stream round one", "stream round two" };
    for (rounds, 0..) |payload, round| {
        const recv_idx: u64 = 70 + round * 2;
        const send_idx: u64 = recv_idx + 1;

        if (stream.pushRecvFixed(0, recv_idx, recv_buf[0..payload.len], .{}) == null) return error.WindowFull;
        if (stream.pushSendFixed(1, send_idx, payload.ptr, payload.len, .{}) == null) return error.WindowFull;
        try stream.commit();

        try collect(&ring, &[_]u64{ recv_idx, send_idx }, &res);
        try std.testing.expectEqual(@as(i32, @intCast(payload.len)), res[0]);
        try std.testing.expectEqual(@as(i32, @intCast(payload.len)), res[1]);
        try std.testing.expectEqualStrings(payload, recv_buf[0..payload.len]);
    }

    // A second fixed round trip on the raw path, to be sure the stream left the
    // slots in a usable state.
    try ring.pushSendFixed(0, 80, "after stream".ptr, 12, .{});
    try ring.pushRecv(pair.client, 81, echo_buf[0..12], .{});
    try collect(&ring, &[_]u64{ 80, 81 }, &res);
    try std.testing.expectEqual(@as(i32, 12), res[0]);
    try std.testing.expectEqualStrings("after stream", echo_buf[0..12]);
}

test "registration errors" {
    var ring: Ring = undefined;
    try ring.init(64, null);
    defer ring.deinit();

    const hole = [_]posix.fd_t{-1};
    const four = [_]posix.fd_t{ -1, -1, -1, -1 };

    // No table yet: both update and unregister are rejected by the kernel.
    try std.testing.expectError(error.UnregisterFilesFailed, ring.unregisterFiles());
    try std.testing.expectError(error.UpdateFilesFailed, ring.updateFiles(0, &hole));

    // An empty registration is invalid.
    try std.testing.expectError(error.RegisterFilesFailed, ring.registerFiles(&[_]posix.fd_t{}));

    try ring.registerFiles(&four);

    // Registering twice is refused.
    try std.testing.expectError(error.RegisterFilesFailed, ring.registerFiles(&four));

    // A window that runs past the end of the table is refused.
    try std.testing.expectError(
        error.UpdateFilesFailed,
        ring.updateFiles(3, &[_]posix.fd_t{ -1, -1 }),
    );

    // In-range updates still succeed, and unregistering drops the table.
    try ring.updateFiles(0, &hole);
    try ring.unregisterFiles();
    try std.testing.expectError(error.UpdateFilesFailed, ring.updateFiles(0, &hole));
}
