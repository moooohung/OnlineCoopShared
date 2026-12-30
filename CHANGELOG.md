# Changelog

## [0.9.41]

Update the whole party together to protocol 628.

- Independent door rewards (on by default), including separation and reunion for regular combat and optional rooms. Special rooms retain the shared route.
- Boon revival and shop trading (on by default), with replay protection and pending recovery after a disconnect.
- Korean native game UI, with English fallback for the overlay.
- The original route voting, token revival, and gifting remain available by default.

## [0.9.40]

Update the whole party together. Back up your saves first.

- Fixed a victory timing issue that could leave players without Chaos Trial credit after killing the final boss. Repeated victory messages count only once.
- Guests now use inactive Vow effects when the game disables Vows.
- Fixed a spectator getting stuck during the Zagreus phase change. This remains an experimental build. A spectator may see Typhon linger at 1 HP until room completion arrives.

## [0.9.38 preview]

Update everyone to protocol 627.

- The host's vows set the combat rules. If the party's Fear exceeds your unlocked maximum, you can still win without earning a Fear record or Testament. Adjust Arcana before joining when the host limits Grasp.
- Charon's Zagreus contract follows the host's roll and requires party-wide access. Vote on it like any other door.
- All four random Chaos Trials use personal kit rolls and shared vows. The game keeps each player's own Trial eligibility, streaks and rewards.

## [0.9.37]

Update the whole party to protocol 626. Dream runs stay solo. The party sees a notice when someone tries the Dream door, and joining a Dream is blocked.

## [0.9.36]

Everyone in the party needs this version. It does not connect to 0.9.31 or older.

Added

- Chaos Trials together. The host picks a Trial at the Pitch-Black Stone, the others head out to join. Every player must have unlocked that Trial in their own save, and if someone hasn't, everybody reads who. Each player's own setup is handed back afterwards, and each keeps their own wins and rewards. A fallen player gets the win too. The random Trials are not included.
- "Share gold or a token" is always there in Charon's shops for everyone who is standing.

Changed

- Gates that cost health: voting costs nothing, and everyone pays only when the whole party goes through. If one player can't pay, everyone reads who, and the party votes again for another door.
- Doors open and everyone leaves at the same moment. Enemies wait until everyone can move.
- Boons: same place and same god for everyone, but each player gets their own three choices.
- Mourning Fields: same reward circles for everyone, and enemies there go for any player.
- Asphodel: one shared green ring.
- Friends and enemies move more smoothly on guests' screens.

Fixed

- Stutters in busy fights.
- A guest's screen could stay black for up to a minute when entering a room.
- A fallen player could get stuck when the others went on to the next room.
- Slow motion from one player's armor break or Death Defiance froze the others.
- Eris, Chaos gates and wells could appear for only some of the players.
- A white ball at the hand of a friend with the staff.

## [0.9.31]

- New icon. Works together with 0.9.30.

## [0.9.30]

First public version (protocol 623). Compared with OnlineCoop 0.1.10, which it is based on:

- Private Steam lobbies and invites.
- Enemies follow the host's game: movement, attacks, warnings and boss phases.
- Friends' attacks, casts, hexes, sprints and familiars are shown.
- Voting on doors, and the party leaves together.
- Watching after a fall, and Revive Tokens in Charon's shop.
- Friends' builds in the boon list, and the party's numbers after a run.
- Shared runs can be continued after everyone has quit.
