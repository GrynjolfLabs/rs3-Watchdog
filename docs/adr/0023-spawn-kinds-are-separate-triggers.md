# Spawn kinds are separate triggers

Entity Spawn listened to NPCs, players, and ground items on one node, and the whole node did not fire while the player was Restricted. That rule is for NPCs. Player Spawn and Ground Item still Fire. Ground Item is also the only one with Mine only, count, and owned. NPC Spawn, Player Spawn, and Ground Item are three triggers. Loc spawn is later. The Location trigger is unchanged.

A saved Entity Spawn whose kind control is `npc`, `player`, or `object` is rewritten to that trigger. Wires to pins the new node does not have are dropped. A preset variable mark on one of those pins is dropped with the wire. A mark on a pin that remains stays on the same node id. Any, a missing kind, a wired kind pin, or any other stored kind stays on Entity Spawn. That type stays registered and off the Palette. While Restricted the whole node does not fire, as it does today.

The content panel and the settings note say NPC spawns, where they used to say Spawn.

## Considered options

One node, with the Restricted check looking at kind. Rejected. That check is how ground items stopped firing, and Mine only already does nothing for NPCs and players.

Split out Ground Item only, and leave NPC and Player on one node. Rejected. Those two do not share a rule for firing while Restricted.

Rewrite a saved Any node into three nodes. Rejected. Any has one `name` wire, and a data input takes one connection.

Rename them Spawn NPC, Spawn Player, and Spawn Ground Item so the alphabetical Palette lists them as a block, or add an order field. Rejected. The names stay NPC Spawn, Player Spawn, and Ground Item.

## Consequences

The Palette keeps sorting the trigger category by display name, so Ground Item, NPC Spawn, and Player Spawn are not a block. None of the three has a kind dropdown or an `entityKind` output. The tile output is labeled Tile. Its stored name stays `coordGrid`, and its data type stays `coordgrid`, so a saved wire still connects. A copy of a saved Entity Spawn stays on that type. The rewrite runs on bucket load, import, and preset load, keeps the node id and layout, and the next save stores the new type.
