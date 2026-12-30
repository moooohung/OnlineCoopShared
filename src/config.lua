return {
  version = 1;
  enabled = true;
  Language = 'auto';               -- auto, ko, en
  IndependentDoorRewards = true;  -- independent routes and rewards
  ReviveOnBoon = true;             -- boon sacrifice
  ShopTrade = true;                -- shop trade

  -- Lobby
  PlayerName = 'Melinoe';
  HostPort = 27777;
  JoinAddress = '';
  -- Connect without the overlay (useful on Mac/CrossOver where ImGui can crash):
  -- 'off', 'host' (open the lobby at startup) or 'join' (join JoinAddress at startup)
  AutoConnect = 'off';
  EnableOverlayUI = true;          -- set false to skip the ImGui window and HUD entirely
  -- Hell2Modding turns V-Sync off while its menu is open, and some graphics
  -- drivers crash after about a minute of that. Close the menu after this many
  -- seconds, and right after Host or Join (0 = only after Host or Join).
  MenuAutoCloseSeconds = 40;

  SharedGuards = true;
  SharedCombat = true;
  HostAttacks = true;
  ShareBossPhases = true;
  ReviveTokens = true;             -- a fallen player stays in the run and watches; a token from Charon's shop revives them
  ReviveTokenCost = 200;           -- gold for one (the same as a Death Defiance refill)
  PartyRescue = false; -- one extra last stand per player per shared run
  -- Party rules
  FollowHostRoute = true;          -- clients go through the same rooms/encounters as the host
  WaitForParty = true;             -- host's doors stay shut until everyone cleared the room
  AnyonePicksDoor = true;          -- any player's door sends everyone there (the host's setting decides)
  RouteVote = true;                -- host: everyone votes on the next door (use a door to vote); off: the first pick decides
  RouteVoteRule = 'most';          -- host: 'most' votes win, a tie is drawn by lot; 'all': everyone has to want the same door; 'host': the host has the last word
  WheelTogether = true;            -- a ship sails on once everyone is at their wheel
  MoveTogether = true;             -- go through the door by yourself when the party goes on
  ShareEnemyDamage = true;         -- your hits/kills apply to the same enemy in everyone's world
  ScaleEnemyHealth = true;         -- scale enemy HP by party size
  EnemyHealthPerExtraPlayer = 0.75; -- +75% enemy HP per extra player (2p 1.75x, 3p 2.5x, 4p 3.25x)
  PartyPressure = false;          -- host adds normal enemies and shortens attack recovery per extra player
  IndependentLoot = true;          -- every player rolls their own boons, relics and shops
  PreferDifferentBoons = false;    -- your boon offers lean towards boons your friends don't have yet
  ShareEffects = true;             -- Weak, Daze and Freeze on an enemy hold in everyone's world
  ForceAsphodelRift = false;       -- testing: Chronos drags you into Asphodel whenever the game allows it (Ephyra, 3rd room on, once a run)
  SkipAsphodelDoor = true;         -- when Chronos drags you into Asphodel, a door beside you skips it (for the whole party)

  -- Visuals
  ShowOtherPlayers = true;
  ShowOtherShots = true;           -- also draw their shots and effects (they only hurt in their own game)
  PlayerOpacity = 1;               -- how solid the other players are drawn (1 = as in their own game)
  ShowHud = true;
  ShowResults = true;              -- the party's numbers: a tab on the victory screen, a table in the Crossroads after a defeat
  SendRate = 20;                   -- position updates per second
}
