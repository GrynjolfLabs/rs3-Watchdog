# Game Message Any is every non-player chat line

Any on the Game Message trigger meant the union of that trigger's Chat Type Groups, so the two chat triggers would not fire on each other's lines. Any now means every chat line that is not a player chat line. A player chat line is a `ChatType` listed on a Player Chat group. Game Message Any reads those groups, so a type added there drops out of Any on its own. A missing or unrecognized type counts as Any. The dropdown label stays Any, and the stored value stays `any`. A named group still matches only that group's ids. Player Chat is unchanged. The Palette calls the Game Message trigger "Fires on any non-player chat message."

## Considered options

Keep Any as the union of the Game Message groups. Rejected. A `ChatType` with no Game Message group never reached a node left on Any, and Any is the default.

Keep the old union as a second dropdown choice. Rejected. The stored value `any` takes the new meaning, including on alerts already saved.

## Consequences

A saved Game Message trigger whose type is Any, and a new one, fires on lines that previously matched neither trigger, once Message contains passes. That includes Engine, examine, mod chat, channel notifications, console, requests, and later `ChatType`s that no Player Chat group lists. A named group does not gain those lines. The Friend login preset stays on Login/Logout.
