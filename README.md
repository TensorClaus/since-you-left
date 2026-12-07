# Since You Left

A Factorio 2.1 mod for shared multiplayer maps. When you join, it shows you what other players built, planned or removed while you were offline, so you don't have to fly over the whole base or ask what your friends did.

![The list that opens when you join, with every changed entity outlined](docs/list.jpg)

Get it on the [Factorio mod portal](https://mods.factorio.com/mod/tensorclaus_since_you_left), or in game under **Mods → Install**.

## What it does

- **A button, not a pop-up.** When you join, a chat line says who changed how many places, and a radar button at the top left shows how many areas are new. Click it, or press **Ctrl + Shift + L** (rebind under Settings → Controls → Mods), to open the list. `/since` works too.
- **A list you can move.** Drag the window by its title bar; it stays where you put it. Close it with the X or the hotkey.
- **Plain rows.** Each row has the main entity's icon, who did what (`friend built 27, planned 20, removed 3`), and how long ago and where from your character (`2 h ago · 340 m NE`, or `on Vulcanus`). Hover a row for the breakdown by type.
- **Click to look.** Clicking a row's icon or text moves the camera there in remote view. Your character stays put. The same building placed in many spots (artillery across the map, say) shares one row, with **<** and **>** buttons to step through the spots.
- **Filters.** With changes on more than one planet or platform, or by more than one player, drop-downs above the list narrow it down.
- **Outlines in the world.** Every changed entity gets its own outline: green built, blue planned (blueprint ghosts not built yet), red removed. On the map (M) each area gets a dashed box and label. Only you see them.
- **Seen, not gone.** Once you've looked at an area and moved on (in person, in remote view or on the map), or after 2 hours of your online time, its row dims and moves to the bottom and its highlights hide. Nothing disappears on its own: tick a row to show its highlights again. **Mark all seen** does it for everything; **Clear seen** removes seen rows. Seen rows also go when you next join.
- **Right names on robot work.** Robot builds are credited to whoever placed the ghost, robot deconstruction to whoever marked it.

![Each changed entity outlined: new assemblers, belts and inserters in green, removed belts in red](docs/outlines.jpg)

Commands: `/since` opens or closes the list, `/since-debug` shows what the mod has recorded.

## Installing

**In game (Windows and Linux):** Main menu → **Mods** → **Install** → search **Since You Left** → **Install**.

**By hand:** put the zip from the mod portal (don't unzip it) in your mods folder:

- Windows: `%APPDATA%\Factorio\mods`
- Linux: `~/.factorio/mods` (Flatpak Steam: `~/.var/app/com.valvesoftware.Steam/.factorio/mods`)

**Dedicated server:** back up the save, put the zip in the server's `mods` folder and restart. Players get the mod automatically when they connect. Tracking starts when the mod is added.

## How it works

- Listens to build, mine, deconstruct and ghost events and stores a small record per change (who, what, where, when, in game ticks) in the save.
- On join, groups the records made since your last visit into areas of changes a few tiles apart (4 to 8, depending on where they fall on a 4-tile grid), and draws them with `LuaRendering` for your player only.
- Runs only when something is built or removed, plus a check once a second while you have areas showing. Records are deleted once every player has seen them.

No gameplay changes: no entities, recipes or settings, only a hotkey. Safe to add to an existing save.

## Known limits

- An area keeps the label it had when you joined: if robots finish a blue planned area while you're online, it stays blue until you look at it.
- Tiles (landfill, concrete, platform foundation) aren't tracked.
- Things destroyed by biters or damage aren't listed, on purpose: only what players build or remove. Entities a mod destroys by script aren't listed either.
- A long belt or rail line links every change it touches, so a big connected build can come out as one row. The breakdown under it still lists every type.
- Text is in English only so far; translations go in `locale/<language>/locale.cfg`.
- In single player there's nobody else to track, so it does nothing.

## Building a release zip

The portal zip must contain a single folder named `tensorclaus_since_you_left_<version>` with `info.json`, `control.lua`, `data.lua`, `locale/`, `changelog.txt` and `thumbnail.png`. Leave out `.git/`, `.gitignore`, `README.md`, `LICENSE`, `docs/` and `tests/`.

Run the tests from the repo root with `lua tests/since_you_left_test.lua` (Lua 5.1+ or LuaJIT; Factorio is stubbed).

## License

MIT, see [LICENSE](LICENSE).

## Disclosure

Built by TensorClaus with AI assistance (Anthropic's Claude): the Lua, the text and the images were drafted with it and tested in-game by hand. The screenshots are real in-game captures.
