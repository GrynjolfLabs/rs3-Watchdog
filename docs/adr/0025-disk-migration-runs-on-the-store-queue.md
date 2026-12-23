# Disk migration runs on the Store queue

A legacy `global` document, the legacy preset library, and each numeric `player_<digits>` key used to copy onto the split keys inside plugin startup. That copy decoded every document and wrote every new key in one Lua callback. The client ends a callback at 1000ms, so a large library could fail the load and retry the same oversized callback on the next launch. Disk migration now lists keys and enqueues one job per document. Job order is `global`, then presets, then each numeric character key whose split key is absent. A later logic tick either decodes one of those documents or writes two keys. Migration writes use the Store queue and the same two-commits-per-tick budget as import, bulk delete, and a large move. ADR 0022 still owns the split-key layout, the legacy snapshot, the size cap, and the rule that a missing new key means migrate.

## Considered options

Keep finishing the copy inside startup, and only compress or chunk the writes. Rejected. Decode plus every `SetString` still shares the startup second.

Decode on the same tick as the first writes. Rejected. A large JSON decode and `SetString` must not share that second.

Deserialize every graph during the copy, as the old startup path did. Rejected. The copy stores each saved graph and Layout as they sit. Deserialize waits for the load queue, and that queue stays idle until the whole batch finishes or fails.

Copy character Buckets on the bucket-loader call, after a queued `global` copy. Rejected. A late tracking-id read would still decode and write that document in one callback, and a listed character would copy while the rest of the batch was still open.

## Consequences

Startup lists PersistentDB keys and enqueues `global` when `scope_global` is absent and the legacy value is present, then the preset library when `scope_presets` is absent and `presets` is present, then each numeric `player_<digits>` key whose new key is absent. It does not decode or write those documents in the plugin script. A display-name `player_*` key stays unread. If listing keys fails, `global` and presets still enqueue, and the bucket loader enqueues the current character when the tracking id is known. If that character's copy is already in the batch, the loader waits. Tests that leave the write budget off still finish the copy inside the call.

A decode tick writes nothing. A write tick commits at most two keys. Scope writes stay in the previous order: the infobox anchor when this is the legacy global document, then each alert key, then the scope key. The preset job writes each payload key, then `scope_presets`. A point already on the infobox key wins. The copy does not call Deserialize.

The manager may open while the batch is open. Tabs, row actions, create, import, export, enable, rename, delete, reorder, lift, and bulk actions are disabled. A line says the alerts are being moved. A disabled slider shows finished jobs over jobs queued.

A size refusal, a false `SetString`, a throw, or a decode timeout fails that job, leaves the new key absent, and keeps the legacy bytes. One failed job does not stop the rest of the batch. An unreadable legacy scope still creates no new key. A failed copy of a character who is not loaded stays a log line. The load that later arms that character shows the dialog and still uses the legacy document. Shutdown drains what that callback can. An unfinished copy stays retryable on the next startup, and the retry overwrites alert keys written before the crash.

After the batch, `global` and the current character load as they do today. No alert graph is restored until every disk-migration job has finished or failed.

Plugins start while the player is logged in. The ADR 0022 sentence that the player does not have to be logged in is stale.
