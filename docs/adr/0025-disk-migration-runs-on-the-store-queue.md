# Disk migration runs on the Store queue

A legacy `global` document used to copy onto the split keys inside plugin startup. That copy decoded the document and wrote every new key in one Lua callback. The client ends a callback at 1000ms, so a large library could fail the load and retry the same oversized callback on the next launch. Disk migration of `global` now lists keys and enqueues the copy. A later logic tick either decodes that one document or writes two keys. Migration writes use the Store queue and the same two-commits-per-tick budget as import, bulk delete, and a large move. ADR 0022 still owns the split-key layout, the legacy snapshot, the size cap, and the rule that a missing new key means migrate.

## Considered options

Keep finishing the copy inside startup, and only compress or chunk the writes. Rejected. Decode plus every `SetString` still shares the startup second.

Decode on the same tick as the first writes. Rejected. A large JSON decode and `SetString` must not share that second.

Deserialize every graph during the copy, as the old startup path did. Rejected. The copy stores each saved graph and Layout as they sit. Deserialize waits for the load queue, and that queue stays idle until the copy finishes or fails.

## Consequences

Startup lists PersistentDB keys and enqueues the `global` copy when `scope_global` is absent and the legacy value is present. It does not decode or write that document in the plugin script. Tests that leave the write budget off still finish the copy inside the call.

A decode tick writes nothing. A write tick commits at most two keys. Writes stay in the previous order: the infobox anchor when this is the legacy global document, then each alert key, then `scope_global`. A point already on the infobox key wins. The copy does not call Deserialize.

The manager may open while the copy is open. Tabs, row actions, create, import, export, enable, rename, delete, reorder, lift, and bulk actions are disabled. A line says the alerts are being moved. A disabled slider shows finished jobs over jobs queued.

A size refusal, a false `SetString`, a throw, or a decode timeout fails the copy, leaves `scope_global` absent, and keeps the legacy bytes. An unreadable legacy document still creates no new key. Shutdown drains what that callback can. An unfinished copy stays retryable on the next startup, and the retry overwrites alert keys written before the crash.

Plugins start while the player is logged in. The ADR 0022 sentence that the player does not have to be logged in is stale.
