# Changelog

All notable changes to Alchemist's Cookbook are listed here.

## 1.1.0

- New: optional **Item Tree** support. If Item Tree is installed, the Cookbook window gets an **Item Tree** button (top right) that opens Item Tree on what the selected recipe makes. Item clicks on Cookbook items now go through the game's own item click, the one bag slots use, so Ctrl + right-click (or whatever click you chose in Item Tree's settings) opens the tree on a recipe, its product or a reagent, Shift-click links the item into an open chat box and Ctrl-click tries it on. Item Tree's own "tree for the hovered item" key now works while you hover a Cookbook item too: Item Tree only looks at the game's tooltips and the Cookbook shows items in its own, so the Cookbook listens for that same key (whatever you bound) only while one of its item tooltips is up and passes every other key straight through. Item Tree's usual block (status, uses, hint) already shows on the Cookbook's tooltips and needs nothing.
- New: optional **Korwin Economy** support. If Korwin Economy is installed, a block under the reagents shows its numbers for the selected recipe: cost (every reagent at the cheaper of its auction and vendor price, so vendor prices Korwin Economy has learned fill in what Auctionator has no price for), **Profit if sold to vendor**, **Profit if sold at auction** (after the 5% cut), **Buy below** (the most to pay for an auction reagent and still profit if sold to a vendor) and **Disenchant** value for gear. Hover the block for the full breakdown. Reagent tooltips add the price used and its buy-below price. A **Korwin** button opens Korwin Economy's recipe report. The product's disenchant breakdown goes on the Cookbook tooltip only if you turned on "Disenchant value on item tooltips" in Korwin Economy, as it does for the game's own tooltips.
- Both are optional and off the moment the other add-on isn't loaded: nothing changes and nothing errors without them. Each has a switch on the settings page ("Works with other add-ons") and as a command: `/acook itemtree [on|off]`, `/acook korwin [on|off]`. The switches are greyed out with "(not installed)" when the add-on isn't there. Both are listed as optional dependencies (`ItemTree`, `KorwinEconomy`), so they load first when present.
- Cleanup: removed an unused helper and three shadowed local names found by luacheck (the file now lints clean).

## 1.0.5

- Tested in-game on WoW Forever 1.60.1.
- Optional Auctionator support: if Auctionator is also installed, the Cookbook automatically shows **To Craft** and **Profit** under the reagents (profit after the 5% auction house cut, red for a loss, `(incomplete)` if a reagent isn't priced) and the same **Vendor** / **Auction** prices on item tooltips that Auctionator shows in your bags. Nothing to configure. Alchemist's Cookbook is complete on its own; without Auctionator nothing is missing or different — they just get even better together.

## 1.0.4

- Code cleanup: removed a leaked global variable. The add-on name is now kept in a local (`addonName`) instead of a follow-up assignment that looked like a global write to lint tools.

## 1.0.3

- Fixed: item tooltips in the Cookbook could compare against the wrong gear. While crafting (for example smelting with the Mining window open), hovering a weapon could show "Equipped With: Mining Pick" and a "Press SHIFT-C to cycle through your main-hand items" line, because the game paired the item with the profession tool in your bags.
- Cookbook item tooltips now compare only with what you're actually wearing in that item's slot: main hand and off hand for weapons, off hand for shields and held items, both slots for rings and trinkets. Profession tools and other items in your bags are never used.
- The compare follows the default UI's rule: it shows while you hold Shift (or your compare key), or all the time if you have "always compare items" turned on. It updates when you press or release Shift or change gear.
- The Cookbook now shows item tooltips in its own tooltip window instead of the game's main one, so it never touches the game's built-in compare.

## 1.0.2

- New recipe filters, as small checkboxes next to the search box and on the settings page:
  - **Skill-ups only** shows only recipes that can still raise your skill (orange, yellow or green) and hides grey ones.
  - **Have materials** shows only recipes you can make at least one of right now from your bags. Tick **+ bank** to count your bank too (as of your last bank visit); it only appears once Have materials is ticked.
- The filters combine with each other and with search. Headers with nothing left under them are hidden, and if nothing matches you get a short message saying which filters are on.
- Slash commands: `/acook skillup`, `/acook have` and `/acook bank` toggle them (add `on` or `off` to set them directly).
- Filters are saved per account. "Defaults" on the settings page turns them off.
- Fixed: a scan that ran while the game was still loading a profession could save it as an extra "Unknown 0/0" tab. Placeholder names (Unknown, in any language) and skill 0/0 are now never saved; the Cookbook works the name out from the skill line or the recipes, or waits and scans again. Any "Unknown" list saved earlier is removed when you log in (chat says so), so just open that profession again.

## 1.0.1

- Fixed the live crafting line. "Done so far" stayed at 0 during a repeat craft, because each finished craft refreshes the open profession's recipe list and the Cookbook treated the next cast as a new batch. Batches are now matched by their spell, so a refresh no longer resets the count.
- Each finished craft is counted once: from the cast finishing, or from the "You create: [item]" chat line if the cast event doesn't arrive. The two are never added together.
- The batch size is read once, when the first cast starts (remaining crafts + 1, the same way the game's own Professions window works it out). "Left" is then the batch size minus what's done, so it can't jump around if the game's own count updates late. Pressing Create or Create All again with a bigger queue starts a new batch.
- The line now reads like `Crafting [Tin Bar]: 2 of 5 done, 3 left` ("left" includes the one being made right now). It clears when the batch finishes, when you jump or move to cancel, or about 8 seconds after crafting stops on its own (for example, out of ore).

## 1.0.0

- First release for WoW Forever (Interface 16001).
- Saves each profession's recipes (per character) whenever you open it the normal way.
- Cookbook window: one tab per saved profession, search by recipe or reagent name, collapsible headers, how many you can make right now, reagent "have / need" counts (bags, plus bank), item tooltips, and a live line while repeat-crafting.
- Minimap button, keybind, `/acook` and `/cookbook`, Esc to close, and a settings page under Esc > Options > AddOns > Alchemist's Cookbook.
- Read-only: never crafts, casts, or opens or closes a profession window.
