# zigring

A Zig wrapper for the io_uring to replace the one they killed...

## Registered files

A ring can register a table of file descriptors and then address its slots instead of raw fds:

```zig
try ring.registerFiles(&[_]posix.fd_t{ -1, listen_fd, -1 });
try ring.updateFiles(0, &[_]posix.fd_t{client_fd});
try ring.pushRecvFixed(0, 1, buf, .{});
try ring.pushSendFixed(1, 2, payload.ptr, payload.len, .{});
try ring.pushCloseFixed(3, 0, .{});
```

Registration, per-slot updates and unregistration map to `io_uring_register(2)`; `updateFiles` changes a window of slots
with one syscall, which is the point of the table: connections can come and go without a full re-registration.

## Gotchas

- **The table is yours.** Indices, occupancy and size are the caller's responsibility: the library keeps no slot
  allocator and no copy of the table size. Nothing is validated locally; out-of-range or empty slots come back as
  `-EBADF` in the completion.
- **`updateFiles` is not validated either.** No table (`-ENXIO`), a window past the end of the table (`-EINVAL`) and an
  empty registration (`-EINVAL`) are all coarse errors (`error.UpdateFilesFailed`, `error.RegisterFilesFailed`), and a
  partial application of the window counts as success.
- **`pushCloseFixed` is a close-direct.** It closes the registered file _and_ frees the slot, so once its completion
  reports `res == 0` the slot can be reused by `updateFiles` without re-registering anything, and a later
  `updateFiles(slot, -1)` is a correct no-op. Do not touch the slot between the push and the completion, except to push
  another close on it.
- **Do not `unregisterFiles` with live operations.** In-flight fixed operations then complete with `-EBADF`. `deinit`
  does not unregister: closing the ring fd releases the table, but that release is asynchronous, so rebinding a port a
  registered listener owned may need an explicit `unregisterFiles`.
- **The address must outlive the request.** `pushConnectAddr`/`pushBindAddr` (and their fixed forms) take a pointer the
  kernel reads while the SQE is processed. Build the address with `Ring.sockaddrIn4`/`Ring.sockaddrIn6` into a record
  that lives until the completion. The `pushConnectIp4`/`pushBindIp4` sugar builds it in its own frame, which is unsafe
  under SQPOLL: it is deprecated, kept only for the integration tests, and will be removed in the next major version.
- **Registered files do not make a ring thread-safe.** One ring per submitting thread, as before; use the `Factory` to
  hand out rings.
