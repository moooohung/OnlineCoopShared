# Online Co-op Shared

Play Hades II together: 2 to 4 players in the same rooms, over private Steam lobbies and invites.

Experimental, unofficial fan mod. Windows, Steam version of the game.

**Make a backup copy of your save files before you use mods. On Windows, the save files are in `C:\Users\<username>\Saved Games\Hades II`.**

## Features

- Shared rooms, enemies and bosses. Enemy movement, attacks and warnings come from the host's game, so everyone sees the same fight.
- Everyone has their own boons, rewards and shops.
- Everyone votes on the next door. The most votes win, a tie is drawn by lot.
- If you fall, you watch the others. A Revive Token from Charon's shop brings a fallen friend back.
- Play fixed and random Chaos Trials together. Everyone needs to unlock the selected Trial. Random Trials roll each player's equipment separately.
- The host sets the party's Vows. Your own unlocks still determine Fear credit.
- Vote on Charon's Zagreus contract when everyone has access. Dreams remain solo.
- See your friends' builds in your boon list.
- Enemy health grows with the size of the party.
- Shared runs can be continued another day.
- Direct IP / LAN as an alternative to Steam.

## Install

1. Install [r2modman](https://thunderstore.io/c/hades-ii/p/ebkr/r2modman/) (use `Manual Download`, then run the setup executable).
2. Find this mod on the `Online` tab, or use `Install with Mod Manager` on the mod's Thunderstore page. All dependencies are installed automatically.
3. Start the game through the mod manager using `Start Modded`.

If the manager can't find your game: open `Settings`, choose `Change Hades II directory`, and select `Hades2.exe` in the game's `Ship` folder.

Every player needs their own copy of the game and the same version of this mod.

## Play together

1. Everyone loads a save and waits in the Crossroads. Similar progress works best.
2. Open the Hell2Modding menu (usually the `Insert` key) and choose `Online Co-op`.
3. Friends choose `Listen for Steam invites`.
4. The host chooses `Host private Steam lobby`, waits for `Hosting on Steam`, then chooses `Invite Steam friends`.
5. Friends accept the invite in Steam while the game is running.
6. Start the run.

Only play with people you trust. For Direct IP / LAN, the host's UDP port 27777 has to be reachable.

## Settings

The common ones are in the `Online Co-op` menu. All of them are in the mod's config file (`Config editor` in r2modman), for example:

- `RouteVote`, `RouteVoteRule`: vote on doors, and how a vote is decided
- `IndependentDoorRewards`: on by default for each player's own door reward and separate optional rooms; turn off for the original voting mode.
- `ReviveOnBoon`: on by default to sacrifice a boon to revive a fallen friend.
- `ShopTrade`: on by default for shop trades. Both players must enable it.
- `Language`: `auto` follows the game's language, `ko` selects Korean text, and `en` selects English. Use the game's Korean language for the Korean font assets. The Hell2Modding overlay stays in English because its Lua API does not expose font atlas loading; native game panels use localized text.
- `ScaleEnemyHealth`, `EnemyHealthPerExtraPlayer`: enemy health for bigger parties
- `ReviveTokens`, `ReviveTokenCost`: revive tokens and their price
- `ShowOtherShots`, `PlayerOpacity`, `ShowHud`: what you see of the others
- `PlayerName`: the name for Direct IP / LAN

## Good to know

- Finish or give up a shared run before you disable or remove the mod.
- The independent-route option is intended for regular F/G/I/P/Q combat, shop and story rooms. Special regions (including Ephyra, Fields of Mourning and ships), bosses, trials, and incompatible reunion choices retain the shared route.
- A shop trade can be proposed once per shop visit; in the shop use Special Interact (when no gift menu is available) or Up + Special Interact, or choose Open shop trade in the overlay. The recipient may accept from another room when safe. Persistent transferable god boons, gold and Life are supported; limited-use or one-shot boons are excluded. Once payment has been sent, reconnect to the same run and counterpart to finish a pending trade rather than retrying the debit. A permanent disconnection or an unconfirmed engine mutation cannot be safely resolved automatically without risking duplication.
- Boon revivals also wait for a confirmed result after a disconnect. A permanently missing player may leave that reward choice pending; do not assume a timeout means the revive failed.
- Do not use it together with other co-op mods, such as OnlineCoop or OnlineCoopReloaded.
- Chaos Trials: every player must have unlocked the Trial in their own save. Random Trials roll equipment separately and use the host's vows.
- Small visual differences between players can happen, and a slow connection shows friends' attacks later.
- The mod contains `CoopSteam.dll`, a small library made for this mod. It connects the mod to Steam's lobbies, invites and messages. It is not made by Valve and not signed. Its [source code](https://github.com/hades2trucoop/OnlineCoopShared/tree/main/native) is public.
- To report a problem, attach `LogOutput.log` from the profile's `ReturnOfModding` folder. Look through it first: it can contain your Windows user name and player names.

## AI Usage Disclaimer

This mod contains code created by Generative AI:
- The majority of the mod's core logic was created by Generative AI.
- Generative AI was used during bug fixing, for tests and to explain the game's codebase.
- The mod does not contain portraits, textures, voice lines or music created by Generative AI. In the game it uses the art that is already installed with Hades II.
- The mod's icon, description and changelog were created by Generative AI. The icon uses no artwork from the game.
- The following AI models were used: Claude (Anthropic) and GPT models (OpenAI).

## Credits

Based on [OnlineCoop 0.1.10](https://thunderstore.io/c/hades-ii/p/ARRAY/OnlineCoop/) by ARRAY / Scooby (MIT licence).

Thanks to the makers of Hell2Modding, ENVY, Chalk, ReLoad, SJSON and ModUtil.

Not affiliated with or endorsed by Supergiant Games or Valve.
